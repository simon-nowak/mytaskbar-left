import XCTest
@testable import MyTaskbar

// invariant I6: nothing below names an AX or CoreGraphics type, and neither framework is
// imported. Every input is plain data. A reducer that could read AX would need a handle
// these tests cannot even express.
final class WindowModelTests: XCTestCase {
    private func model(_ events: [WindowEvent]) -> WindowModel {
        var m = WindowModel()
        for event in events { m.apply(event) }
        return m
    }

    private func discovered(
        _ pid: pid_t, _ appName: String, _ wid: WindowNumber,
        title: String? = "w", minimized: Bool = false
    ) -> WindowEvent {
        .windowDiscovered(pid: pid, appName: appName, wid: wid, title: title, isMinimized: minimized)
    }

    private func titles(_ bars: [BarApp]) -> [String] {
        bars.flatMap { app in app.windows.map { "\(app.name)/\($0.title)" } }
    }

    // MARK: - I5: order is first-seen, never z-order

    func testOrderIsFirstSeenSequence() {
        let m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(2, "Xcode", 201, title: "B"),
            discovered(1, "Safari", 102, title: "C"),
            .onScreenSnapshot([tag(101, 1), tag(201, 1), tag(102, 1)]),
        ])
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []),
            ["Safari/A", "Safari/C", "Xcode/B"]
        )
    }

    func testClosingAnAppsFirstWindowDoesNotReorderTheBar() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(2, "Xcode", 201, title: "B"),
            .onScreenSnapshot([tag(101, 1), tag(201, 1)]),
        ])
        // Safari's first window closes and a new one opens: Safari's slot is sticky, and
        // the new window sorts after its surviving siblings.
        m.apply(.windowDestroyed(pid: 1, wid: 101))
        m.apply(discovered(1, "Safari", 103, title: "C"))
        m.apply(discovered(1, "Safari", 104, title: "D"))
        m.apply(.onScreenSnapshot([tag(201, 1), tag(103, 1), tag(104, 1)]))
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []),
            ["Safari/C", "Safari/D", "Xcode/B"]
        )
    }

    // MARK: - I1: the pipeline may never be the reason a window disappears

    func testOnScreenSnapshotNeverRemovesAWindow() {
        var m = model([
            discovered(1, "Safari", 101),
            .onScreenSnapshot([tag(101, 7)]),
        ])
        m.apply(.onScreenSnapshot([]))
        XCTAssertNotNil(m.windows[101], "an empty on-screen list is a tag, not a removal")
        XCTAssertEqual(m.windows[101]?.lastSeenDisplayID, 7, "the cached display survives")
        XCTAssertFalse(m.windows[101]?.isOnScreen ?? true)
    }

    func testDestroyAndTerminateAreTheOnlyRemovals() {
        var m = model([
            discovered(1, "Safari", 101),
            discovered(1, "Safari", 102),
            discovered(2, "Xcode", 201),
        ])
        m.apply(.windowDestroyed(pid: 1, wid: 101))
        XCTAssertNil(m.windows[101])
        XCTAssertNotNil(m.windows[102])

        m.apply(.appTerminated(pid: 1))
        XCTAssertNil(m.windows[102])
        XCTAssertNil(m.apps[1])
        XCTAssertNotNil(m.windows[201], "one app quitting must not touch another")
    }

    // MARK: - findings 27 + 52: minimized windows land on exactly one display

    func testMinimizedWindowSurvivesSpaceChangeAndKeepsOneDisplay() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(2, "Xcode", 201, title: "B"),
            .onScreenSnapshot([tag(101, 2), tag(201, 3)]),
        ])
        m.apply(.windowMinimized(wid: 101))
        // Space change: a minimized window has no bounds, so it is simply absent.
        m.apply(.onScreenSnapshot([tag(201, 3)]))
        // ...and back again, with the other display's window still listed.
        m.apply(.onScreenSnapshot([tag(201, 3)]))

        let bars = m.bars(mainDisplayID: 9)
        let carrying = bars.filter { $0.value.contains { app in app.windows.contains { $0.wid == 101 } } }
        XCTAssertEqual(carrying.count, 1, "exactly one display, never zero of three (finding 27)")
        XCTAssertEqual(carrying.keys.first, 2, "and it is the display it was last seen on")
        XCTAssertTrue(bars[2]?.first?.windows.first?.isMinimized ?? false)
    }

    func testWindowMinimizedBeforeLaunchBorrowsItsAppsDisplay() {
        // §3.1's documented cold-start default: no bounds, no lastSeenDisplayID.
        let m = model([
            discovered(1, "Safari", 101, title: "visible"),
            discovered(1, "Safari", 102, title: "was minimized", minimized: true),
            .onScreenSnapshot([tag(101, 3)]),
        ])
        let bars = m.bars(mainDisplayID: 9)
        XCTAssertEqual(bars.keys.sorted(), [3], "sibling's display, not the main display")
        XCTAssertEqual(titles(bars[3] ?? []), ["Safari/visible", "Safari/was minimized"])
    }

    /// finding 59, I1's seventh door. Shows the vanish state a dropped `kAXWindowMiniaturized`
    /// produces, and that the event `resyncExistingWindows` emits is what brings the window
    /// back — on its cached display, not the main one.
    func testResyncedMinimizeStateRecoversAWindowThatVanishedFromEveryBar() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            .onScreenSnapshot([tag(101, 2)]),
        ])
        XCTAssertEqual(titles(m.bars(mainDisplayID: 9)[2] ?? []), ["Safari/A"])

        // The window is minimized for real, so it leaves the on-screen list — but the
        // notification never arrived, so the model still believes isMinimized == false.
        m.apply(.onScreenSnapshot([]))
        XCTAssertTrue(
            m.bars(mainDisplayID: 9).isEmpty,
            "the bug: not on-screen, not minimized, app not hidden — on no bar at all"
        )
        XCTAssertNotNil(m.windows[101], "still tracked, which is what makes recovery possible")

        // What the re-read emits once it sees kAXMinimized disagree with the model.
        m.apply(.windowMinimized(wid: 101))
        let recovered = m.bars(mainDisplayID: 9)
        XCTAssertEqual(recovered.keys.sorted(), [2], "back, and on the display it was last seen on")
        XCTAssertEqual(titles(recovered[2] ?? []), ["Safari/A"])
        XCTAssertTrue(recovered[2]?.first?.windows.first?.isMinimized ?? false)
    }

    func testUnpluggingADisplayReroutesItsWindowsInsteadOfLosingThem() {
        // finding 27's other door: a minimized window can never be re-tagged, so a stale
        // display id would put it on a bar that no longer exists.
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(1, "Safari", 102, title: "B"),
            .onScreenSnapshot([tag(101, 1), tag(102, 2)]),
        ])
        m.apply(.windowMinimized(wid: 102))
        let afterUnplug = m.bars(mainDisplayID: 1, liveDisplays: [1])
        XCTAssertEqual(afterUnplug.keys.sorted(), [1])
        XCTAssertEqual(titles(afterUnplug[1] ?? []), ["Safari/A", "Safari/B"])

        // No live set means "caller does not know" — trust the cache, do not stampede.
        XCTAssertEqual(m.bars(mainDisplayID: 1).keys.sorted(), [1, 2])
    }

    func testMinimizedWindowWithNoSiblingFallsBackToMainDisplay() {
        let m = model([discovered(1, "Slack", 101, title: "x", minimized: true)])
        XCTAssertEqual(m.bars(mainDisplayID: 9).keys.sorted(), [9])
    }

    func testDeminiaturizeRetagsToTheDisplayItActuallyAppearsOn() {
        var m = model([discovered(1, "Safari", 101, title: "A", minimized: true)])
        XCTAssertEqual(m.bars(mainDisplayID: 9).keys.sorted(), [9])
        m.apply(.windowDeminiaturized(wid: 101))
        m.apply(.onScreenSnapshot([tag(101, 2)]))
        XCTAssertEqual(m.bars(mainDisplayID: 9).keys.sorted(), [2])
    }

    // MARK: - F2/15: Cmd-H

    func testHiddenAppKeepsItsWindowsOnTheBar() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            .onScreenSnapshot([tag(101, 2)]),
        ])
        m.apply(.appHidden(pid: 1))
        m.apply(.onScreenSnapshot([]))   // Cmd-H removes it from the on-screen list
        XCTAssertEqual(titles(m.bars(mainDisplayID: 9)[2] ?? []), ["Safari/A"])
        // ...and says so, so the bar can dim it. Staying on the bar at full brightness would
        // have the bar claim a window is visible when ⌘H made it not.
        XCTAssertEqual(m.bars(mainDisplayID: 9)[2]?.first?.isHidden, true)

        m.apply(.appUnhidden(pid: 1))
        m.apply(.onScreenSnapshot([tag(101, 2)]))
        XCTAssertEqual(titles(m.bars(mainDisplayID: 9)[2] ?? []), ["Safari/A"])
        XCTAssertEqual(m.bars(mainDisplayID: 9)[2]?.first?.isHidden, false)
    }

    func testWindowOnAnotherSpaceIsOffTheBarButStaysInTheModel() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            .onScreenSnapshot([tag(101, 2)]),
        ])
        m.apply(.onScreenSnapshot([]))   // not minimized, not hidden ⇒ another Space
        XCTAssertTrue(m.bars(mainDisplayID: 9).isEmpty)
        XCTAssertNotNil(m.windows[101], "still tracked, so it comes back on the way back")
    }

    // MARK: - findings 30 + 38: titles

    func testUntitledWindowRendersTheAppName() {
        let m = model([
            discovered(1, "Slack", 101, title: nil),
            .onScreenSnapshot([tag(101, 1)]),
        ])
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Slack/Slack"])
    }

    func testEmptyTitleCountsAsNoTitle() {
        let m = model([
            discovered(1, "Slack", 101, title: ""),
            .onScreenSnapshot([tag(101, 1)]),
        ])
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Slack/Slack"])
    }

    func testTitleRetryIsBoundedThenGivesUp() {
        var m = model([discovered(1, "Slack", 101, title: nil)])
        for attempt in 1...WindowModel.maxTitleAttempts {
            XCTAssertEqual(m.windowsNeedingTitle().map(\.wid), [101], "attempt \(attempt)")
            m.apply(.titleChanged(wid: 101, title: nil))
        }
        XCTAssertTrue(m.windowsNeedingTitle().isEmpty, "bounded to \(WindowModel.maxTitleAttempts)")
    }

    func testTitleChangedReplacesTheTitleAndResetsTheRetryBudget() {
        var m = model([
            discovered(1, "Safari", 101, title: nil),
            .titleChanged(wid: 101, title: nil),
            .titleChanged(wid: 101, title: "Real Title"),
            .onScreenSnapshot([tag(101, 1)]),
        ])
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/Real Title"])
        XCTAssertTrue(m.windowsNeedingTitle().isEmpty)

        m.apply(.titleChanged(wid: 101, title: ""))
        XCTAssertEqual(m.windowsNeedingTitle().map(\.wid), [101])
    }

    /// finding 96, and it **inverts what this test asserted before the ledger existed.** It used to
    /// pin finding 82's price: destroy-then-rediscover of the same wid drew a fresh `seq` and moved
    /// the window to the end of its app's group, so an element swap the reaper reported as
    /// destroy-then-discover silently reordered the bar (I5). That is now impossible by
    /// construction — `windowSeqs` hands the sequence back — which is the whole claim of the
    /// ledger, and this is the assertion that proves it rather than a comment claiming it.
    ///
    /// The coordinator's two-strike reaper is **not** made redundant: what a destroy still costs is
    /// a broadcast with the button gone and another with it back, which is I1-shaped flicker rather
    /// than an ordering loss. That half is pinned in `WindowCoordinatorTests`.
    func testDestroyThenRediscoverKeepsTheSequenceAndTheAppsOrder() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(1, "Safari", 102, title: "B"),
            .onScreenSnapshot([tag(101, 1), tag(102, 1)]),
        ])
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/A", "Safari/B"])
        let seq = m.windows[101]?.seq

        // A re-discovery alone is order-preserving — the guard in `windowDiscovered`.
        m.apply(discovered(1, "Safari", 101, title: "A"))
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/A", "Safari/B"])

        // And with a destroy in front of it — the case the guard cannot see — the ledger is what
        // holds the position.
        m.apply(.windowDestroyed(pid: 1, wid: 101))
        XCTAssertNil(m.windows[101], "the destroy still removes it; only the position is remembered")
        m.apply(discovered(1, "Safari", 101, title: "A"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(102, 1)]))
        XCTAssertEqual(m.windows[101]?.seq, seq, "re-adoption must look the sequence up, not mint one")
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/A", "Safari/B"],
            "so the window comes back in its own slot, not at the end of its app's group (I5)"
        )

        // The ledger may not outlive the app: pids are recycled, so a relaunch under the same pid
        // must draw a fresh sequence rather than inherit the dead app's layout.
        m.apply(.appTerminated(pid: 1))
        m.apply(discovered(1, "Safari", 102, title: "B"))
        m.apply(discovered(1, "Safari", 101, title: "A"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(102, 1)]))
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/B", "Safari/A"],
            "`.appTerminated` is the ledger's only clear — a relaunched app inherits nothing"
        )
    }

    /// finding 89, stated at the reducer where the damage actually lands. `.appTerminated` is
    /// not a small event: it drops the app **and every window carrying its pid**, and a
    /// re-attachment afterwards draws a fresh app `seq`, so the app comes back at the *end* of
    /// the bar. That pair — I1 then I5 — is the whole price of one spurious `invalidUIElement`
    /// from a live app, and it is why `WindowCoordinator` corroborates a `.gone` **before**
    /// `detach` rather than inside `quarantine`, which runs one line too late.
    ///
    /// The reducer cannot express the fix (it lives behind AX). This exists so the cost is
    /// visible in one assertion to anyone tempted to move the guard back.
    func testAppTerminatedDropsEveryWindowAndReattachMovesTheAppLast() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(1, "Safari", 102, title: "B"),
            discovered(2, "Xcode", 201, title: "C"),
            .onScreenSnapshot([tag(101, 1), tag(102, 1), tag(201, 1)]),
        ])
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/A", "Safari/B", "Xcode/C"])

        m.apply(.appTerminated(pid: 1))
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Xcode/C"],
            "one `.gone` costs *every* window of that app, not the one that failed — I1"
        )

        m.apply(discovered(1, "Safari", 101, title: "A"))
        m.apply(discovered(1, "Safari", 102, title: "B"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(102, 1), tag(201, 1)]))
        XCTAssertEqual(
            titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Xcode/C", "Safari/A", "Safari/B"],
            "and re-attachment moves the app to the end of the bar — I5"
        )
    }

    func testRediscoveryDoesNotReassignTheSequence() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(2, "Xcode", 201, title: "B"),
        ])
        let seq = m.windows[101]?.seq
        m.apply(discovered(1, "Safari", 101, title: "A"))
        XCTAssertEqual(m.windows[101]?.seq, seq)

        // finding 62: the re-discovery must not leave its sequence number unconsumed for the
        // next window to collide with. Gaps are fine; a shared number is not, because Swift's
        // sort is unstable and I5 would stop holding.
        m.apply(discovered(2, "Xcode", 202, title: "C"))
        XCTAssertEqual(Set(m.windows.values.map(\.seq)).count, m.windows.count, "seq collision")
        XCTAssertEqual(Set(m.apps.values.map(\.seq)).count, m.apps.count, "app seq collision")
        m.apply(.onScreenSnapshot([tag(101, 1), tag(201, 1)]))
        XCTAssertEqual(titles(m.bars(mainDisplayID: 1)[1] ?? []), ["Safari/A", "Xcode/B"])
    }

    // MARK: - M3 / §11a: exactly one item on the whole bar is focused

    /// All the focused items on every display, as "app/title".
    private func focused(_ bars: [DisplayNumber: [BarApp]]) -> [String] {
        bars.sorted { $0.key < $1.key }.flatMap { _, apps in
            apps.flatMap { app in app.windows.filter(\.isFocused).map { "\(app.name)/\($0.title)" } }
        }
    }

    /// The invariant, across three displays and two apps: **one**, not one per app and not one
    /// per display. It holds structurally — the model stores a single optional wid — so this is
    /// the assertion that the structure is actually the one being drawn from.
    func testExactlyOneItemIsFocusedAcrossEveryDisplay() {
        var m = model([
            discovered(1, "Safari", 101, title: "A"),
            discovered(1, "Safari", 102, title: "B"),
            discovered(2, "Xcode", 201, title: "C"),
            .onScreenSnapshot([tag(101, 1), tag(102, 2), tag(201, 3)]),
        ])
        XCTAssertEqual(focused(m.bars(mainDisplayID: 1, liveDisplays: [1, 2, 3])), [])

        m.apply(.focusChanged(wid: 102))
        XCTAssertEqual(focused(m.bars(mainDisplayID: 1, liveDisplays: [1, 2, 3])), ["Safari/B"])

        // Focus moves to another app on another display: the previous holder must go dark with
        // no event of its own, which is what one shared optional buys over a flag per window.
        m.apply(.focusChanged(wid: 201))
        XCTAssertEqual(focused(m.bars(mainDisplayID: 1, liveDisplays: [1, 2, 3])), ["Xcode/C"])

        m.apply(.focusChanged(wid: nil))
        XCTAssertEqual(focused(m.bars(mainDisplayID: 1, liveDisplays: [1, 2, 3])), [])
    }

    /// Minimize and Cmd-H both mean "this is not the frontmost app's focused window any more",
    /// and both arrive **before** the app re-reports its focus. Without these two lines the
    /// highlight sits on a minimized or hidden item in between — visible, and wrong.
    func testMinimizeAndHideClearTheFocusTheyInvalidate() {
        var m = model([discovered(1, "Safari", 101, title: "A"), .focusChanged(wid: 101)])
        m.apply(.windowMinimized(wid: 101))
        XCTAssertNil(m.focusedWid, "a minimized window is never the focused window")

        m.apply(.windowDeminiaturized(wid: 101))
        XCTAssertNil(m.focusedWid, "and restoring it does not silently re-focus it either")

        m.apply(.focusChanged(wid: 101))
        m.apply(.appHidden(pid: 1))
        XCTAssertNil(m.focusedWid, "a hidden app is not frontmost")

        // A *different* app's minimize must not steal the highlight.
        m.apply(.appUnhidden(pid: 1))
        m.apply(discovered(2, "Xcode", 201, title: "C"))
        m.apply(.focusChanged(wid: 101))
        m.apply(.windowMinimized(wid: 201))
        m.apply(.appHidden(pid: 2))
        XCTAssertEqual(m.focusedWid, 101)
    }

    /// A focused window that goes away must not leave the wid behind: `CGWindowID`s are reused,
    /// and a resurrected one would light an unrelated window.
    func testCloseAndQuitClearTheFocusedWid() {
        var m = model([discovered(1, "Safari", 101, title: "A"), .focusChanged(wid: 101)])
        m.apply(.windowDestroyed(pid: 1, wid: 101))
        XCTAssertNil(m.focusedWid)

        m.apply(discovered(2, "Xcode", 201, title: "C"))
        m.apply(.focusChanged(wid: 201))
        m.apply(.appTerminated(pid: 2))
        XCTAssertNil(m.focusedWid, "cleared before the pid stops being knowable")
    }

    private func tag(_ wid: WindowNumber, _ display: DisplayNumber) -> OnScreenTag {
        OnScreenTag(wid: wid, displayID: display)
    }

    // MARK: - M4 / §11b: the user's order, keyed by bundle identifier

    private static let ada = "com.test.ada"
    private static let bea = "com.test.bea"
    private static let cyd = "com.test.cyd"

    private func identified(_ pid: pid_t, _ bundleID: String) -> WindowEvent {
        .appBundleIdentified(pid: pid, bundleID: bundleID)
    }

    /// Just the app names, in bar order — which is the one thing every assertion below is about.
    private func appNames(_ m: WindowModel) -> [String] {
        (m.bars(mainDisplayID: 1)[1] ?? []).map(\.name)
    }

    /// Three bundled apps, discovered — and therefore first-seen ordered — Ada, Bea, Cyd.
    private func threeBundledApps() -> WindowModel {
        model([
            discovered(1, "Ada", 101), identified(1, Self.ada),
            discovered(2, "Bea", 201), identified(2, Self.bea),
            discovered(3, "Cyd", 301), identified(3, Self.cyd),
            .onScreenSnapshot([tag(101, 1), tag(201, 1), tag(301, 1)]),
        ])
    }

    /// invariant I5 as §11b amends it: **the user's order where one exists, first-seen otherwise.**
    /// The first assertion is the "otherwise" half, so the second cannot pass on an empty fixture.
    func testUserOrderOverridesFirstSeenOrder() {
        var m = threeBundledApps()
        XCTAssertEqual(appNames(m), ["Ada", "Bea", "Cyd"], "no stored order ⇒ first-seen")
        m.apply(.appOrderChanged([Self.cyd, Self.ada, Self.bea]))
        XCTAssertEqual(appNames(m), ["Cyd", "Ada", "Bea"])
    }

    /// §11b: "an app not in the list sorts **after** those that are, by first-seen". Bea is pinned
    /// although it was seen second, so the two unpinned apps must fall in behind it while keeping
    /// their own first-seen order relative to each other.
    func testAnAppWithNoStoredOrderSortsAfterEveryAppThatHasOne() {
        var m = threeBundledApps()
        m.apply(.appOrderChanged([Self.bea]))
        XCTAssertEqual(appNames(m), ["Bea", "Ada", "Cyd"])
    }

    /// **A nil from the world is never guessed at, applied to ordering.** Rue has no bundle
    /// identifier — a real state for an unbundled process — and it was seen *first*, so anything that
    /// gave an unidentifiable app a low rank would put it in front of the app the user pinned.
    ///
    /// The second half pins the ingest sanitiser: this list arrives from `UserDefaults`, which the
    /// user can edit, and a duplicate would hand two apps the same rank — a non-deterministic sort
    /// between them, which is the exact reshuffle I5 forbids, arriving through a data file.
    func testAnAppWithNoBundleIdentifierNeverSortsFirst() {
        var m = model([
            discovered(9, "Rue", 901),
            discovered(1, "Ada", 101), identified(1, Self.ada),
            .onScreenSnapshot([tag(901, 1), tag(101, 1)]),
        ])
        XCTAssertEqual(appNames(m), ["Rue", "Ada"], "first-seen, before any order is stored")
        m.apply(.appOrderChanged([Self.ada]))
        XCTAssertEqual(appNames(m), ["Ada", "Rue"], "no identifier ⇒ unpinned, never first")

        m.apply(.appOrderChanged(["", Self.ada, Self.ada, Self.bea, ""]))
        XCTAssertEqual(m.appOrder, [Self.ada, Self.bea], "empties and duplicates never reach a rank")
    }

    /// §11b's live-model rule. The drop is computed from **two app identities**, so a window — or a
    /// whole app — arriving while the user's finger is down cannot move where the drop lands. The
    /// assertion is that the same press produces the same relative placement before and after an
    /// insert that shifts every index on the bar.
    func testAMidDragInsertDoesNotChangeTheDropTarget() {
        var m = threeBundledApps()
        // The user presses Cyd and drags it onto Ada's left half.
        let before = m.appOrder(moving: 3, onto: 1, after: false)
        XCTAssertEqual(before, [Self.cyd, Self.ada, Self.bea])

        // Mid-drag: a fourth app launches and opens a window.
        m.apply(discovered(4, "Dot", 401))
        m.apply(identified(4, "com.test.dot"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(201, 1), tag(301, 1), tag(401, 1)]))

        let after = m.appOrder(moving: 3, onto: 1, after: false)
        XCTAssertEqual(after, [Self.cyd, Self.ada, Self.bea, "com.test.dot"])
        XCTAssertEqual(
            after?.prefix(3).map { $0 }, before,
            "the insert appends; it must not reorder the three apps the drag is about")

        m.apply(.appOrderChanged(after ?? []))
        XCTAssertEqual(appNames(m), ["Cyd", "Ada", "Bea", "Dot"])
    }

    /// `after` decides the side, and applying the same drop twice must be a **no-op**. This is the
    /// property that stops a live-preview drag oscillating: with the side derived from the current
    /// order instead, every landed step flips the answer and a stationary hand flickers the bar
    /// between two orders. Asserted as idempotence, because that is what the drag actually relies on.
    func testTheDropSideComesFromTheCallerAndApplyingItTwiceIsANoOp() {
        var m = threeBundledApps()
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: true), [Self.bea, Self.cyd, Self.ada],
                       "Ada dropped on Cyd's right half lands after it")
        m.apply(.appOrderChanged([Self.bea, Self.cyd, Self.ada]))
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: true), [Self.bea, Self.cyd, Self.ada],
                       "and the same drop again changes nothing")
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: false), [Self.bea, Self.ada, Self.cyd],
                       "the left half puts it before")
    }

    /// A drop with nothing to persist is refused outright rather than applied to the bar and lost on
    /// the next launch: an app with no bundle identifier cannot be named in a stored list.
    func testADropThatCouldNotBePersistedIsRefused() {
        let m = model([
            discovered(9, "Rue", 901),
            discovered(1, "Ada", 101), identified(1, Self.ada),
            .onScreenSnapshot([tag(901, 1), tag(101, 1)]),
        ])
        XCTAssertNil(m.appOrder(moving: 1, onto: 1, after: true), "an app dropped on itself")
        XCTAssertNil(m.appOrder(moving: 9, onto: 1, after: true), "the dragged app has no identifier")
        XCTAssertNil(m.appOrder(moving: 1, onto: 9, after: true), "the target app has no identifier")
        XCTAssertNil(m.appOrder(moving: 1, onto: 77, after: true), "the target is not in the model")
    }

    /// §11b acceptance 1 and 4, without a relaunch: the stored list holds no pid, so feeding it back
    /// into a **fresh model with different pids, discovered in a different order** has to reproduce
    /// the same bar. This is also the whole reason the order is keyed by bundle identifier.
    func testTheStoredOrderSurvivesASimulatedRelaunchWithNewPids() {
        var first = threeBundledApps()
        let stored = first.appOrder(moving: 3, onto: 1, after: false)
        first.apply(.appOrderChanged(stored ?? []))
        XCTAssertEqual(appNames(first), ["Cyd", "Ada", "Bea"])

        var second = WindowModel()
        second.apply(.appOrderChanged(stored ?? []))
        for event in [
            discovered(77, "Bea", 771), identified(77, Self.bea),
            discovered(88, "Cyd", 881), identified(88, Self.cyd),
            discovered(99, "Ada", 991), identified(99, Self.ada),
            .onScreenSnapshot([tag(771, 1), tag(881, 1), tag(991, 1)]),
        ] { second.apply(event) }
        XCTAssertEqual(appNames(second), ["Cyd", "Ada", "Bea"])
    }

    /// The half of acceptance 4 that only shows up on the *second* drag: a stored id whose app is not
    /// running is carried through at its stored position. Drop it and the app loses its slot the
    /// moment anything else on the bar is moved — silently, and only for a user who had quit it.
    func testAnOrderEntryForAnAppThatIsNotRunningKeepsItsSlot() {
        var m = WindowModel()
        m.apply(.appOrderChanged([Self.ada, Self.bea, Self.cyd]))
        for event in [
            discovered(2, "Bea", 201), identified(2, Self.bea),
            discovered(3, "Cyd", 301), identified(3, Self.cyd),
            .onScreenSnapshot([tag(201, 1), tag(301, 1)]),
        ] { m.apply(event) }
        XCTAssertEqual(appNames(m), ["Bea", "Cyd"], "Ada is pinned but not running")
        XCTAssertEqual(
            m.appOrder(moving: 3, onto: 2, after: false), [Self.ada, Self.cyd, Self.bea],
            "Ada keeps its slot although it owns nothing on the bar")
    }

    /// §11b acceptance 5's live half: an app that launches after a reorder is unpinned, so it goes to
    /// the end of the bar exactly as first-seen order would put it.
    func testAnAppLaunchedAfterAReorderStillGoesToTheEndOfTheBar() {
        var m = threeBundledApps()
        m.apply(.appOrderChanged([Self.cyd, Self.ada, Self.bea]))
        m.apply(discovered(4, "Dot", 401))
        m.apply(identified(4, "com.test.dot"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(201, 1), tag(301, 1), tag(401, 1)]))
        XCTAssertEqual(appNames(m), ["Cyd", "Ada", "Bea", "Dot"])
    }

    /// **The accepted cost of keying by bundle identifier, written down as an assertion rather than
    /// left to be found.** A reorder expresses the whole bar's order as identifiers, and an app that
    /// has none cannot appear in it — so the first drag anywhere on the bar moves such an app behind
    /// every app that does have one. It is a position, never a disappearance. If this ever matters,
    /// the fix is a second rank source, not a guessed identifier.
    func testAReorderCannotPinAnAppWithNoIdentifierAndMovesItAfterThePinnedOnes() {
        var m = model([
            discovered(1, "Ada", 101), identified(1, Self.ada),
            discovered(9, "Rue", 901),
            discovered(2, "Bea", 201), identified(2, Self.bea),
            .onScreenSnapshot([tag(101, 1), tag(901, 1), tag(201, 1)]),
        ])
        XCTAssertEqual(appNames(m), ["Ada", "Rue", "Bea"])
        m.apply(.appOrderChanged(m.appOrder(moving: 2, onto: 1, after: false) ?? []))
        XCTAssertEqual(appNames(m), ["Bea", "Ada", "Rue"])
    }
}
