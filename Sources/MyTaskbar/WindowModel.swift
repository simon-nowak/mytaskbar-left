import Foundation

// invariant I6: no AX or CoreGraphics type appears anywhere in this file — note the
// imports. A window id is a plain UInt32 and a display is a plain UInt32, so a
// reducer case *cannot* read AX even by mistake: it has no handle to read with.
// That is what makes I3 ("titles read at discovery only") structural rather than a
// rule someone has to remember.
typealias WindowNumber = UInt32
typealias DisplayNumber = UInt32

/// A window the on-screen list currently reports, and the display it landed on.
/// invariant I1: this is a *positive tag only*. A snapshot that omits a window
/// marks it off-screen; it never removes it from the model.
struct OnScreenTag: Equatable {
    let wid: WindowNumber
    let displayID: DisplayNumber
}

/// Everything the event layer is allowed to tell the model. All plain data (I6).
enum WindowEvent: Equatable {
    /// The one event that carries a title (I3): a window's first sighting via `kAXWindows`
    /// or `kAXWindowCreated`, after the liveness probe passed.
    case windowDiscovered(pid: pid_t, appName: String, wid: WindowNumber, title: String?, isMinimized: Bool)
    /// finding 94: **the pid is load-bearing, not context.** `CGWindowID`s are recycled, and this
    /// event is delivered from `kAXUIElementDestroyed`, i.e. after a latency the dying app
    /// controls. Without the owning pid the reducer cannot tell "remove the window that died"
    /// from "remove whichever window now happens to hold that number".
    case windowDestroyed(pid: pid_t, wid: WindowNumber)
    case windowMinimized(wid: WindowNumber)
    case windowDeminiaturized(wid: WindowNumber)
    /// From `kAXTitleChanged`, or from a bounded title re-read (finding 30).
    /// A nil/empty title counts one failed attempt.
    case titleChanged(wid: WindowNumber, title: String?)
    case appHidden(pid: pid_t)
    case appUnhidden(pid: pid_t)
    case appTerminated(pid: pid_t)
    /// M4 (§11b): the app's **bundle identifier**, read from the world at discovery — the same
    /// shape as `.appHidden`'s seed (finding 97), and here for the same reason: it is an app-level
    /// fact that no notification ever announces.
    ///
    /// The payload is a non-optional `String` on purpose. §11b keys the user's order by bundle
    /// identifier, and a `nil` from the world must never be guessed at (I1's corollary) — so an app
    /// whose identifier does not resolve emits **nothing**, keeps `bundleID == nil`, and is ranked
    /// as *unpinned* rather than as "sorts first". A nil that could travel in this event would be
    /// one `?? ""` away from giving every unidentifiable app the same rank.
    case appBundleIdentified(pid: pid_t, bundleID: String)
    /// M4 (§11b): the user's app order, as bundle identifiers, newest-first-wins. The one event
    /// that comes from the *user* rather than from the world, which is why it carries no pid: pids
    /// change every launch and a stored order that named them would be worthless by design.
    case appOrderChanged([String])
    case onScreenSnapshot([OnScreenTag])
    /// M3 (§11a): the frontmost app's focused window, or nil for "nothing on the bar is
    /// focused". The event layer resolves the pair — frontmost app *and* its
    /// `kAXFocusedWindow` — so the reducer receives one wid and I6 still holds.
    case focusChanged(wid: WindowNumber?)
}

struct WindowState: Equatable {
    let wid: WindowNumber
    let pid: pid_t
    /// invariant I5: monotonic first-seen sequence, assigned once at discovery.
    let seq: UInt64
    var title: String?
    var titleAttempts: Int
    var isMinimized: Bool
    var isOnScreen: Bool
    /// finding 27: minimized and hidden windows have no `kCGWindowBounds`, so the
    /// bounds-vs-display rule would route them to zero of three bars. Cached while
    /// on-screen, used forever after.
    var lastSeenDisplayID: DisplayNumber?
}

struct AppWindowGroup: Equatable {
    let pid: pid_t
    var name: String
    var isHidden: Bool
    /// invariant I5: the app's first window's sequence, sticky for the app's lifetime so
    /// closing the first window does not make the app jump along the bar.
    let seq: UInt64
    /// M4 (§11b): the only app identity that survives a relaunch. **Nil is a real answer**, not a
    /// placeholder — see `.appBundleIdentified`.
    var bundleID: String?
}

/// What chunk 3 draws: one display's worth of bar, already ordered.
struct BarWindow: Equatable {
    let wid: WindowNumber
    /// Already resolved: the AX title, or the app name when there is none (finding 38).
    let title: String
    let isMinimized: Bool
    /// M3 (§11a): true for at most one window across every display. See `WindowModel.focusedWid`.
    let isFocused: Bool
}

struct BarApp: Equatable {
    let pid: pid_t
    let name: String
    /// ⌘H. An app-level fact because that is what it is — `hide()` takes the whole app, never one
    /// window — but every one of its windows renders dimmed, same as minimized.
    let isHidden: Bool
    let windows: [BarWindow]
}

/// The pure reducer. No timers, no AX, no CG — feed it events, ask it for bars.
struct WindowModel: Equatable {
    /// finding 30: a nil title is re-read on later reconciles, bounded, then falls back
    /// to the app name.
    static let maxTitleAttempts = 3

    private(set) var apps: [pid_t: AppWindowGroup] = [:]
    private(set) var windows: [WindowNumber: WindowState] = [:]
    private var nextSeq: UInt64 = 0

    /// finding 96 — **the seq ledger.** invariant I5 has two failure classes and only one of them
    /// has a structural fix: "a `seq` is reassigned when a window is re-adopted" (findings 82, 89,
    /// and the re-discovery guard below), against "the order discovery *iterates* in defines bar
    /// order" (findings 90, 92, which no data structure can fix — nothing makes you iterate the
    /// right list). This closes the first class by construction: a wid this app has held before
    /// **looks its sequence up instead of minting a new one**, so every removal path — including
    /// ones not yet written — is position-preserving without its author having to notice.
    ///
    /// It survives `.windowDestroyed` and the reaper on purpose, and is cleared **only** on
    /// `.appTerminated`, where the pid stops meaning that app at all.
    ///
    /// **The property to name before someone finds it as a bug:** this is keyed by wid, it
    /// outlives the window, and wids are recycled — so a genuinely new window that reuses a dead
    /// sibling's wid *within the same app* inherits that sibling's position rather than appearing
    /// last. That is a position, never a disappearance, so it is harmless; and it is the same
    /// keying question as finding 94's, which is why the two were done together. Across apps it
    /// cannot happen at all: the ledger is keyed by pid first.
    ///
    /// ponytail: grows by one entry per (app, wid) ever seen, freed when the app quits. A few
    /// hundred bytes for an app that churns thousands of windows in one run; give it an LRU only
    /// if that is ever measured.
    private var windowSeqs: [pid_t: [WindowNumber: UInt64]] = [:]

    /// §11g / finding 103 — **the per-display arrival ledger, and it is what `orderKey`'s second
    /// component actually is.** `AppWindowGroup.seq` answers "when was this app first seen
    /// *anywhere*", and nobody asked first seen **where** until there were three displays: an app
    /// present at cold start carries a low number onto every display it is ever dragged to, so it
    /// landed at the **front** of a bar it had just arrived on.
    ///
    /// Minted from the same `nextSeq` counter the first time an app gets a window attributed to that
    /// display. Both halves of the user's report then hold by construction: a display with no entry
    /// mints a fresh, higher number, so an arriving app is **last**; the display the app came from
    /// keeps its entry, so returning restores the **previous** slot.
    ///
    /// **One counter for every order value is load-bearing, not tidiness.** `orderKey` falls back to
    /// the app's global `seq` for a display this app has never been tagged on, and because both
    /// values are draws from `nextSeq` no two apps can ever hold the *same* number — a tie would be
    /// finding 62's reshuffle (Swift's sort is not stable) arriving through the fallback.
    ///
    /// Retained when the app leaves a display, cleared **only** on `.appTerminated` — the same
    /// lifecycle as `windowSeqs` above and the same retention rule as a stored pin, and for the same
    /// reason in all three: a pid stops meaning that app there and nowhere else.
    private var displaySeqs: [DisplayNumber: [pid_t: UInt64]] = [:]

    /// M3 (§11a). **One `Optional` for the whole model, never a flag per window.** "Exactly one
    /// item in the whole bar is Focused" is then true by construction — not one per app, not one
    /// per display, and not something every mutation has to remember to clear on the previous
    /// holder.
    ///
    /// This reverses chunk 3's "no focus flag in the model" decision **deliberately, and only
    /// for rendering.** That decision — read `kAXFocusedWindow` at click time rather than cache
    /// a flag that goes stale — is still in force at its own call site, and must stay there. The
    /// distinction is the whole reason both can be right: **a stale focus flag is cosmetic when
    /// drawing and wrong when acting.** Rendering needs focus *continuously*, so it is cached
    /// here; `BarController.raiseOrMinimize` keeps reading focus live, because a click that
    /// minimizes the wrong window is not cosmetic. Do not "unify" them — that is a one-line
    /// change either way and both directions are a regression.
    private(set) var focusedWid: WindowNumber?

    /// M4 (§11b) — **the user's order, and I5's amended wording lives on this one property.**
    ///
    /// I5 used to read "bar order is a monotonic first-seen sequence". It now reads: *bar order is
    /// the user's order where one exists for that app, and first-seen order otherwise.* Everything
    /// I5 protected against still applies — a z-order reshuffle, hash-order recovery (finding 92),
    /// a re-adoption drawing a fresh sequence — and for an app named here it applies **more**
    /// strongly, because none of those can touch a rank that is keyed by bundle identifier rather
    /// than by pid, by `seq`, or by AX element. That is the clause the whole feature exists for: an
    /// app the user positioned must not move because its element was replaced (82), because it was
    /// spuriously detached (89), or because a recovery pass re-enumerated in a different order (92).
    ///
    /// Entries are ordered and unique. An id here that names no running app is **kept** — a pinned
    /// app that quits must find its slot again when it relaunches, which is only possible if the
    /// slot outlives the process.
    private(set) var appOrder: [String] = []

    mutating func apply(_ event: WindowEvent) {
        switch event {
        case let .windowDiscovered(pid, appName, wid, title, isMinimized):
            // finding 62: consumed the moment it is read, before any branch can return
            // without incrementing. Gaps in the sequence are harmless — only the ordering is
            // load-bearing — but two entities sharing a number makes the sort at `bars` and
            // `windows` non-deterministic between them, because Swift's sort is not stable.
            // That is precisely the reshuffle I5 exists to stop.
            let minted = nextSeq
            nextSeq += 1
            if apps[pid] == nil {
                // §11b: `bundleID: nil` — the identifier arrives on its own event, *after* this
                // one, for the same reason `isHidden` does (finding 97's ordering note): the group
                // has to exist before an app-level fact can land on it.
                apps[pid] = AppWindowGroup(
                    pid: pid, name: appName, isHidden: false, seq: minted, bundleID: nil)
            } else {
                apps[pid]?.name = appName
            }
            // finding 94, the half a pid on `.windowDestroyed` cannot do alone. A `CGWindowID`
            // names exactly one **live** window system-wide, so an entry attributing this wid to a
            // *different* pid is provably stale: the wid was recycled while its old owner's
            // `kAXUIElementDestroyed` was still in flight, and this discovery is a positive AX
            // read from the new owner. Evicting it is therefore not I1's door — I1 forbids
            // *`CGWindowList` absence* removing a window, and this is the opposite kind of signal.
            //
            // Without it the fix is a **no-op on the very sequence it was written for**: the guard
            // below refuses to overwrite the stale entry, so the new window is drawn under the old
            // app's group, the model still reports the old pid, and the delayed destroy — which
            // carries that same old pid — passes the ownership check and deletes the new window's
            // only button for the rest of its app's life.
            if let stale = windows[wid], stale.pid != pid {
                windows.removeValue(forKey: wid)
                // The highlight must not be inherited by whatever now holds the number (M3).
                clearFocus(ifWid: wid)
            }
            guard windows[wid] == nil else {
                // Re-discovery (a reconcile confirming a window we already have) must not
                // reassign seq — that is exactly the bar-reshuffle I5 forbids.
                if let title, !title.isEmpty { setTitle(wid, title) }
                return
            }
            // finding 96: look the sequence up, mint only for a wid this app has never held.
            let seq = windowSeqs[pid]?[wid] ?? minted
            windowSeqs[pid, default: [:]][wid] = seq
            windows[wid] = WindowState(
                wid: wid,
                pid: pid,
                seq: seq,
                title: normalized(title),
                titleAttempts: 0,
                isMinimized: isMinimized,
                isOnScreen: false,
                lastSeenDisplayID: nil
            )

        case let .windowDestroyed(pid, wid):
            // finding 94: **remove the window that died, not the window that holds its number.**
            // A bare `removeValue(forKey: wid)` here is an I1 door with no recovery path: app A's
            // window (wid 42) dies, wid 42 is reused by a new window of app B and adopted
            // normally, and A's delayed destroy deletes B's entry. Nothing brings it back —
            // B's element is already in `app.windows`, so `discoverWindows` never re-emits a
            // discovery for it, and the resync only touches title and minimized state. B is
            // button-less until B quits: low probability, permanent, silent.
            guard windows[wid]?.pid == pid else { return }
            windows.removeValue(forKey: wid)
            clearFocus(ifWid: wid)

        case let .windowMinimized(wid):
            windows[wid]?.isMinimized = true
            // A minimized window is never the focused window. The app does move focus elsewhere
            // and `kAXFocusedWindowChanged` follows, but the minimize notification arrives
            // first, and in between the highlight must not sit on a minimized item.
            clearFocus(ifWid: wid)

        case let .windowDeminiaturized(wid):
            windows[wid]?.isMinimized = false

        case let .titleChanged(wid, title):
            setTitle(wid, title)

        case let .appHidden(pid):
            apps[pid]?.isHidden = true
            // Same shape as minimize: a hidden app is not the frontmost app, so none of its
            // windows can be the one focused item.
            clearFocus(ifPid: pid)

        case let .appUnhidden(pid):
            apps[pid]?.isHidden = false

        case let .appTerminated(pid):
            // Before the filter below, or the owning pid is no longer knowable.
            clearFocus(ifPid: pid)
            apps.removeValue(forKey: pid)
            windows = windows.filter { $0.value.pid != pid }
            // finding 96: the ledger's one and only clear, and it must stay the only one. Pids are
            // recycled, so keeping positions across a termination would let an unrelated app
            // inherit them — and an app that genuinely relaunches has genuinely new windows.
            // This is also why the ledger is a backstop *under* findings 89 and 95 rather than a
            // replacement for them: those guards stop the spurious `.appTerminated` **event**,
            // which is a window-loss (I1), and by the time one is emitted the ledger is gone too.
            windowSeqs.removeValue(forKey: pid)
            // §11g: the per-display ledger's one and only clear, for the same reason and on the same
            // event as the line above it.
            displaySeqs = displaySeqs.mapValues { $0.filter { $0.key != pid } }

        case let .onScreenSnapshot(tags):
            let byWid = Dictionary(tags.map { ($0.wid, $0.displayID) }, uniquingKeysWith: { a, _ in a })
            // invariant I1: off the on-screen list means minimized, app-hidden, on another Space, or
            // closing. All four keep their model entry and their cached display — only the flag drops,
            // and the loop below puts it back for everything the snapshot did list.
            for wid in windows.keys { windows[wid]?.isOnScreen = false }
            // §11g / finding 103, and **finding 92 verbatim if this order is left to chance.** This
            // loop mints per-display arrival numbers, so *it defines bar order* — I5's rule is that
            // any code iterating apps while discovering them is making an ordering decision, never an
            // implementation detail. `windows.keys` is hash order, seeded per process, and `tags` is
            // `CGWindowList`'s front-to-back z-order, which I5 forbids outright. Window `seq` is the
            // order these windows were discovered in, i.e. the order the bar already draws them in,
            // so it is both deterministic and already meaningful. One sort per pass over the
            // on-screen set, next to a `CGWindowList` read and an AX walk.
            let arrivals: [(seq: UInt64, wid: WindowNumber, pid: pid_t, display: DisplayNumber)] =
                windows.values
                    .compactMap { w in
                        byWid[w.wid].map { (seq: w.seq, wid: w.wid, pid: w.pid, display: $0) }
                    }
                    .sorted { $0.seq < $1.seq }
            for a in arrivals {
                windows[a.wid]?.isOnScreen = true
                windows[a.wid]?.lastSeenDisplayID = a.display
                guard displaySeqs[a.display]?[a.pid] == nil else { continue }
                // **An app's first placement is its discovery, not an arrival**, so it keeps the
                // number it already has. §11g does not say this and it is not decoration: a window
                // minimized since before launch is never tagged, yet `displayID(for:)` has already
                // put its app on a bar at its first-seen position (§3.1) — so drawing a fresh, high
                // number the moment the user restores it would send the app to the end of a bar it
                // was already sitting on. That is I5's "must not jump along the bar", through a new
                // door. Only reaching a **further** display is an arrival, and an arrival draws.
                //
                // Both branches are the same clock, which is why they are comparable: `seq` is
                // "when this app was discovered", a draw is "now". Neither can collide with the
                // other, so §11g's no-ties property is untouched.
                if let discovered = apps[a.pid]?.seq,
                   !displaySeqs.contains(where: { $0.value[a.pid] != nil }) {
                    displaySeqs[a.display, default: [:]][a.pid] = discovered
                } else {
                    displaySeqs[a.display, default: [:]][a.pid] = nextSeq
                    nextSeq += 1
                }
            }

        case let .appBundleIdentified(pid, bundleID):
            // No-op for an app with no group yet, which is why the coordinator emits this *after*
            // the pass's discoveries. Never cleared: nothing revokes an app's bundle identifier,
            // and clearing it would silently unpin the app.
            apps[pid]?.bundleID = bundleID

        case let .appOrderChanged(ids):
            // Sanitised on ingest, because this list comes back from `UserDefaults` — which the
            // user can edit and which survives every future version of this app. A duplicate entry
            // would give two apps the **same rank**, and Swift's sort is not stable: that is the
            // non-deterministic reshuffle I5 exists to forbid, arriving through a data file instead
            // of through code. An empty string is dropped for the same reason — it is not an
            // identifier, and `bundleID` is nil rather than "" for an app that has none.
            var seen: Set<String> = []
            appOrder = ids.filter { !$0.isEmpty && seen.insert($0).inserted }

        case let .focusChanged(wid):
            focusedWid = wid
        }
    }

    private mutating func clearFocus(ifWid wid: WindowNumber) {
        if focusedWid == wid { focusedWid = nil }
    }

    private mutating func clearFocus(ifPid pid: pid_t) {
        if let focusedWid, windows[focusedWid]?.pid == pid { self.focusedWid = nil }
    }

    private mutating func setTitle(_ wid: WindowNumber, _ title: String?) {
        guard windows[wid] != nil else { return }
        if let good = normalized(title) {
            windows[wid]?.title = good
            windows[wid]?.titleAttempts = 0
        } else {
            windows[wid]?.title = nil
            windows[wid]?.titleAttempts += 1
        }
    }

    private func normalized(_ title: String?) -> String? {
        guard let title, !title.isEmpty else { return nil }
        return title
    }

    /// invariant I3's bounded exception: which windows still deserve a title re-read.
    /// Plain data out, so the caller resolves the AX element itself.
    func windowsNeedingTitle() -> [(pid: pid_t, wid: WindowNumber)] {
        windows.values
            .filter { $0.title == nil && $0.titleAttempts < Self.maxTitleAttempts }
            .sorted { $0.seq < $1.seq }
            .map { (pid: $0.pid, wid: $0.wid) }
    }

    /// A window shows on the bar when it is on the visible Space, minimized, or its app is
    /// hidden. Off-screen and not minimized and not hidden means "on another Space" — the
    /// only case §5 excludes.
    /// ponytail: a Cmd-H'd app whose window is also on another Space still shows. One
    /// spurious button in a corner case; add a Space tag only if it is ever noticed
    /// (there is no public Space membership for an off-screen window anyway).
    private func isOnBar(_ w: WindowState) -> Bool {
        w.isOnScreen || w.isMinimized || (apps[w.pid]?.isHidden ?? false)
    }

    /// finding 52: display attribution is model work, not the panel's.
    ///
    /// `liveDisplays` closes finding 27's door in the one direction the plan does not
    /// mention: unplug a display and every window cached on it — including the minimized
    /// ones, which can never be re-tagged — would be attributed to a display no panel
    /// exists for, so they would vanish from all bars. Empty means "caller does not know",
    /// which trusts the cache rather than stampeding everything onto the main display.
    func displayID(
        for w: WindowState, mainDisplayID: DisplayNumber, liveDisplays: Set<DisplayNumber> = []
    ) -> DisplayNumber {
        if let cached = w.lastSeenDisplayID, liveDisplays.isEmpty || liveDisplays.contains(cached) {
            return cached
        }
        // Documented cold-start default (§3.1): a window already minimized when we
        // launched never had bounds. Borrow the app's oldest placed sibling, else main.
        let sibling = windows.values
            .filter {
                guard $0.pid == w.pid, let display = $0.lastSeenDisplayID else { return false }
                return liveDisplays.isEmpty || liveDisplays.contains(display)
            }
            .min { $0.seq < $1.seq }
        return sibling?.lastSeenDisplayID ?? mainDisplayID
    }

    /// Every on-bar window, grouped by display then app, ordered per I5. A window appears
    /// under exactly one display id.
    func bars(
        mainDisplayID: DisplayNumber, liveDisplays: Set<DisplayNumber> = []
    ) -> [DisplayNumber: [BarApp]] {
        var grouped: [DisplayNumber: [pid_t: [WindowState]]] = [:]
        for w in windows.values where isOnBar(w) {
            let display = displayID(
                for: w, mainDisplayID: mainDisplayID, liveDisplays: liveDisplays
            )
            grouped[display, default: [:]][w.pid, default: []].append(w)
        }
        // Built once for the whole call rather than per comparison: the sort below asks for it
        // O(n log n) times.
        let ranks = appOrderRanks()
        // §11g: keyed by display rather than `mapValues`, because the sort key now needs the display
        // it is sorting — an app's position is a fact about *this* bar, not about the app.
        var byDisplay: [DisplayNumber: [BarApp]] = [:]
        for (display, byPid) in grouped {
            byDisplay[display] = byPid.compactMap { pid, ws -> BarApp? in
                guard let app = apps[pid] else { return nil }
                return BarApp(
                    pid: pid,
                    name: app.name,
                    isHidden: app.isHidden,
                    windows: ws.sorted { $0.seq < $1.seq }.map {
                        BarWindow(
                            wid: $0.wid,
                            title: $0.title ?? app.name,   // finding 38
                            isMinimized: $0.isMinimized,
                            isFocused: $0.wid == focusedWid
                        )
                    }
                )
            }
            // invariant I5, as amended by §11b and §11g: **the user's order where one exists,
            // per-display arrival order otherwise** — never `CGWindowList`'s front-to-back z-order.
            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }
        }
        return byDisplay
    }

    /// I5's sort key, and the two halves are in this order deliberately.
    ///
    /// `Int.max` for an unpinned app is §11b's "an app not in the list sorts *after* those that
    /// are, by first-seen" — one comparison, no second sort. **The `flatMap` is the load-bearing
    /// line:** a nil `bundleID` cannot index the rank table at all, so it takes the unpinned rank.
    /// Written as `rank[app?.bundleID ?? ""]` it would give every unidentifiable app whatever rank
    /// an empty-string entry happened to hold — and the entries come from a file the user can edit.
    /// A nil from the world is never guessed at (I1's corollary).
    ///
    /// §11g: the second half is **this display's** arrival number (see `displaySeqs`), which is why
    /// the display is a parameter. **Pins stay global on purpose** — a pinned app is pinned
    /// everywhere, the rank dominates, and per-display arrival orders only the unpinned tail. "Make
    /// ordering per-display" reads as though it should apply to the rank as well; it must not.
    ///
    /// The fallback is the app's global first-seen `seq`, for a display this app has never been
    /// *tagged* on: a window minimized since before launch (§3.1's cold-start default) or one
    /// rerouted by an unplug (finding 27) is placed by `displayID(for:)` without a snapshot ever
    /// naming that display. It keeps such an app where today's global sequence puts it — which can
    /// misplace it along the bar, never hide it, the same direction I1 requires of that attribution.
    private func orderKey(_ pid: pid_t, on display: DisplayNumber, _ ranks: [String: Int]) -> (Int, UInt64) {
        let app = apps[pid]
        return (app?.bundleID.flatMap { ranks[$0] } ?? Int.max,
                displaySeqs[display]?[pid] ?? app?.seq ?? 0)
    }

    private func appOrderRanks() -> [String: Int] {
        Dictionary(
            appOrder.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// M4 (§11b): the list to store after the user drops app `pid` on app `target`, `after` naming
    /// which side of it (see `BarDropTarget.after`).
    ///
    /// **Pure, and it takes app identities rather than indices — that is §11b's rule, not a style
    /// choice.** A window can open or close while the user's finger is down, which changes every
    /// index on the bar; nothing here reads one, so a concurrent insert cannot make the drop land
    /// somewhere else. **And the side comes from the caller rather than from the current order**,
    /// which is what makes applying the same drop twice a no-op: derived here as "after it if the
    /// dragged app currently sits before it", every landed step would flip the answer and a
    /// stationary hand would oscillate the bar.
    ///
    /// Returns nil — "no move" — when either app has no bundle identifier (nothing could be
    /// persisted, so a visible reorder would silently evaporate on the next launch), when the target
    /// is not an app this model knows, or when both name the same app.
    ///
    /// The list it returns is `appOrder` extended with every *unpinned* app in **`display`'s** order,
    /// so the drop is expressed against the order the user is actually looking at. Ids already stored
    /// for apps that are not running are carried through **at their stored positions**, which is what
    /// lets a pinned app that has quit find its slot again when it comes back.
    ///
    /// §11g / finding 104 — **`display` is the drop's own bar, and the invariant it buys is that the
    /// list this edits is the list that bar renders.** The unpinned tail used to be global first-seen
    /// order, which was §11b's own wording and was correct until §11g made the *rendered* tail
    /// per-display arrival order. On a bar an app had arrived on, the two disagreed: on `[ChatGPT,
    /// DataGrip, Finder]` (Finder newest there, oldest globally) dropping DataGrip after Finder edited
    /// `[Finder, ChatGPT, DataGrip]` and stored `[Finder, DataGrip, ChatGPT]` — **two apps the user
    /// never touched moved, and the dragged app landed somewhere they had not pointed at.** The list
    /// the drop edits must be the list the bar renders; anything else is a drag doing something other
    /// than what the user aimed at.
    ///
    /// The one shared `orderKey` is why: it is *the* definition of what a bar draws, so ordering the
    /// tail with it cannot drift from `bars()` the way a second copy of the rule already did. Apps with
    /// nothing on this bar interleave by the same key's `app.seq` fallback and are simply carried
    /// through — restricted to the apps `display` shows, the list is that bar, exactly.
    func appOrder(
        moving pid: pid_t, onto target: pid_t, after: Bool, on display: DisplayNumber
    ) -> [String]? {
        guard let dragged = apps[pid]?.bundleID, let landing = apps[target]?.bundleID,
              dragged != landing
        else { return nil }
        var ids = appOrder + unpinnedBundleIDs(on: display)
        guard let from = ids.firstIndex(of: dragged) else { return nil }
        ids.remove(at: from)
        guard let now = ids.firstIndex(of: landing) else { return nil }
        ids.insert(dragged, at: after ? now + 1 : now)
        return ids
    }

    /// Bundle ids of apps the user has never positioned, in the order **`display`'s bar** draws them —
    /// i.e. the tail of that bar. `orderKey` is the sort, not a copy of it: see `appOrder(moving:…)`.
    /// The pinned apps it sorts to the front are then dropped by `seen`, which cannot disturb the
    /// relative order of the ones that survive.
    ///
    /// Deduped: two live instances of one app (`open -n`) share an identifier and therefore share a
    /// slot, which is a position, never a disappearance — and they yield the same string, so which of
    /// the two the sort reaches first cannot change the result.
    private func unpinnedBundleIDs(on display: DisplayNumber) -> [String] {
        var seen = Set(appOrder)
        let ranks = appOrderRanks()
        return apps.values
            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }
            .compactMap { app in
                guard let id = app.bundleID, seen.insert(id).inserted else { return nil }
                return id
            }
    }

    /// One line per display for the os_log trace. Cheap enough to build only on change.
    func summary(mainDisplayID: DisplayNumber, liveDisplays: Set<DisplayNumber> = []) -> String {
        bars(mainDisplayID: mainDisplayID, liveDisplays: liveDisplays)
            .sorted { $0.key < $1.key }
            .map { display, apps in
                let items = apps.map { "\($0.name)×\($0.windows.count)" }.joined(separator: " ")
                return "[\(display): \(items)]"
            }
            .joined(separator: " ")
    }
}
