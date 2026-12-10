import AppKit
import os

/// One drawn button. **Everything that affects the item's appearance lives in here and
/// nothing else does**, which is what reduces §6.10's dirty-rect rule to a one-line `!=`.
struct BarItem: Equatable {
    enum Kind: Equatable {
        case window(WindowNumber)
        /// §5 / F8: the single item rendered while the Accessibility grant is missing.
        case grantAccess
        /// §4: `_AXUIElementGetWindow` never resolved. One disabled item — there is no
        /// pid-only degraded mode (finding 43).
        case disabled
    }

    let kind: Kind
    /// Click target and icon identity. 0 for the two single-item states.
    let pid: pid_t
    let title: String
    let isMinimized: Bool
    /// The owning app is ⌘H-hidden. Dimmed identically to minimized: §11a's table has no row
    /// for a hidden app, but its windows are just as invisible as a minimized one's, so the bar
    /// must not draw them as if they were on screen. Carried per item rather than read from the
    /// app at draw time for the same reason `isFocused` is — see the note below.
    let isHidden: Bool
    /// M3 (§11a): the frontmost app's focused window — at most one item on the whole bar.
    ///
    /// It lives **here**, and that is a constraint rather than a placement preference:
    /// `changedBarItems` is exact only because `BarItem` carries everything that affects
    /// appearance, which is what makes §6.10's one-item invalidation structural. Held anywhere
    /// else, a focus change would either be invisible to the diff or force it to invalidate
    /// everything. Why focus is cached at all is on `WindowModel.focusedWid`.
    ///
    /// Hover is deliberately *not* here — see `BarView.hoverIndex`.
    let isFocused: Bool
    /// Draws the group divider on this item's **own** top edge — inside its own rect, so
    /// invalidating the item repaints the divider with it.
    let startsGroup: Bool
}

/// Pure geometry, free of AppKit state so it can be reasoned about (and asserted) directly.
enum BarLayout {
    /// The bar is a column on the left edge: fixed width, one row per window, first row on top.
    /// Wide enough to read a title, narrow enough not to eat the screen; longer titles truncate.
    static let width: CGFloat = 240
    static let padding: CGFloat = 4
    static let maxItemHeight: CGFloat = 28
    /// Smallest row that still fits a 16 pt icon.
    /// ponytail: past this the column clips rather than scrolling or merging groups.
    static let minItemHeight: CGFloat = 20

    /// **Load-bearing for §6.10, not a style choice.** The row height is a function of the
    /// item *count* and the column height and of nothing else — in particular not of the titles.
    /// iTerm2's window title carries an animating braille spinner and fires
    /// `kAXTitleChanged` at ~1 Hz permanently; if layout tracked the text, every spinner
    /// frame would reflow and repaint the whole column. A count change is a real change
    /// and is allowed to reflow.
    static func slotHeight(count: Int, barHeight: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let available = max(0, barHeight - 2 * padding)
        return min(maxItemHeight, max(minItemHeight, (available / CGFloat(count)).rounded(.down)))
    }

    /// The view is flipped, so y grows downward and index 0 is the top row.
    static func itemFrame(_ index: Int, slot: CGFloat, barWidth: CGFloat) -> NSRect {
        NSRect(x: 0, y: padding + CGFloat(index) * slot, width: barWidth, height: slot)
    }

    static func itemIndex(atY position: CGFloat, slot: CGFloat, count: Int) -> Int? {
        guard slot > 0, position >= padding else { return nil }
        let index = Int((position - padding) / slot)
        return index < count ? index : nil
    }
}

/// The diff. Equal counts mean the geometry is untouched, so only the indices whose drawn
/// appearance actually differs need invalidating. Unequal counts fall back to "everything",
/// which the caller turns into a full-bounds redraw — necessary, because a shrink also has
/// to clear the vacated slots.
func changedBarItems(from old: [BarItem], to new: [BarItem]) -> [Int] {
    guard old.count == new.count else { return Array(new.indices) }
    return new.indices.filter { old[$0] != new[$0] }
}

/// §5 / F8's two single-item states. File-scope `let`s because `BarItem` is a value: there is
/// nothing to allocate per refresh.
let grantAccessItem = BarItem(
    kind: .grantAccess, pid: 0, title: "Grant Accessibility access",
    isMinimized: false, isHidden: false, isFocused: false, startsGroup: false
)
let identityUnavailableItem = BarItem(
    kind: .disabled, pid: 0, title: "Window identity unavailable",
    isMinimized: false, isHidden: false, isFocused: false, startsGroup: false
)

/// finding 71: **status decides first, and it decides alone.** A non-`.running` status can
/// never render model items no matter what the model holds — which is what stops a revoked
/// grant from leaving three bars listing windows that no longer exist. Putting the branch here
/// rather than in `refresh()` makes that invariant a property of one pure function instead of
/// something that depends on the order in which the coordinator mutates itself.
///
/// invariant I5: inside `.running`, render the order the model hands us. There is deliberately
/// no sort here.
func barItems(status: CoordinatorStatus, apps: [BarApp]) -> [BarItem] {
    switch status {
    case .untrusted:
        return [grantAccessItem]
    case .identityUnavailable:
        return [identityUnavailableItem]
    case .idle, .running:
        return apps.flatMap { app in
            app.windows.enumerated().map { index, window in
                BarItem(
                    kind: .window(window.wid),
                    pid: app.pid,
                    title: window.title,
                    isMinimized: window.isMinimized,
                    isHidden: app.isHidden,
                    isFocused: window.isFocused,
                    startsGroup: index == 0
                )
            }
        }
    }
}

/// M4 (§11b): what one press-drag-release on the bar amounts to, decided by `BarDragGesture` and
/// carried out by `BarController`. Four cases, because a press is genuinely four things until it
/// ends.
enum BarGestureOutcome: Equatable {
    case none
    /// A press that never passed the threshold. Click semantics are the ones §5 always had.
    case click(BarItem)
    /// **App identities, never indices** (§11b's live-model rule). One drag emits a run of these —
    /// each one is "the group under the cursor right now" — and applying the same one twice is a
    /// no-op, so the run is idempotent per cursor position.
    case reorder(dragged: pid_t, onto: pid_t, after: Bool)
    case finished(cancelled: Bool)
}

/// M4 (§11b): where a drop would land — an app group, and which side of it.
struct BarDropTarget: Equatable {
    let pid: pid_t
    /// True when the cursor is past the middle of that group's span.
    ///
    /// **This is the whole of the drag's hysteresis, and it is a correctness fix rather than a
    /// polish one.** The obvious rule — "land after the target if the dragged app currently sits
    /// before it" — oscillates: the moment the swap lands, the relation flips while the cursor has
    /// not moved, so the next 1 pt of hand jitter swaps it straight back. Over a three-window group
    /// that is a bar flickering between two orders under a stationary hand. Deriving the side from
    /// the *cursor* instead of from the current order makes each step a pure function of where the
    /// hand is, so repeating it is a no-op and the flip points going left and right differ by half a
    /// group — which is exactly what hysteresis means.
    let after: Bool
}

/// M4 (§11b): the app group under `y`, and which side of it a drop would land on.
///
/// A free function, and pure, for the reason `changedBarItems` is one: it is the drag's only piece
/// of arithmetic, and driving the `NSView` it is called from needs a synthesised `NSEvent` in a real
/// window. **It walks outward to the group's edges rather than measuring one slot**, because §11b
/// reorders whole groups: with three Finder windows adjacent, the flip point has to be the middle of
/// all three, not the middle of whichever one the cursor happens to be over.
///
/// Nil for empty bar space and for §5's grant item / §4's disabled item — neither is an app, so
/// neither can be dropped on.
func dropTarget(atY position: CGFloat, items: [BarItem], slot: CGFloat) -> BarDropTarget? {
    guard let index = BarLayout.itemIndex(atY: position, slot: slot, count: items.count),
          case .window(_) = items[index].kind
    else { return nil }
    let pid = items[index].pid
    var first = index, last = index
    while first > 0, items[first - 1].pid == pid { first -= 1 }
    while last + 1 < items.count, items[last + 1].pid == pid { last += 1 }
    let middle = BarLayout.padding + CGFloat(first + last + 1) / 2 * slot
    return BarDropTarget(pid: pid, after: position > middle)
}

/// M4 (§11b): the press-versus-drag decision, as a value with no AppKit in it.
///
/// It is a separate type for one reason: **the threshold and the click fallback are the two rules
/// §11b's own table lists as hazards, and neither is testable through an `NSEvent`.** A hit-test
/// result and a point are all it takes to drive every branch, so the view's three mouse overrides
/// reduce to coordinate conversion plus a hit-test — and the rules themselves are asserted directly.
struct BarDragGesture {
    /// §11b: ~4 pt. Below it the press is a click; a taskbar button is a small target and a hand
    /// resting on a trackpad moves a point or two.
    static let threshold: CGFloat = 4

    private var origin: CGPoint?
    private var pressed: BarItem?
    private var dragging = false

    /// **Holds the pressed `BarItem`, not its index.** The model can change between press and
    /// release, and an index would then name a different app's button.
    mutating func down(at point: CGPoint, item: BarItem?) {
        origin = point
        pressed = item
        dragging = false
    }

    /// `target` is what `dropTarget(atY:items:slot:)` answers for the cursor now, or nil for empty bar
    /// space, for a non-app item, **and for a cursor that has left the bar** — §11b puts cross-display
    /// drags out of scope, so a drag that wanders off the source panel has nothing to land on until it
    /// comes back.
    ///
    /// A target naming the dragged app itself proposes nothing, which is both halves of one rule:
    /// §11b moves whole groups, so dragging Finder's second window onto its first is not a reorder —
    /// and once a step has landed, the cursor is sitting on the group it just moved, which is where
    /// the hysteresis on `BarDropTarget.after` keeps it still.
    mutating func dragged(to point: CGPoint, target: BarDropTarget?) -> BarGestureOutcome {
        guard let origin, let pressed, case .window(_) = pressed.kind else { return .none }
        if !dragging {
            guard hypot(point.x - origin.x, point.y - origin.y) > Self.threshold else { return .none }
            dragging = true
        }
        guard let target, target.pid != pressed.pid else { return .none }
        return .reorder(dragged: pressed.pid, onto: target.pid, after: target.after)
    }

    /// A press that never became a drag is a click, and that is the whole of §11b's first hazard.
    ///
    /// **Where the action fires had to move, and this is the one place §11b's "click semantics are
    /// unchanged" is not literally achievable:** the old handler acted on mouse-*down*, and you
    /// cannot know whether a press is a click until it ends. What a click *does* is unchanged; when
    /// it does it moved from press to release. There is no third option — deciding on mouse-down
    /// means every drag also raises the window it started from.
    mutating func up(at point: CGPoint, inBar: Bool) -> BarGestureOutcome {
        defer {
            origin = nil
            pressed = nil
            dragging = false
        }
        guard dragging else {
            guard let pressed else { return .none }
            return .click(pressed)
        }
        // §11b: a drop outside the source panel is **cancelled**, not applied to another display.
        // Panels are per display and a window's display is model-derived (§3.2), so landing an item
        // on another display's bar would mean *moving the window*, which is a different feature.
        return .finished(cancelled: !inBar)
    }
}

/// `NSRunningApplication.icon` is a cross-process lookup; drawing is per dirty rect, so it
/// would otherwise be paid on every spinner tick. Pruned to the pids actually on a bar, so
/// a long session does not accumulate an icon per dead process.
@MainActor
enum AppIconCache {
    private static var cache: [pid_t: NSImage] = [:]

    static func icon(for pid: pid_t) -> NSImage? {
        guard pid > 0 else { return nil }
        if let hit = cache[pid] { return hit }
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
        cache[pid] = icon
        return icon
    }

    static func keep(_ pids: Set<pid_t>) {
        guard cache.count > pids.count else { return }
        cache = cache.filter { pids.contains($0.key) }
    }
}

/// One custom view per panel. Draws icon + title per window, grouped by app, in the order it
/// is handed. No layer tree, no subviews, no `NSVisualEffectView` (§3.3), no animation.
final class BarView: NSView {
    /// M4: one closure for the whole press-drag-release, replacing the old `onClick`. The gesture
    /// decides which of §11b's outcomes it was; the controller carries it out.
    var onGesture: (@MainActor (BarGestureOutcome) -> Void)?
    /// External file drops are routed to the window under the cursor.
    var onFileDrop: (@MainActor (BarItem, [URL]) -> Bool)?
    /// §9. `nil` means empty bar space, which the controller turns into the Quit-MyTaskbar
    /// menu — the same branch as the two non-window items.
    var onMenu: (@MainActor (BarItem?) -> NSMenu?)?

    private var items: [BarItem] = []
    private var slot: CGFloat = 0
    /// finding 68: the bar height `slot` was computed against. Not redundant with `slot` —
    /// with few items the slot is clamped to `maxItemHeight`, so a display growing taller
    /// keeps the same slot *and* count, and the newly exposed part of the column would
    /// never be painted. AppKit's own resize invalidation probably hides that, which is
    /// exactly why not to lean on it: `update` claims to be self-sufficient.
    private var slotBarHeight: CGFloat = 0
    /// M3 (§11a): hover is **view state, and that is why it is not on `BarItem`.**
    /// `changedBarItems` answers one question — "which items did this *model update* change" —
    /// and the cursor is not a model input. Folding it into `BarItem` would mean every refresh
    /// re-injecting the hover flag it must not lose, and a mouse move having to travel through
    /// the reducer to reach a repaint. So hover invalidates its own two rects below and the model
    /// diff stays exact. Focus is the opposite case for the opposite reason; both are argued
    /// where they are declared.
    private var hoverIndex: Int?
    private var hoverArea: NSTrackingArea?
    /// M4 (§11b). View state for the same reason `hoverIndex` is: the cursor is not a model input.
    private var gesture = BarDragGesture()
    private let font = NSFont.systemFont(ofSize: 11)
    /// §11a constraint 2: bold must not change layout, and it structurally cannot —
    /// `BarLayout.slotHeight` takes a count and a bar height and no items at all, so there is no
    /// path from a glyph width to a frame. Pinned by `testSlotHeightIgnoresTitles`.
    private let boldFont = NSFont.boldSystemFont(ofSize: 11)
    private let truncating: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private let log = Logger(subsystem: "io.gitlab.dave3991.mytaskbar", category: "render")

    /// The panel is opaque and this view fills it, so say so: otherwise AppKit widens every
    /// dirty rect into "redraw what is behind you too", which is the whole point of §6.10.
    override var isOpaque: Bool { true }

    /// Top-left origin, so row 0 is the top of the column and the layout reads in screen order.
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    /// §3.3: the first click must register while MyTaskbar is inactive. The panel is
    /// `.nonactivatingPanel`, so without this the click is swallowed as an activation click
    /// that never happens.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var mouseDownCanMoveWindow: Bool { false }

    /// §6.10 in one function. Only the items whose appearance changed are invalidated;
    /// the full bounds are invalidated only when the geometry genuinely moved.
    func update(_ new: [BarItem]) {
        let newSlot = BarLayout.slotHeight(count: new.count, barHeight: bounds.height)
        let sameGeometry =
            newSlot == slot && new.count == items.count && bounds.height == slotBarHeight
        let changed = changedBarItems(from: items, to: new)
        items = new
        slot = newSlot
        slotBarHeight = bounds.height

        guard sameGeometry else {
            log.debug("invalidate FULL barh=\(Int(self.bounds.height)) items=\(new.count)")
            setNeedsDisplay(bounds)
            return
        }
        for index in changed {
            let rect = BarLayout.itemFrame(index, slot: slot, barWidth: bounds.width)
            log.debug(
                "invalidate item=\(index) y=\(Int(rect.minY)) h=\(Int(rect.height)) barh=\(Int(self.bounds.height))"
            )
            setNeedsDisplay(rect)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()

        var drawn = 0
        for index in items.indices {
            let frame = BarLayout.itemFrame(index, slot: slot, barWidth: bounds.width)
            guard frame.intersects(dirtyRect) else { continue }
            draw(items[index], in: frame, hovered: index == hoverIndex)
            drawn += 1
        }
        // Reading this log: AppKit **coalesces several `setNeedsDisplay(rect:)` calls into
        // their union** before it calls `draw`, so two separated items changing in the same
        // cycle legitimately report `items=2` and a tall `h=`. That is correct behaviour, not
        // a dirty-rect violation — do not "fix" it. What would be a violation is `h=` tracking
        // the whole bar when only one item changed.
        log.debug(
            "draw y=\(Int(dirtyRect.minY)) h=\(Int(dirtyRect.height)) barh=\(Int(self.bounds.height)) items=\(drawn)"
        )
    }

    private func draw(_ item: BarItem, in frame: NSRect, hovered: Bool) {
        let chip = frame.insetBy(dx: 4, dy: 2)
        // **One gap height everywhere, and the group divider lives inside it.** The 2 pt inset
        // leaves exactly 4 pt between two chips, and `frame.minY` is the middle of that gap, so
        // the hairline needs no room reserved for it.
        if item.startsGroup, frame.minY > BarLayout.padding {
            NSColor.separatorColor.setFill()
            NSRect(x: 10, y: frame.minY, width: frame.width - 20, height: 1).fill()
        }
        guard chip.width > 4, chip.height > 4 else { return }

        let dimmed = item.isMinimized || item.isHidden || item.kind == .disabled
        // §11a's four states. **Semantic colours only, and never an alpha applied to one** — both
        // themes then work for free and finding 40's theme trigger keeps applying. Deliberately
        // *not* literal Luna chrome: the behaviour is XP's (one unmistakable active button), the
        // finish is native, and a sunken 3-D bevel would look alien on macOS 26. Focus outranks
        // hover, because the cursor passing over the active window must not erase which window is
        // active.
        //
        // **`dimmed` deliberately has no fill of its own.** §11a's table dims minimized with the
        // *label* and specifies no fill, so there isn't one. One was tried —
        // `controlColor.withAlphaComponent(0.45)` — and it was inverted in dark mode: dark aqua's
        // `controlColor` is white at low alpha, and `withAlphaComponent` **replaces** that alpha
        // rather than fading the composited colour, so the chip composited to (132,132,132) over a
        // (30,30,30) bar — brighter than a normal chip's (86,86,86) and the most prominent thing on
        // the bar, i.e. the exact opposite of dimmed. Correct in light, inverted in dark, which is
        // how it survived review. `secondaryLabelColor` and the icon fade below are the dimming,
        // and both are appearance-correct by definition. Do not reintroduce a hand-composited fill.
        let fill: NSColor =
            item.isFocused ? .selectedContentBackgroundColor
            : hovered ? .unemphasizedSelectedContentBackgroundColor
            : .controlColor
        fill.setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()

        var textRect = chip.insetBy(dx: 5, dy: 0)
        if let icon = AppIconCache.icon(for: item.pid) {
            let iconRect = NSRect(x: chip.minX + 4, y: chip.midY - 8, width: 16, height: 16)
            icon.draw(in: iconRect, from: .zero, operation: .sourceOver,
                      fraction: dimmed && !item.isFocused ? 0.55 : 1)
            textRect = NSRect(x: iconRect.maxX + 4, y: chip.minY,
                              width: chip.maxX - iconRect.maxX - 8, height: chip.height)
        }
        guard textRect.width > 6 else { return }

        // `alternateSelectedControlTextColor` is the documented partner of
        // `selectedContentBackgroundColor`; `labelColor` on an accent fill is unreadable in
        // light mode. `secondaryLabelColor` is the ~60 % dim §11a asks for, by definition.
        let textColor: NSColor =
            item.isFocused ? .alternateSelectedControlTextColor
            : dimmed ? .secondaryLabelColor
            : .labelColor
        // Fixed 14 pt line box rather than measuring the string: the measurement would be
        // paid per item per redraw, and an 11 pt system font never exceeds it. Bold is taller in
        // no direction that matters here, and it is clipped to the same slot either way.
        (item.title as NSString).draw(
            in: NSRect(x: textRect.minX, y: textRect.midY - 7, width: textRect.width, height: 14),
            withAttributes: [
                .font: item.isFocused ? boldFont : font,
                .foregroundColor: textColor,
                .paragraphStyle: truncating,
            ]
        )
    }

    // MARK: - Hover (§11a)

    /// One tracking area for the whole view, rebuilt whenever AppKit says the geometry moved.
    ///
    /// `.activeAlways` is load-bearing rather than defensive: MyTaskbar is never the active
    /// application (I4), so `.activeInKeyWindow` and `.activeInActiveApp` would deliver nothing,
    /// ever. `.mouseMoved` is what tracks the item *under* the cursor — enter and exit fire only
    /// at the view's own edge, and the whole bar is a single view with no subviews (§3.3).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { setHover(itemIndex(at: event)) }
    override func mouseMoved(with event: NSEvent) { setHover(itemIndex(at: event)) }
    override func mouseExited(with event: NSEvent) { setHover(nil) }

    /// Exactly two rects — the item the cursor left and the one it entered — which is the same
    /// discipline §6.10 imposes on a model change, applied to the one appearance input that does
    /// not come from the model. An out-of-range index after a shrink simply matches no item, so
    /// it needs no clamp: it draws nothing and the next move corrects it.
    private func setHover(_ index: Int?) {
        guard index != hoverIndex else { return }
        let left = hoverIndex
        hoverIndex = index
        for itemIndex in [left, index].compactMap({ $0 }) {
            setNeedsDisplay(BarLayout.itemFrame(itemIndex, slot: slot, barWidth: bounds.width))
        }
    }

    private func itemIndex(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return BarLayout.itemIndex(atY: point.y, slot: slot, count: items.count)
    }

    private func item(atY position: CGFloat) -> BarItem? {
        BarLayout.itemIndex(atY: position, slot: slot, count: items.count).map { items[$0] }
    }

    // MARK: - File drops

    private func dropItem(_ sender: NSDraggingInfo) -> BarItem? {
        let point = convert(sender.draggingLocation, from: nil)
        guard bounds.contains(point), let item = item(atY: point.y),
              case .window = item.kind else { return nil }
        return item
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard dropItem(sender) != nil,
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                        options: [.urlReadingFileURLsOnly: true])
        else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropItem(sender) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let item = dropItem(sender),
              let urls = sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
              ) as? [URL], !urls.isEmpty else { return false }
        return onFileDrop?(item, urls) ?? false
    }

    /// finding 40's belt-and-braces partner: this is AppKit's own hook and it is the one
    /// that actually fires on a light/dark switch. `BarController` also listens for
    /// `AppleInterfaceThemeChangedNotification` because §3.3 specifies it; both do the same
    /// idempotent full invalidation.
    override func viewDidChangeEffectiveAppearance() {
        setNeedsDisplay(bounds)
    }

    // MARK: - Press, drag, release (§11b)
    //
    // These three are adapters and nothing else: convert to view coordinates, hit-test, hand both to
    // `BarDragGesture`. Every decision — threshold, click fallback, cancel — is in that value, which
    // is what makes the rules assertable without an `NSEvent`.
    //
    // invariant I4 holds here for the same structural reason it holds for a click: the panel is a
    // `.nonactivatingPanel`, and **nothing on this path activates anything**. `BarController`'s
    // reorder branch calls no `activate()`, which is the difference from `handleClick`. The panel
    // also sets `isMovableByWindowBackground = false` and this view returns
    // `mouseDownCanMoveWindow = false`, without which a drag would drag the *bar*.
    //
    // M3's note about acting on mouse-down no longer applies: this now has something to cancel into,
    // which is exactly what §11b's threshold asks for. See `BarDragGesture.up`.

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        gesture.down(at: point, item: item(atY: point.y))
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // Off the bar means no target at all — §11b's cross-display rule, applied at the one place
        // that could otherwise reorder from a cursor sitting over another display.
        let target = bounds.contains(point)
            ? dropTarget(atY: point.y, items: items, slot: slot)
            : nil
        deliver(gesture.dragged(to: point, target: target))
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        deliver(gesture.up(at: point, inBar: bounds.contains(point)))
    }

    private func deliver(_ outcome: BarGestureOutcome) {
        guard outcome != .none else { return }
        onGesture?(outcome)
    }

    /// §9's presentation decision: build the menu, hand it back, and let AppKit present and
    /// track it. Not `popUp(positioning:at:in:)` — no positioning arithmetic, no manual
    /// tracking call, and this is the path AppKit optimises for right-click.
    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(itemIndex(at: event).map { items[$0] })
    }
}
