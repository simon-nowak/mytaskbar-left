import AppKit
import CoreGraphics

extension NSScreen {
    /// Only the *id*, deliberately. Placement works in `NSScreen`'s bottom-left space and
    /// the model's attribution works in `CGDisplayBounds`'s top-left space (chunk-2 defect
    /// 3); handing a rectangle across that boundary is the sign error that survived three
    /// review rounds. An id has no origin to get wrong.
    var barDisplayID: DisplayNumber? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

final class BarPanel: NSPanel {
    /// §12 (M5): the panel's content is a container, not the bar itself. The bar is still the
    /// whole width on every display that has no Start button, and `bar` stays the property every
    /// caller already uses — the split is invisible from here outwards.
    private let content = BarContentView(frame: .zero)
    var bar: BarView { content.bar }
    var start: StartButtonView { content.start }

    /// The main display can change under us — a dock cycle moved the menu bar between displays on
    /// this machine — so this is set on every `place()` pass rather than decided once at creation.
    func setShowsStart(_ shows: Bool) { content.showsStart = shows }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // finding 10: the default is `true`, which hides the bar the instant any other app
        // activates — that is, always. This is the trap that comes attached to the fix.
        hidesOnDeactivate = false
        // finding 25: NSPanel does not float. Without this the bar sits at `.normal` and any
        // maximized window covers it — invisible on all three screens from first launch.
        // `NSWindow.Level.dock` is deprecated to 10.13 and warns on a 14.0 target; this is
        // the same number spelled the non-deprecated way. Do **not** "improve" it to
        // `CGShieldingWindowLevel` or above — that leaks every window title onto the lock
        // screen, which is the over-correction finding 25 warns about in the same breath.
        // Measured: this resolves to 20, against CGShieldingWindowLevel() = 2147483628.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        // ponytail: exactly these three, and the **absence is load-bearing**. Neither
        // `.fullScreenAuxiliary` nor `.canJoinAllApplications` is set, and the probe has now
        // run: `[.canJoinAllSpaces, .stationary, .ignoresCycle]` leaves the bar **visible**
        // over a genuinely fullscreen window, and so does the same list plus
        // `.fullScreenPrimary` — Apple's documented opt-out, which is not one. So the absence
        // is not "omission suffices"; it is that setting either flag only makes the bar *more*
        // present. Fullscreen is handled by `setHidden(_:)` below, driven by a Space-type
        // query. Do not "complete" this list.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        // §3.3: solid and opaque, and no NSVisualEffectView anywhere in the app. Vibrancy
        // re-blurs its backdrop on every change behind it, and across 6400 px that is the
        // worst case this project exists to avoid.
        isOpaque = true
        backgroundColor = .windowBackgroundColor
        hasShadow = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        // §11a's hover state. `NSTrackingArea` with `.mouseMoved` is documented as sufficient,
        // and this is one line that does not depend on that reading being right. No idle cost:
        // mouse-moved events exist only while the mouse moves, and delivery is still gated by
        // the tracking area to the cursor being over this 30 pt strip.
        acceptsMouseMovedEvents = true
        // No `canBecomeKey`/`canBecomeMain` overrides: both are already false for a
        // borderless non-activating panel, so they would be no-ops (§3.3).
        contentView = content
    }

    /// §3.3's fullscreen hide, one display's worth (finding 32).
    ///
    /// **`alphaValue`, never `orderOut`.** Ordering out costs the level, the frame, all-Spaces
    /// membership and reliable reappearance — a shipping bar switched away from it for exactly
    /// that — and `place()` would then order the panel straight back in on its next pass,
    /// because it treats `!isVisible` as "needs ordering front".
    ///
    /// `ignoresMouseEvents` moves with it, and that is not belt-and-braces: this strip sits
    /// exactly where a fullscreen video's controls are, so an invisible-but-clickable bar would
    /// eat them. A 0-alpha window is widely *believed* to be click-through already; this costs
    /// one line and does not depend on the belief.
    ///
    /// The guard is load-bearing rather than a micro-optimisation: `refresh()` runs on every
    /// model change, and iTerm2's title spinner alone is ~1 Hz forever, so an unguarded
    /// assignment would be a window-server round trip per panel per spinner frame.
    func setHidden(_ hidden: Bool) {
        let alpha: CGFloat = hidden ? 0 : 1
        guard alphaValue != alpha else { return }
        alphaValue = alpha
        ignoresMouseEvents = hidden
    }

    /// finding 17. Bottom of `visibleFrame`, snapping through to `frame.minY` when the gap is
    /// under ~10 pt. A Dock that is visible and reserving space leaves a much larger gap and
    /// is respected.
    ///
    /// **Measured on macOS 26.5, and it corrects finding 17 and finding 69 both** — with Dock
    /// auto-hide on, `visibleFrame.minY - frame.minY` is **0.0**, on all three displays.
    /// There is no reveal-zone inset, so the snap is arithmetically a no-op here and nothing
    /// about hot zones motivates it. Keep it anyway: it costs one comparison and it is the
    /// only thing standing between a Dock configuration that *does* reserve a few points and
    /// a sliver of exposed desktop under the bar, which reads as a rendering bug. Cosmetic
    /// insurance, not a hot-zone workaround.
    ///
    /// `visibleFrame` tracks *reserved* space, so the transient reveal of an already-hidden
    /// Dock changes nothing and needs no handling — keep this sentence, or the next reader
    /// builds something.
    static func frame(for screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let full = screen.frame
        let y = visible.minY - full.minY < 10 ? full.minY : visible.minY
        return NSRect(x: visible.minX, y: y, width: visible.width, height: BarLayout.height)
    }
}

/// §11d / I7: where the bar's own edges are, for the one thing that needs to know — the
/// auto-resize pass, which decides whether a window is full-height and how short to make it.
///
/// **Distances up from the display's bottom edge, never a rectangle, and that is the whole
/// design.** `NSScreen` is bottom-left and `kCGWindowBounds` is top-left (§3.2), and handing a
/// rectangle across that boundary is the sign error that survived three review rounds. A
/// *distance* has no origin to get wrong: both numbers here are the difference of two values from
/// the same bottom-left space, and the caller subtracts them from a top-left `maxY`. Same trick as
/// `barDisplayID` handing over an id rather than a frame.
///
/// Lives next to `frame(for:)` deliberately: these two must agree about where the bar is, and
/// they cannot drift while they are three lines apart.
@MainActor
func barStripInsets() -> [DisplayNumber: BarStrip] {
    var strips: [DisplayNumber: BarStrip] = [:]
    for screen in NSScreen.screens {
        guard let id = screen.barDisplayID else { continue }
        let bar = BarPanel.frame(for: screen)
        strips[id] = BarStrip(
            bottom: bar.minY - screen.frame.minY, top: bar.maxY - screen.frame.minY
        )
    }
    return strips
}
