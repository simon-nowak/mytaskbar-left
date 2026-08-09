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
    private static let dot = "com.test.dot"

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
        let before = m.appOrder(moving: 3, onto: 1, after: false, on: 1)
        XCTAssertEqual(before, [Self.cyd, Self.ada, Self.bea])

        // Mid-drag: a fourth app launches and opens a window.
        m.apply(discovered(4, "Dot", 401))
        m.apply(identified(4, "com.test.dot"))
        m.apply(.onScreenSnapshot([tag(101, 1), tag(201, 1), tag(301, 1), tag(401, 1)]))

        let after = m.appOrder(moving: 3, onto: 1, after: false, on: 1)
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
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: true, on: 1), [Self.bea, Self.cyd, Self.ada],
                       "Ada dropped on Cyd's right half lands after it")
        m.apply(.appOrderChanged([Self.bea, Self.cyd, Self.ada]))
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: true, on: 1), [Self.bea, Self.cyd, Self.ada],
                       "and the same drop again changes nothing")
        XCTAssertEqual(m.appOrder(moving: 1, onto: 3, after: false, on: 1), [Self.bea, Self.ada, Self.cyd],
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
        XCTAssertNil(m.appOrder(moving: 1, onto: 1, after: true, on: 1), "an app dropped on itself")
        XCTAssertNil(m.appOrder(moving: 9, onto: 1, after: true, on: 1), "the dragged app has no identifier")
        XCTAssertNil(m.appOrder(moving: 1, onto: 9, after: true, on: 1), "the target app has no identifier")
        XCTAssertNil(m.appOrder(moving: 1, onto: 77, after: true, on: 1), "the target is not in the model")
    }

    /// §11b acceptance 1 and 4, without a relaunch: the stored list holds no pid, so feeding it back
    /// into a **fresh model with different pids, discovered in a different order** has to reproduce
    /// the same bar. This is also the whole reason the order is keyed by bundle identifier.
    func testTheStoredOrderSurvivesASimulatedRelaunchWithNewPids() {
        var first = threeBundledApps()
        let stored = first.appOrder(moving: 3, onto: 1, after: false, on: 1)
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
            m.appOrder(moving: 3, onto: 2, after: false, on: 1), [Self.ada, Self.cyd, Self.bea],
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
        m.apply(.appOrderChanged(m.appOrder(moving: 2, onto: 1, after: false, on: 1) ?? []))
        XCTAssertEqual(appNames(m), ["Bea", "Ada", "Rue"])
    }

    // MARK: - §11g / finding 103: bar order is per-display arrival, not global first-seen

    /// App names in bar order on one display. `mainDisplayID: 9` is never one of the displays these
    /// tests tag, so a window that fell through to the main-display default would show up as a
    /// separate bar rather than quietly joining the one under assertion.
    private func appNames(
        _ m: WindowModel, on display: DisplayNumber, main: DisplayNumber = 9
    ) -> [String] {
        (m.bars(mainDisplayID: main)[display] ?? []).map(\.name)
    }

    /// **I5's own forbidden symptom, reached through the ledger §11g adds — and §11g does not mention
    /// it.** A window minimized since before launch has no bounds, so no snapshot ever names its
    /// display (§3.1) and `displayID(for:)` places it on the main display by fallback: the app is on
    /// that bar, at its first-seen position, before any arrival is recorded. Treating the tag it
    /// finally gets when the user restores it as an *arrival* draws a fresh, high number and sends the
    /// app to the end of the bar it was already sitting on — I5's "closing the first window must not
    /// make the app jump" in a new door. So an app's **first** placement keeps its discovery number,
    /// and only reaching a *further* display is an arrival.
    func testRestoringAWindowMinimizedSinceBeforeLaunchDoesNotMoveItsApp() {
        var m = model([
            discovered(1, "Ada", 101, minimized: true),
            discovered(2, "Bea", 201),
            .onScreenSnapshot([tag(201, 5)]),
        ])
        XCTAssertEqual(
            appNames(m, on: 5, main: 5), ["Ada", "Bea"],
            "Ada is on the bar by fallback, at its first-seen position")

        m.apply(.windowDeminiaturized(wid: 101))
        m.apply(.onScreenSnapshot([tag(101, 5), tag(201, 5)]))
        XCTAssertEqual(
            appNames(m, on: 5, main: 5), ["Ada", "Bea"],
            "restored on the bar it was already on: it must not move")
    }

    /// The user's report, and my own captured `[30: Finder×1 ChatGPT×1 DataGrip×1 TextEdit×1]`.
    /// Finder is the **oldest** app on the machine and the **newest** arrival on display 30, and one
    /// global first-seen number can only express the first of those.
    func testAnAppArrivingOnANewDisplayLandsLastOnThatBar() {
        var m = model([
            discovered(1, "Finder", 101),        // seq 0 — the front of every bar, before §11g
            discovered(2, "ChatGPT", 201),
            discovered(3, "DataGrip", 301),
            .onScreenSnapshot([tag(101, 1), tag(201, 30), tag(301, 30)]),
        ])
        XCTAssertEqual(appNames(m, on: 30), ["ChatGPT", "DataGrip"])
        // The drag itself: a re-attribution and nothing else, which is all `kAXWindowMoved`
        // produces (finding 93).
        m.apply(.onScreenSnapshot([tag(101, 30), tag(201, 30), tag(301, 30)]))
        XCTAssertEqual(
            appNames(m, on: 30), ["ChatGPT", "DataGrip", "Finder"],
            "last, not first: the two windows already there do not move")
    }

    /// The half of the report that already worked and must keep working. The per-display entry is
    /// **retained** when the app leaves, so coming back is not a fresh arrival.
    ///
    /// **The fixture is the probe here, and the obvious one is worthless** — it was written first and
    /// a re-mint-every-pass mutant passed it. ChatGPT is discovered *first*, so its window carries the
    /// older `seq`, but it starts on display 30; Finder, seen second, is therefore display 1's
    /// earlier arrival and sits ahead of it there. Re-minting instead of retaining then mints in
    /// window-`seq` order and lets ChatGPT overtake Finder the moment Finder comes home. With both
    /// apps' windows discovered in the same order they reach display 1, re-minting reproduces the
    /// correct answer by accident and the test proves nothing.
    func testReturningToItsOriginalDisplayRestoresThePreviousSlot() {
        var m = model([
            discovered(2, "ChatGPT", 201),
            discovered(1, "Finder", 101),
            .onScreenSnapshot([tag(201, 30), tag(101, 1)]),
        ])
        m.apply(.onScreenSnapshot([tag(201, 1), tag(101, 1)]))
        XCTAssertEqual(
            appNames(m, on: 1), ["Finder", "ChatGPT"],
            "ChatGPT arrived on display 1 second, so it is second — §11g's other half")

        m.apply(.onScreenSnapshot([tag(201, 1), tag(101, 30)]))
        XCTAssertEqual(appNames(m, on: 1), ["ChatGPT"], "Finder is on display 30 now")
        XCTAssertEqual(appNames(m, on: 30), ["Finder"])

        m.apply(.onScreenSnapshot([tag(201, 1), tag(101, 1)]))
        XCTAssertEqual(
            appNames(m, on: 1), ["Finder", "ChatGPT"],
            "its previous slot — ahead of an app whose window is older than its own")
    }

    /// **Finding 92's shape, on §11g's code — and the reason it takes eight apps rather than two.**
    /// The mint loop runs while iterating windows, so *it* defines bar order (I5): `windows.keys` is
    /// hash order seeded per process, and the `tags` array is `CGWindowList`'s z-order, which I5
    /// forbids deciding anything. Eight apps arrive on display 30 in one snapshot and this asserts a
    /// **specific** order, not merely a repeatable one — hash order coincides with it once in 8!
    /// runs, the tags are handed over in the exact opposite order, and neither ascending pid nor
    /// ascending wid can produce it either. A two-app probe, or one that only re-ran and compared,
    /// would pass every naive `.sorted()`.
    func testAppsArrivingInOneSnapshotAreOrderedByDiscoveryNotByHashOrder() {
        // Discovery order, and pids *descend* as it ascends.
        let names = ["Hugo", "Ada", "Fay", "Cleo", "Gus", "Bea", "Eve", "Dax"]
        var m = WindowModel()
        for (i, name) in names.enumerated() {
            m.apply(discovered(pid_t(108 - i), name, WindowNumber(200 + i)))
        }
        m.apply(.onScreenSnapshot((0..<8).map { tag(WindowNumber(200 + $0), 1) }))
        XCTAssertEqual(appNames(m, on: 1), names, "display 1 is first-seen ordered, as ever")

        // Every app then opens a second window on display 30, discovered in a *different* order —
        // so the order they arrive there is not their global first-seen order, and is not derivable
        // from pid or from wid either.
        let arriving = [3, 6, 0, 5, 2, 7, 1, 4]
        for i in arriving { m.apply(discovered(pid_t(108 - i), names[i], WindowNumber(300 + i))) }
        m.apply(.onScreenSnapshot(
            (0..<8).map { tag(WindowNumber(200 + $0), 1) }
                + arriving.reversed().map { tag(WindowNumber(300 + $0), 30) }))

        XCTAssertEqual(
            appNames(m, on: 30), arriving.map { names[$0] },
            "arrival order on display 30, from window seq — not hash, z-, pid or wid order")
        XCTAssertEqual(appNames(m, on: 1), names, "and display 1 did not reshuffle")
    }

    /// §11g's first boundary: **pins stay global.** Bea is pinned ahead of Ada and reaches display 30
    /// *after* it, so per-display arrival on its own would put Bea second there. The rank dominates
    /// the key, so it does not — "make ordering per-display" must never reach the pin.
    func testAPinnedAppKeepsItsPinnedPositionOnEveryDisplay() {
        var m = model([
            discovered(1, "Ada", 101), identified(1, Self.ada),
            discovered(2, "Bea", 201), identified(2, Self.bea),
            .appOrderChanged([Self.bea, Self.ada]),
            .onScreenSnapshot([tag(101, 1), tag(201, 1)]),
        ])
        XCTAssertEqual(appNames(m, on: 1), ["Bea", "Ada"], "the user put Bea first")

        m.apply(discovered(1, "Ada", 102))          // Ada reaches display 30 first...
        m.apply(.onScreenSnapshot([tag(101, 1), tag(102, 30), tag(201, 1)]))
        m.apply(discovered(2, "Bea", 202))          // ...and Bea only afterwards
        m.apply(.onScreenSnapshot([tag(101, 1), tag(102, 30), tag(201, 1), tag(202, 30)]))

        XCTAssertEqual(appNames(m, on: 30), ["Bea", "Ada"], "pinned everywhere, arrival or not")
        XCTAssertEqual(appNames(m, on: 1), ["Bea", "Ada"])
    }

    /// §11g's claim that cold start is unaffected, asserted rather than assumed — **and it is only
    /// true of an app whose windows are all on one display, which §11g does not say.** Every app's
    /// first placement keeps its discovery number, so each bar below is ordered exactly as the global
    /// sequence ordered it before this change. The tags are scrambled on purpose: that is z-order, and
    /// I5 forbids it deciding anything.
    func testColdStartLeavesEveryBarInFirstSeenOrder() {
        let m = model([
            discovered(1, "Ada", 101), discovered(2, "Bea", 201),
            discovered(3, "Cyd", 301), discovered(4, "Dot", 401),
            .onScreenSnapshot([tag(401, 2), tag(201, 2), tag(301, 1), tag(101, 1)]),
        ])
        XCTAssertEqual(appNames(m, on: 1), ["Ada", "Cyd"])
        XCTAssertEqual(appNames(m, on: 2), ["Bea", "Dot"])
    }

    /// **The one case where cold start does differ from before §11g, pinned rather than left to be
    /// found.** Ada spans two displays: it is the oldest app, but it reaches display 2 *last* in the
    /// very pass that discovers everything, so on that bar it is last. The global sequence used to put
    /// it first there — the same "oldest app jumps to the front of a bar it just reached" the user
    /// reported, in the one shape that survives inside a single pass. Ada's own bar, display 1, is
    /// unchanged. Deliberate: a bar orders by arrival *on that bar*, and there is no privileged
    /// "first pass" that could make both answers true at once.
    func testAnAppSpanningTwoDisplaysAtColdStartIsOrderedByArrivalOnEachBar() {
        let m = model([
            discovered(1, "Ada", 101),          // display 1
            discovered(2, "Bea", 201),          // display 2
            discovered(1, "Ada", 102),          // ...and Ada reaches display 2, after Bea
            discovered(3, "Cyd", 301),          // display 2
            .onScreenSnapshot([tag(101, 1), tag(201, 2), tag(102, 2), tag(301, 2)]),
        ])
        XCTAssertEqual(appNames(m, on: 1), ["Ada"])
        XCTAssertEqual(
            appNames(m, on: 2), ["Bea", "Cyd", "Ada"],
            "arrival on display 2, not global first-seen — which would have read Ada, Bea, Cyd")
    }

    /// `orderKey`'s fallback must be the app's own global `seq` and **never a shared constant.**
    /// Eight apps minimized since before launch (§3.1's cold-start default) are never tagged, so no
    /// display holds an arrival number for any of them — a constant would give all eight the *same*
    /// key, and Swift's sort is not stable: finding 62's reshuffle, reached through the one branch
    /// with no arrival to sort by. Eight again, so a tie cannot pass by luck.
    func testAppsWithNoArrivalOnTheirBarKeepFirstSeenOrder() {
        let names = ["Hugo", "Ada", "Fay", "Cleo", "Gus", "Bea", "Eve", "Dax"]
        var m = WindowModel()
        for (i, name) in names.enumerated() {
            m.apply(discovered(pid_t(108 - i), name, WindowNumber(400 + i), minimized: true))
        }
        XCTAssertEqual(
            appNames(m, on: 9), names,
            "no display was ever tagged, so first-seen decides — and it is unique per app")
    }

    /// The per-display ledger's clear, which is the only reason it lives on `.appTerminated`: pids
    /// are recycled, and an unrelated app inheriting a slot on a display it has never been on is
    /// precisely what the clear exists to stop.
    func testANewAppUnderARecycledPidDoesNotInheritTheOldAppsSlot() {
        var m = model([
            discovered(1, "Ada", 101),
            discovered(2, "Bea", 201),
            .onScreenSnapshot([tag(101, 5), tag(201, 5)]),
        ])
        XCTAssertEqual(appNames(m, on: 5), ["Ada", "Bea"])

        m.apply(.appTerminated(pid: 1))
        m.apply(discovered(1, "Zoe", 111))          // the pid comes back as a different app
        m.apply(.onScreenSnapshot([tag(201, 5), tag(111, 5)]))
        XCTAssertEqual(appNames(m, on: 5), ["Bea", "Zoe"], "Zoe arrives; it does not inherit")
    }

    // MARK: - Finding 104: a drop edits the list its own bar draws, not a global one

    private static let finder = "com.apple.finder"
    private static let chatgpt = "com.openai.chat"
    private static let datagrip = "com.jetbrains.datagrip"
    private static let textedit = "com.apple.TextEdit"

    /// **§11b's drop arithmetic and §11g's rendered order, on the one bar where they disagreed.** The
    /// stored tail was global first-seen order — §11b's own wording — and correct until §11g made the
    /// *drawn* tail per-display arrival order. Finder is the oldest app globally and the newest arrival
    /// on display 30, so bar 30 draws `[ChatGPT, DataGrip, Finder]` while global first-seen order reads
    /// `[Finder, ChatGPT, DataGrip]`: the list the drop edited was not the list the user was looking at.
    ///
    /// The user drags DataGrip onto Finder's right half, wanting `[ChatGPT, Finder, DataGrip]`. Against
    /// the global tail they got `[Finder, DataGrip, ChatGPT]` stored *and drawn* — two apps they never
    /// touched moved, and the dragged app did not land where they dropped it.
    ///
    /// **The fixture's whole job is that arrival order and first-seen order differ here**; one where
    /// they agree (the test below) cannot fail against the bug at all. TextEdit has never been on
    /// display 30 and is in the fixture for the other half of the property: it must be carried through
    /// untouched, by the same key's `app.seq` fallback.
    func testADropIsComputedAgainstTheOrderTheDropsOwnBarDraws() {
        var m = model([
            discovered(1, "Finder", 101), identified(1, Self.finder),       // oldest app globally
            discovered(2, "ChatGPT", 201), identified(2, Self.chatgpt),
            discovered(3, "DataGrip", 301), identified(3, Self.datagrip),
            discovered(4, "TextEdit", 401), identified(4, Self.textedit),   // never on display 30
            .onScreenSnapshot([tag(101, 1), tag(201, 30), tag(301, 30), tag(401, 1)]),
        ])
        // Finder's window is dragged to display 30, where it therefore arrives last (§11g).
        m.apply(.onScreenSnapshot([tag(101, 30), tag(201, 30), tag(301, 30), tag(401, 1)]))
        XCTAssertEqual(
            appNames(m, on: 30), ["ChatGPT", "DataGrip", "Finder"],
            "the bar the user is looking at — and not global first-seen order, which reads Finder first")
        XCTAssertEqual(appNames(m, on: 1), ["TextEdit"], "Finder's only window left display 1")

        let stored = m.appOrder(moving: 3, onto: 1, after: true, on: 30)
        XCTAssertEqual(
            stored, [Self.chatgpt, Self.textedit, Self.finder, Self.datagrip],
            "bar 30's tail is what the drop edits, so DataGrip lands directly after Finder")
        XCTAssertEqual(
            stored?.filter { $0 != Self.datagrip },
            [Self.chatgpt, Self.textedit, Self.finder],
            "only the dragged app moved: every other entry is exactly where the tail had it")

        m.apply(.appOrderChanged(stored ?? []))
        XCTAssertEqual(
            appNames(m, on: 30), ["ChatGPT", "Finder", "DataGrip"],
            "where the user aimed — the global tail drew [Finder, DataGrip, ChatGPT] here")
    }

    /// The no-regression half: on a bar whose arrival order **equals** first-seen order the answer must
    /// be byte-identical to what the global tail produced, because on such a bar the two orders are the
    /// same list. Everything is discovered and tagged on display 30 in one pass, so every app keeps its
    /// discovery number there (§11g's first-placement rule) and the orders coincide by construction.
    func testADropOnABarWhoseArrivalOrderMatchesFirstSeenOrderIsUnchanged() {
        var m = model([
            discovered(1, "Finder", 101), identified(1, Self.finder),
            discovered(2, "ChatGPT", 201), identified(2, Self.chatgpt),
            discovered(3, "DataGrip", 301), identified(3, Self.datagrip),
            discovered(4, "TextEdit", 401), identified(4, Self.textedit),
            .onScreenSnapshot([tag(101, 30), tag(201, 30), tag(301, 30), tag(401, 30)]),
        ])
        XCTAssertEqual(
            appNames(m, on: 30), ["Finder", "ChatGPT", "DataGrip", "TextEdit"],
            "arrival order is first-seen order on this bar")

        let stored = m.appOrder(moving: 3, onto: 1, after: true, on: 30)
        XCTAssertEqual(
            stored, [Self.finder, Self.datagrip, Self.chatgpt, Self.textedit],
            "§11b's answer, unchanged")
        m.apply(.appOrderChanged(stored ?? []))
        XCTAssertEqual(appNames(m, on: 30), ["Finder", "DataGrip", "ChatGPT", "TextEdit"])
    }

    /// §11g's boundary applied to the drop side: **pins stay global, so which bar the drop happened on
    /// cannot move a pinned app.** Bea is pinned ahead of Ada, and the two *unpinned* apps reach display
    /// 30 in the reverse of their display-1 order — so the two bars have genuinely different tails and a
    /// drop reading the wrong bar would be visible. Ada is dropped on Bea's left half from each bar in
    /// turn: the tails follow their own bar, and the pinned pair lands identically both times.
    func testAPinnedAppLandsInTheSameSlotWhicheverBarTheDropHappenedOn() {
        var m = model([
            discovered(1, "Ada", 101), identified(1, Self.ada),
            discovered(2, "Bea", 201), identified(2, Self.bea),
            discovered(3, "Cyd", 301), identified(3, Self.cyd),
            discovered(4, "Dot", 401), identified(4, Self.dot),
            .appOrderChanged([Self.bea, Self.ada]),
            .onScreenSnapshot([tag(101, 1), tag(201, 1), tag(301, 1), tag(401, 1)]),
        ])
        // All four reach display 30, the two unpinned ones in the reverse of their display-1 order.
        for event in [
            discovered(4, "Dot", 402), discovered(3, "Cyd", 302),
            discovered(2, "Bea", 202), discovered(1, "Ada", 102),
        ] { m.apply(event) }
        m.apply(.onScreenSnapshot([
            tag(101, 1), tag(201, 1), tag(301, 1), tag(401, 1),
            tag(102, 30), tag(202, 30), tag(302, 30), tag(402, 30),
        ]))
        XCTAssertEqual(appNames(m, on: 1), ["Bea", "Ada", "Cyd", "Dot"])
        XCTAssertEqual(
            appNames(m, on: 30), ["Bea", "Ada", "Dot", "Cyd"],
            "the two bars' tails differ, so the display the drop names is load-bearing here")

        let onOne = m.appOrder(moving: 1, onto: 2, after: false, on: 1)
        let onThirty = m.appOrder(moving: 1, onto: 2, after: false, on: 30)
        XCTAssertEqual(onOne, [Self.ada, Self.bea, Self.cyd, Self.dot], "display 1's tail")
        XCTAssertEqual(onThirty, [Self.ada, Self.bea, Self.dot, Self.cyd], "display 30's tail")
        XCTAssertEqual(
            onOne?.prefix(2).map { $0 }, onThirty?.prefix(2).map { $0 },
            "the pinned pair is decided by the stored rank alone, never by arrival on the drop's bar")
    }
}
