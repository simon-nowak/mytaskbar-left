import AppKit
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

    /// **The same three menus, asserted on the controller rather than on the function.** Every other
    /// test in this file asserts `contextMenuActions`, and that is exactly why the bug this test
    /// exists for stayed green: the function answered `[.restartTaskbar, .quitTaskbar]` while
    /// `BarController.makeMenu` hardcoded `[.quitTaskbar]` for the same branch, so the *recovery*
    /// menu — empty bar space, `Grant Accessibility access`, the disabled item — was the one menu
    /// with no `Restart MyTaskbar` in it. A tested pure function whose only caller reimplements the
    /// decision is not a tested decision.
    ///
    /// Asserted on `NSMenuItem.title`, i.e. on the rows the user reads, which needs no AX and no
    /// running app: the non-window branch probes no window, so this is as hermetic as the rest of
    /// the file. The literal titles are the load-bearing part — comparing the controller against
    /// `contextMenuActions` alone would pass with both copies wrong in the same direction — and the
    /// last assertion is the "one source" property itself.
    @MainActor
    func testTheControllerRoutesEmptyBarSpaceAndBothSingleItemStatesThroughOneSourceOfMenuContents() {
        let controller = BarController(coordinator: WindowCoordinator(source: FakeWindowSource()))
        for item in [nil, grantAccessItem, identityUnavailableItem] {
            let menu = controller.makeMenu(for: item)
            XCTAssertEqual(
                menu?.items.map(\.title),
                ["Restart MyTaskbar", "Quit MyTaskbar"],
                "the recovery menu for \(String(describing: item?.kind)) lost a row"
            )
            // The property, not the payload: the controller must not carry a second copy of the
            // branch table. Kept alongside the literals above so a mutation of *either* is caught.
            XCTAssertEqual(
                menu?.items.compactMap { ($0.representedObject as? MenuCommand)?.action },
                contextMenuActions(
                    kind: item?.kind, hasWindowElement: false, isMinimized: false,
                    hasMinimizeButton: false, hasCloseButton: false, hasFullScreenButton: false)
            )
        }
    }

    /// **§9's third menu — the `NSStatusItem` one — asserted on the rows the user reads.** PLAN:622
    /// requires Restart *and* Quit there, for the reason it gives: this is the only entry point that
    /// survives the bars failing to render at all, and Restart is the action most likely to fix that
    /// state. It shipped with `Quit` alone. Same failure mode as the test above — a plan table row
    /// whose only check was a pure function two files away — so it gets the same kind of test.
    ///
    /// Hermetic for the same reason: `NSMenu` builds headlessly, this menu reads no AX and needs no
    /// status bar, and nothing is invoked. **Not verified here: that Restart actually relaunches** —
    /// clicking it would relaunch the test runner, and `restartSelf` spawns a real process. What is
    /// verified is that the row is wired *to* that one implementation through the same `MenuCommand`
    /// route as every other Restart, which is why mutating the shared dispatcher fails this too.
    @MainActor
    func testTheStatusItemMenuCarriesRestartAboveQuit() {
        let bars = BarController(coordinator: WindowCoordinator(source: FakeWindowSource()))
        let menu = statusItemMenu(bars)
        // Restart *above* Quit, matching the context menus. `Quit` keeps its short shipped label.
        XCTAssertEqual(menu.items.map(\.title), ["Restart MyTaskbar", "Quit"])
        guard menu.items.count == 2 else { return XCTFail("the status item menu lost a row") }
        // Not a dead row: the shared dispatcher, targeting the object that owns `restartSelf`.
        XCTAssertEqual((menu.items[0].representedObject as? MenuCommand)?.action, .restartTaskbar)
        XCTAssertTrue(menu.items[0].target === bars)
        XCTAssertNotNil(menu.items[0].action)
        // Quit, untouched: no target, because the responder chain is what reaches `NSApp`.
        XCTAssertEqual(menu.items[1].action, #selector(NSApplication.terminate(_:)))
        XCTAssertNil(menu.items[1].target)
        XCTAssertEqual(menu.items[1].keyEquivalent, "q")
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

    private func title(
        _ action: WindowMenuAction, window: String = "scratch.txt", app: String = "TextEdit"
    ) -> String {
        action.title(appName: app, windowTitle: window)
    }

    /// **The window actions name the window, the app actions name the app**, which is the split in
    /// what the actions actually do: with three Finder windows open, `Minimize Finder` reads as
    /// "minimize the app" while the row minimizes only the window that was right-clicked. Curly
    /// quotes are the macOS convention (Finder's `Compress “file”`); straight ones read as code.
    func testWindowActionsNameTheWindowAndAppActionsNameTheApp() {
        XCTAssertEqual(title(.minimize), "Minimize \u{201C}scratch.txt\u{201D}")
        XCTAssertEqual(title(.restore), "Restore \u{201C}scratch.txt\u{201D}")
        XCTAssertEqual(title(.close), "Close \u{201C}scratch.txt\u{201D}")
        // The *verb* stays static — the button route cannot report fullscreen state — but naming the
        // window is orthogonal to that and says which window the toggle applies to.
        XCTAssertEqual(title(.fullScreen), "Full Screen \u{201C}scratch.txt\u{201D}")
        XCTAssertEqual(title(.hideApp), "Hide TextEdit")
        XCTAssertEqual(title(.quitApp), "Quit TextEdit")
        XCTAssertEqual(title(.quitTaskbar), "Quit MyTaskbar")
        XCTAssertEqual(title(.restartTaskbar), "Restart MyTaskbar")
        XCTAssertEqual(title(.separator), "")
    }

    /// **Never `Minimize “”`.** finding 38 resolves an empty AX title to the app name one layer up,
    /// so an Electron window arrives here already named — asserted, because that is the case the
    /// user will actually see. Only a window with no name *and* an app with no name loses the quoted
    /// part, and it must then read as a bare verb rather than as empty quotes or a trailing space.
    func testAnEmptyWindowTitleFallsBackToTheAppNameAndNeverRendersEmptyQuotes() {
        XCTAssertEqual(title(.minimize, window: "", app: "Slack"), "Minimize \u{201C}Slack\u{201D}")
        XCTAssertEqual(title(.close, window: "", app: ""), "Close")
        for action in [WindowMenuAction.minimize, .restore, .close, .fullScreen] {
            for label in [title(action, window: "", app: ""), title(action, window: "", app: "Slack")] {
                XCTAssertFalse(label.contains("\u{201C}\u{201D}"), "empty quotes in \(label)")
                XCTAssertEqual(label, label.trimmingCharacters(in: .whitespaces), "stray space in '\(label)'")
            }
        }
    }

    /// Middle-truncation, and the property that matters is which end survives: the tail of a real
    /// title is usually what distinguishes it (`… – API.Client.cs`), so both ends have to be kept or
    /// several rows read identically. The limit counts the ellipsis, so no row can exceed it.
    func testALongWindowTitleIsMiddleTruncatedKeepingBothEnds() {
        let long = "Riverbit – API.Client – src/net/RequestFactory.Client.cs"
        XCTAssertTrue(long.count > 40, "fixture must actually be over the limit")
        let label = title(.minimize, window: long)
        let quoted = String(label.dropFirst("Minimize \u{201C}".count).dropLast())
        XCTAssertEqual(quoted.count, 40, "the limit includes the ellipsis")
        XCTAssertTrue(quoted.hasPrefix("Riverbit"), "the head must survive")
        XCTAssertTrue(quoted.hasSuffix("Client.cs"), "and so must the tail — it is the distinguishing part")
        XCTAssertTrue(quoted.contains("\u{2026}"))
        // A title at or under the limit is untouched, ellipsis and all.
        XCTAssertEqual(middleTruncated("scratch.txt"), "scratch.txt")
        XCTAssertEqual(middleTruncated(String(repeating: "x", count: 40)).count, 40)
        XCTAssertEqual(middleTruncated(String(repeating: "x", count: 41)).count, 40)
    }
}
