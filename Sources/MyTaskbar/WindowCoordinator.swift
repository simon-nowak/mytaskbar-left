import AppKit
import ApplicationServices
import os

enum CoordinatorStatus: Equatable {
    case idle
    case running
    /// §5: chunk 3 renders one "Grant Accessibility access" item, never three empty bars.
    case untrusted
    /// §4: `dlsym` failed, so there is no AX ↔ CGWindowID mapping. One disabled item.
    case identityUnavailable
}

/// §11d / **I7's ledger entry: what we asked for, and the geometry the world showed us when we
/// asked.** Both halves are load-bearing, and the second is the one that stops the loop.
///
/// §11d's rule 1 says to record the frame we set and ignore the next resize notification "when it
/// matches", and **that is not sufficient, which is worth writing down because it is the plan's own
/// wording.** An app is free to answer a size write with something other than what we asked for:
/// iTerm2 — the app in the user's original complaint — rounds a window's height to whole character
/// cells. Its window therefore *still* reaches below the bar after our write, the next pass
/// computes the same target and writes again, the app rounds again, and MyTaskbar spins forever
/// writing into another process. Matching on the frame makes it worse rather than better: a
/// clamped answer never matches, so nothing would ever be suppressed.
///
/// This is the guard that actually terminates: **one write per (target, observed geometry).** An
/// app that clamps is written to twice — once for the geometry we saw, once for the geometry it
/// chose — and then never again until something outside this app changes that geometry. An app
/// that refuses outright is written to exactly once.
///
/// **`observed` is therefore also the expiry**, and reading this type as "windows we have already
/// handled" is the bug that shipped: an entry is a fact about one rect, and a window observed at a
/// different one has left it behind. `moveWindowsClearOfTheBar` drops the entry there, which is
/// the only reason a re-zoom or a monitor being reconnected — both of which restore a rect this
/// table has already seen — do not leave the window under the bar until the next relaunch.
///
/// Keyed by *element* rather than by wid, in `TrackedApp` rather than on the coordinator: elements
/// are never recycled, so a new window can never inherit a dead sibling's answer the way a reused
/// `CGWindowID` could (finding 94's keying question, one layer over), and the whole table dies with
/// its app in finding 33's teardown.
private struct ResizeAttempt: Equatable {
    let target: Rect
    let observed: Rect
}

/// Per-pid AX state. Reference type so a mutation cannot land on a stale dictionary copy.
/// Main-actor-only by construction: nothing here ever leaves `WindowCoordinator`, which is
/// why the platform handles behind `ElementRef`/`ObserverRef` not being Sendable never comes up.
private final class TrackedApp {
    let pid: pid_t
    let element: ElementRef
    let observer: ObserverRef
    var name: String
    /// M4 (§11b). `var` and not `let`: `runningApp(pid:)` can answer nil for the identifier at the
    /// moment we attach, and an app that stays nil is permanently unpinnable — so `attach` fills it
    /// in on any later pass that does resolve it. See the assignment there.
    var bundleID: String?
    /// element → wid, cached at discovery. This cache is mandatory, not an optimisation:
    /// a `kAXUIElementDestroyed` element may not be passed to *any* AX function, so
    /// `_AXUIElementGetWindow` cannot run at destroy time. Do not add a "resolve the wid
    /// here" line to the destroy handler — it appears to work and fails intermittently.
    /// ponytail: linear identity scan; a handful of windows per app.
    var windows: [(element: ElementRef, wid: WindowNumber)] = []
    /// finding 82: wids whose liveness probe failed on the **previous** reap pass. The reaper is
    /// only a backstop for a missed `kAXUIElementDestroyed` — the normal removal path is that
    /// notification, which is immediate — so requiring two *consecutive* confirmations delays
    /// nothing a user experiences and makes a transient element swap a complete no-op.
    var reapCandidates: Set<WindowNumber> = []
    /// §11d / I7: the one auto-resize attempt already made for each of this app's windows. See
    /// `ResizeAttempt`.
    var resizeAttempts: [ElementRef: ResizeAttempt] = [:]
    /// §11d rule 1: windows we have just written a size to, and therefore expect one
    /// `kAXWindowResized` echo back from. Consumed one-shot by the notification handler, so our own
    /// write does not feed the debounced pass.
    /// ponytail: a write the app never answers leaves one stale entry, which swallows one later
    /// resize notification for that window and costs a display re-tag that any other event
    /// repairs. Give it a deadline only if that is ever observed.
    var resizeEchoes: Set<ElementRef> = []

    init(
        pid: pid_t, element: ElementRef, observer: ObserverRef, name: String, bundleID: String?
    ) {
        self.pid = pid
        self.element = element
        self.observer = observer
        self.name = name
        self.bundleID = bundleID
    }
}

/// Owns the AX observers and the `NSWorkspace` subscriptions, and feeds the pure reducer.
/// No UI: chunk 3 reads `model.bars(mainDisplayID:)` and draws it.
///
/// finding 91: every platform call goes through `WindowSource`, so this type contains policy
/// only — which failure retries, which notification is registered on which element, what may
/// remove a window — and a test can drive all of it without AX.
@MainActor
final class WindowCoordinator {
    /// finding 71: **every status change repaints.** Status does not travel through `emit()` —
    /// that broadcast is gated on `model != before`, which a status change does not touch — so
    /// without this a revoked grant leaves the bars listing windows that no longer exist and
    /// nothing ever corrects them: the observers are gone, so nothing will ever emit again.
    /// This is half the fix; see `teardownAll()` for the other half and why each is useless
    /// alone.
    private(set) var status: CoordinatorStatus = .idle {
        didSet { ModelBroadcast.didChange?() }
    }
    private(set) var model = WindowModel()

    /// §3.3: the displays whose *currently active* Space is a fullscreen Space. The bar is
    /// hidden on exactly those, **per display** (finding 32) — with separate Spaces per
    /// display, a global rule would blank the other two bars while the user is fullscreen on
    /// one.
    ///
    /// Same reason `status` has a `didSet`: this does not travel through `emit()`, whose
    /// broadcast is gated on the *model* changing, and a Space going fullscreen changes no
    /// window state whatsoever. Unlike `status` it is reassigned on every tag pass, so the
    /// comparison is what keeps a repaint tied to a real change.
    private(set) var fullscreenDisplays: Set<DisplayNumber> = [] {
        didSet {
            guard fullscreenDisplays != oldValue else { return }
            ModelBroadcast.didChange?()
        }
    }

    private let source: WindowSource
    private var tracked: [pid_t: TrackedApp] = [:]
    /// pids that will never attach (finding 58). Cleared when the pid stops running.
    private var quarantined: Set<pid_t> = []
    private var appScanToken = 0
    private var tagPassToken = 0
    private var rediscoverToken = 0
    private var subscribed = false
    private var liveDisplays: Set<DisplayNumber> = []
    private let log = Logger(subsystem: "io.gitlab.dave3991.mytaskbar", category: "model")

    /// §3.2 drops the own-pid filter from the *CGWindowList* predicate, correctly: our
    /// panels sit above layer 0. It says nothing about the AX layer, where the same filter
    /// is load-bearing for a different reason — an observer on ourselves means our own
    /// panels enter the model through `kAXWindows`, and every self read re-enters our own
    /// AppKit synchronously (§3.1 names that as a crash class). Nothing is gained: a bar
    /// must never list itself.
    private let ownPID: pid_t

    /// finding 90's failure state — "tracked but empty" — is invisible from the model, which is
    /// exactly why `scanApps`'s `tracked[pid] == nil` gate could not recover it. Exposed because
    /// it is the one fact that distinguishes that state, and it is what the log line already
    /// prints.
    var trackedAppCount: Int { tracked.count }

    init(source: WindowSource = RealWindowSource()) {
        self.source = source
        self.ownPID = source.ownPID
    }

    func start() {
        source.onEvent = { [weak self] event in self?.handle(event) }
        source.setMessagingTimeout(0.5)

        guard source.windowIdentityAvailable else {
            status = .identityUnavailable
            log.error("_AXUIElementGetWindow is unavailable — no AX/CGWindowID mapping (§4)")
            return
        }
        // §3.3 / finding 88: the *other* private symbol, and deliberately **not** the guard
        // above. A missing `CGSSpaceGetType` costs one cosmetic feature — the bar stays
        // visible over fullscreen Spaces, exactly the status quo — so it is logged once here,
        // never retried, and changes no status. Making the two private symbols "consistent"
        // would take the whole app down over a cosmetic problem.
        if !source.spaceTypeAvailable {
            log.error("CGSSpaceGetType is unavailable — the bar will stay visible over fullscreen Spaces (§3.3)")
        }
        // finding 90. §3.1's cold-start pass runs **once**, from `beginIfTrusted()`. AX is
        // unavailable while the screen is locked, so a launch during a lock enumerates almost
        // nothing, and I2 forbids the sweeping timer that would notice later: measured, 8 windows
        // against 26 for a process started twenty minutes apart. `subscribeAvailability` carries
        // the two notifications that say AX plausibly works again, and it is called from here
        // rather than from `subscribeWorkspace()` on purpose: the pass has to be reachable from
        // **every** status, not only from `.running`. A launch that never got past `.untrusted` —
        // and the `teardownAll()` edge below — need the same trigger, and `subscribeWorkspace()`
        // only ever runs after a successful trust check.
        source.subscribeAvailability()
        beginIfTrusted()
    }

    // MARK: - Events in

    /// §3.1's event layer, now one switch. Each branch is the handler that used to be an
    /// `@objc` selector on this class; the subscriptions themselves moved to `WindowSource`.
    private func handle(_ event: WindowSourceEvent) {
        switch event {
        case .appsChanged:
            scheduleAppScan()

        case .appTerminated(let pid):
            // Precise counterpart to scanApps' sweep, and the one that beats pid recycling.
            quarantined.remove(pid)
            detach(pid)

        case .appActivated(let pid):
            if tracked[pid] == nil { scheduleAttach(pid) } else { reconcile(pid) }
            // M3: the frontmost app changed, so the one focused item on the whole bar changed.
            // After the reconcile, so a window discovered by it can be the one that lights up.
            updateFocus()

        case .appHidden(let pid):
            emit([.appHidden(pid: pid)])
            scheduleTagPass()

        case .appUnhidden(let pid):
            emit([.appUnhidden(pid: pid)])
            scheduleTagPass()

        case .activeSpaceChanged:
            // finding 16: during a Space transition CGS still answers with the Space being
            // *left*, so read after a one-shot delay. I2 permits one-shot; nothing repeats.
            scheduleTagPass()

        // Not in §3.1, and it needs to be: without it, unplugging a display leaves every
        // window cached on it attributed to a display that no longer has a panel. finding 36
        // is why it is debounced rather than direct — `didChangeScreenParameters` also fires
        // on EDR headroom changes, which HDR video does in bursts.
        case .screenParametersChanged:
            scheduleTagPass()
            // **finding 35's shape, and the reason the debounced pass alone is not enough here.**
            // `didChangeScreenParameters` is posted when the *display* layout changes, and
            // WindowServer then spends the better part of a second relocating and rescaling windows
            // onto whatever displays remain. The 250 ms pass therefore reads geometry that is still
            // in motion: a window that ends up under the bar arrives there after we looked, and
            // auto-resize waits for the next unrelated event to notice. Windows whose app posts no
            // `kAXWindowMoved` for a WindowServer-driven move wait for an app activation.
            //
            // Deliberately `scheduleTagPass()` rather than a second `tagOnScreen()`: an EDR headroom
            // change posts this notification in bursts during HDR video (finding 36), and routing
            // the late one back through the same debounce collapses a whole burst into one pass —
            // the extra cost of a storm is one no-op closure per notification, not one
            // `CGWindowList` read per notification.
            source.after(1.0) { [weak self] in self?.scheduleTagPass() }

        case .axMayBeUsableAgain:
            axMayBeUsableAgain()

        case .grantMayHaveChanged:
            recheckGrant()

        case let .axNotification(name, element):
            handle(notification: name, element: element)
        }
    }

    /// A wake from sleep with the screen locked delivers both of finding 90's notifications,
    /// seconds apart, so this is debounced exactly like the tag pass. A redundant run is harmless
    /// anyway — the pass is idempotent through the existing-pid and existing-wid guards — the
    /// debounce just stops it costing one `kAXWindows` per app twice.
    private func axMayBeUsableAgain() {
        recheckGrant()
        rediscoverToken += 1
        let token = rediscoverToken
        source.after(0.5) { [weak self] in
            guard let self, token == self.rediscoverToken else { return }
            self.rediscoverAll()
        }
    }

    /// finding 90's fix, and **the part that a literal reading of the plan misses**: re-running
    /// `scanApps()` alone does not fix the reported bug.
    ///
    /// Two failure shapes come out of a locked-screen cold start, and only one of them
    /// self-heals. If `makeObserver` fails, the pid never enters `tracked`, so the next
    /// KVO-driven `scanApps()` reschedules it — that one recovers on its own. If the observer
    /// attaches and only `kAXWindows` fails, the pid **is** in `tracked` with zero windows, and
    /// `scanApps()` skips it forever (`tracked[pid] == nil` is its whole gate). That is the
    /// state the user reported — "I have to tap into window to see app on taskbar" — because
    /// `didActivateApplication` → `reconcile` is then the only path left, and it re-discovers
    /// **one** app.
    ///
    /// **The second shape is the one that happens, and it is measured, not inferred.** A build
    /// launched during a real screen lock (2026-08-09 17:49:51, lock at 17:49:10) reported
    /// `over 80 tracked apps` while the model held **zero** windows: `AXObserverCreate` and
    /// `AXObserverAddNotification` both succeed on a locked screen, and only the `kAXWindows`
    /// read fails. So `scanApps()` on its own — the obvious reading of finding 90's fix — would
    /// have skipped all eighty and changed nothing. The loop below is the half that matters.
    ///
    /// So both halves are needed, and the second is `scheduleAttach` rather than `reconcile`
    /// deliberately: `attach` skips observer creation for an already-tracked pid and goes
    /// straight to `discoverWindows`, which makes it §3.1's pass verbatim — including the
    /// bounded 3-attempt backoff. `reconcile` has no retry, so a pass that fired while AX was
    /// still settling would have left the bug in place with nothing to try again.
    ///
    /// finding 92: **the retry order is I5.** Each pid draws its app `seq` when its first window is
    /// discovered, and `bars()` orders apps by that `seq` — so whatever order this loop attaches in
    /// *is* the order the apps appear on the bar. Driven from `Array(tracked.keys)` that was
    /// dictionary hash order, seeded per process, which made the whole bar's app order arbitrary
    /// after a locked cold start where a normal cold start follows `runningApps`. Same set, ordered
    /// source: `scanApps()` already walks `runningApps`, so this reuses the one ordering the rest
    /// of the app treats as canonical. Not a "restore the previous sequence on re-adoption"
    /// mechanism — this is an ordering *source*, and the recovered bar only has to match what a
    /// normal cold start would have produced.
    private func rediscoverAll() {
        guard status == .running else { return }
        let count = tracked.count
        log.notice("finding 90: re-running §3.1's discovery pass over \(count, privacy: .public) tracked apps")
        scanApps()
        // The set semantics are `tracked`, not `runningApps`: every tracked pid gets its retry.
        // The leftover loop is not decoration — `scanApps()` above detaches what is missing from
        // *its* read of `runningApps`, and this is a second read of a list the system owns, so a
        // pid can be tracked and absent here. Sorted rather than hash-ordered for the same reason
        // as the main loop: whatever order this attaches in is bar order.
        var remaining = Set(tracked.keys)
        for app in source.runningApps where remaining.contains(app.pid) {
            remaining.remove(app.pid)
            scheduleAttach(app.pid)
        }
        for pid in remaining.sorted() { scheduleAttach(pid) }
    }

    /// finding 90's related risk, **closed rather than flagged**. `.apiDisabled` from any AX read
    /// routes to `teardownAll()`, which sets `.untrusted` and paints §5's grant item. If AX can
    /// answer `apiDisabled` while the screen is locked, the bar claims the permission was
    /// revoked when it was not — and nothing would ever correct it, because the
    /// `com.apple.accessibility.api` watcher only fires on a *real* grant change and the grant
    /// never changed. The plan asserts the unlock trigger recovers that state; it only does
    /// through this line, since every other recovery path is gated on `.running`.
    ///
    /// Shared with the grant watcher so there is one definition of "the grant is live again,
    /// restart" rather than two that can drift.
    private func recheckGrant() {
        guard status == .untrusted, source.isTrusted(prompt: false) else { return }
        source.stopWatchingGrant()
        beginIfTrusted()
    }

    // MARK: - Permission

    private func beginIfTrusted() {
        guard source.isTrusted(prompt: true) else {
            status = .untrusted
            log.notice("Accessibility not granted; waiting for the grant")
            source.startWatchingGrant()
            return
        }
        status = .running
        subscribeWorkspace()
        // §3.1: app discovery is KVO on runningApplications — not
        // didLaunchApplicationNotification (fires for only some apps) and not
        // isFinishedLaunching (lies).
        source.observeRunningApps()
        scanApps()
    }

    private func subscribeWorkspace() {
        // Revoke-then-regrant calls beginIfTrusted() a second time; without this guard every
        // workspace observer would be registered twice and each Cmd-H would reconcile twice.
        guard !subscribed else { return }
        subscribed = true
        source.subscribeWorkspace()
    }

    // MARK: - Debounces

    /// finding 64: the *only* route to a tag pass. Every trigger goes through this one
    /// debounce, so there is no asymmetry left to document — and the coalescing is free where
    /// it matters most: cold start used to call `tagOnScreen` once per attached app, which on
    /// this machine was ~80 `CGWindowListCopyWindowInfo` calls in a burst, and is now one.
    /// Closing or minimizing several windows at once collapses the same way.
    ///
    /// The 250 ms is not on the responsiveness path for minimize: `isMinimized` is set by the
    /// notification immediately and `isOnBar` already includes it, so the button never
    /// flickers. A brand-new window does wait one debounce for its display tag.
    private func scheduleTagPass() {
        tagPassToken += 1
        let token = tagPassToken
        source.after(0.25) { [weak self] in
            guard let self, token == self.tagPassToken else { return }
            self.tagOnScreen()
        }
    }

    // MARK: - App tracking

    private func scheduleAppScan() {
        appScanToken += 1
        let token = appScanToken
        source.after(0.25) { [weak self] in
            guard let self, token == self.appScanToken else { return }
            self.scanApps()
        }
    }

    private func scanApps() {
        guard status == .running else { return }
        var live = Set<pid_t>()
        for app in source.runningApps {
            let pid = app.pid
            guard pid > 0, pid != ownPID, !app.isTerminated else { continue }
            live.insert(pid)
            // finding 39: per-pid setup is ~7 AX round trips; do not pay it for helpers
            // that can never own a window.
            //
            // finding 95, and the reason this line moved rather than gaining a guard: **the
            // activation-policy filter answers "should we START tracking" and is the wrong
            // question for "should we STOP".** An app that flips to `.prohibited` while tracked
            // still has windows on the bar; excluded from `live` it was detached *alive* →
            // `.appTerminated` → the reducer drops every one of its windows (I1) → KVO re-adds the
            // pid → re-attachment draws a fresh `seq` → the app teleports to the end of the bar
            // (I5). §9a's own table listed this path and it was never fixed. Keeping the filter on
            // this branch only *deletes* the trigger instead of guarding against it.
            //
            // `isTerminated` deliberately stays in `live`'s filter above: it is a liveness fact,
            // not a policy one, so it is the right question for both branches — and the
            // corroboration below agrees with it, so a genuinely dead app is still swept. Dropping
            // it too (the literal reading of "build `live` from all running pids") breaks
            // `formIntersection(live)`: the quarantine would then only ever clear on the terminate
            // notification, and `WindowCoordinatorTests` catches exactly that.
            //
            // **Honest limit on this line, so nobody claims more for it than it earns:** with the
            // corroboration below in place, moving this filter is not separately observable. A
            // `.prohibited` app is a live registered application, so `isRunning` answers true and
            // the sweep refuses to detach it either way — the mutation that reverts *only* this
            // line is caught by nothing. It is kept because it makes `live` mean live for whatever
            // reads that set next, which is the class of latent defect this file keeps paying for,
            // not because a test can tell the difference.
            guard !app.isProhibited else { continue }
            if tracked[pid] == nil, !quarantined.contains(pid) { scheduleAttach(pid) }
        }
        // finding 95's second half (finding 89's shape at app scope): this sweep was the last
        // one-strike removal in the app. A pid absent from a **single** `runningApplications` read
        // is corroborated before anything is removed, exactly as a `.gone` is — and for the same
        // reason, since `detach` emits `.appTerminated` and that costs every window of the app.
        // Short-circuits, so the extra read is paid only for a tracked pid that is already missing,
        // which is normally none. A pid that really did exit answers false here and is still swept;
        // and if it somehow answered true forever, `didTerminateApplication` and the `.gone` path
        // both still remove it, so this cannot strand a dead app on the bar.
        for pid in Array(tracked.keys) where !live.contains(pid) && !source.isRunning(pid: pid) {
            detach(pid)
        }
        // This needs its own line: the sweep above walks `tracked`, and a quarantined pid is
        // by definition *not* in `tracked`, so it would never be cleared — the set would
        // grow for the process lifetime and, worse, a recycled pid would inherit the
        // quarantine and never attach.
        quarantined.formIntersection(live)
    }

    /// finding 39 / 34: defer a new pid ~250 ms, then a bounded backoff — three attempts,
    /// no more. `.unknown` is the only failure worth retrying.
    private func scheduleAttach(_ pid: pid_t, attempt: Int = 0) {
        let delays = [0.25, 0.5, 1.0]
        guard attempt < delays.count else { return }
        source.after(delays[attempt]) { [weak self] in self?.attach(pid, attempt: attempt) }
    }

    private func attach(_ pid: pid_t, attempt: Int) {
        guard status == .running, pid != ownPID,
              let app = source.runningApp(pid: pid),
              !app.isTerminated, !app.isProhibited
        else { return }

        if tracked[pid] == nil {
            switch makeObserver(pid: pid, name: app.name ?? "Untitled", bundleID: app.bundleID) {
            case .success(let observed): tracked[pid] = observed
            case .failure(.unknown): scheduleAttach(pid, attempt: attempt + 1); return
            case .failure(.apiDisabled): teardownAll(); return
            case .failure(.identityUnavailable): identityLost(); return
            case .failure(.unsupported): quarantine(pid, reason: .unsupported); return
            case .failure(.gone): quarantine(pid, reason: .gone); return
            }
        }
        // §11b, and it is a repair rather than a tidy-up: an app whose `bundleIdentifier` did not
        // resolve on the pass that attached it can never be pinned, and — worse — an app the user
        // *has* pinned would silently lose its slot for the rest of the session. `attach` is
        // re-entered for a tracked pid by finding 90's rediscovery pass, so this is the one place a
        // late identifier can land. Only ever filled in, never overwritten: nothing revokes an
        // app's bundle identifier, and re-reading it would be a second door onto the same slot.
        if tracked[pid]?.bundleID == nil { tracked[pid]?.bundleID = app.bundleID }
        // AX-readiness edge = first successful subscription (§3.1). Windows that existed
        // before this moment send no kAXWindowCreated, so enumerate now.
        switch discoverWindows(pid: pid) {
        // M3: also the cold-start path for focus. Nothing has activated yet at launch, so the
        // first attach of the already-frontmost app is the only chance to light its item.
        // ponytail: every other attach re-reads the frontmost app's focus and emits the value
        // already held, which `emit` drops. ~2 extra AX reads per attach against one responsive
        // app, inside a burst that already does one `kAXWindows` per app; a `pid == frontmost`
        // gate would just be the same read spelled twice.
        case .success: scheduleTagPass(); updateFocus()
        case .failure(.unknown): scheduleAttach(pid, attempt: attempt + 1)
        case .failure(.apiDisabled): teardownAll()
        case .failure(.identityUnavailable): identityLost()
        case .failure(.unsupported): detach(pid); quarantine(pid, reason: .unsupported)
        // finding 89: the corroborated case must come first, and an uncorroborated `.gone` is
        // handled exactly as `.unknown` — retry, remove nothing.
        case .failure(.gone) where isSpuriousGone(pid): scheduleAttach(pid, attempt: attempt + 1)
        case .failure(.gone): detach(pid); quarantine(pid, reason: .gone)
        }
    }

    /// finding 89: **a `.gone` is corroborated before `detach`, not inside `quarantine`.**
    ///
    /// `detach` emits `.appTerminated`, and the reducer drops the app *and*
    /// `windows.filter { $0.value.pid != pid }` — so one spurious `invalidUIElement` from a
    /// **live** app clears every one of its buttons (I1) and, on re-attachment, draws a fresh
    /// app `seq`, moving the app to the end of the bar (I5). Finding 66's liveness guard lives
    /// one line too late to stop either: by the time `quarantine` runs, the event is out.
    ///
    /// A running process means the `.gone` says nothing about the *app*, so the caller treats
    /// it as `.unknown`. This also *reduces* churn rather than adding any: the app stays in
    /// `tracked`, so `scanApps` no longer sees an untracked pid and reschedules `attach` at
    /// ~1 Hz (finding 58's shape). The cost is that an app which answers `invalidUIElement`
    /// forever while alive keeps its windows on the bar — which is I1 working as intended, and
    /// individual dead windows are still removed by the reaper's own two-strike probe.
    ///
    /// Deliberately **not** applied to `.unsupported`: that is a genuine, permanent "this
    /// process has no AX server", and it reaches `detach` only after `kAXWindows` itself
    /// failed, so there are no windows to lose.
    private func isSpuriousGone(_ pid: pid_t) -> Bool {
        guard source.isRunning(pid: pid) else { return false }
        log.debug(
            "pid \(pid, privacy: .public): .gone from a live process — retrying, nothing removed (finding 89)"
        )
        return true
    }

    /// finding 58: `attach` gave up after three tries but left no record, so the next
    /// `scanApps` — KVO-driven off `runningApplications`, which churns about once a second
    /// per finding 39's own evidence — saw `tracked[pid] == nil` and scheduled three more,
    /// forever. Roughly 1 Hz of failed AX round trips in the app whose one surviving design
    /// principle is having no background cost. Against the spirit of I2 with no timer in
    /// sight.
    ///
    /// Only provably-permanent failures land here: `.unsupported` (no AX server, ever) and
    /// `.gone` (the process is on its way out). `.cannotComplete` stays retryable — that one
    /// is genuinely transient, and quarantining it would drop a busy app's windows, which is
    /// I1.
    ///
    /// ponytail: an app that answers `cannotComplete` *forever* still costs ~3 AX calls per
    /// scan. Bounded, self-healing, and strictly safer than the alternative. Give it its own
    /// strike count only if such an app is actually observed.
    private func quarantine(_ pid: pid_t, reason: AXFailure) {
        // finding 66: `.gone` is only permanent if the process really is gone. One spurious
        // `invalidUIElement` from a live app would otherwise remove it from the bar for that
        // app's entire lifetime, because `formIntersection(live)` cannot clear a pid that is
        // still running — I1's door reopening *through* this fix rather than around it.
        // A genuinely dead pid needs no quarantine to stop the retry loop anyway: it drops out
        // of `runningApplications`, so `scanApps` never reschedules it. The quarantine only
        // covers the gap before that happens.
        //
        // finding 89 makes this redundant on the two paths that reach `detach` first, and it
        // is kept anyway: `attach`'s observer-creation failure still arrives here directly,
        // and both guards are one comparison.
        if reason == .gone, source.isRunning(pid: pid) { return }
        guard quarantined.insert(pid).inserted else { return }
        log.debug("quarantined pid \(pid, privacy: .public): \(String(describing: reason), privacy: .public)")
    }

    private func makeObserver(
        pid: pid_t, name: String, bundleID: String?
    ) -> Result<TrackedApp, AXFailure> {
        let observer: ObserverRef
        switch source.createObserver(pid: pid) {
        case .success(let created): observer = created
        case .failure(let failure): return .failure(failure)
        }

        let element = source.appElement(pid: pid)
        // finding 24, left column: these three go on the *app* element.
        for notification in [kAXWindowCreatedNotification,
                             kAXFocusedWindowChangedNotification,
                             kAXTitleChangedNotification] {
            if let failure = source.addNotification(observer, element, notification) {
                return .failure(failure)
            }
        }
        source.activate(observer)
        return .success(TrackedApp(
            pid: pid, element: element, observer: observer, name: name, bundleID: bundleID))
    }

    /// finding 33: symmetric teardown. The table is keyed by pid and the entry is removed
    /// *first*, so a notification already queued for a quitting app finds no entry and
    /// returns — nothing is passed through the refcon, so there is no box to dangle.
    private func detach(_ pid: pid_t) {
        guard let app = tracked.removeValue(forKey: pid) else { return }
        source.deactivate(app.observer)
        // The observer and every retained element go with `app`. Individual
        // AXObserverRemoveNotification calls are pointless once the observer dies, and
        // illegal for window elements that died with the app.
        emit([.appTerminated(pid: pid)])
    }

    private func detachAll() {
        for pid in Array(tracked.keys) { detach(pid) }
        quarantined.removeAll()
    }

    private func teardownAll() {
        log.error("kAXErrorAPIDisabled: Accessibility grant revoked — tearing down (§3.1)")
        // finding 71: status **before** teardown, and the two halves of that finding each look
        // redundant next to the other, so: `detachAll()` emits one `.appTerminated` per pid and
        // every one of those repaints. With status still `.running` those repaints render an
        // emptying model, and the user watches three bars go blank instead of showing §5's
        // grant item — F8's exact failure, arrived at through ordering. The `didSet` on
        // `status` does not save it: that fires once, *after* the flash. And this reordering
        // does not save the no-tracked-apps case: `detachAll()` then emits nothing at all, so
        // only the `didSet` repaints. Both are load-bearing. Do not delete either.
        status = .untrusted
        detachAll()
        source.startWatchingGrant()
    }

    /// §4's documented degradation, reached from the second line of defence rather than from
    /// `start()`'s check. Not a crash: the plan asks for one disabled item, so a refactor
    /// that loses the launch guard degrades instead of trapping.
    private func identityLost() {
        log.error("_AXUIElementGetWindow stopped resolving — no AX/CGWindowID mapping (§4)")
        // finding 71, identical shape to `teardownAll()` — status first, for the same reasons.
        status = .identityUnavailable
        detachAll()
    }

    // MARK: - Discovery (§3.1's pass)

    /// Enumerate `kAXWindows` — the only source that includes minimized and hidden windows,
    /// and the only way to reach a window's AX element at all (finding 50). Never seeded
    /// from `CGWindowList`: a window absent from the on-screen list would then never enter
    /// the model, which is I1's sixth door.
    private func discoverWindows(pid: pid_t) -> Result<Void, AXFailure> {
        guard let app = tracked[pid] else { return .failure(.gone) }
        let elements: [ElementRef]
        // This read comes first because the reap and adopt steps below need `elements` — but it
        // has a second effect worth keeping deliberately: a fully hung app fails here and costs
        // exactly one messaging timeout for the whole pass, instead of one per window. Do not
        // move the per-window work above it.
        switch source.windows(of: app.element) {
        case .success(let found): elements = found
        case .failure(let failure): return .failure(failure)
        }

        // Computed before this pass's discoveries land, so a window discovered a moment ago
        // is not immediately re-read for the title we just failed to get.
        var events = resyncExistingWindows(in: app)
        var reaped = reapDeadWindows(in: app, stillListed: elements)

        var discoveries: [WindowEvent] = []
        for element in elements where !app.windows.contains(where: { $0.element == element }) {
            switch adopt(element, in: app) {
            case .success(let event):
                discoveries.append(event)
                // A live element claiming a reaped wid means the element was replaced, not
                // the window closed. Keeping the model entry preserves its I5 sequence.
                if case let .windowDiscovered(_, _, wid, _, _) = event { reaped.remove(wid) }
            case .failure(.apiDisabled): return .failure(.apiDisabled)
            case .failure(.identityUnavailable): return .failure(.identityUnavailable)
            // finding 26: `gone` ⇒ drop; `unknown` ⇒ the next reconcile tries again.
            case .failure: continue
            }
        }
        // finding 94: the owning pid travels with the wid. The reaper is per-app, so `pid` is the
        // owner by construction — but the *reducer* is what needs to know it, because by the time
        // one of these is applied the wid may already name someone else's window.
        events += reaped.map { .windowDestroyed(pid: pid, wid: $0) }
        events += discoveries
        events += hiddenResync(pid: pid)
        // §11b, and it rides *after* the discoveries for the identical reason `hiddenResync` does:
        // the app group does not exist until `.windowDiscovered` creates it, so an app-level fact
        // emitted earlier is a silent no-op on the very pass that matters.
        events += bundleResync(pid: pid)
        emit(events)
        return .success(())
    }

    /// finding 60: a reaper for a `kAXUIElementDestroyed` that never arrived — registration
    /// can partially fail in `adopt`, and AX is unreliable for a busy app. Without this a
    /// dropped destroy leaves a ghost button naming a window that no longer exists, until
    /// its app quits.
    ///
    /// **This removes windows, and that does not violate I1.** I1 forbids *`CGWindowList`
    /// absence* from removing anything, because absence there means minimized, hidden, on
    /// another Space, or closing — four indistinguishable states. Absence from `kAXWindows`
    /// **plus a positive liveness probe returning `invalidUIElement`** is a different and
    /// unambiguous signal: the element is dead. Absence alone must never remove; the probe is
    /// the whole authorisation. Do not "simplify" this by dropping the probe.
    /// finding 82: **this is an I5 fix, not a cosmetic one.** Measured on Calendar: an app
    /// replaced its window element and the replacement arrived 264 ms later, i.e. on the *next*
    /// pass. `windowDestroyed` deleted the model entry, so re-discovery drew a fresh `nextSeq`
    /// — and `bars()` orders an app's windows by `seq`, so the window jumps to the end of its
    /// app's group. Invisible for a one-window app; a visible reshuffle for any other. Two full
    /// reflows (11–15 ms each) for a window that never went anywhere.
    ///
    /// finding 96 changed what this paragraph's *last step* costs, and the guard stays anyway.
    /// `WindowModel`'s seq ledger now hands the same sequence back on re-adoption, so a
    /// destroy-then-rediscover no longer reorders the group. What it still does is remove the
    /// window from the model in between — one broadcast with the button gone, then another with it
    /// back — and that is an I1-shaped flicker, not an ordering one. The ledger is a backstop
    /// under this guard, never a licence to drop it.
    ///
    /// Two things fix it and **neither works alone**:
    ///
    /// 1. *Two consecutive confirmations* bridge the gap between the element dying and its
    ///    replacement being listed.
    /// 2. *Removal keyed by element, not wid.* Once the replacement is adopted, both elements
    ///    carry the same wid; the old `removeAll { dead.contains($0.wid) }` would delete the
    ///    live entry too — so strike two would reintroduce the very bug strike one avoided.
    ///    A wid is only reported destroyed when **no** tracked element still claims it.
    private func reapDeadWindows(
        in app: TrackedApp, stillListed elements: [ElementRef]
    ) -> Set<WindowNumber> {
        var failing: Set<WindowNumber> = []
        var deadElements: [ElementRef] = []
        for (element, wid) in app.windows where !elements.contains(element) {
            if case .failure(.gone) = source.probeRole(of: element) {
                failing.insert(wid)
                deadElements.append(element)
            }
        }
        // Strike one records and returns nothing; a wid that recovers drops off the list, so the
        // two confirmations have to be consecutive.
        let confirmed = failing.intersection(app.reapCandidates)
        app.reapCandidates = failing.subtracting(confirmed)
        guard !confirmed.isEmpty else { return [] }
        app.windows.removeAll { entry in
            confirmed.contains(entry.wid) && deadElements.contains(entry.element)
        }
        return confirmed.filter { wid in !app.windows.contains { $0.wid == wid } }
    }

    /// finding 26's liveness probe. Finder keeps a CGWindow listed for seconds after close
    /// while its AX element dies in ~20 ms; a stale `kAXWindows` entry adopted without a
    /// probe becomes a permanent untitled ghost button that no event can remove.
    private func adopt(_ element: ElementRef, in app: TrackedApp) -> Result<WindowEvent, AXFailure> {
        if case .failure(let failure) = source.probeRole(of: element) {
            return .failure(failure)
        }
        let wid: WindowNumber
        switch source.windowNumber(of: element) {
        case .success(let resolved): wid = resolved
        case .failure(let failure): return .failure(failure)
        }
        // finding 24, right column: these three arrive *only* if registered on the window
        // element. On the app element none of them is ever delivered — closed windows
        // linger forever and minimize is never observed.
        //
        // These three are **fatal**: without them the model corrupts silently rather than
        // merely looking wrong (findings 2, 24) — a closed window becomes a permanent ghost
        // button, and a missed minimize drops the window off every bar with nothing able to
        // bring it back (finding 59's seventh door).
        for notification in [kAXUIElementDestroyedNotification,
                             kAXWindowMiniaturizedNotification,
                             kAXWindowDeminiaturizedNotification] {
            if let failure = source.addNotification(app.observer, element, notification) {
                return .failure(failure)
            }
        }
        // finding 93: `kAXWindowMoved` is registered because display attribution *is* geometry
        // (§3.2), reversing §3.1's "the bar does not need geometry". Dragging a titlebar
        // activates the app, so the only tag pass runs at the **start** of the drag against
        // the old bounds and nothing fires when it ends. finding 19: these are sent at the end
        // of a move, not continuously — one event per completed drag. `kAXWindowResized` is
        // deliberately absent: a resize does not change which display the origin is on.
        //
        // **Best-effort, and the asymmetry with the loop above is the point — do not tidy them
        // back into one list.** That list is all-or-nothing, so an app whose AX server refuses
        // `kAXWindowMoved` (plausible for Electron or any non-cooperative server) would have
        // *every one of its windows* dropped from the bar. Moved is a nice-to-have: without it
        // an item sits on the wrong display's bar until the next tag pass, which is annoying,
        // not broken, and is exactly the pre-finding-93 behaviour. Trading all of an app's
        // windows for it is the wrong side of that trade.
        if let failure = source.addNotification(app.observer, element, kAXWindowMovedNotification) {
            log.notice(
                "kAXWindowMoved registration failed for pid \(app.pid, privacy: .public): \(String(describing: failure), privacy: .public) — adopting anyway, display attribution falls back to the tag pass (finding 93)"
            )
        }
        // §11d rule 3. finding 93 left `kAXWindowResized` out for a reason that is still true — a
        // resize cannot change which display a window's origin is on — and auto-resize needs it for
        // a different one: a resize (a green-button zoom, a drag of the bottom edge) is *how* a
        // window comes to overlap the bar.
        //
        // Best-effort like moved, and written out separately rather than folded in with it: the
        // consequence of a refusal differs (moved costs a late display re-tag, resized costs
        // auto-resize on that window), so each gets its own line and its own mutation probe. The
        // rule they share is the one above: never in the all-or-nothing list, or an app whose AX
        // server refuses a nice-to-have loses every window from the bar.
        if let failure = source.addNotification(app.observer, element, kAXWindowResizedNotification) {
            log.notice(
                "kAXWindowResized registration failed for pid \(app.pid, privacy: .public): \(String(describing: failure), privacy: .public) — adopting anyway, auto-resize will not fire for this window (§11d)"
            )
        }
        app.windows.append((element, wid))
        // I3: the only place a title is read at discovery. No subrole read (finding 56).
        return .success(.windowDiscovered(
            pid: app.pid,
            appName: app.name,
            wid: wid,
            title: source.title(of: element),
            isMinimized: source.isMinimized(element) ?? false
        ))
    }

    /// Two re-reads for windows we already track, in one walk.
    ///
    /// - Titles: I3's bounded exception (finding 30) — a title that came back nil is re-read
    ///   at most `maxTitleAttempts` times, then falls back to the app name.
    /// - Minimized: finding 59, I1's **seventh** door. `isMinimized` was read exactly once,
    ///   in `adopt`, and the notification was its only mutation path. Drop one
    ///   `kAXWindowMiniaturized` — plausible, since registration can partially fail — and the
    ///   model believes the window is un-minimized while it has left the on-screen list, so
    ///   `isOnScreen || isMinimized || app.isHidden` is false on all three counts and **the
    ///   window disappears from the bar with nothing able to bring it back**. This is the
    ///   self-healing path that closes it.
    ///
    /// A nil read is skipped rather than guessed: an unresponsive app must not be able to
    /// invent a state change.
    ///
    /// finding 65: the minimized re-read is filtered to the windows where the seventh door can
    /// actually open — the model believes them **not minimized, not on-screen, and their app
    /// not hidden**, which is exactly the set `isOnBar` excludes. Those are the only windows a
    /// stale `isMinimized` can make vanish; for anything already on the bar a stale flag is
    /// cosmetic. Unfiltered, this cost one blocking round trip per window of the target app on
    /// *every* Cmd-Tab, and per finding 37 each native tab is its own window — 15 synchronous
    /// IPCs to switch into a busy Safari. The filtered set is normally empty and grows only
    /// with windows genuinely on another Space.
    private func resyncExistingWindows(in app: TrackedApp) -> [WindowEvent] {
        let needTitle = Set(model.windowsNeedingTitle().filter { $0.pid == app.pid }.map(\.wid))
        let appHidden = model.apps[app.pid]?.isHidden ?? false
        var events: [WindowEvent] = []
        for (element, wid) in app.windows {
            if needTitle.contains(wid) {
                events.append(.titleChanged(wid: wid, title: source.title(of: element)))
            }
            // finding 94's keying, one layer up and found while implementing it: `app.windows` is
            // this app's element→wid cache, and after a wid is recycled it can name a wid the
            // **model** now attributes to a different app. Without `known.pid == app.pid` this loop
            // reads *our* dead element and emits `.windowMinimized` against *their* live window.
            //
            // Currently unreachable through the real source — a recycled wid means our element is
            // destroyed, and AX answers `kAXErrorInvalidUIElement`, which `isMinimized` maps to nil
            // and finding 59's rule then discards. It is written down anyway because the whole
            // point of finding 65's filter comment below is that the filter may be *widened*, and
            // "safe because the element happens to be dead" is exactly the kind of two-hop
            // argument this file keeps paying for. One comparison, and the property is local.
            guard let known = model.windows[wid], known.pid == app.pid,
                  !known.isMinimized, !known.isOnScreen, !appHidden
            else { continue }
            // Written as a diff rather than "if minimized" so it stays correct if the filter
            // above is ever widened; within this filter only the minimize direction can fire.
            if let minimized = source.isMinimized(element), minimized != known.isMinimized {
                events.append(minimized ? .windowMinimized(wid: wid) : .windowDeminiaturized(wid: wid))
            }
        }
        return events
    }

    /// finding 97, and it is finding 59's seventh door with `isHidden` substituted for
    /// `isMinimized`. `AppWindowGroup` was constructed `isHidden: false` at discovery and
    /// `didHideApplicationNotification` was its **only** mutation path — so an app already ⌘H'd
    /// when we launched read false, its windows were off the on-screen list and not minimized,
    /// and `isOnScreen || isMinimized || app.isHidden` was false on all three counts: the app was
    /// **entirely absent** from every bar until the user unhid it, and no reconcile could repair
    /// it (`resyncExistingWindows` re-reads the *window*'s `kAXMinimized`, and a hidden app's
    /// window is not minimized).
    ///
    /// **The general rule, which is why this sits beside the two reads above rather than in the
    /// `.appHidden` handler: any model flag that gates `isOnBar` must be seeded from the world at
    /// discovery, not only from a notification.** Events that fired before we launched never
    /// arrive.
    ///
    /// Written as a diff in both directions, exactly like the minimized re-read: it is then a
    /// resync as well as a seed, so a dropped `didUnhideApplication` self-heals on the next pass
    /// instead of dimming an app's items for its lifetime.
    ///
    /// A nil read emits nothing (finding 59's rule). Guessing `false` is the dangerous
    /// direction — it would clear a genuine hide and take every one of that app's windows off
    /// the bar (I1).
    ///
    /// **Ordering is load-bearing:** the caller appends this *after* this pass's discoveries,
    /// because `.appHidden` is `apps[pid]?.isHidden = true` and the app group does not exist
    /// until `.windowDiscovered` creates it. Moved earlier — into `resyncExistingWindows`, whose
    /// events go first — it is a silent no-op on the very pass that matters.
    private func hiddenResync(pid: pid_t) -> [WindowEvent] {
        guard let hidden = source.isHidden(pid: pid),
              hidden != (model.apps[pid]?.isHidden ?? false)
        else { return [] }
        return [hidden ? .appHidden(pid: pid) : .appUnhidden(pid: pid)]
    }

    /// M4 (§11b): the app's bundle identifier, seeded onto the group the same way `isHidden` is —
    /// **from the world, at discovery, and re-diffed on every later pass**, because no notification
    /// announces it. It is not read through the seam here: `attach` already paid for it on the one
    /// call (`runningApp(pid:)`) that §3.1 lets do a bundle lookup, so this is a cached read.
    ///
    /// A nil identifier emits **nothing** — that is I1's corollary applied to ordering rather than
    /// to visibility. An app with no identifier is unpinnable and ranks after every pinned app; an
    /// app whose identifier merely failed to resolve gets it on the next pass, which is what keeps
    /// a pinned app's slot from depending on one lookup succeeding.
    /// **The first version of this guard was the no-op finding 97's ordering note warns about, and it
    /// was written *after* reading that note.** It required `model.apps[pid]` to already exist — but
    /// this pass's discoveries have not been applied yet when this runs (they are collected into an
    /// array and applied together in `emit`), so on the pass that creates an app's group the guard was
    /// false and the identifier never landed. Nothing recovered it either: the *next* pass sees a
    /// group whose `bundleID` is nil and would emit, so it healed one reconcile late — which is
    /// invisible in a test that drains the clock and fatal for the first paint. Compare against
    /// `model.apps[pid]?.bundleID` — nil for a group that does not exist yet — and the event travels
    /// in the same batch as the discovery it belongs to.
    ///
    /// `!app.windows.isEmpty` is what replaces the group check: an app with no adopted window has no
    /// group and is getting none on this pass, so emitting for it would be one wasted event per
    /// window-less app per pass — about fifty of them on this machine.
    private func bundleResync(pid: pid_t) -> [WindowEvent] {
        guard let app = tracked[pid], let bundleID = app.bundleID, !app.windows.isEmpty,
              model.apps[pid]?.bundleID != bundleID
        else { return [] }
        return [.appBundleIdentified(pid: pid, bundleID: bundleID)]
    }

    /// M4 (§11b): the user's order in, from `BarController` — the drop, and the stored list at
    /// launch. Routed through `emit` and not assigned directly, which buys two things for one line:
    /// the whole-model comparison there means a drop that changes nothing repaints nothing, and the
    /// repaint that a drop *does* need is the one every other model change already uses.
    ///
    /// `UserDefaults` deliberately does **not** appear in this type. Every platform fact reaches the
    /// coordinator through `WindowSource`, and a defaults read here would also make the hermetic
    /// test suite depend on whatever the test runner's own defaults domain happens to hold.
    func setAppOrder(_ bundleIDs: [String]) {
        emit([.appOrderChanged(bundleIDs)])
    }

    private func reconcile(_ pid: pid_t) {
        switch discoverWindows(pid: pid) {
        case .failure(.apiDisabled): teardownAll()
        case .failure(.identityUnavailable): identityLost()
        case .failure(.unsupported): detach(pid); quarantine(pid, reason: .unsupported)
        // finding 89, same shape as `attach`'s: a `.gone` from a live process is treated as
        // `.unknown`, so nothing is removed and the next pass retries.
        case .failure(.gone) where isSpuriousGone(pid): scheduleTagPass()
        case .failure(.gone): detach(pid); quarantine(pid, reason: .gone)
        // `.unknown` is an unresponsive app, never a reason to forget windows (I1).
        case .success, .failure(.unknown): scheduleTagPass()
        }
    }

    /// M3 (§11a): resolve the **pair** — frontmost app *and* that app's `kAXFocusedWindow` —
    /// into the single wid the reducer stores. Reading only `kAXFocusedWindow` would light one
    /// item per app, because an app answers that attribute while it is in the background; the
    /// same trap `raiseOrMinimize` documents for clicking.
    ///
    /// **No AX read against our own pid**, which is why the ownPID guard is not merely tidy:
    /// §3.1 names a self-read as a crash class (it re-enters our own AppKit synchronously).
    /// Keeping the previous value there is also the right answer — a menu of ours cannot change
    /// which window the user is looking at.
    ///
    /// Every failure resolves to nil rather than to the previous value: highlighting *nothing*
    /// while a busy app is unreadable is invisible, whereas keeping the flag leaves the
    /// highlight on the app the user just switched away from, which is the visibly wrong one.
    /// ponytail: `.apiDisabled` is not routed to teardown from here — this call always sits
    /// beside a `reconcile`/`attach` that does route it, and a false teardown is far worse than
    /// a missing highlight for one event.
    private func updateFocus() {
        guard let front = source.frontmostPID, front != ownPID else { return }
        guard let app = tracked[front],
              case .success(let element) = source.focusedWindow(of: app.element),
              case .success(let wid) = source.windowNumber(of: element)
        else { emit([.focusChanged(wid: nil)]); return }
        emit([.focusChanged(wid: wid)])
    }

    /// The one `CGWindowList` call. I1: a positive tag only — it may confirm or place a
    /// window, never remove one.
    private func tagOnScreen() {
        guard status == .running else { return }
        let displays = source.displayFrames()
        liveDisplays = Set(displays.map(\.id))
        // §3.3 / finding 87: the fullscreen query rides *this* pass instead of getting its own
        // `activeSpaceDidChange` handler, and it queries every display each time. Every
        // trigger already funnels through `scheduleTagPass()` — Space change, screen
        // parameters, hide/unhide, and via `reconcile` both app activation and
        // `kAXFocusedWindowChanged` — a broader trigger set than anyone would design
        // deliberately, already coalesced into one debounce, and it inherits future triggers
        // for free. It also sidesteps a question nobody here can answer confidently: whether
        // `activeSpaceDidChange` fires when a window goes fullscreen on a display the user is
        // not watching. Entering fullscreen almost always activates that app, which reaches
        // this same pass by another route.
        fullscreenDisplays = source.fullscreenDisplays(liveDisplays)
        // One `CGWindowList` read feeds both halves of this pass, and one attribution rule serves
        // both: §11d's auto-resize needs exactly the bounds and exactly the display tags the model
        // needs. A second read, or a second "which display is this on" rule, would be finding 64
        // and §3.2 respectively, reintroduced.
        let listed = source.onScreenWindows()
        let tags = onScreenTags(listed, displays: displays)
        emit([.onScreenSnapshot(tags)])
        // After the emit, never before: the model must not wait on a synchronous AX write into
        // another process, and a write that hangs then costs a late bar rather than a stale one.
        moveWindowsClearOfTheBar(listed, tags: tags, displays: displays)
    }

    /// §11d / **I7 — the only place in this app that mutates another application's window with no
    /// user action.** Read the invariant before changing anything here: *we move a window that sits
    /// against the display's left edge clear of the left bar, and never anything else, and never more
    /// than once per external event.*
    ///
    /// This is what makes a double-click zoom (or a drag to the left edge, or a left-half tile) leave
    /// the bar visible: macOS fills the display's usable area, which does not know about the bar, so
    /// the window arrives under it and is moved right afterwards. Its right edge stays where it was —
    /// a zoomed window comes out exactly as wide as the room beside the bar — and a narrower window
    /// is shifted right without being narrowed.
    ///
    /// Rides the existing debounced pass (finding 87's lesson: one pass, one debounce, and it
    /// inherits every trigger for free — `kAXWindowCreated`, `kAXWindowMoved`, `kAXWindowResized`,
    /// app activation, Space change, screen parameters).
    ///
    /// **Five gates, each a hazard rather than a nicety:**
    ///
    /// 1. **The window's left edge is the bar's own left edge, to within 1 pt** — zoomed, tiled left,
    ///    or dropped on the edge. A window the user deliberately placed so it overlaps the bar by a
    ///    few points is left alone, and so is one hanging off the display's left side; shoving those
    ///    is what makes this feature hated (§11d rule 2).
    /// 2. **The display has a bar** — a display with no panel has no strip, so nothing there is
    ///    ever touched.
    /// 3. **That display's active Space is not a fullscreen one.** §11d does not mention this and it
    ///    is not optional: a fullscreen window's bounds *are* the display's, so it passes gate 1,
    ///    and §3.3 hides the bar on exactly that display — we would cut a strip out of a fullscreen
    ///    video for a bar nobody can see.
    /// 4. **Rightward only, `y` and height untouched.** The target keeps the window's top and height
    ///    and puts its left edge at the bar's right edge; it is clamped to the display's right edge
    ///    and skipped if less than 100 pt would be left, so it can never grow a window or push one
    ///    off the display.
    /// 5. **One write per (target, observed geometry)** — `ResizeAttempt`, which is what makes the
    ///    loop terminate, and which expires as soon as the window is seen anywhere else. Both
    ///    halves are load-bearing: without the ledger we spin, without the expiry a window is
    ///    moved once per launch and never again (see the expiry itself, below). After a successful
    ///    write the window's left edge is a bar-width away from gate 1's, so the trigger is false by
    ///    itself; the ledger is for an app that answers by moving the window straight back.
    ///
    /// Windows with no AX element (Electron, §3.2) are absent from `app.windows` and cannot be
    /// moved at all. Skipped silently: a log line for them would print on every pass forever.
    private func moveWindowsClearOfTheBar(
        _ listed: [ListedWindow], tags: [OnScreenTag], displays: [DisplayFrame]
    ) {
        let strips = source.barStrips
        guard !strips.isEmpty else { return }
        let onDisplay = Dictionary(tags.map { ($0.wid, $0.displayID) }, uniquingKeysWith: { a, _ in a })
        let bounds = Dictionary(displays.map { ($0.id, $0.bounds) }, uniquingKeysWith: { a, _ in a })
        for w in listed {
            guard let app = tracked[w.pid],
                  let element = app.windows.first(where: { $0.wid == w.wid })?.element
            else { continue }
            // **The ledger expires the moment the window is somewhere else, and this line is the
            // whole of gate 5's second half.** An entry says "at *this* geometry, that write is
            // already made" — a statement about one rect, not about the window for the rest of the
            // session. Left permanent it tombstones the most repeatable rects macOS has: the zoom
            // frame is deterministic, and a display reconnect restores window frames exactly, so a
            // re-zoom or a dock/undock returns a window to a geometry already in the table and it
            // is never written to again. That is the reported bug — the window sits under the bar
            // until MyTaskbar is relaunched, because relaunching is what clears this table.
            //
            // Termination is untouched, because the shapes that need the guard both leave the
            // window *at* `observed`: an app that refuses outright never moves it, and an app that
            // puts it straight back settles on the geometry it chose (see `ResizeAttempt`). Only a
            // window that has actually moved or been resized since drops its entry.
            //
            // Ahead of the display gates deliberately: a window parked on a bar-less display, or on
            // one showing a fullscreen Space, must still expire — otherwise coming back is exactly
            // the case above with an extra step.
            if let attempt = app.resizeAttempts[element], attempt.observed != w.bounds {
                app.resizeAttempts.removeValue(forKey: element)
            }
            guard let displayID = onDisplay[w.wid], let strip = strips[displayID],
                  !fullscreenDisplays.contains(displayID), let display = bounds[displayID]
            else { continue }
            // Both edges in `kCGWindowBounds`' space. x runs the same way as `NSScreen`'s, and the
            // insets crossed over as distances from the display's left edge regardless.
            let barLeft = display.x + strip.left
            let barRight = display.x + strip.right
            guard abs(w.bounds.x - barLeft) <= 1 else { continue }
            let width = min(w.bounds.width, display.x + display.width - barRight)
            guard width >= 100 else { continue }
            let target = Rect(x: barRight, y: w.bounds.y, width: width, height: w.bounds.height)
            guard target != w.bounds else { continue }
            let attempt = ResizeAttempt(target: target, observed: w.bounds)
            guard app.resizeAttempts[element] != attempt else { continue }
            app.resizeAttempts[element] = attempt
            app.resizeEchoes.insert(element)
            if let failure = source.setWindowFrame(
                element, x: target.x, y: target.y, width: target.width, height: target.height)
            {
                // No write happened, so no echo is coming and the expectation would swallow a real
                // one. Bounded by the ledger above: this logs once per geometry, never per pass.
                app.resizeEchoes.remove(element)
                log.notice(
                    "auto-move refused by pid \(w.pid, privacy: .public) wid \(w.wid, privacy: .public): \(String(describing: failure), privacy: .public) (§11d)"
                )
                continue
            }
            // The one audit trail this feature has. It is bounded by the ledger — one line per
            // window per external geometry change — and it is the only way to tell after the fact
            // that we altered someone else's window, which is what I7 deserves.
            log.notice(
                "auto-move pid \(w.pid, privacy: .public) wid \(w.wid, privacy: .public): x \(Int(w.bounds.x), privacy: .public) -> \(Int(target.x), privacy: .public), width \(Int(w.bounds.width), privacy: .public) -> \(Int(target.width), privacy: .public) (§11d)"
            )
        }
    }

    // MARK: - Notifications in, model out

    private func handle(notification: String, element: ElementRef) {
        // note 1: the pid comes from the element — a local struct read, valid even for an
        // element that has already died. finding 33: an unknown pid returns immediately.
        guard let pid = source.pid(of: element), let app = tracked[pid] else { return }

        switch notification {
        case kAXWindowCreatedNotification:
            guard !app.windows.contains(where: { $0.element == element }) else { return }
            // finding 63: `if case .success` swallowed the failure, so a grant revoked at the
            // exact moment a window opened was noticed only on the next reconcile. Every
            // other call site routes `.apiDisabled` to teardown; so does this one now.
            switch adopt(element, in: app) {
            case .success(let event):
                emit([event])
                scheduleTagPass()
            case .failure(.apiDisabled): teardownAll()
            case .failure(.identityUnavailable): identityLost()
            case .failure(.unsupported), .failure(.gone), .failure(.unknown): break
            }

        case kAXFocusedWindowChangedNotification:
            // finding 37: the only signal for a within-app tab switch.
            reconcile(pid)
            // M3. This fires for background apps too — an app may move its own focus while not
            // frontmost — and `updateFocus` reads the frontmost app itself, so those re-emit the
            // value already held and `emit` drops them as a no-change.
            updateFocus()

        case kAXTitleChangedNotification:
            // Registered on the app element, delivered with the window element that changed.
            guard let wid = wid(of: element, in: app) else { return }
            emit([.titleChanged(wid: wid, title: source.title(of: element))])

        case kAXUIElementDestroyedNotification:
            // The element is invalid here: identity only, never an AX call. The wid is
            // already cached from discovery, which is the only reason this works.
            //
            // finding 94: `pid` comes from the *dying element* (a local struct read), so it is the
            // window's real owner however late this notification is. That is the whole fix — this
            // event is delivered after a latency the dying app controls, and wids are recycled
            // inside that window.
            guard let index = app.windows.firstIndex(where: { $0.element == element })
            else { return }
            // §11d: element-keyed, so this is only housekeeping — nothing can inherit these the way
            // a recycled wid could. Dropped here rather than left for the app's teardown so a
            // long-lived app that opens and closes thousands of windows does not accumulate them.
            app.resizeAttempts.removeValue(forKey: element)
            app.resizeEchoes.remove(element)
            emit([.windowDestroyed(pid: pid, wid: app.windows.remove(at: index).wid)])

        case kAXWindowMiniaturizedNotification:
            guard let wid = wid(of: element, in: app) else { return }
            emit([.windowMinimized(wid: wid)])
            scheduleTagPass()

        case kAXWindowDeminiaturizedNotification:
            guard let wid = wid(of: element, in: app) else { return }
            emit([.windowDeminiaturized(wid: wid)])
            // A window minimized since before launch has no cached display; this is where
            // it gets a real one (finding 27).
            scheduleTagPass()

        case kAXWindowMovedNotification:
            // finding 93. No model event of its own: the move is entirely a re-attribution, and
            // `onScreenSnapshot` is the one thing that reads bounds. Routed through the existing
            // debounce rather than a new path — finding 87's lesson, one pass, one debounce.
            scheduleTagPass()

        case kAXWindowResizedNotification:
            // §11d rules 1 and 3, and the same debounced pass as everything else — no new trigger
            // set (finding 87).
            //
            // **Our own writes arrive here.** `AXUIElementSetAttributeValue` on a window's size
            // fires this notification, so the echo of a write we just made is consumed instead of
            // being fed back into the pass that made it: one write per external event rather than
            // one write per echo.
            //
            // Suppression is by **identity, one-shot**, not by comparing the frame we asked for —
            // see `ResizeAttempt` for why the frame comparison §11d specifies is the unsafe half of
            // this rule, and for the guard that makes termination hold regardless of how many
            // echoes an app sends. A user resize that races our echo is swallowed once and costs
            // nothing but a late display re-tag, which any later pass repairs.
            guard app.resizeEchoes.remove(element) == nil else { return }
            scheduleTagPass()

        default:
            break
        }
    }

    private func wid(of element: ElementRef, in app: TrackedApp) -> WindowNumber? {
        app.windows.first { $0.element == element }?.wid
    }

    private func emit(_ events: [WindowEvent]) {
        guard !events.isEmpty else { return }
        let before = model
        for event in events { model.apply(event) }
        // ponytail: whole-model Equatable compare to detect a real change. O(windows), paid
        // per event and never on a timer; swap for a revision counter if it ever shows up
        // in a profile.
        guard model != before else { return }
        // chunk 3: the model's one outbound edge (see ModelBroadcast). Fired here — after the
        // change has been proved — because there is no other signal: I2 bans polling and the
        // AX notifications reach nothing but this object.
        ModelBroadcast.didChange?()
        let summary = model.summary(
            mainDisplayID: source.mainDisplayID, liveDisplays: liveDisplays
        )
        // `.public` **because this is `.debug`**: debug messages are not persisted, so they never
        // reach the unified log's store or a sysdiagnose, and the app names here are exposed only
        // to whoever is already streaming this machine's log. That buys the only view of bar
        // composition there is — `[30: Finder×1 ChatGPT×1 DataGrip×1 TextEdit×1]` is what exposed
        // the per-display ordering bug. `.private` would cost it outright: revealing private data
        // needs an installed `com.apple.system.logging` profile, not a local flag.
        // **Promote this to `.notice` and it must become `.private` in the same change** — at
        // `.notice` it persists, and then it is a record of which apps the user runs and when.
        log.debug("model \(summary, privacy: .public)")
    }
}

/// finding 89's probe, and the platform fact the guard rests on: `NSRunningApplication` is
/// non-nil for a running *application* and reports `isTerminated` once it exits.
///
/// It answers **nil for a live process that is not a registered application** (measured), and
/// that is safe here in the only direction it can go: every tracked pid came from
/// `NSWorkspace.runningApplications` in the first place, and a nil would merely fall back to
/// the pre-finding-89 behaviour rather than inventing a removal.
///
/// A free function rather than a method so the assumption above can be asserted in a test
/// without an AX-shaped coordinator to stand up.
@MainActor
func processIsRunning(_ pid: pid_t) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
    return !app.isTerminated
}
