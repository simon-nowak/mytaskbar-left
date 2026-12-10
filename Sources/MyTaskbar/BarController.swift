import AppKit
import ApplicationServices
import CoreGraphics
import os

/// The model's one outbound edge.
///
/// §8's chunk-3 contract names `bars(mainDisplayID:liveDisplays:)` as the render *input* but
/// names no change *signal*, and none existed: `WindowCoordinator.emit` logged and returned.
/// Nothing else can supply it — I2 bans polling, and `kAXWindowCreated` / `kAXTitleChanged` /
/// `kAXUIElementDestroyed` reach only the coordinator's observer. So this is a single
/// optional closure, fired from `emit()` at the exact point the coordinator has already
/// proved the model changed. It stays UI-free so `WindowCoordinator` keeps knowing nothing
/// about panels.
@MainActor
enum ModelBroadcast {
    static var didChange: (@MainActor () -> Void)?
}

/// Owns one panel per display and turns `WindowModel` into pixels. No timers, no polling:
/// every entry point here is a notification, a one-shot `asyncAfter`, or a click.
///
/// `@MainActor` on the type, not on the members: everything it touches — `NSScreen`,
/// `NSPanel`, `AXUIElement`, `ModelBroadcast` — is main-isolated already, and `NSObject`
/// brings no isolation of its own. Annotating the members instead would leave the stored
/// properties nonisolated and re-open every diagnostic one call site at a time.
@MainActor
final class BarController: NSObject {
    private let coordinator: WindowCoordinator
    /// finding 36: keyed by display id and **never destroyed and recreated**.
    /// `didChangeScreenParameters` also fires on EDR headroom changes, which HDR video does
    /// continuously — destroy/recreate would tear down and rebuild three panels in bursts
    /// during video playback.
    private var panels: [DisplayNumber: BarPanel] = [:]
    /// The subset of `panels` that currently has a display attached. Not `panels.keys`:
    /// because a panel outlives its display, passing raw keys as `liveDisplays` would keep
    /// asserting an unplugged display and strand every window cached on it — the exact I1
    /// door the parameter exists to close.
    private var liveDisplays: Set<DisplayNumber> = []
    private var placeToken = 0
    /// M4 (§11b): the order as it stood when the current drag began, or nil when no drag is in
    /// flight. It exists because the drag **commits as it moves** — that is what makes the bar
    /// itself the drag preview — so "a drop outside the source panel cancels" needs something to go
    /// back to. Snapshotted on the first reorder step rather than on a press, so a plain click
    /// stores nothing and cancels nothing.
    private var orderBeforeDrag: [String]?
    /// §12 (M5). Owned here rather than by the panel: exactly one menu exists no matter how many
    /// bars do, and every event that must close it — a Space change, a display change, a wake, a
    /// gesture on the bar — already arrives at this object.
    private let startMenu = StartMenu()
    private let log = Logger(subsystem: "io.gitlab.dave3991.mytaskbar", category: "bar")

    /// M4 (§11b): the app's **first and only** persisted state. An ordered list of bundle
    /// identifiers, never pids — pids change every launch.
    private static let appOrderKey = "barAppOrder"

    init(coordinator: WindowCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func start() {
        ModelBroadcast.didChange = { [weak self] in self?.refresh() }
        // Posted by NSApplication, not NSWorkspace. Selector-based like the coordinator's,
        // which keeps AppKit's non-Sendable Notification out of a @Sendable closure.
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        // §12: the menu is not `.canJoinAllSpaces`, so a Space switch would otherwise leave it
        // open on a Space the user is no longer looking at.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(closeStartMenu),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        startMenu.onOpenChanged = { [weak self] open in
            guard let self else { return }
            for panel in self.panels.values { panel.start.isOn = open }
        }
        // finding 40: with dirty-rect-only redraws there is otherwise no trigger, and the
        // bars would keep light colours on a dark desktop until something unrelated
        // repainted. `BarView.viewDidChangeEffectiveAppearance` covers the same ground with
        // AppKit's own hook; both invalidations are idempotent.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(themeDidChange),
            name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
        // §11b, and **before `place()`** so the very first paint is already in the user's order
        // rather than snapping into it a frame later. Read here rather than in `WindowCoordinator`
        // on purpose: the coordinator reaches the platform only through `WindowSource`, and a
        // defaults read there would also leak the test runner's own defaults into its test suite.
        coordinator.setAppOrder(UserDefaults.standard.stringArray(forKey: Self.appOrderKey) ?? [])
        place()
    }

    // MARK: - Placement

    @objc private func screenParametersDidChange() {
        // Closed **now**, not after the debounce: `place()` is 250 ms away and the menu is
        // positioned against geometry that has already stopped being true.
        closeStartMenu()
        schedulePlace()
    }

    @objc private func closeStartMenu() {
        startMenu.close()
    }

    @objc private func didWake() {
        closeStartMenu()
        place()
        // finding 35: the wake notification *precedes* the display layout change, so one
        // extra one-shot pass afterwards. I2 permits one-shot; nothing here repeats.
        after(0.75) { [weak self] in self?.place() }
    }

    private func schedulePlace() {
        placeToken += 1
        let token = placeToken
        after(0.25) { [weak self] in
            guard let self, token == self.placeToken else { return }
            self.place()
        }
    }

    private func place() {
        var live: Set<DisplayNumber> = []
        // §12: whichever display is main *now*. Read per pass, because it moves — a dock cycle on
        // this machine handed the menu bar from the 32" display to the laptop.
        let main = CGMainDisplayID()
        for screen in NSScreen.screens {
            guard let id = screen.barDisplayID else { continue }
            live.insert(id)
            let frame = BarPanel.frame(for: screen)
            if let panel = panels[id] {
                panel.setShowsStart(id == main)
                // finding 36: move only on a real difference. An EDR headroom change posts
                // the same notification with identical geometry, and this is where that
                // storm stops.
                if panel.frame != frame { panel.setFrame(frame, display: false) }
                if !panel.isVisible { panel.orderFront(nil) }
            } else {
                let panel = BarPanel(frame: frame)
                // §11g: `id` is captured because a drop's arithmetic is a fact about **this** bar
                // (see `WindowModel.appOrder(moving:onto:after:on:)`), and this closure is the only
                // place that knows which bar the gesture came from — the outcome carries app
                // identities, and the model's per-display order is not derivable from those.
                panel.bar.onGesture = { [weak self] outcome in self?.handle(outcome, on: id) }
                panel.bar.onFileDrop = { [weak self] item, urls in
                    self?.handleFileDrop(item, urls: urls) ?? false
                }
                panel.bar.onMenu = { [weak self] item in self?.makeMenu(for: item) }
                panel.start.onPress = { [weak self] in self?.toggleStart(on: id) }
                panel.setShowsStart(id == main)
                panels[id] = panel
                panel.orderFront(nil)
                log.notice("panel created for display \(id) w=\(Int(frame.width))")
            }
        }
        // A display that comes back finds its panel with level, all-Spaces membership and
        // stationary behaviour intact, and only needs ordering in again.
        for (id, panel) in panels where !live.contains(id) { panel.orderOut(nil) }
        liveDisplays = live
        refresh()
    }

    // MARK: - Render

    private func refresh() {
        let status = coordinator.status
        // ponytail: computed even for the two single-item states, where `barItems` then throws
        // it away. One wasted O(windows) pass on a status change — a rare event — beats a
        // second place where the finding-71 status branch has to be got right.
        let modelBars = coordinator.model.bars(
            mainDisplayID: CGMainDisplayID(), liveDisplays: liveDisplays)

        var pids: Set<pid_t> = []
        // §3.3: per display, never globally (finding 32) — with separate Spaces per display, a
        // global rule blanks the other two bars while the user is fullscreen on one. Applied
        // here rather than on a Space notification of its own because `refresh()` is the one
        // thing every trigger already ends at, including `place()` — so a panel created or
        // re-ordered for a display that is *currently* fullscreen gets the right alpha without
        // a second code path.
        let fullscreen = coordinator.fullscreenDisplays
        // §12, and **the guard is the whole point**: `refresh()` runs on every model change, which
        // iTerm2's title spinner makes about once a second forever. Closing the menu from here
        // unconditionally would shut it a beat after it opened, every time. It closes only when the
        // bar it is anchored to is itself going invisible.
        if startMenu.isOpen, fullscreen.contains(CGMainDisplayID()) { closeStartMenu() }
        for (id, panel) in panels {
            panel.setHidden(fullscreen.contains(id))
            // §5 / F8: one item on *every* bar while untrusted, never three empty ones. A
            // revoked grant must not look like a crash.
            let items = barItems(status: status, apps: modelBars[id] ?? [])
            pids.formUnion(items.map(\.pid))
            panel.bar.update(items)
        }
        AppIconCache.keep(pids)
    }

    @objc private func themeDidChange() {
        for panel in panels.values { panel.bar.setNeedsDisplay(panel.bar.bounds) }
    }

    // MARK: - Press, drag, release (§5 click, §11b reorder)

    /// One dispatcher for everything a press on the bar can turn out to be. `BarDragGesture` has
    /// already decided which; this only carries it out.
    /// §12: the menu opens beside the top `buttonHeight` of that display's bar panel, in screen
    /// coordinates. Taken from the panel's own frame rather than from the screen's, so it is the
    /// same rectangle the button was drawn into however the bar was placed.
    private func toggleStart(on display: DisplayNumber) {
        guard let panel = panels[display],
              let screen = NSScreen.screens.first(where: { $0.barDisplayID == display })
        else { return }
        startMenu.toggle(
            anchor: NSRect(
                x: panel.frame.minX, y: panel.frame.maxY - StartLayout.buttonHeight,
                width: panel.frame.width, height: StartLayout.buttonHeight),
            on: screen)
    }

    private func handle(_ outcome: BarGestureOutcome, on display: DisplayNumber) {
        // Any real gesture on the bar dismisses the menu. The bar panel never becomes key, so
        // nothing else on this path would.
        closeStartMenu()
        switch outcome {
        case .none:
            break

        case .click(let item):
            handleClick(item)

        case let .reorder(dragged, target, after):
            // The snapshot has to be taken before the first change and only then — a press that
            // never moves must leave nothing behind to restore.
            if orderBeforeDrag == nil {
                orderBeforeDrag = coordinator.model.appOrder
                // invariant I4, checked by mechanism and not by eye — the same before/after pair
                // finding 71 used for the context menu, and the same risk: a drag is the other
                // gesture that conventionally activates its owner. The `.finished` branch logs the
                // "after". A drag that changes `frontmost` is a defect even though the panel is
                // `.nonactivatingPanel`; this is what would show it.
                log.notice("reorder starting; frontmost=\(self.frontmostName(), privacy: .private)")
            }
            guard let order = coordinator.model.appOrder(
                moving: dragged, onto: target, after: after, on: display)
            else { return }
            // **§6.10's one sanctioned exception, and the reason it is one.** This lands in the
            // model, so it reaches `refresh()` → `BarView.update`, where a reordered bar changes most
            // of its items and the per-item invalidations union into what is effectively a full-bar
            // repaint — several per second while the drag lasts. That is acceptable *here and
            // nowhere else* because it is bounded by the user's hand and stops the instant they let
            // go: there is no idle cost, and no event outside a live drag can reach this line. A
            // repaint budget that also had to cover a spinner ticking at 1 Hz forever is what §6.10
            // is actually about. Do not read this as §6.10 being relaxed, and do not copy the
            // pattern to anything the user is not holding.
            //
            // Committing as the cursor moves — rather than previewing and applying on release — is
            // also what keeps the drop honest under §11b's live-model rule: every step recomputes
            // from the current model against two app identities, so a window opening mid-drag cannot
            // shift where the release lands.
            coordinator.setAppOrder(order)
            // **Written here rather than on release, so what is stored is always what the user can
            // see.** Persisting only on `.finished` makes the whole drag depend on one `mouseUp`
            // arriving: lose it — a panel ordered out mid-drag when a display is unplugged is the
            // plausible way — and the bar keeps the new order for the session while the file still
            // holds the old one, so the reorder silently un-does itself at the next launch. A write
            // per step is bounded by the user's hand, exactly like the repaint above, and
            // `UserDefaults` coalesces its own flush.
            persistAppOrder()

        case .finished(let cancelled):
            let snapshot = orderBeforeDrag
            orderBeforeDrag = nil
            // A drag that never found a target changed nothing: nothing to restore, and nothing was
            // written.
            guard let snapshot else { return }
            if cancelled {
                coordinator.setAppOrder(snapshot)
                persistAppOrder()
                log.notice("reorder cancelled: dropped outside the source panel (§11b)")
                return
            }
            // The "after" half of the I4 pair logged at the first step. Nothing on this path
            // activates anything, so these two lines must report the same application.
            log.notice(
                "reorder committed; frontmost=\(self.frontmostName(), privacy: .private) (I4)"
            )
        }
    }

    /// §11b's persistence, and the whole of it: **an ordered list of bundle identifiers, never pids.**
    /// Read from the model rather than from the list just computed, so what lands on disk is the
    /// sanitised value the reducer accepted and not the raw one.
    private func persistAppOrder() {
        UserDefaults.standard.set(coordinator.model.appOrder, forKey: Self.appOrderKey)
    }

    /// A file dropped on a window button first raises that exact window, then asks the owning
    /// application to open the dropped files. This mirrors the XP taskbar's drag-to-activate flow.
    private func handleFileDrop(_ item: BarItem, urls: [URL]) -> Bool {
        guard case .window(let wid) = item.kind,
              let app = NSRunningApplication(processIdentifier: item.pid),
              let appURL = app.bundleURL else { return false }
        closeStartMenu()
        raiseForDrop(wid: wid, pid: item.pid, modelSaysMinimized: item.isMinimized)
        NSWorkspace.shared.open(
            urls, withApplicationAt: appURL,
            configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil
        )
        return true
    }

    /// Unlike a click, a drop must never minimize the window it lands on.
    private func raiseForDrop(wid: WindowNumber, pid: pid_t, modelSaysMinimized: Bool) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let target = axWindow(wid: wid, of: appElement)
        let minimized = target.flatMap { axBool($0, kAXMinimizedAttribute) } ?? modelSaysMinimized
        if app.isHidden { app.unhide() }
        if let target {
            if minimized { report(axSet(target, kAXMinimizedAttribute, kCFBooleanFalse), "drop restore") }
            report(axPerform(target, kAXRaiseAction), "drop raise")
        }
        app.activate()
    }

    private func handleClick(_ item: BarItem) {
        switch item.kind {
        case .grantAccess:
            // finding 67: the prompt alone is a dead end. macOS shows it **once per app** and
            // `beginIfTrusted()` already spent it at launch, so a user who dismissed it would
            // click this — the only thing between them and a working app — and get nothing,
            // forever. The prompt stays first for the genuinely-not-yet-prompted path; the
            // pane is the fallback that always works. The coordinator's
            // `com.apple.accessibility.api` watcher picks the grant up live, so no relaunch.
            if !AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary),
               let pane = URL(string:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(pane)
            }
        case .disabled:
            break
        case .window(let wid):
            raiseOrMinimize(wid: wid, pid: item.pid, modelSaysMinimized: item.isMinimized)
        }
    }

    /// §5's click behaviour: **two mutually exclusive branches, not a sequence.** Written as a
    /// numbered list it read as "…and then minimize it", which minimizes every window you
    /// click.
    ///
    /// invariant I4 holds structurally rather than by care: the panel is
    /// `.nonactivatingPanel`, so MyTaskbar never becomes the active application, and
    /// `app.activate()` is what makes the *clicked* window's app frontmost.
    private func raiseOrMinimize(wid: WindowNumber, pid: pid_t, modelSaysMinimized: Bool) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        let appElement = AXUIElementCreateApplication(pid)

        // §8's contract: there is no focus flag in the model, deliberately. Read
        // `kAXFocusedWindow` on the app *now* — authoritative — rather than caching something
        // that goes stale between events.
        var focused: AXUIElement?
        if case .success(let element) =
            axValue(appElement, kAXFocusedWindowAttribute) as Result<AXUIElement, AXFailure> {
            focused = element
        }
        var focusedWid: WindowNumber?
        if let focused, case .success(let resolved) = axWindowNumber(focused) {
            focusedWid = resolved
        }

        // Only resolves the element the slow way when the click is *not* on the focused
        // window, which is the common minimize case.
        let target = focusedWid == wid ? focused : axWindow(wid: wid, of: appElement)
        // Read live, same reasoning as focus: a dropped `kAXWindowMiniaturized` would
        // otherwise make the first click on a restored-looking window do nothing.
        let minimized = target.flatMap { axBool($0, kAXMinimizedAttribute) } ?? modelSaysMinimized

        // §5 says "if the clicked window is already focused ⇒ minimize", and taken literally
        // that is wrong: an app answers `kAXFocusedWindow` while it is in the *background*,
        // so clicking a background app's front window would minimize the very window the
        // user was trying to raise. "Already focused" has to mean frontmost app *and* its
        // focused window — which is also exactly the pair §6.3 asserts.
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if let target, isFrontmost, focusedWid == wid, !minimized, !app.isHidden {
            report(axSet(target, kAXMinimizedAttribute, kCFBooleanTrue), "click minimize")
            return
        }

        if app.isHidden { app.unhide() }
        if let target {
            // `kAXRaiseAction` does **not** clear the minimized flag, and restoring a
            // minimized window is the single thing a taskbar exists for.
            if minimized {
                report(axSet(target, kAXMinimizedAttribute, kCFBooleanFalse), "click restore")
            }
            report(axPerform(target, kAXRaiseAction), "click raise")
        }
        // §3.2: an Electron window has no AX element at all — degrade to focusing the app
        // rather than doing nothing. Cross-app activation is advisory on macOS 14+; if this
        // is ever observed not to move focus, the escape hatch is AltTab's private
        // `_SLPSSetFrontProcessWithOptions`, and it is not to be reached for before then.
        app.activate()
    }

    /// Chunk 3 re-resolves the element from `kAXWindows` at click time instead of reaching
    /// into the coordinator's element→wid cache. A click is a human-scale event, so a handful
    /// of AX round trips is free, and it keeps the contract one-way: chunk 3 is handed data,
    /// never AX handles.
    private func axWindow(wid: WindowNumber, of appElement: AXUIElement) -> AXUIElement? {
        guard case .success(let elements) =
            axValue(appElement, kAXWindowsAttribute) as Result<[AXUIElement], AXFailure>
        else { return nil }
        return elements.first {
            guard case .success(let resolved) = axWindowNumber($0) else { return false }
            return resolved == wid
        }
    }

    // MARK: - Context menu (§9)

    /// Called from `BarView.menu(for:)`; `item` is nil for empty bar space.
    ///
    /// Internal rather than private **so the menu the user actually gets is assertable**, not just
    /// the function that decides its contents. `contextMenuActions` was right and this was wrong for
    /// as long as only the function had a test — see the finding-83 note on the non-window branch
    /// below.
    func makeMenu(for item: BarItem?) -> NSMenu? {
        // invariant I4, checked by mechanism and not by eye (§9.2). This pairs with the
        // reading in `menuDidClose`. A context menu is the one UI element that conventionally
        // *does* activate its owner, and the reason to expect otherwise here — `NSStatusItem`
        // menus in `LSUIElement` apps don't activate theirs — is an analogy, not a citation.
        log.notice("menu opening; frontmost=\(self.frontmostName(), privacy: .private)")

        // **One source of menu contents.** This branch used to hardcode `[.quitTaskbar]` while
        // `contextMenuActions(kind: nil, …)` answered `[.restartTaskbar, .quitTaskbar]`, so finding
        // 83's "Restart is in every menu" was false in exactly the menu §9 / finding 85 names as the
        // *recovery path*: empty bar space, `Grant Accessibility access`, and the disabled item. A
        // stuck user's two options there are the grant item and Restart, and Restart was the one
        // missing. The tests stayed green because they asserted the function, never this caller.
        //
        // `item?.kind` is the honest input and not a stand-in for nil: nil is empty bar space, and
        // the two single-item kinds take the same branch inside the function (finding 73). The five
        // booleans are the no-window answers — this branch has no window to probe.
        guard let item, case .window(let wid) = item.kind else {
            let actions = contextMenuActions(
                kind: item?.kind, hasWindowElement: false, isMinimized: false,
                hasMinimizeButton: false, hasCloseButton: false, hasFullScreenButton: false)
            return buildMenu(actions, appName: "", windowTitle: "", wid: 0, pid: 0)
        }
        let appName = NSRunningApplication(processIdentifier: item.pid)?.localizedName
            ?? item.title
        let target = axWindow(wid: wid, of: AXUIElementCreateApplication(item.pid))
        // Read live rather than trusting the model's flag, for the same reason the click path
        // does: a dropped `kAXWindowMiniaturized` would otherwise put the wrong label on the
        // one item whose whole job is to reflect state.
        let minimized = target.flatMap { axBool($0, kAXMinimizedAttribute) } ?? item.isMinimized
        let actions = contextMenuActions(
            kind: item.kind,
            hasWindowElement: target != nil,
            isMinimized: minimized,
            hasMinimizeButton: target.map { hasButton(kAXMinimizeButtonAttribute, of: $0) } ?? false,
            hasCloseButton: target.map { hasButton(kAXCloseButtonAttribute, of: $0) } ?? false,
            hasFullScreenButton: target.map { hasButton(kAXFullScreenButtonAttribute, of: $0) } ?? false
        )
        // `item.title` is the model's already-resolved label — the AX title, or the app name when
        // there is none (finding 38) — so the window rows read `Minimize “Untitled.rtf”` and an
        // Electron window reads `Minimize “Slack”`. Read fresh with the menu, like every other
        // input here: a title that changed since the last repaint should name the current window.
        return buildMenu(actions, appName: appName, windowTitle: item.title, wid: wid, pid: item.pid)
    }

    /// The documented check §9 chose over an undocumented state read: no button, no item.
    /// finding 80 generalised it — Minimize/Restore is gated the same way, through this same
    /// call, because a *documented structural* attribute is the one thing on a lying window
    /// that told the truth.
    private func hasButton(_ attribute: String, of window: AXUIElement) -> Bool {
        if case .success = axValue(window, attribute) as Result<AXUIElement, AXFailure> {
            return true
        }
        return false
    }

    /// Internal for the same reason `makeMenu` is, and now for a second one: §9's third menu — the
    /// `NSStatusItem` one — is built from here too (`statusItemMenu`), so `Restart MyTaskbar` takes
    /// the identical route there as in every context menu. One label, one dispatcher, one relaunch.
    func buildMenu(
        _ actions: [WindowMenuAction], appName: String, windowTitle: String,
        wid: WindowNumber, pid: pid_t
    ) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        for action in actions {
            guard action != .separator else { menu.addItem(.separator()); continue }
            let mi = NSMenuItem(
                title: action.title(appName: appName, windowTitle: windowTitle),
                action: #selector(performMenuCommand(_:)),
                keyEquivalent: ""
            )
            mi.target = self
            mi.representedObject = MenuCommand(action: action, wid: wid, pid: pid)
            menu.addItem(mi)
        }
        return menu
    }

    /// **The menu acts; the model observes.** Every branch is one AX call or one
    /// `NSRunningApplication` call, and nothing here writes to the model — the bar updates
    /// only when the resulting `kAXWindowMiniaturized` / `kAXUIElementDestroyed` /
    /// `didTerminateApplication` notification arrives.
    ///
    /// invariant I1, and the case that makes this a requirement rather than a preference:
    /// **Close on a document with unsaved changes.** The app raises a save sheet and the window
    /// does *not* close, so no `kAXUIElementDestroyed` ever arrives — an optimistic removal
    /// would delete a live window from the bar with nothing able to bring it back. That is the
    /// *common* outcome of Close in an editor, and `terminate()` has the identical shape. If the
    /// latency ever reads badly the upgrade path is a **visual** pending state (dim the item),
    /// never a speculative model write.
    @objc private func performMenuCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? MenuCommand else { return }
        // Our own two items first: they carry a pid only incidentally, so they must not go
        // through the target-app guard below.
        switch command.action {
        case .quitTaskbar: NSApp.terminate(nil); return
        case .restartTaskbar: restartSelf(); return
        default: break
        }
        // The app can have quit while the menu was open (finding 74's app-level twin).
        guard let app = NSRunningApplication(processIdentifier: command.pid) else { return }

        // finding 74: right-click → menu opens → the window dies → the user picks Close. The
        // element is resolved *now*, and a missing one is a silent no-op rather than an error.
        guard let window = axWindow(wid: command.wid, of: AXUIElementCreateApplication(command.pid))
        else { return }

        switch command.action {
        case .minimize:
            report(axSet(window, kAXMinimizedAttribute, kCFBooleanTrue), "minimize")
        case .restore:
            // Un-hide **first**, and only on this direction: clearing `kAXMinimized` on a
            // window whose app is Cmd-H'd un-minimizes something that stays invisible, so the
            // item visibly does nothing. finding 75 makes Minimize/Restore a deliberate
            // duplicate of the left-click path precisely so a divergence like this surfaces —
            // `raiseOrMinimize` unhides on the same branch, and the two must stay in step.
            if app.isHidden { app.unhide() }
            report(axSet(window, kAXMinimizedAttribute, kCFBooleanFalse), "restore")
        // `kAXCloseAction` does not exist; the close box is the documented route, and §9 picked
        // the same shape for fullscreen so both are one call through one helper.
        case .close:
            press(kAXCloseButtonAttribute, of: window, label: "close")
        case .fullScreen:
            press(kAXFullScreenButtonAttribute, of: window, label: "fullscreen")
        case .separator, .restartTaskbar, .quitTaskbar:
            break
        }
    }

    /// finding 84. A detached `/bin/sh` child, because `NSWorkspace.openApplication` is async and
    /// our own termination would cancel it.
    ///
    /// **The child waits for our pid to exit** instead of guessing with `sleep 1`, and that is what
    /// removes the `open` vs `open -n` decision: in the normal case we are gone before it runs, so
    /// plain `open` launches a fresh instance.
    ///
    /// **The cap is 30 s, and it used to be 5.** The old comment called capping out "visible and
    /// harmless" — it is neither. `open` then activates the still-running instance and does not
    /// launch anything; a moment later termination finally completes and the user is left with **no
    /// taskbar at all** and no way back except Finder. Reported once, from a build where quitting
    /// evidently took longer than five seconds. A longer wait costs a lingering `sh` in the rare
    /// stall and removes the only path where Restart can end with nothing running.
    ///
    /// **`-n` is deliberately absent, and the wait loop is what makes that safe.** Do not "fix"
    /// the bare `open` by adding `-n`: that makes two taskbars across three displays
    /// *structurally possible*, and it would happen precisely when termination is misbehaving,
    /// which is the worst moment to double the UI. Without `-n` it is impossible.
    ///
    /// The bundle path is `$0` and the pid is `$1` — passed as arguments, never interpolated
    /// into the script.
    private func restartSelf() {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = [
            "-c",
            "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done; exec /usr/bin/open \"$0\"",
            Bundle.main.bundlePath,
            String(ProcessInfo.processInfo.processIdentifier),
        ]
        do {
            try child.run()
        } catch {
            // Terminating after a failed spawn would leave the user with no taskbar and no way
            // back short of Finder. Staying up is strictly better than a one-way trip.
            log.error("restart: relaunch helper did not spawn: \(error.localizedDescription, privacy: .public)")
            return
        }
        log.notice("restart: helper spawned, terminating")
        NSApp.terminate(nil)
    }

    private func press(_ buttonAttribute: String, of window: AXUIElement, label: String) {
        // A window that stopped offering the button between menu build and pick is the same
        // silent no-op as a dead one.
        guard case .success(let button) = axValue(window, buttonAttribute)
            as Result<AXUIElement, AXFailure> else { return }
        report(axPerform(button, kAXPressAction), label)
    }

    /// §9's error rule in one place. `.gone` is silent: `invalidUIElement` means the window is
    /// already closed, which is what the user wanted. `.unknown` — chiefly `cannotComplete` —
    /// means the app is busy: log once, do not retry, and do not remove the item.
    /// ponytail: `.apiDisabled` is logged, not routed to teardown. The coordinator reaches the
    /// same conclusion on its next AX read, which any app activation triggers; add a path here
    /// only if a revoked grant is ever observed to leave stale bars for more than a click.
    ///
    /// **`label` is `.public` because every caller passes a literal action name** — "close",
    /// "minimize", "click raise" — never a window or document title. It is the action that
    /// failed, not what it acted on, so it is not user data. **A caller that passes a title
    /// here turns a persisted `.notice` into a leak of the user's document names**: pass
    /// `.private` on that line, or keep the literals.
    private func report(_ result: Result<Void, AXFailure>, _ label: String) {
        guard case .failure(let failure) = result, failure != .gone else { return }
        log.notice(
            "menu \(label, privacy: .public) failed: \(String(describing: failure), privacy: .public)"
        )
    }

    private func frontmostName() -> String {
        NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil"
    }
}

/// The second half of I4's mechanical check (§9.2): the menu is AppKit's to track, so its
/// dismissal is only observable through the delegate.
extension BarController: NSMenuDelegate {
    func menuDidClose(_ menu: NSMenu) {
        log.notice("menu closed; frontmost=\(self.frontmostName(), privacy: .private)")
    }
}

/// I2: one-shot only, never anything that repeats.
/// ponytail: `WindowCoordinator` has a private three-line twin. Two copies of three lines
/// beats a shared utility file; fold them together if a third caller ever appears.
private func after(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(body) }
}
