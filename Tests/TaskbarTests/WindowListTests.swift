import XCTest
@testable import MyTaskbar

/// The junk filter and the display-attribution rule, over sample `CGWindowList`
/// dictionaries. The keys are written out as strings — they are the documented values of
/// the `kCGWindow*` constants — so no CoreGraphics type appears in this file either.
final class WindowListTests: XCTestCase {
    private func entry(
        layer: Int = 0, wid: Int = 42, pid: Int = 500,
        x: Double = 0, y: Double = 0, width: Double = 400, height: Double = 300,
        alpha: Double = 1
    ) -> [String: Any] {
        [
            "kCGWindowLayer": layer,
            "kCGWindowNumber": wid,
            "kCGWindowOwnerPID": pid,
            "kCGWindowAlpha": alpha,
            "kCGWindowBounds": ["X": x, "Y": y, "Width": width, "Height": height],
        ]
    }

    func testKeepsOrdinaryWindows() {
        let kept = filterListedWindows([entry(wid: 42, pid: 501, x: 10, y: 20)])
        XCTAssertEqual(
            kept,
            [ListedWindow(wid: 42, pid: 501, bounds: Rect(x: 10, y: 20, width: 400, height: 300))]
        )
    }

    func testDropsNonZeroLayerZeroIdAndUndersizedWindows() {
        let raw: [[String: Any]] = [
            entry(layer: 25),                        // menu extra / Dock / cursor
            entry(layer: -2147483603),               // wallpaper
            entry(wid: 0),                           // finding 14
            entry(width: 80, height: 300),           // size floor
            entry(width: 400, height: 40),
            entry(width: 100, height: 50),           // floor is strict
            ["kCGWindowLayer": 0, "kCGWindowNumber": 9],   // no bounds at all
        ]
        XCTAssertEqual(filterListedWindows(raw), [])
    }

    func testKeepsWhatFinding14DroppedAsCargoCult() {
        // A fully transparent window is kept: nothing on-screen measures alpha 0, and a
        // window mid-fade would otherwise flicker out of the bar.
        XCTAssertEqual(filterListedWindows([entry(alpha: 0)]).count, 1)
        // No own-pid filter either — layer 0 already excludes our own panels.
        XCTAssertEqual(filterListedWindows([entry(pid: Int(getpid()))]).count, 1)
    }

    func testAttributesEachWindowToTheDisplayItOverlapsMost() {
        // The measured layout: 6400×3600 primary, two 1920×1080 to its right.
        let displays = [
            DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 6400, height: 3600)),
            DisplayFrame(id: 2, bounds: Rect(x: 6400, y: 0, width: 1920, height: 1080)),
            DisplayFrame(id: 3, bounds: Rect(x: 8320, y: 0, width: 1920, height: 1080)),
        ]
        let windows = [
            ListedWindow(wid: 1, pid: 1, bounds: Rect(x: 100, y: 100, width: 800, height: 600)),
            ListedWindow(wid: 2, pid: 1, bounds: Rect(x: 6500, y: 100, width: 800, height: 600)),
            ListedWindow(wid: 3, pid: 1, bounds: Rect(x: 8400, y: 100, width: 800, height: 600)),
            // Straddling 2 and 3, mostly on 3.
            ListedWindow(wid: 4, pid: 1, bounds: Rect(x: 8220, y: 0, width: 400, height: 500)),
        ]
        XCTAssertEqual(
            onScreenTags(windows, displays: displays),
            [
                OnScreenTag(wid: 1, displayID: 1),
                OnScreenTag(wid: 2, displayID: 2),
                OnScreenTag(wid: 3, displayID: 3),
                OnScreenTag(wid: 4, displayID: 3),
            ]
        )
    }

    func testAWindowOverlappingNoDisplayGetsNoTag() {
        // I1: no tag leaves the cached display alone. Placing it "nowhere" is the failure
        // finding 27 exists to prevent.
        let displays = [DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080))]
        let offscreen = [ListedWindow(wid: 1, pid: 1, bounds: Rect(x: -5000, y: 0, width: 400, height: 300))]
        XCTAssertEqual(onScreenTags(offscreen, displays: displays), [])
    }

    /// §3.3: the app's second private-symbol group. If it stops resolving, the bar silently
    /// starts showing over fullscreen Spaces again — a degradation with no user-visible error,
    /// which is exactly the kind CI should catch instead of a user. Needs no window server and
    /// no grant: `dlsym` is a local lookup.
    func testPrivateSpaceTypeSymbolsStillResolve() {
        XCTAssertTrue(
            cgsSpaceTypeAvailable,
            "CGSMainConnectionID / CGSManagedDisplayGetCurrentSpace / CGSSpaceGetType — see PLAN §3.3"
        )
    }

    /// The safe direction, and the only one assertable without a live fullscreen Space: a
    /// display id that cannot exist must answer "not fullscreen". Every failure path in the
    /// query has to fail this way, because a bar that vanishes over an ordinary desktop is a
    /// far worse bug than one that shows over fullscreen content.
    func testUnknownDisplayIsNeverReportedFullscreen() {
        XCTAssertEqual(fullscreenSpaceDisplays([]), [])
        XCTAssertEqual(fullscreenSpaceDisplays([0, 999_999]), [])
    }

    /// §11d / I7's one coordinate conversion, against the real `NSScreen`: each inset is a
    /// **non-negative distance right from its display's left edge**, and the gap between them is
    /// exactly the bar's width. A negative or swapped value here is the shape that would have a window
    /// moved to the wrong edge.
    @MainActor
    func testTheBarStripIsTheBarsWidthRightOfEachDisplaysLeftEdge() {
        for (id, strip) in barStripInsets() {
            XCTAssertGreaterThanOrEqual(strip.left, 0, "display \(id): the bar cannot sit left of its display")
            XCTAssertEqual(
                strip.right - strip.left, Double(BarLayout.width), accuracy: 0.001,
                "display \(id): the strip must be exactly the bar, in the same space as the bar"
            )
        }
    }

    /// The column is a fixed width, starts no further in than a small Dock reservation, and spans
    /// its display's visible height, on every real display.
    @MainActor
    func testTheBarIsAFixedWidthColumnOnTheLeftOfEachDisplay() {
        for screen in NSScreen.screens {
            let frame = BarPanel.frame(for: screen)
            XCTAssertEqual(frame.width, BarLayout.width, accuracy: 0.001)
            XCTAssertEqual(frame.height, screen.visibleFrame.height, accuracy: 0.001)
            XCTAssertEqual(frame.minY, screen.visibleFrame.minY, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(frame.minX, screen.frame.minX)
            XCTAssertLessThan(frame.minX - screen.frame.minX, screen.frame.width / 4)
        }
    }

    /// A `kCGWindowBounds` that cannot be read drops the whole entry, which is what makes §11d's
    /// "a nil geometry read touches nothing" true one layer down: the auto-resize pass never sees
    /// a window it has no bounds for, so it cannot guess in either direction.
    func testAnUnreadableBoundsDropsTheEntryRatherThanDefaultingIt() {
        var missing = entry()
        missing["kCGWindowBounds"] = nil
        var malformed = entry()
        malformed["kCGWindowBounds"] = ["X": 0, "Y": 0, "Width": 400]
        XCTAssertTrue(filterListedWindows([missing, malformed]).isEmpty)
    }

    @MainActor
    func testFilterParsesRealCoreGraphicsOutput() {
        // Guards the string keys above against a CFNumber-vs-Int bridging surprise: the
        // live list must parse into at least this machine's own windows.
        let live = filterListedWindows(copyOnScreenWindows())
        XCTAssertFalse(live.isEmpty, "no on-screen window survived the filter — key mismatch?")
        XCTAssertTrue(live.allSatisfy { $0.wid != 0 && $0.bounds.width > 100 })
        XCTAssertFalse(activeDisplayFrames().isEmpty)
    }
}
