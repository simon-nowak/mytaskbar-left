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
    /// ~1 Hz forever, and if layout tracked the text every frame would reflow the whole column.
    /// Slot height is a function of count and bar height and of nothing else.
    func testSlotHeightIgnoresTitles() {
        let short = [item(1, "⠂"), item(2, "b")]
        let long = [item(1, "⠐ Building 12/40 — a very long window title indeed"), item(2, "b")]
        XCTAssertEqual(
            BarLayout.slotHeight(count: short.count, barHeight: 1200),
            BarLayout.slotHeight(count: long.count, barHeight: 1200)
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
        // The bold label is drawn inside a fixed slot: the height is a function of the count and
        // the bar height, and a focus change alters neither (finding F-F).
        XCTAssertEqual(
            BarLayout.slotHeight(count: old.count, barHeight: 1200),
            BarLayout.slotHeight(count: new.count, barHeight: 1200)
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

    // MARK: - M4 / §11b: press versus drag

    /// §11b's first hazard, and the reason `BarDragGesture` is a value: **a press under the threshold
    /// is a click, and click semantics are the ones §5 always had.** Three points are asserted here —
    /// under the threshold, *at* it, and the release — because the failure that matters is a bar where
    /// every click has quietly become a one-pixel drag.
    func testAPressUnderTheDragThresholdIsStillAClick() {
        var gesture = BarDragGesture()
        let pressed = item(1, "a", pid: 11)
        let target = BarDropTarget(pid: 22, after: true)
        gesture.down(at: CGPoint(x: 10, y: 15), item: pressed)
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 13, y: 15), target: target), .none,
            "3 pt is a hand resting on a trackpad, not a drag")
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 14, y: 15), target: target), .none,
            "and the threshold itself is not past it")
        XCTAssertEqual(gesture.up(at: CGPoint(x: 14, y: 15), inBar: true), .click(pressed))
    }

    /// The other side of the same rule. Note what the release is: `.finished`, **never** a click — a
    /// drag that also raised the window it started from is what deciding on mouse-down would give.
    func testAPressPastTheThresholdBecomesADragAndNeverAClick() {
        var gesture = BarDragGesture()
        gesture.down(at: .zero, item: item(1, "a", pid: 11))
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 40, y: 0), target: BarDropTarget(pid: 22, after: true)),
            .reorder(dragged: 11, onto: 22, after: true),
            "identities, never indices — a mid-drag insert must not move the drop")
        XCTAssertEqual(gesture.up(at: CGPoint(x: 40, y: 0), inBar: true), .finished(cancelled: false))
    }

    /// §11b: cross-display drags are out of scope, so a drop outside the source panel **cancels**.
    /// The middle assertion is the half that matters — while the cursor is off the bar there is
    /// nothing to land on, so no reorder is even proposed.
    func testADropOutsideTheSourceBarIsCancelled() {
        var gesture = BarDragGesture()
        gesture.down(at: .zero, item: item(1, "a", pid: 11))
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 40, y: 0), target: BarDropTarget(pid: 22, after: false)),
            .reorder(dragged: 11, onto: 22, after: false))
        XCTAssertEqual(gesture.dragged(to: CGPoint(x: 40, y: 900), target: nil), .none)
        XCTAssertEqual(gesture.up(at: CGPoint(x: 40, y: 900), inBar: false), .finished(cancelled: true))
    }

    /// §5's grant item and §4's disabled item are not apps: neither can be dragged nor dropped on,
    /// and the grant item in particular must keep working as a click — it is the only thing between a
    /// user with a revoked grant and a working app.
    func testTheTwoSingleItemStatesAreNeitherDraggedNorADropTarget() {
        var gesture = BarDragGesture()
        gesture.down(at: .zero, item: grantAccessItem)
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 40, y: 0), target: BarDropTarget(pid: 11, after: true)),
            .none)
        XCTAssertEqual(gesture.up(at: CGPoint(x: 40, y: 0), inBar: true), .click(grantAccessItem))
        // …and neither is a drop target, which is decided one layer earlier, by the hit-test.
        XCTAssertNil(dropTarget(atY: 10, items: [identityUnavailableItem], slot: 100))
        XCTAssertNil(dropTarget(atY: 10, items: [grantAccessItem], slot: 100))
    }

    /// A drag that never leaves the group it started on proposes nothing: §11b moves whole app
    /// groups, so dropping Finder's second window onto its first is not a reorder. It is also where
    /// the drag comes to rest after a step lands — the cursor is then over the group it just moved.
    func testADragWithinOneAppGroupProposesNoReorder() {
        var gesture = BarDragGesture()
        gesture.down(at: .zero, item: item(1, "a", pid: 11))
        XCTAssertEqual(
            gesture.dragged(to: CGPoint(x: 40, y: 0), target: BarDropTarget(pid: 11, after: true)),
            .none)
    }

    /// §11b drags **groups**, so the side a drop lands on flips at the middle of the whole group's
    /// span — not at the middle of whichever of its windows the cursor happens to be over. Three
    /// windows of app 22 at a 100 pt slot span y 4…304, so the flip is at 154, and a cursor two
    /// windows in is still on the group's upper half.
    func testTheDropSideFlipsAtTheMiddleOfTheWholeGroupsSpan() {
        let items = [item(1, "b1", pid: 22), item(2, "b2", pid: 22),
                     item(3, "b3", pid: 22), item(4, "a1", pid: 11)]
        XCTAssertEqual(dropTarget(atY: 100, items: items, slot: 100),
                       BarDropTarget(pid: 22, after: false))
        XCTAssertEqual(dropTarget(atY: 150, items: items, slot: 100),
                       BarDropTarget(pid: 22, after: false), "still the group's upper half at y=150")
        XCTAssertEqual(dropTarget(atY: 250, items: items, slot: 100),
                       BarDropTarget(pid: 22, after: true))
        XCTAssertEqual(dropTarget(atY: 310, items: items, slot: 100),
                       BarDropTarget(pid: 11, after: false), "the one-window group next door")
        XCTAssertNil(dropTarget(atY: 1000, items: items, slot: 100), "past the last item")
    }
}
