import XCTest
@testable import MyTaskbar

/// §6.10's spinner rule, asserted rather than eyeballed. The three pure functions the render
/// path is built on are all here; no AppKit instance is needed to pin the property that
/// matters, which is why they are free functions in the first place.
final class BarLayoutTests: XCTestCase {
    private func item(
        _ wid: WindowNumber, _ title: String, pid: pid_t = 501, focused: Bool = false
    ) -> BarItem {
        BarItem(
            kind: .window(wid), pid: pid, title: title,
            isMinimized: false, isHidden: false, isFocused: focused, startsGroup: false
        )
    }

    /// The whole basis of the dirty-rect rule: iTerm2's braille spinner rewrites a title at
    /// ~1 Hz forever, and if width tracked the text every frame would reflow the 6400 px bar.
    /// Slot width is a function of count and bar width and of nothing else.
    func testSlotWidthIgnoresTitles() {
        let short = [item(1, "⠂"), item(2, "b")]
        let long = [item(1, "⠐ Building 12/40 — a very long window title indeed"), item(2, "b")]
        XCTAssertEqual(
            BarLayout.slotWidth(count: short.count, barWidth: 6400),
            BarLayout.slotWidth(count: long.count, barWidth: 6400)
        )
    }

    /// One title change ⇒ exactly one index invalidated. If this ever returns more, the bar
    /// is repainting more than it changed.
    func testOnlyTheChangedItemIsDirty() {
        let old = [item(1, "⠂ zsh"), item(2, "notes"), item(3, "mail")]
        var new = old
        new[1] = item(2, "notes edited")
        XCTAssertEqual(changedBarItems(from: old, to: new), [1])
        XCTAssertEqual(changedBarItems(from: old, to: old), [])
    }

    /// §11a constraint 2: a focus change dirties **exactly two** items — the one losing focus
    /// and the one gaining it — and never reflows. `changedBarItems` returning fewer than all
    /// indices is precisely what tells `update` the geometry is untouched, so this assertion is
    /// the no-reflow guarantee and not merely a count.
    func testFocusChangeDirtiesExactlyTheTwoItemsInvolved() {
        let old = [item(1, "zsh", focused: true), item(2, "notes"), item(3, "mail")]
        var new = old
        new[0] = item(1, "zsh")
        new[2] = item(3, "mail", focused: true)
        XCTAssertEqual(changedBarItems(from: old, to: new), [0, 2])
        // The bold label is drawn inside a fixed slot: the width is a function of the count and
        // the bar width, and a focus change alters neither (finding F-F).
        XCTAssertEqual(
            BarLayout.slotWidth(count: old.count, barWidth: 6400),
            BarLayout.slotWidth(count: new.count, barWidth: 6400)
        )
    }

    /// The rest of `BarItem` is unchanged, so a focus flag that never reached it would make the
    /// diff report *nothing* and the bar would never repaint the highlight. Belt to the braces
    /// above, aimed at the other failure direction.
    func testFocusIsPartOfTheItemsIdentity() {
        XCTAssertNotEqual(item(1, "zsh"), item(1, "zsh", focused: true))
        XCTAssertEqual(barItems(status: .running, apps: twoApps).map(\.isFocused), [true, false, false])
    }

    /// A count change is a real change and is allowed to reflow everything — the caller turns
    /// "all indices" into a full-bounds redraw, which is also what clears a vacated slot.
    func testCountChangeDirtiesEverything() {
        let old = [item(1, "a"), item(2, "b"), item(3, "c")]
        XCTAssertEqual(changedBarItems(from: old, to: Array(old.prefix(2))), [0, 1])
    }

    private var twoApps: [BarApp] {
        [
            BarApp(pid: 9, name: "Zed", isHidden: false, windows: [
                BarWindow(wid: 7, title: "z1", isMinimized: false, isFocused: true),
                BarWindow(wid: 8, title: "z2", isMinimized: true, isFocused: false),
            ]),
            BarApp(pid: 1, name: "Ada", isHidden: true, windows: [
                BarWindow(wid: 3, title: "a1", isMinimized: false, isFocused: false),
            ]),
        ]
    }

    /// invariant I5: `barItems` flattens the order it is given and sorts nothing. Only the
    /// first window of each app opens a group.
    func testBarItemsPreserveModelOrderAndMarkGroups() {
        let items = barItems(status: .running, apps: twoApps)
        XCTAssertEqual(items.map(\.title), ["z1", "z2", "a1"])
        XCTAssertEqual(items.map(\.startsGroup), [true, false, true])
        XCTAssertEqual(items.map(\.isMinimized), [false, true, false])
    }

    /// §11a has no row for a ⌘H-hidden app, and before this its windows drew at full brightness —
    /// the bar claiming a window is visible when it is not. `isHidden` is an app fact, so it has to
    /// reach every one of that app's items or constraint 1's diff cannot see the change; asserted
    /// on the flattening rather than on a colour, because the colour is AppKit's to pick.
    func testHiddenAppMarksEveryOneOfItsItems() {
        XCTAssertEqual(barItems(status: .running, apps: twoApps).map(\.isHidden), [false, false, true])
        XCTAssertNotEqual(
            BarApp(pid: 1, name: "Ada", isHidden: true, windows: []),
            BarApp(pid: 1, name: "Ada", isHidden: false, windows: [])
        )
    }

    /// finding 71. The failure this replaces was three *empty* bars on a runtime revocation —
    /// F8's exact failure reached through ordering rather than through forgetting the item. The
    /// assertion is that status alone decides, with a non-empty model present to be ignored.
    func testNonRunningStatusRendersOneItemWhateverTheModelHolds() {
        XCTAssertEqual(
            barItems(status: .untrusted, apps: twoApps).map(\.title),
            ["Grant Accessibility access"]
        )
        XCTAssertEqual(barItems(status: .identityUnavailable, apps: twoApps).count, 1)
        // ...and the same model does render three items once trusted, so the test above is
        // about the status and not about an accidentally empty fixture.
        XCTAssertEqual(barItems(status: .running, apps: twoApps).count, 3)
    }
}
