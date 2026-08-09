import XCTest
@testable import MyTaskbar

/// §9's branch table, asserted rather than clicked through. `contextMenuActions` takes
/// booleans instead of AX handles precisely so the whole table is reachable with no running
/// app and no UI harness — the `barItems` model.
final class BarMenuTests: XCTestCase {
    private func actions(
        _ kind: BarItem.Kind?,
        element: Bool = true,
        minimized: Bool = false,
        minimizeButton: Bool = true,
        closeButton: Bool = true,
        fullScreen: Bool = true
    ) -> [WindowMenuAction] {
        contextMenuActions(
            kind: kind,
            hasWindowElement: element,
            isMinimized: minimized,
            hasMinimizeButton: minimizeButton,
            hasCloseButton: closeButton,
            hasFullScreenButton: fullScreen
        )
    }

    /// The full window menu, in §9's order, with the separator where it separates the two
    /// window actions from the two app-level ones.
    func testWindowMenuOrder() {
        XCTAssertEqual(
            actions(.window(7)),
            [.minimize, .close, .fullScreen, .separator, .hideApp, .quitApp,
             .separator, .restartTaskbar]
        )
    }

    /// The one item whose label reflects state. Only that item changes — a minimized window
    /// can still be closed and fullscreened.
    func testMinimizedItemBecomesRestoreAndNothingElseMoves() {
        let up = actions(.window(7), minimized: false)
        let down = actions(.window(7), minimized: true)
        XCTAssertEqual(up.first, .minimize)
        XCTAssertEqual(down.first, .restore)
        XCTAssertEqual(Array(up.dropFirst()), Array(down.dropFirst()))
    }

    /// §9: hidden, not disabled, when the app exposes no fullscreen button — and the rest of
    /// the menu is untouched, so a Preferences panel still gets Close.
    func testFullScreenItemIsAbsentWithoutTheButton() {
        let without = actions(.window(7), fullScreen: false)
        XCTAssertFalse(without.contains(.fullScreen))
        XCTAssertEqual(without,
                       [.minimize, .close, .separator, .hideApp, .quitApp, .separator, .restartTaskbar])
    }

    /// finding 80. Measured on TextEdit's `Open` panel, which has no minimize button and where
    /// `axSet(kAXMinimized, true)` **returns success while nothing minimizes** — the item has to
    /// go, or the menu offers an action that provably does nothing.
    func testMinimizeItemIsAbsentWithoutTheButton() {
        let panel = actions(.window(7), minimizeButton: false, fullScreen: false)
        XCTAssertEqual(panel, [.close, .separator, .hideApp, .quitApp, .separator, .restartTaskbar])
        XCTAssertFalse(panel.contains(.minimize))
        XCTAssertFalse(panel.contains(.restore))
    }

    /// The gate must not eat **Restore**, which would be far worse than the bug it fixes: a
    /// minimized window with no way back is the one failure a taskbar cannot have. Measured: a
    /// real document window reports `minimizeBtn=PRESENT` whether minimized or not, so the two
    /// inputs are independent — asserted here so the gate can never be folded into `isMinimized`.
    func testMinimizedWindowKeepsRestoreWhenTheButtonIsPresent() {
        XCTAssertEqual(actions(.window(7), minimized: true, minimizeButton: true).first, .restore)
        XCTAssertEqual(actions(.window(7), minimized: false, minimizeButton: true).first, .minimize)
    }

    /// §3.2's degradation rule: an Electron window has no AX element, so it gets app-level
    /// items only. The assertion that matters is the *absence* — window items here would look
    /// live and silently do nothing.
    func testWindowWithoutAXElementGetsAppLevelOnly() {
        let electron = actions(.window(7), element: false)
        XCTAssertEqual(electron, [.hideApp, .quitApp, .separator, .restartTaskbar])
        for dead in [WindowMenuAction.minimize, .restore, .close, .fullScreen] {
            XCTAssertFalse(electron.contains(dead))
        }
    }

    /// finding 73: empty bar space *and* both single-item states — which are right-clickable
    /// and both carry `pid: 0` — take one branch. `pid: 0` reaching an app-level action would
    /// be a `hide()` on nothing at best. finding 83 puts both of our own items here, and only
    /// here, because this is the one branch with no `Quit <other app>` to sit next to.
    func testNonWindowMenusGetRestartAndQuitAndNothingElse() {
        for kind in [nil, grantAccessItem.kind, identityUnavailableItem.kind] {
            XCTAssertEqual(actions(kind), [.restartTaskbar, .quitTaskbar])
        }
    }

    /// finding 83's rule, asserted as the invariant rather than menu by menu: **no menu ever
    /// contains both `Quit <other app>` and `Quit MyTaskbar`.** That adjacency is what got Force
    /// Quit cut, and it is the property that would quietly break if someone "unified" the
    /// branches. Restart, by contrast, is in every menu.
    func testQuitTaskbarNeverSitsNextToQuittingSomeoneElse() {
        let every: [[WindowMenuAction]] = [
            actions(nil),
            actions(grantAccessItem.kind),
            actions(identityUnavailableItem.kind),
            actions(.window(7)),
            actions(.window(7), minimized: true),
            actions(.window(7), element: false),
            actions(.window(7), minimizeButton: false, closeButton: false, fullScreen: false),
        ]
        for menu in every {
            XCTAssertFalse(
                menu.contains(.quitApp) && menu.contains(.quitTaskbar),
                "Quit <app> and Quit MyTaskbar in one menu: \(menu)"
            )
            XCTAssertTrue(menu.contains(.restartTaskbar), "Restart missing from \(menu)")
            XCTAssertNotEqual(menu.first, .separator, "menu opens with a stray separator: \(menu)")
            // Our own items live in the trailing block, whichever of the two shapes it is.
            let ours: Set<WindowMenuAction> = [.restartTaskbar, .quitTaskbar]
            let tail = Array(menu.reversed().prefix { ours.contains($0) })
            XCTAssertTrue(tail.contains(.restartTaskbar), "Restart is not in the tail of \(menu)")
        }
    }

    /// finding 80's sibling, approved after the same measurement: TextEdit's `Open` panel reports
    /// `closeBtn=absent(-25212)`, so an ungated `Close` there is an item that provably does
    /// nothing. With no buttons at all the window contributes no rows — only the app-level block.
    func testCloseItemIsAbsentWithoutTheButton() {
        XCTAssertFalse(actions(.window(7), closeButton: false).contains(.close))
        // No leading separator: writing this assertion is what surfaced that gating Close made
        // the "no window rows at all" shape reachable for the first time.
        XCTAssertEqual(
            actions(.window(7), minimizeButton: false, closeButton: false, fullScreen: false),
            [.hideApp, .quitApp, .separator, .restartTaskbar]
        )
    }

    /// The app name is interpolated into the two app-level items and into neither window one.
    func testTitles() {
        XCTAssertEqual(WindowMenuAction.hideApp.title(appName: "Safari"), "Hide Safari")
        XCTAssertEqual(WindowMenuAction.quitApp.title(appName: "Safari"), "Quit Safari")
        XCTAssertEqual(WindowMenuAction.quitTaskbar.title(appName: "Safari"), "Quit MyTaskbar")
        XCTAssertEqual(WindowMenuAction.minimize.title(appName: "Safari"), "Minimize")
        XCTAssertEqual(WindowMenuAction.restore.title(appName: "Safari"), "Restore")
        // Static by design: the button route cannot report fullscreen state.
        XCTAssertEqual(WindowMenuAction.fullScreen.title(appName: "Safari"), "Full Screen")
    }
}
