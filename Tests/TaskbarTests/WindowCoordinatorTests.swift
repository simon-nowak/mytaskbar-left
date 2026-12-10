import ApplicationServices
import XCTest
@testable import MyTaskbar

/// finding 91: the coordinator's first tests. Every one of these pins a *named invariant* against
/// a failure class that has already shipped a bug, and every assertion is on the **model** — what
/// the user would see on the bar — never on the sequence of calls the coordinator made to get
/// there. A test that pins the implementation has to be rewritten by the next refactor, and
/// finding 44 already deleted one assertion that passed by construction.
@MainActor
final class WindowCoordinatorTests: XCTestCase {
    /// **Hold the result.** `WindowCoordinator.start()` installs `[weak self]` on the source's event
    /// closure, so a coordinator nothing keeps alive is released the moment this returns and every
    /// later `fake.send(...)` is silently dropped — the test then reads as "the trigger did nothing"
    /// with no hint of why. `_ = started(fake)` is only ever safe when nothing follows it.
    private func started(_ fake: FakeWindowSource) -> WindowCoordinator {
        let coordinator = WindowCoordinator(source: fake)
        coordinator.start()
        fake.drain()
        return coordinator
    }

    /// One app, one window, on-screen, cold-started successfully.
    private func oneWindowApp(
        _ fake: FakeWindowSource, pid: pid_t = 101, wid: WindowNumber = 100, title: String = "Doc"
    ) -> ElementRef {
        fake.addApp(pid)
        let element = fake.addWindow(pid: pid, wid: wid, title: title)
        fake.markAllOnScreen()
        return element
    }

    private func barApps(_ coordinator: WindowCoordinator, display: DisplayNumber = 1) -> [BarApp] {
        coordinator.model.bars(mainDisplayID: display, liveDisplays: [display])[display] ?? []
    }

    // MARK: - 1 / finding 90 — the user's bug

    /// **The reported bug, end to end.** A cold start while the screen is locked: observer creation
    /// succeeds for all 80 apps and only `kAXWindows` fails (measured — 80 tracked apps, zero
    /// windows), so every app is *tracked but empty*. That is the state `scanApps` cannot fix,
    /// because `tracked[pid] == nil` is its whole gate, and I2 means nothing sweeps later.
    ///
    /// This test fails against the half-fix: with `rediscoverAll` calling `scanApps()` alone, all
    /// eighty apps are already tracked, nothing is rescheduled, and the model stays empty forever
    /// — "I have to tap into window to see app on taskbar".
    func testLockedColdStartTracksEveryAppWithNoWindowsAndTheUnlockTriggerCompletesTheModel() {
        let fake = FakeWindowSource()
        let pids = (1...80).map { pid_t(1000 + $0) }
        for (index, pid) in pids.enumerated() {
            fake.addApp(pid)
            fake.addWindow(pid: pid, wid: WindowNumber(500 + index), title: "w\(index)")
            // A locked screen answers the `kAXWindows` read with something that maps to
            // `.unknown`, forever, while every observer call succeeds.
            fake.apps[pid]?.windowsFailure = .unknown
        }
        fake.markAllOnScreen()

        let coordinator = started(fake)

        // The distinguishing fact: tracked, and empty. Not "nothing happened".
        XCTAssertEqual(coordinator.trackedAppCount, 80, "every app must be tracked (observers attach while locked)")
        XCTAssertTrue(coordinator.model.windows.isEmpty, "AX enumeration failed, so no window can be known")
        XCTAssertEqual(coordinator.status, .running, "a locked screen is not a revoked grant (finding 90)")

        // The screen unlocks: AX starts answering and the one event fires.
        for pid in pids { fake.apps[pid]?.windowsFailure = nil }
        fake.send(.axMayBeUsableAgain)
        fake.drain()

        XCTAssertEqual(coordinator.model.windows.count, 80, "every window must be recovered without the user touching anything")
        XCTAssertEqual(coordinator.model.apps.count, 80)
        XCTAssertEqual(barApps(coordinator).count, 80, "and all of them must reach the bar")
    }

    /// finding 90's **first** half, and the reason `rediscoverAll` calls `scanApps()` as well as
    /// re-attaching the tracked pids. The other failure shape is an app whose observer never
    /// attached, so it is not in `tracked` at all — and an unlock does not churn
    /// `runningApplications`, so no KVO scan is coming. Without `scanApps()` on this path that app
    /// stays off the bar until something unrelated launches or quits.
    func testAnAppThatNeverAttachedIsRecoveredByTheUnlockTriggerWithNoAppListChurn() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.createObserverFailure = .unknown

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.trackedAppCount, 0, "observer creation failed, so the pid is not tracked")

        fake.createObserverFailure = nil
        fake.send(.axMayBeUsableAgain)
        fake.drain()

        XCTAssertEqual(coordinator.trackedAppCount, 1)
        XCTAssertEqual(barApps(coordinator).count, 1)
    }

    /// The same shape through the ordinary KVO scan — the pre-existing path that always did
    /// self-heal. Both are kept because the two shapes together are what made the first version of
    /// finding 90's fix a no-op: each half of `rediscoverAll` covers one of them, and with only one
    /// test the difference is invisible.
    func testAnAppThatFailedObserverCreationIsRecoveredByAnOrdinaryScan() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.createObserverFailure = .unknown

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.trackedAppCount, 0)

        fake.createObserverFailure = nil
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertEqual(coordinator.trackedAppCount, 1)
        XCTAssertEqual(coordinator.model.windows.count, 1)
    }

    /// finding 92, and an **I5** test rather than a finding-90 one: the recovery pass gets the
    /// windows back, and it must also get them back *in the right order*.
    ///
    /// Every app in the locked cold start above is tracked-but-empty, so no app has drawn a `seq`
    /// yet — the unlock pass assigns all forty of them, in whatever order it iterates. Driven from
    /// `Array(tracked.keys)` that is dictionary hash order, which Swift seeds per process, so the
    /// user unlocks the Mac and the bar's apps come back shuffled where a normal cold start follows
    /// `runningApps`. I5's own tests never saw it: they pin that a `seq` is not *reassigned*, and
    /// here nothing is reassigned — the sequence is drawn once, from the wrong order.
    ///
    /// The fixture's order is neither sorted nor reverse-sorted, so sorting the pids fails this
    /// too, and with 40 apps a hash order that happens to match is impossible rather than unlikely.
    func testTheUnlockPassRebuildsTheBarInRunningAppsOrderNotDictionaryHashOrder() {
        let fake = FakeWindowSource()
        let pids = (1...40).map { pid_t(1000 + $0) }
        // Adjacent pairs swapped: 1002, 1001, 1004, 1003, …
        let launchOrder = stride(from: 0, to: pids.count, by: 2).flatMap { [pids[$0 + 1], pids[$0]] }
        fake.runningAppOrder = launchOrder
        for (index, pid) in pids.enumerated() {
            fake.addApp(pid)
            fake.addWindow(pid: pid, wid: WindowNumber(500 + index), title: "w\(index)")
            fake.apps[pid]?.windowsFailure = .unknown
        }
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.trackedAppCount, pids.count)
        XCTAssertTrue(coordinator.model.apps.isEmpty, "nothing was discovered, so no app has drawn a seq yet")

        for pid in pids { fake.apps[pid]?.windowsFailure = nil }
        fake.send(.axMayBeUsableAgain)
        fake.drain()

        XCTAssertEqual(
            barApps(coordinator).map(\.pid), launchOrder,
            "the recovered bar must be in `runningApps` order — what a normal cold start produces — not dictionary hash order (I5)"
        )
    }

    // MARK: - 2 / findings 66 + 89 — `.gone` from a live app

    /// I1 and I5 together. `detach` emits `.appTerminated`, and the reducer drops the app *and*
    /// every window of it, so one spurious `invalidUIElement` from a live app used to clear all its
    /// buttons and — on re-attachment — draw a fresh app `seq`, moving the app to the end of the
    /// bar. Nothing may be removed and nothing may move.
    func testSpuriousGoneFromALiveAppRemovesNothingAndDoesNotMoveItAlongTheBar() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "First")
        fake.addApp(102)
        fake.addWindow(pid: 102, wid: 200, title: "Second")
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102])
        let seqBefore = coordinator.model.apps[101]?.seq

        // The live app answers `invalidUIElement` for its window list.
        fake.apps[101]?.windowsFailure = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()

        XCTAssertNotNil(coordinator.model.windows[100], "a live app's window may never be removed by a `.gone` (I1)")
        XCTAssertEqual(coordinator.model.apps[101]?.seq, seqBefore, "and it may not be re-sequenced (I5)")
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102], "the app must not jump to the end of the bar")

        // And when the app answers again, nothing has to be rebuilt.
        fake.apps[101]?.windowsFailure = nil
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102])
        XCTAssertEqual(coordinator.model.windows.count, 2)
    }

    /// The retry half: `attach` treats an uncorroborated `.gone` exactly as `.unknown`, so §3.1's
    /// bounded backoff keeps going and the window arrives with no external trigger at all.
    func testGoneFromALiveAppIsRetriedWithinTheBoundedBackoff() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.apps[101]?.windowsFailure = .gone
        fake.apps[101]?.windowsFailuresLeft = 2   // the third attempt of three succeeds

        let coordinator = started(fake)

        XCTAssertEqual(coordinator.model.windows.count, 1, "a retryable failure must be retried, not quarantined")
        XCTAssertEqual(barApps(coordinator).first?.windows.first?.title, "Doc")
    }

    /// The other direction, which must still work or a quitting app never leaves the bar: the
    /// process really is gone, so the app is removed and the pid quarantined.
    func testGoneFromADeadProcessRemovesTheAppAndDoesNotRetryIt() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.windows.count, 1)

        // Dead process, still listed by `runningApplications` — the gap the quarantine covers.
        fake.apps[101]?.isRunning = false
        fake.apps[101]?.windowsFailure = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()

        XCTAssertTrue(coordinator.model.windows.isEmpty)
        XCTAssertNil(coordinator.model.apps[101])
        XCTAssertEqual(coordinator.trackedAppCount, 0)

        // finding 58: quarantined, so the ~1 Hz scan does not schedule three more attempts — even
        // though AX would now answer.
        fake.apps[101]?.windowsFailure = nil
        fake.send(.appsChanged)
        fake.drain()
        XCTAssertEqual(coordinator.trackedAppCount, 0, "a quarantined pid must not be retried")
        XCTAssertTrue(coordinator.model.windows.isEmpty)
    }

    // MARK: - 3 / findings 60 + 82 — the reaper

    /// The reaper is the only thing allowed to remove a window on AX *absence*, and only with a
    /// positive `invalidUIElement` probe behind it. Two consecutive confirmations, because an app
    /// that replaces an element lists the replacement on the *next* pass, 264 ms later (measured).
    func testTheReaperNeedsTwoConsecutiveConfirmationsBeforeRemovingAWindow() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        let coordinator = started(fake)

        // The window leaves `kAXWindows` and its element is dead. Strike one.
        fake.apps[101]?.listed = []
        fake.roleFailure[element] = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNotNil(coordinator.model.windows[100], "one confirmation may not remove a window")

        // A probe that recovers resets the count — the confirmations have to be *consecutive*.
        fake.roleFailure[element] = nil
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNotNil(coordinator.model.windows[100])

        // Strike one again, then two.
        fake.roleFailure[element] = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNotNil(coordinator.model.windows[100])
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNil(coordinator.model.windows[100], "two consecutive probes saying `invalidUIElement` must reap it")
    }

    /// Absence alone may never remove: without the probe answering `invalidUIElement`, a window
    /// missing from `kAXWindows` stays. That is the boundary that keeps I1 intact while the reaper
    /// still works — `cannotComplete` from a busy app must not cost the user a button.
    func testAWindowAbsentFromKAXWindowsIsNotRemovedWhileItsProbeSaysUnknown() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        let coordinator = started(fake)

        fake.apps[101]?.listed = []
        fake.roleFailure[element] = .unknown
        for _ in 0..<4 {
            fake.send(.appActivated(pid: 101))
            fake.drain()
        }
        XCTAssertNotNil(coordinator.model.windows[100], "absence plus `cannotComplete` may never remove (I1)")
    }

    /// finding 82: an app replaces its window element between two passes. Removal is keyed by
    /// **element**, so the dead entry goes and the live one — same wid — stays; and because the
    /// model entry is never deleted, the window keeps its `seq` and does not jump to the end of its
    /// app's group (I5).
    func testACrossPassElementSwapRemovesNothingAndChangesNoSequence() {
        let fake = FakeWindowSource()
        let old = oneWindowApp(fake)
        let coordinator = started(fake)
        let seqBefore = coordinator.model.windows[100]?.seq
        XCTAssertNotNil(seqBefore)

        // Pass two: the element is replaced by a new one carrying the same wid, and the old one is
        // dead. This is strike one for the old element *and* the adoption of its replacement.
        let new = fake.addWindow(pid: 101, wid: 100, title: "Doc")
        fake.apps[101]?.listed = [new]
        fake.roleFailure[old] = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertEqual(coordinator.model.windows[100]?.seq, seqBefore)

        // Pass three: strike two on the old element, while the app is momentarily too busy to
        // answer for the *live* one. That combination is what separates element-keyed removal from
        // wid-keyed removal, and it is the scenario finding 82 was measured in — an app that is
        // swapping window elements is a busy app, and `cannotComplete` is what a busy app answers.
        // Keyed by wid, strike two deletes the live entry too, so nothing claims the wid, the
        // window is reported destroyed, and re-discovery draws a fresh `seq`. Keyed by element,
        // only the dead entry goes and this read is never even reached.
        fake.roleFailure[new] = .unknown
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertEqual(coordinator.model.windows.count, 1)
        XCTAssertEqual(coordinator.model.windows[100]?.seq, seqBefore, "a swapped element must not re-sequence the window (I5)")
        fake.roleFailure[new] = nil

        // And the replacement is a real, working element afterwards: its destroy still lands.
        XCTAssertTrue(fake.deliverFromWindow(kAXUIElementDestroyedNotification, new))
        XCTAssertNil(coordinator.model.windows[100])
    }

    // MARK: - 4 / finding 58 — quarantine

    /// `.unsupported` is "this process has no AX server, ever". Quarantining it is what stopped
    /// ~1 Hz of failed AX round trips forever, and the quarantine has to *clear* or a recycled pid
    /// inherits it and never attaches.
    func testUnsupportedQuarantinesThePidAndTheQuarantineClearsWhenItLeavesTheLiveSet() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.apps[101]?.windowsFailure = .unsupported

        let coordinator = started(fake)
        XCTAssertTrue(coordinator.model.windows.isEmpty)
        XCTAssertEqual(coordinator.trackedAppCount, 0)

        // AX would answer now, but the pid is quarantined, so nothing is retried.
        fake.apps[101]?.windowsFailure = nil
        fake.send(.appsChanged)
        fake.drain()
        XCTAssertEqual(coordinator.trackedAppCount, 0, "a quarantined pid must not be retried")

        // `quarantined.formIntersection(live)`: the pid drops out of the live set, which clears it.
        fake.apps[101]?.isTerminated = true
        fake.send(.appsChanged)
        fake.drain()
        fake.apps[101]?.isTerminated = false
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertEqual(coordinator.trackedAppCount, 1, "the quarantine must clear, or a recycled pid never attaches")
        XCTAssertEqual(coordinator.model.windows.count, 1)
    }

    /// The other clear, and the one that beats pid recycling: `didTerminateApplication`.
    func testTerminationClearsTheQuarantine() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.apps[101]?.windowsFailure = .unsupported
        let coordinator = started(fake)
        XCTAssertEqual(coordinator.trackedAppCount, 0)

        fake.send(.appTerminated(pid: 101))
        fake.apps[101]?.windowsFailure = nil
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertEqual(coordinator.trackedAppCount, 1)
        XCTAssertEqual(coordinator.model.windows.count, 1)
    }

    // MARK: - 5 / finding 24 — which element gets which notification

    /// The finding that silently ships nothing. Destroy, minimize and deminimize are delivered
    /// **only** to whoever registered them on the *window* element; registered on the app element
    /// they never arrive at all, with no error anywhere — closed windows linger and minimize is
    /// never observed, and I3 forbids the reconcile read that would paper over it.
    func testDestroyAndMinimizeAreRegisteredOnTheWindowElementNotTheAppElement() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        let coordinator = started(fake)

        // Right column, on the window element.
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowMiniaturizedNotification, element))
        fake.drain()
        XCTAssertEqual(coordinator.model.windows[100]?.isMinimized, true)

        XCTAssertTrue(fake.deliverFromWindow(kAXWindowDeminiaturizedNotification, element))
        fake.drain()
        XCTAssertEqual(coordinator.model.windows[100]?.isMinimized, false)

        // The app element is *not* registered for them — which is the whole of finding 24: had the
        // registrations gone there, the three deliveries above would have been refused instead.
        XCTAssertFalse(fake.deliverFromApp(kAXUIElementDestroyedNotification, pid: 101, with: element))
        XCTAssertFalse(fake.deliverFromApp(kAXWindowMiniaturizedNotification, pid: 101, with: element))

        // Left column, on the app element, delivered with the window that changed.
        XCTAssertTrue(fake.deliverFromApp(kAXTitleChangedNotification, pid: 101, with: element))
        fake.titles[element] = "Renamed"
        XCTAssertTrue(fake.deliverFromApp(kAXTitleChangedNotification, pid: 101, with: element))
        XCTAssertEqual(barApps(coordinator).first?.windows.first?.title, "Renamed")

        XCTAssertTrue(fake.deliverFromWindow(kAXUIElementDestroyedNotification, element))
        XCTAssertNil(coordinator.model.windows[100], "the destroy notification is the normal removal path")
    }

    // MARK: - 6 / finding 26 — the liveness probe before adopting

    /// A stale `kAXWindows` array can list an already-dead element (Finder keeps a CGWindow listed
    /// for seconds after close while its AX element dies in ~20 ms). Adopted without the probe it
    /// becomes a permanent untitled ghost button no event can remove — and one dead element must
    /// not cost the pass its live ones.
    func testAStaleElementIsNotAdoptedWhenItsRoleProbeSaysInvalidUIElement() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "Live")
        let stale = fake.addWindow(pid: 101, wid: 200, title: "Ghost")
        fake.roleFailure[stale] = .gone
        fake.markAllOnScreen()

        let coordinator = started(fake)

        XCTAssertNil(coordinator.model.windows[200], "a dead element must never become a button")
        XCTAssertNotNil(coordinator.model.windows[100], "and it must not cost the pass its live windows")
        XCTAssertEqual(coordinator.model.windows.count, 1)

        // `cannotComplete` is the other direction: unknown, so the next pass adopts it.
        fake.roleFailure[stale] = nil
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNotNil(coordinator.model.windows[200])
    }

    // MARK: - 7 / finding 33 — a notification queued for a pid that is gone

    /// An app can quit with a notification already queued. The table is keyed by pid and the entry
    /// is removed first, so the callback finds nothing and returns — it must not crash, and it must
    /// certainly not put the app back on the bar.
    func testAQueuedNotificationForATerminatedPidNeitherCrashesNorResurrectsTheApp() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.windows.count, 1)

        fake.send(.appTerminated(pid: 101))
        fake.drain()
        XCTAssertTrue(coordinator.model.windows.isEmpty)
        XCTAssertTrue(coordinator.model.apps.isEmpty)

        // Still-registered, still-deliverable: exactly a callback queued before the quit.
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowMiniaturizedNotification, element))
        XCTAssertTrue(fake.deliverFromWindow(kAXUIElementDestroyedNotification, element))
        XCTAssertTrue(fake.deliverFromApp(kAXWindowCreatedNotification, pid: 101, with: element))
        XCTAssertTrue(fake.deliverFromApp(kAXFocusedWindowChangedNotification, pid: 101, with: element))
        fake.drain()

        XCTAssertTrue(coordinator.model.apps.isEmpty, "a dead pid's queued notification must not resurrect it")
        XCTAssertTrue(coordinator.model.windows.isEmpty)
    }

    // MARK: - 8 / findings 87 + 88 — the fullscreen query

    /// §3.3 per display, not globally (finding 32): with separate Spaces per display, a global rule
    /// would blank the other two bars while the user is fullscreen on one.
    func testTheFullscreenQueryNamesOnlyTheDisplayThatIsFullscreen() {
        let fake = FakeWindowSource()
        fake.displays = [
            DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080)),
            DisplayFrame(id: 2, bounds: Rect(x: 1920, y: 0, width: 1920, height: 1080)),
            DisplayFrame(id: 3, bounds: Rect(x: 3840, y: 0, width: 1512, height: 982)),
        ]
        _ = oneWindowApp(fake)
        fake.fullscreen = [2]

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.fullscreenDisplays, [2], "exactly the fullscreen display, so only its panel hides")

        // A display that is no longer attached can never be reported, or a panel would stay hidden
        // with nothing left to unhide it.
        fake.fullscreen = [99]
        fake.send(.activeSpaceChanged)
        fake.drain()
        XCTAssertTrue(coordinator.fullscreenDisplays.isEmpty)

        fake.fullscreen = [1, 3]
        fake.send(.activeSpaceChanged)
        fake.drain()
        XCTAssertEqual(coordinator.fullscreenDisplays, [1, 3])
        XCTAssertEqual(coordinator.status, .running)
    }

    /// finding 88: a missing `CGSSpaceGetType` degrades to "never hide the bar" — the status quo
    /// the user has lived with — and changes **no** status. Routing it through
    /// `.identityUnavailable` "so both private symbols behave the same" would take the whole app
    /// down over a cosmetic problem.
    func testAMissingSpaceTypeSymbolNeverHidesTheBarAndChangesNoStatus() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.spaceTypeAvailable = false
        fake.fullscreen = [1]

        let coordinator = started(fake)

        XCTAssertTrue(coordinator.fullscreenDisplays.isEmpty, "a bar that vanishes over an ordinary desktop is the worse bug")
        XCTAssertEqual(coordinator.status, .running, "one cosmetic feature degrades; the app does not")
        XCTAssertEqual(barApps(coordinator).count, 1)
    }

    /// §4's guard, by contrast, *is* fatal to the model: without `_AXUIElementGetWindow` there is no
    /// AX ↔ CGWindowID mapping at all, so §5 renders one disabled item rather than an empty bar.
    /// The pair matters — the two private symbols deliberately do not behave the same.
    func testAMissingWindowIdentitySymbolStopsBeforeTrackingAnything() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.windowIdentityAvailable = false

        let coordinator = started(fake)

        XCTAssertEqual(coordinator.status, .identityUnavailable)
        XCTAssertEqual(coordinator.trackedAppCount, 0)
        XCTAssertTrue(coordinator.model.windows.isEmpty)
    }

    // MARK: - I1's original door: the on-screen list may only ever tag

    /// I1 in one assertion, at the layer where it was breached six times: a window that drops off
    /// `CGWindowList` keeps its model entry, its cached display and its `seq`. Only its `isOnScreen`
    /// changes — which is why a minimized window still has a bar button to click.
    func testTheOnScreenListNeverRemovesAWindowFromTheModel() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.windows[100]?.lastSeenDisplayID, 1)
        let seqBefore = coordinator.model.windows[100]?.seq

        // Minimized: gone from the on-screen list, and its `kAXMinimized` says so.
        fake.minimized[element] = true
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowMiniaturizedNotification, element))
        fake.onScreen = []
        fake.drain()

        XCTAssertNotNil(coordinator.model.windows[100], "CGWindowList absence may never remove (I1)")
        XCTAssertEqual(coordinator.model.windows[100]?.seq, seqBefore)
        XCTAssertEqual(coordinator.model.windows[100]?.lastSeenDisplayID, 1, "the cached display is what routes it to a bar")
        XCTAssertEqual(barApps(coordinator).first?.windows.first?.isMinimized, true)
    }

    // MARK: - finding 93 — a window dragged to another display must change bars

    /// The user's bug: "when I move window app from one display to another, taskbar item doesn't
    /// move with the app." Display attribution is `kCGWindowBounds` ∩ `CGDisplayBounds` (§3.2), so
    /// geometry decides which bar a window belongs to — which is why §3.1's "the bar does not need
    /// geometry" was wrong and `kAXWindowMoved` has to be subscribed.
    ///
    /// This fails if the notification is registered on the **app** element instead of the window
    /// element (finding 24): the fake delivers only where something registered, so
    /// `deliverFromWindow` returns false and the window stays on display 1.
    func testAWindowMovedToAnotherDisplayMovesToThatDisplaysBar() {
        let fake = FakeWindowSource()
        fake.displays = [
            DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080)),
            DisplayFrame(id: 2, bounds: Rect(x: 1920, y: 0, width: 1920, height: 1080)),
        ]
        let element = oneWindowApp(fake)
        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.windows[100]?.lastSeenDisplayID, 1)
        XCTAssertEqual(barApps(coordinator, display: 1).count, 1)

        // The drag: new bounds on display 2, then the one notification AX sends when it ends.
        fake.onScreen = [ListedWindow(wid: 100, pid: 101, bounds: fake.displays[1].bounds)]
        XCTAssertTrue(
            fake.deliverFromWindow(kAXWindowMovedNotification, element),
            "kAXWindowMoved must be registered on the window element (finding 24) or it never arrives"
        )
        fake.drain()

        XCTAssertEqual(coordinator.model.windows[100]?.lastSeenDisplayID, 2, "the move must re-tag the display")
        XCTAssertEqual(
            coordinator.model.bars(mainDisplayID: 1, liveDisplays: [1, 2])[1] ?? [],
            [],
            "the item must leave the old display's bar"
        )
        XCTAssertEqual(
            coordinator.model.bars(mainDisplayID: 1, liveDisplays: [1, 2])[2]?.count, 1,
            "and appear on the new display's bar"
        )
    }

    /// finding 93's cost, capped. `adopt`'s registration list is all-or-nothing — one failed
    /// `addNotification` fails the whole adoption — so adding `kAXWindowMoved` to it made a
    /// nice-to-have fatal: an app whose AX server refuses that one name loses **every window** from
    /// the bar. Destroy/miniaturize/deminiaturize stay fatal because without them the model
    /// corrupts silently (findings 2, 24, 59); moved is best-effort because without it an item sits
    /// on the wrong bar until the next tag pass, which is what the user already lived with.
    ///
    /// Mutation-proof in both directions: fold `kAXWindowMoved` back into the fatal loop and the
    /// bar assertions fail; make one of the other three best-effort and
    /// `testAMinimizeWhoseRegistrationWasRefusedIsNotSilentlyAdopted` below fails.
    func testAWindowIsStillAdoptedWhenOnlyKAXWindowMovedRegistrationIsRefused() {
        let fake = FakeWindowSource()
        let element = oneWindowApp(fake)
        fake.addNotificationFailure[kAXWindowMovedNotification] = .unknown

        let coordinator = started(fake)

        XCTAssertNotNil(coordinator.model.windows[100], "a refused kAXWindowMoved must not cost the window")
        XCTAssertEqual(barApps(coordinator).first?.windows.count, 1, "and it must still reach the bar")
        XCTAssertEqual(coordinator.status, .running)
        // The other three did register, so the load-bearing paths still work on this window.
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowMiniaturizedNotification, element))
        // And the degradation is exactly the documented one: no move notification arrives.
        XCTAssertFalse(fake.deliverFromWindow(kAXWindowMovedNotification, element))
    }

    /// The asymmetry's other half, so "best-effort" cannot quietly spread to the three names that
    /// must stay fatal. A window adopted without `kAXWindowMiniaturized` is finding 59's seventh
    /// door: it leaves the on-screen list, the model still believes it un-minimized, and
    /// `isOnScreen || isMinimized || app.isHidden` is false on all three counts.
    func testAMinimizeWhoseRegistrationWasRefusedIsNotSilentlyAdopted() {
        let fake = FakeWindowSource()
        _ = oneWindowApp(fake)
        fake.addNotificationFailure[kAXWindowMiniaturizedNotification] = .unknown

        let coordinator = started(fake)

        XCTAssertNil(coordinator.model.windows[100], "minimize registration is fatal to adoption")
        XCTAssertTrue(barApps(coordinator).isEmpty)
    }

    // MARK: - finding 97 — an app already ⌘H-hidden at launch

    /// **The reported bug, end to end.** Hide an app with ⌘H, restart MyTaskbar, and that app was
    /// *entirely absent* from every bar until you unhid it. `didHideApplicationNotification` was
    /// `isHidden`'s only source, and an event that fired before we launched never arrives: the
    /// group was built `isHidden: false`, the window is off the on-screen list (a hidden app's
    /// windows are), and it is not minimized — `isOnScreen || isMinimized || app.isHidden` false
    /// on all three counts (I1). `resyncExistingWindows` cannot repair it either, because it
    /// re-reads the *window*'s `kAXMinimized` and a hidden app's window is not minimized.
    ///
    /// `markAllOnScreen` is deliberately **not** called: that absence *is* the bug's precondition.
    /// So this asserts the whole chain — the world read, the event reaching the reducer after the
    /// app group exists, and finding 27's display fallback placing a window that never had bounds.
    func testAnAppAlreadyHiddenBeforeLaunchHasItsWindowsOnTheBar() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "Doc")
        fake.apps[101]?.isHidden = true

        let coordinator = started(fake)

        XCTAssertEqual(
            coordinator.model.apps[101]?.isHidden, true,
            "a flag that gates `isOnBar` must be seeded from the world at discovery (finding 97)"
        )
        XCTAssertEqual(
            barApps(coordinator).first?.windows.map(\.wid), [100],
            "a ⌘H'd app's window must be on the bar — that button is the only way back to it (I1)"
        )
        XCTAssertEqual(
            barApps(coordinator).first?.isHidden, true, "and it must render dimmed, not as on-screen"
        )
    }

    /// The seed is written as a **diff in both directions**, so it is also the resync a dropped
    /// `didUnhideApplication` needs — otherwise the flag sticks true and every one of that app's
    /// items stays dimmed for its lifetime.
    ///
    /// Phase 1 pins the dangerous direction: an unanswered read must change nothing. `nil` here is
    /// a pid that is not a registered application, and guessing `false` for it would clear a
    /// genuine hide and take every one of that app's windows off the bar (I1) — which is finding
    /// 59's "a nil read is never guessed at" applied to the second of the two states.
    func testAStaleHiddenFlagIsResyncedFromTheWorldButNeverFromAnUnansweredRead() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "Doc")
        fake.apps[101]?.isHidden = true

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.apps[101]?.isHidden, true)

        // Phase 1: the read stops answering. Nothing may move.
        fake.apps[101]?.isHidden = nil
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertEqual(
            coordinator.model.apps[101]?.isHidden, true,
            "an unanswered `isHidden` may never be guessed as `false` — that clears a real hide (I1)"
        )
        XCTAssertEqual(barApps(coordinator).first?.windows.count, 1)

        // Phase 2: unhidden in the world with no notification delivered — the next pass corrects
        // it, and the window is back on the on-screen list where an unhidden app's window belongs.
        fake.apps[101]?.isHidden = false
        fake.markAllOnScreen()
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertEqual(
            coordinator.model.apps[101]?.isHidden, false,
            "a dropped didUnhideApplication must self-heal on the next discovery pass"
        )
        XCTAssertEqual(barApps(coordinator).first?.isHidden, false, "so the items stop being dimmed")
        XCTAssertEqual(barApps(coordinator).first?.windows.count, 1)
    }

    // MARK: - finding 94 — `windowDestroyed` was wid-keyed and wids are recycled

    /// **I1 with no recovery path, and the plan's own fix is a no-op without its second half.**
    /// `kAXUIElementDestroyed` arrives after a latency the dying app controls, and a `CGWindowID`
    /// is reused as soon as its window is gone. So: app A's window (wid 42) dies; before A's
    /// destroy is delivered, wid 42 is handed to a new window of app B and adopted normally; the
    /// delayed destroy deletes **B's** entry. Nothing brings it back — B's element is already in
    /// `app.windows`, so `discoverWindows` never re-emits a discovery for it, and the resync only
    /// touches title and minimized state. B is button-less until B quits.
    ///
    /// Two mutations, one for each half, and the middle assertion is the one that matters:
    ///
    /// - Drop the reducer's `windows[wid]?.pid == pid` check and the **final** assertion fails.
    /// - Drop the stale-owner eviction in `.windowDiscovered` and the **middle** one fails — and
    ///   with it the pid check becomes worthless, because the model still attributes wid 42 to A
    ///   at the moment A's destroy arrives, so the check passes and deletes B's window anyway.
    func testADelayedDestroyFromOneAppMayNotRemoveAnotherAppsWindowThatReusedTheWid() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        let doomed = fake.addWindow(pid: 101, wid: 42, title: "A doc")
        fake.addApp(102)
        fake.addWindow(pid: 102, wid: 200, title: "B doc")
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.model.windows[42]?.pid, 101)

        // A's window closes — its element is dead and off `kAXWindows` — and the window server
        // hands wid 42 straight to a new window of B, which is adopted the ordinary way. A's
        // `kAXUIElementDestroyed` has not been delivered yet.
        fake.apps[101]?.listed = []
        let reuser = fake.addWindow(pid: 102, wid: 42, title: "B new")
        fake.markAllOnScreen()
        XCTAssertTrue(fake.deliverFromApp(kAXWindowCreatedNotification, pid: 102, with: reuser))
        fake.drain()
        XCTAssertEqual(
            coordinator.model.windows[42]?.pid, 102,
            "a live AX read from the new owner proves the old entry is stale — the wid must transfer"
        )
        XCTAssertEqual(barApps(coordinator).first(where: { $0.pid == 102 })?.windows.count, 2)

        // The delayed destroy finally arrives, carrying A's pid because it is read from the dying
        // element itself.
        XCTAssertTrue(fake.deliverFromWindow(kAXUIElementDestroyedNotification, doomed))
        fake.drain()

        XCTAssertEqual(
            coordinator.model.windows[42]?.pid, 102,
            "A's destroy may never remove B's window — permanent, silent, and exactly what I1 forbids"
        )
        XCTAssertEqual(
            barApps(coordinator).first(where: { $0.pid == 102 })?.windows.map(\.wid), [200, 42],
            "and B keeps both of its buttons"
        )
    }

    /// finding 94's keying one layer up: after a wid is recycled, the *old* app's element→wid cache
    /// still names it, and `resyncExistingWindows` walks that cache and writes to the model by wid.
    /// So a reconcile of the old app must not be able to mutate the new owner's window.
    ///
    /// The fake answers `isMinimized` for the stale element, which real AX would refuse — that is
    /// the point: the guard has to be local rather than resting on "the element is dead by now".
    func testAReconcileOfTheOldOwnerCannotMutateTheWindowThatReusedItsWid() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        let doomed = fake.addWindow(pid: 101, wid: 42, title: "A doc")
        fake.addApp(102)
        fake.markAllOnScreen()
        let coordinator = started(fake)

        // wid 42 transfers to app 102, whose window is on another Space — off the on-screen list
        // and not minimized, i.e. exactly the set finding 65's filter selects.
        fake.apps[101]?.listed = []
        let reuser = fake.addWindow(pid: 102, wid: 42, title: "B new")
        fake.onScreen = []
        XCTAssertTrue(fake.deliverFromApp(kAXWindowCreatedNotification, pid: 102, with: reuser))
        fake.drain()
        XCTAssertEqual(coordinator.model.windows[42]?.pid, 102)
        XCTAssertEqual(coordinator.model.windows[42]?.isMinimized, false)

        // App 101 reconciles and its own stale element claims to be minimized.
        fake.minimized[doomed] = true
        fake.roleFailure[doomed] = .unknown   // absence + unknown never reaps (I1), so the tuple stays
        fake.send(.appActivated(pid: 101))
        fake.drain()

        XCTAssertEqual(
            coordinator.model.windows[42]?.isMinimized, false,
            "one app's element may never write to another app's window, however the wid is keyed"
        )
        XCTAssertEqual(coordinator.model.windows[42]?.pid, 102)
    }

    // MARK: - finding 95 — `scanApps`'s sweep was the last one-strike removal

    /// §9a's table already named this door and it was never closed: `live` excluded
    /// `activationPolicy == .prohibited`, so an app that flips to `.prohibited` **while tracked**
    /// was detached alive → `.appTerminated` → the reducer drops every one of its windows (I1) →
    /// KVO re-adds the pid → re-attachment draws a fresh `seq` → the app teleports to the end of
    /// the bar (I5).
    ///
    /// The fix is not a guard on the removal, it is the observation that the activation-policy
    /// filter answers "should we start tracking" and is the wrong question for "should we stop".
    /// Both phases are asserted because the bug has two halves and the second is only reachable
    /// once the app is allowed back: with the filter still on the sweep, phase 1 loses the windows
    /// and phase 2 brings them back **last**.
    func testAnAppThatFlipsToProhibitedWhileTrackedKeepsItsWindowsAndItsBarPosition() {
        let fake = FakeWindowSource()
        for (pid, wid) in [(pid_t(101), WindowNumber(100)), (102, 200), (103, 300)] {
            fake.addApp(pid)
            fake.addWindow(pid: pid, wid: wid, title: "w\(wid)")
        }
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102, 103])
        let seqBefore = coordinator.model.apps[102]?.seq

        // The middle app becomes an accessory/prohibited process while it still owns a window.
        fake.apps[102]?.isProhibited = true
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertNotNil(
            coordinator.model.windows[200],
            "a policy flip is not a termination — its window is still on screen and still clickable (I1)"
        )
        XCTAssertEqual(coordinator.trackedAppCount, 3, "and it must not be detached alive")
        XCTAssertEqual(coordinator.model.apps[102]?.seq, seqBefore, "nor re-sequenced (I5)")
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102, 103], "so it keeps its slot")

        // Back to a normal policy: still no churn, still in place.
        fake.apps[102]?.isProhibited = false
        fake.send(.appsChanged)
        fake.drain()
        XCTAssertEqual(
            barApps(coordinator).map(\.pid), [101, 102, 103],
            "with the filter still on the sweep, this is where the app reappears at the end"
        )
    }

    /// finding 95's other trigger and finding 89's shape at app scope: a pid transiently missing
    /// from **one** `runningApplications` read. `detach` emits `.appTerminated`, which costs every
    /// window of the app, so the read is corroborated before anything is removed — the same
    /// two-source rule the reaper, finding 89 and finding 66 all now follow.
    func testATrackedPidMissingFromOneRunningAppsReadIsCorroboratedBeforeAnythingIsRemoved() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "First")
        fake.addApp(102)
        fake.addWindow(pid: 102, wid: 200, title: "Second")
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102])
        let seqBefore = coordinator.model.apps[102]?.seq

        // One read omits 102 entirely; the process is still a live application.
        fake.runningAppOrder = [101]
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertNotNil(coordinator.model.windows[200], "one missing read may not remove an app's windows (I1)")
        XCTAssertEqual(coordinator.trackedAppCount, 2)

        // The next read lists it again, and nothing had to be rebuilt.
        fake.runningAppOrder = nil
        fake.send(.appsChanged)
        fake.drain()
        XCTAssertEqual(coordinator.model.apps[102]?.seq, seqBefore, "and it may not draw a fresh seq (I5)")
        XCTAssertEqual(barApps(coordinator).map(\.pid), [101, 102])

        // The other direction still works, or a quit app never leaves the bar: absent from the
        // read **and** not a live process.
        fake.runningAppOrder = [101]
        fake.apps[102]?.isRunning = false
        fake.send(.appsChanged)
        fake.drain()
        XCTAssertNil(coordinator.model.windows[200], "a corroborated absence must still detach")
        XCTAssertEqual(coordinator.trackedAppCount, 1)
    }

    // MARK: - finding 96 — the seq ledger

    /// The ledger's two halves, which are one test because the second is what stops it from being
    /// wrong: a window destroyed and re-discovered keeps its position, and an app that terminates
    /// and relaunches keeps nothing.
    ///
    /// This is the class of I5 door a data structure can close — "a `seq` is reassigned on
    /// re-adoption" (findings 82, 89, the re-discovery guard) — as opposed to "the order discovery
    /// iterates in defines bar order" (findings 90, 92), which no data structure fixes. It makes
    /// removal paths **not yet written** position-preserving, which is why it is worth having on
    /// top of the per-door guards rather than instead of them.
    func testARediscoveredWindowKeepsItsPositionButARelaunchedAppDoesNot() {
        let fake = FakeWindowSource()
        fake.addApp(101)
        let first = fake.addWindow(pid: 101, wid: 100, title: "First")
        let second = fake.addWindow(pid: 101, wid: 200, title: "Second")
        fake.markAllOnScreen()

        let coordinator = started(fake)
        XCTAssertEqual(barApps(coordinator).first?.windows.map(\.wid), [100, 200])
        let seqFirst = coordinator.model.windows[100]?.seq

        // The normal removal path — a real `kAXUIElementDestroyed` — then the same wid is
        // discovered again behind a new element, which is what an element swap looks like once the
        // reaper's two strikes have been spent.
        fake.apps[101]?.listed = [second]
        XCTAssertTrue(fake.deliverFromWindow(kAXUIElementDestroyedNotification, first))
        fake.drain()
        XCTAssertNil(coordinator.model.windows[100])

        fake.addWindow(pid: 101, wid: 100, title: "First again")
        fake.markAllOnScreen()
        fake.send(.appActivated(pid: 101))
        fake.drain()

        XCTAssertEqual(
            coordinator.model.windows[100]?.seq, seqFirst,
            "re-adoption must look the sequence up, not mint a new one (finding 96)"
        )
        XCTAssertEqual(
            barApps(coordinator).first?.windows.map(\.wid), [100, 200],
            "so the window returns to its own slot instead of the end of its app's group (I5)"
        )

        // Termination is the ledger's only clear, and it has to be: pids are recycled, so a
        // relaunch under the same pid must not inherit a dead app's layout. Its windows come back
        // in the opposite order and the bar must follow.
        fake.send(.appTerminated(pid: 101))
        fake.drain()
        XCTAssertTrue(coordinator.model.windows.isEmpty)

        fake.apps[101]?.listed = []
        fake.addWindow(pid: 101, wid: 200, title: "Second again")
        fake.addWindow(pid: 101, wid: 100, title: "First again")
        fake.markAllOnScreen()
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertEqual(
            barApps(coordinator).first?.windows.map(\.wid), [200, 100],
            "a relaunched app draws a fresh sequence — the ledger must not survive `.appTerminated`"
        )
    }

    // MARK: - 12 / §11d + I7 — moving a window that would sit under the bar

    /// **Every assertion in this section is on the writes we make into another process rather than
    /// on the model, and that is not a lapse from this file's rule** — auto-move changes no model
    /// state whatsoever. `setWindowFrame` *is* the whole observable behaviour, so it is what has to
    /// be pinned. It is also the only feature here that acts on a window the user never touched, on
    /// our own schedule, which is why I7 exists and why each gate below has a test of its own.
    ///
    /// Display 1 is 1920×1080 at the origin, and the bar is a 240 pt column on its left edge. So a
    /// zoomed window is 1920 wide at x 0, and moving it clear of the bar means x 240 and width 1680,
    /// which keeps its right edge on the display's.
    private func zoomedWindowUnderTheBar(
        _ fake: FakeWindowSource, x: Double = 0
    ) -> ElementRef {
        fake.barStrips = [1: BarStrip(left: 0, right: 240)]
        fake.addApp(101)
        let element = fake.addWindow(pid: 101, wid: 100, title: "Doc")
        fake.onScreen = [
            ListedWindow(wid: 100, pid: 101, bounds: Rect(x: x, y: 0, width: 1920, height: 1080))
        ]
        return element
    }

    /// §11d rule 2's positive case, as an assertion on the world rather than on our intent: the left
    /// edge goes to the bar's right edge, the right edge stays where it was, and the top and height
    /// are untouched.
    ///
    /// The second listed window is §3.2's Electron case — in `CGWindowList`, no AX element, so it
    /// cannot be moved at all. It must be skipped silently rather than logged per pass.
    func testAZoomedWindowIsMovedClearOfTheBarAndKeepsItsRightEdge() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.onScreen.append(
            ListedWindow(wid: 777, pid: 101, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080))
        )

        let coordinator = started(fake)

        XCTAssertEqual(fake.frameWrites.count, 1, "one window is movable; the element-less one is skipped")
        XCTAssertNotNil(coordinator.model.windows[100], "and moving a window is not a model event at all")
        XCTAssertEqual(fake.frameWrites.first?.x, 240, "the left edge goes to the bar's right edge")
        XCTAssertEqual(fake.frameWrites.first?.width, 1680, "so the right edge stays on the display's")
        XCTAssertEqual(
            fake.onScreen.first?.bounds, Rect(x: 240, y: 0, width: 1680, height: 1080),
            "top and height are untouched"
        )
    }

    /// **§11d rule 2's whole point, and the line between "Windows-like" and "fights the user".** A
    /// window whose left edge stops 100 pt in from the display's edge overlaps the 240 pt bar by
    /// 140 pt — and the user put it there. Shoving that one is what makes this feature hated.
    func testAWindowTheUserPlacedOverTheBarIsLeftAlone() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake, x: 100)

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.status, .running)

        XCTAssertTrue(
            fake.frameWrites.isEmpty,
            "only a window that already sits against the display's left edge may be moved (§11d rule 2)"
        )
        XCTAssertEqual(fake.onScreen.first?.bounds.x, 100, "and its geometry is untouched")
    }

    /// A window narrower than the room beside the bar is shifted right and keeps its width: only a
    /// window that would otherwise run off the display's right edge is narrowed.
    func testANarrowWindowAgainstTheEdgeIsShiftedWithoutBeingNarrowed() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.onScreen = [
            ListedWindow(wid: 100, pid: 101, bounds: Rect(x: 0, y: 50, width: 800, height: 600))
        ]

        _ = started(fake)

        XCTAssertEqual(fake.frameWrites.count, 1)
        XCTAssertEqual(
            fake.onScreen.first?.bounds, Rect(x: 240, y: 50, width: 800, height: 600),
            "moved right of the bar, with its top, width and height untouched"
        )
    }

    /// The gate keys on **the window's own display**, not on "a bar exists somewhere". The control
    /// half is what makes that distinguishable: move the bar onto the window's display and the very
    /// same window is moved.
    func testAWindowOnADisplayWithNoBarIsNeverTouched() {
        let fake = FakeWindowSource()
        fake.displays = [
            DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080)),
            DisplayFrame(id: 2, bounds: Rect(x: 1920, y: 0, width: 1920, height: 1080)),
        ]
        _ = zoomedWindowUnderTheBar(fake)
        fake.barStrips = [2: BarStrip(left: 0, right: 240)]

        let coordinator = started(fake)
        XCTAssertTrue(fake.frameWrites.isEmpty, "display 1 has no bar, so nothing on it may be touched")
        XCTAssertEqual(coordinator.status, .running)

        fake.barStrips = [1: BarStrip(left: 0, right: 240)]
        fake.send(.activeSpaceChanged)
        fake.drain()
        XCTAssertEqual(fake.frameWrites.count, 1, "the same window, now under a bar, is moved")
    }

    /// **Not in §11d, and not optional.** A fullscreen window's bounds *are* the display's, so it
    /// passes the left-edge gate — and §3.3 hides the bar on exactly the display whose active
    /// Space is fullscreen. Without this gate we would cut 240 pt out of a fullscreen video for a bar
    /// nobody can see.
    func testAWindowOnADisplayShowingAFullscreenSpaceIsNeverTouched() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.fullscreen = [1]

        let coordinator = started(fake)
        XCTAssertTrue(fake.frameWrites.isEmpty, "the bar is hidden there, so there is nothing to make room for")
        XCTAssertEqual(coordinator.fullscreenDisplays, [1])

        fake.fullscreen = []
        fake.send(.activeSpaceChanged)
        fake.drain()
        XCTAssertEqual(fake.frameWrites.count, 1, "and when the bar is back, the window is moved")
    }

    /// I1's corollary — *a nil from the world is never guessed* — applied to geometry. A window whose
    /// `kCGWindowBounds` cannot be read is dropped by `filterListedWindows` before this pass sees
    /// it, which is exactly the state modelled here: no bounds, therefore neither "overlapping" nor
    /// "not overlapping", therefore skipped. The window keeps its model entry (I1) — a failed
    /// geometry read may not cost it a thing.
    func testAWindowWhoseBoundsCannotBeReadIsNeitherMovedNorLostFromTheModel() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.onScreen = []

        let coordinator = started(fake)

        XCTAssertTrue(fake.frameWrites.isEmpty, "a window with no readable geometry must not be guessed at")
        XCTAssertNotNil(coordinator.model.windows[100], "and absence from the on-screen list removes nothing (I1)")
    }

    /// **§11d rule 1.** `AXUIElementSetAttributeValue` on a window's size fires `kAXWindowResized`,
    /// which routes into the debounced pass that made the write. The echo is consumed by identity,
    /// one-shot, so one external event costs one write and one pass.
    ///
    /// **What this test deliberately also pins, and why:** for a well-behaved app the *write* count
    /// stays at one even with the suppression deleted — the window's left edge now sits at the
    /// bar's right edge, so the trigger is arithmetically false on the second pass. A test that asserted
    /// only the write count would therefore pass against a deleted guard, which is exactly the
    /// no-op class this codebase has shipped twice (findings 90 and 94). The pass count is what
    /// makes the suppression observable at all; the loop itself needs the test below.
    func testOurOwnResizeEchoDoesNotFeedBackIntoThePassThatMadeIt() {
        let fake = FakeWindowSource()
        let element = zoomedWindowUnderTheBar(fake)

        let coordinator = started(fake)
        XCTAssertEqual(coordinator.status, .running)

        XCTAssertEqual(fake.frameWrites.count, 1)
        XCTAssertEqual(fake.onScreenReads, 1, "our own echo must not cost the pass that made the write")

        // One-shot, not a permanent mute. This also proves rule 3's registration: the fake delivers
        // only where something registered, and `kAXWindowResized` has to be on the **window**
        // element (finding 24's table) or it never arrives at all.
        XCTAssertTrue(
            fake.deliverFromWindow(kAXWindowResizedNotification, element),
            "kAXWindowResized must be registered on the window element or no resize is ever observed"
        )
        fake.drain()
        XCTAssertEqual(fake.onScreenReads, 2, "a resize that is not ours must reach the pass")
        XCTAssertEqual(fake.frameWrites.count, 1, "and the moved window no longer qualifies")
    }

    /// **The write loop, and the only shape it actually has.** An app is free to answer a frame write
    /// by putting the window straight back — a window manager that re-zooms, or an app with its own
    /// idea of where a window belongs. Its window then still sits against the bar, the next pass
    /// computes the same target and writes again, and the app reverts again: MyTaskbar spinning
    /// forever writing into another process, in the project whose one surviving design principle is
    /// having no background cost.
    ///
    /// `ResizeAttempt` is the guard that terminates: one write per (target, observed geometry). Two
    /// echoes per write, because AX promises no number and a guard that only holds for exactly one
    /// is not a guard — with two, the echo suppression alone leaves the loop wide open.
    ///
    /// Delete that ledger check and this test does not fail politely: the fake's scheduler never
    /// settles, which is what its `drain` precondition exists to catch (I2).
    func testAnAppThatPutsTheWindowBackIsWrittenToABoundedNumberOfTimes() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.revertsFrameWrites = true
        fake.resizeEchoCount = 2

        let coordinator = started(fake)
        XCTAssertNotNil(coordinator.model.windows[100], "the argument with the app costs the window nothing (I1)")

        XCTAssertEqual(
            fake.frameWrites.count, 1,
            "once for the geometry we saw, then never again while the window sits at it"
        )
        XCTAssertEqual(fake.onScreen.first?.bounds.x, 0, "the app wins the argument and we stop having it")
    }

    /// An app that refuses the write outright is asked exactly once, so a window that can never be
    /// moved does not cost an AX round trip per pass for the rest of the session.
    func testAnAppThatRefusesTheMoveIsAskedOnceAndNotOnEveryPass() {
        let fake = FakeWindowSource()
        _ = zoomedWindowUnderTheBar(fake)
        fake.resizeFailure = .unknown

        let coordinator = started(fake)
        fake.send(.activeSpaceChanged)
        fake.drain()
        fake.send(.activeSpaceChanged)
        fake.drain()

        XCTAssertEqual(fake.onScreenReads, 3, "three passes ran")
        XCTAssertEqual(fake.frameWrites.count, 1, "and the refused window was asked on the first one only")
        XCTAssertNotNil(coordinator.model.windows[100], "a refused move costs the window nothing (I1)")
    }

    /// **The reported bug: "I have to restart the taskbar to get my window out from under the
    /// bar."** `ResizeAttempt`'s ledger is a fact about one *geometry*, and it was being read as a
    /// fact about the *window* — kept for the life of the process. That makes every rect macOS
    /// reproduces exactly a rect we write to once per launch and never again, and macOS reproduces
    /// two of them constantly: the zoom frame is deterministic, and reconnecting a display restores
    /// the frames windows had on it. So a monitor round trip — or, with no monitors involved at
    /// all, the un-zoom/re-zoom below — puts the window back under the bar for good, and relaunching
    /// is the only thing that clears the table. Hence the user's workaround.
    ///
    /// The middle step is the one that must be a *different* rect and must be checked: it is what
    /// distinguishes "the window has moved on" from the two shapes the ledger genuinely guards, both
    /// of which leave the window sitting at `observed` — the refusing app above, and the clamping
    /// app in the test before it. Neither loosens here; this test only asserts the third case.
    func testAWindowReturningToAGeometryWeAlreadyMovedIsMovedAgain() {
        let fake = FakeWindowSource()
        let element = zoomedWindowUnderTheBar(fake)

        let coordinator = started(fake)
        XCTAssertEqual(fake.frameWrites.count, 1, "zoomed, so it is moved once to begin with")
        XCTAssertEqual(fake.onScreen.first?.bounds.x, 240)

        // The user un-zooms: a rect that reaches nowhere near the bar.
        fake.onScreen = [
            ListedWindow(wid: 100, pid: 101, bounds: Rect(x: 200, y: 100, width: 800, height: 600))
        ]
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowResizedNotification, element))
        fake.drain()
        XCTAssertEqual(fake.frameWrites.count, 1, "a window nowhere near the bar is not touched")

        // And zooms again — the identical rect, which is the whole point.
        fake.onScreen = [
            ListedWindow(wid: 100, pid: 101, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080))
        ]
        XCTAssertTrue(fake.deliverFromWindow(kAXWindowResizedNotification, element))
        fake.drain()

        XCTAssertEqual(
            fake.frameWrites.count, 2,
            "the ledger entry expired when the window moved: the re-zoomed window is moved again"
        )
        XCTAssertEqual(fake.frameWrites.last?.x, 240, "to the bar's right edge, as before")
        XCTAssertEqual(fake.onScreen.first?.bounds.y, 0, "and its top is still untouched (I7)")
        XCTAssertNotNil(coordinator.model.windows[100])
    }

    /// **The other half of the monitor-swap report: the debounced pass reads geometry that is still
    /// in motion.** `didChangeScreenParameters` is posted when the display layout changes, and
    /// WindowServer then takes the better part of a second to relocate and rescale windows onto
    /// whatever displays remain — so the window that ends up under the bar arrives there after the
    /// 250 ms pass has already looked. finding 35's one-shot second pass, which `didWake` already
    /// uses for the same reason, is what catches it.
    ///
    /// The virtual clock is what makes this testable at all: the world changes at 0.5 s, between the
    /// debounced pass and the late one, and **no further event is sent** — which is the whole claim.
    /// Without the late pass this window waits for an app activation to be noticed, and that is the
    /// "restart the taskbar" symptom by a second route.
    func testAWindowWindowServerRelocatesLateAfterADisplayChangeIsStillMadeRoomFor() {
        let fake = FakeWindowSource()
        fake.barStrips = [1: BarStrip(left: 0, right: 240)]
        fake.addApp(101)
        fake.addWindow(pid: 101, wid: 100, title: "Doc")
        fake.onScreen = [
            ListedWindow(wid: 100, pid: 101, bounds: Rect(x: 200, y: 100, width: 800, height: 600))
        ]

        let coordinator = started(fake)
        XCTAssertTrue(fake.frameWrites.isEmpty, "nothing reaches the bar to begin with")

        fake.send(.screenParametersChanged)
        // WindowServer finishes moving windows half a second in: after the debounced pass, before
        // the late one. Scheduled on the same virtual clock the coordinator's own delays use.
        fake.after(0.5) {
            fake.onScreen = [
                ListedWindow(wid: 100, pid: 101, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080))
            ]
        }
        fake.drain()

        XCTAssertEqual(
            fake.frameWrites.count, 1,
            "the late pass finds the window WindowServer had not moved yet when the first pass ran"
        )
        XCTAssertEqual(fake.frameWrites.first?.x, 240, "moved to the bar's right edge")
        XCTAssertNotNil(coordinator.model.windows[100])
    }

    // MARK: - 13 / M4 §11b — a pinned app's slot survives everything I5 protects against
    //
    // These are the clause the whole feature exists for. §11b's amended I5 says an app the user has
    // positioned "must not move because its AX element was replaced, because it was spuriously
    // detached, or because a recovery pass re-enumerated in a different order" — and each of those
    // three is a finding that already shipped a bug (82, 89, 92). Every test below therefore does the
    // thing that **destroys the app's `seq`** and asserts the bar is unmoved anyway.
    //
    // Deliberately absent, so nobody adds it thinking it was forgotten: an element-swap (82) variant.
    // An app's `seq` is sticky across a window destroy and finding 96's ledger hands a window its own
    // sequence back, so a pinned app's slot is invariant there for reasons that predate this feature
    // — the test would pass with every line of §11b's code deleted.
    // `testACrossPassElementSwapRemovesNothingAndChangesNoSequence` already pins that path.

    /// Two bundled apps, Ada first-seen then Bea, both on the bar.
    private func twoBundledApps(_ fake: FakeWindowSource) {
        fake.addApp(101, name: "Ada", bundleID: "com.test.ada")
        fake.addWindow(pid: 101, wid: 1, title: "a1")
        fake.addApp(102, name: "Bea", bundleID: "com.test.bea")
        fake.addWindow(pid: 102, wid: 2, title: "b1")
        fake.markAllOnScreen()
    }

    /// §11b acceptance 4, and the strongest form of the clause: the app is *gone* — its group, its
    /// `seq` and finding 96's ledger all destroyed — and it comes back as a **different process**.
    /// Everything pid-keyed or sequence-keyed has been thrown away, and the slot survives because the
    /// rank is keyed by bundle identifier and by nothing else.
    ///
    /// Without the pinning, Ada re-enters the model with the highest sequence in it and the bar reads
    /// `Bea, Ada` — finding 82/89/92's shared symptom, reached the honest way.
    func testAPinnedAppKeepsItsSlotWhenItQuitsAndRelaunchesUnderANewPid() {
        let fake = FakeWindowSource()
        twoBundledApps(fake)
        let coordinator = started(fake)
        XCTAssertEqual(barApps(coordinator).map(\.name), ["Ada", "Bea"], "first-seen to begin with")
        XCTAssertEqual(
            coordinator.model.apps[101]?.bundleID, "com.test.ada",
            "the identifier reaches the model from the discovery pass, or nothing below is pinnable")

        coordinator.setAppOrder(["com.test.ada", "com.test.bea"])

        // Ada quits for real.
        fake.apps[101] = nil
        fake.send(.appTerminated(pid: 101))
        fake.drain()
        XCTAssertEqual(barApps(coordinator).map(\.name), ["Bea"])
        XCTAssertNil(coordinator.model.apps[101])

        // …and relaunches. New pid, new element, new sequence — the stored order names none of them.
        fake.addApp(201, name: "Ada", bundleID: "com.test.ada")
        fake.addWindow(pid: 201, wid: 3, title: "a2")
        fake.markAllOnScreen()
        fake.send(.appsChanged)
        fake.drain()

        XCTAssertEqual(
            barApps(coordinator).map(\.name), ["Ada", "Bea"],
            "a pinned app returns to its chosen slot, not to the end of the bar (§11b)")
    }

    /// finding 89's shape, and §11b's "must not move because it was spuriously detached". The guard
    /// added for 89 stops the *spurious* case; this drives the case where the detach is legitimate —
    /// both signals agree the app is gone — so the app group and its sequence really are destroyed,
    /// and then the same process turns out to be alive after all. Only the pinned rank puts it back.
    func testAPinnedAppKeepsItsSlotAcrossADetachAndReAdoption() {
        let fake = FakeWindowSource()
        twoBundledApps(fake)
        let coordinator = started(fake)
        coordinator.setAppOrder(["com.test.ada", "com.test.bea"])
        XCTAssertEqual(barApps(coordinator).map(\.name), ["Ada", "Bea"])

        // Corroborated `.gone`: `isRunning` agrees, so finding 89 lets the detach through.
        fake.apps[101]?.isRunning = false
        fake.apps[101]?.windowsFailure = .gone
        fake.send(.appActivated(pid: 101))
        fake.drain()
        XCTAssertNil(coordinator.model.apps[101], "the app group — and its sequence — is gone")

        fake.apps[101]?.isRunning = true
        fake.apps[101]?.windowsFailure = nil
        fake.send(.appActivated(pid: 101))
        fake.drain()

        XCTAssertEqual(coordinator.model.windows.count, 2, "nothing was lost (I1)")
        XCTAssertEqual(
            barApps(coordinator).map(\.name), ["Ada", "Bea"],
            "re-adoption draws a fresh sequence; the user's slot outranks it (§11b)")
    }

    /// finding 92 with a stored order on top of it. The locked cold start leaves every app tracked and
    /// empty, and whatever order the recovery pass attaches in **is** the order sequences are drawn
    /// in — that is the invariant 92 added to I5. Here the recovery runs Ada-first while the user's
    /// stored order says Bea-first, so the two disagree and only one can win.
    func testAPinnedAppKeepsItsSlotWhenTheRecoveryPassReEnumeratesInADifferentOrder() {
        let fake = FakeWindowSource()
        twoBundledApps(fake)
        for pid in [pid_t(101), pid_t(102)] { fake.apps[pid]?.windowsFailure = .unknown }

        let coordinator = started(fake)
        XCTAssertTrue(coordinator.model.windows.isEmpty, "AX was dark: tracked, and empty")
        // Loaded from `UserDefaults` at launch, exactly as `BarController.start()` loads it.
        coordinator.setAppOrder(["com.test.bea", "com.test.ada"])

        fake.runningAppOrder = [101, 102]
        for pid in [pid_t(101), pid_t(102)] { fake.apps[pid]?.windowsFailure = nil }
        fake.send(.axMayBeUsableAgain)
        fake.drain()

        XCTAssertEqual(coordinator.model.windows.count, 2, "finding 90's recovery still recovers")
        XCTAssertEqual(
            barApps(coordinator).map(\.name), ["Bea", "Ada"],
            "the recovery pass drew Ada's sequence first; the user's order still decides (§11b)")
    }

    /// The identifier is read once, on the `runningApp(pid:)` call `attach` already makes — and that
    /// read can answer nil. An app left permanently unidentified is permanently unpinnable, and worse,
    /// an app the user *had* pinned would silently sit at the end of the bar for the rest of the
    /// session. `attach` is re-entered by finding 90's recovery pass, which is where a late identifier
    /// lands.
    func testAnIdentifierThatDidNotResolveAtAttachIsPickedUpByALaterPass() {
        let fake = FakeWindowSource()
        fake.addApp(101, name: "Ada")
        fake.addWindow(pid: 101, wid: 1, title: "a1")
        fake.addApp(102, name: "Bea", bundleID: "com.test.bea")
        fake.addWindow(pid: 102, wid: 2, title: "b1")
        fake.markAllOnScreen()

        let coordinator = started(fake)
        coordinator.setAppOrder(["com.test.bea", "com.test.ada"])
        XCTAssertNil(coordinator.model.apps[101]?.bundleID)
        XCTAssertEqual(barApps(coordinator).map(\.name), ["Bea", "Ada"], "Ada is unpinned, so it is last")

        fake.apps[101]?.bundleID = "com.test.ada"
        fake.send(.axMayBeUsableAgain)
        fake.drain()

        XCTAssertEqual(coordinator.model.apps[101]?.bundleID, "com.test.ada")
        XCTAssertEqual(
            barApps(coordinator).map(\.name), ["Bea", "Ada"],
            "…and it is still Bea-first, now because the user said so rather than by accident")
        XCTAssertEqual(
            coordinator.model.appOrder(moving: 101, onto: 102, after: false, on: 1),
            ["com.test.ada", "com.test.bea"],
            "the app is pinnable once the identifier lands")
    }
}
