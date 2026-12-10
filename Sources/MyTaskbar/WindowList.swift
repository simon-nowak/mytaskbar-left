import AppKit
import CoreGraphics
import Foundation

/// A plain rectangle, so the filter and the attribution rule stay testable without
/// CoreGraphics in scope (I6 applies to the reducer; this keeps its inputs clean too).
struct Rect: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    func intersectionArea(_ other: Rect) -> Double {
        let w = min(x + width, other.x + other.width) - max(x, other.x)
        let h = min(y + height, other.y + other.height) - max(y, other.y)
        return w > 0 && h > 0 ? w * h : 0
    }
}

struct ListedWindow: Equatable {
    let wid: WindowNumber
    let pid: pid_t
    let bounds: Rect
}

struct DisplayFrame: Equatable {
    let id: DisplayNumber
    let bounds: Rect
}

/// §11d / I7: one display's bar, as **distances right from that display's left edge**. Computed by
/// `barStripInsets()`. A distance rather than a rectangle, so no origin can be got wrong; x runs the
/// same way in `NSScreen` space and in `kCGWindowBounds` space, so unlike a vertical bar there is no
/// flip to be careful about.
///
/// A display with no bar has no entry at all — that absence is one of I7's gates, so it must be
/// expressible.
struct BarStrip: Equatable {
    /// The bar's left edge. Zero unless something to its left reserves space (a left-edge Dock).
    let left: Double
    /// The bar's right edge — where the left edge of a window moved clear of the bar is put.
    let right: Double
}

/// F7 as corrected by finding 14: `layer == 0`, `wid != 0`, and a size floor.
/// Deliberately *not* here: `kCGWindowAlpha == 0` (nothing on-screen measures 0, and a
/// window mid-fade would flicker out of the bar) and an own-pid filter (our panels sit
/// above layer 0). No subrole gate either — cut in finding 56.
/// The window-title key of the on-screen list is never read, at any point — not even
/// opportunistically — so Screen Recording is never triggered. Its name is deliberately
/// not spelled here: §6 grep-enforces that the string appears nowhere in Sources/.
func filterListedWindows(_ raw: [[String: Any]]) -> [ListedWindow] {
    raw.compactMap { entry in
        guard number(entry[kCGWindowLayer as String])?.intValue == 0,
              let wid = number(entry[kCGWindowNumber as String])?.uint32Value, wid != 0,
              let pid = number(entry[kCGWindowOwnerPID as String])?.int32Value,
              let bounds = rect(entry[kCGWindowBounds as String]),
              bounds.width > 100, bounds.height > 50
        else { return nil }
        return ListedWindow(wid: wid, pid: pid, bounds: bounds)
    }
}

// CGWindowList hands back CFNumbers; a hand-built test dictionary hands back Swift Ints.
// NSNumber is the one cast both bridge to (`Any` holding a Swift Int does *not* cast
// straight to UInt32).
private func number(_ value: Any?) -> NSNumber? { value as? NSNumber }

private func rect(_ value: Any?) -> Rect? {
    guard let d = value as? [String: Any],
          let x = number(d["X"])?.doubleValue, let y = number(d["Y"])?.doubleValue,
          let w = number(d["Width"])?.doubleValue, let h = number(d["Height"])?.doubleValue
    else { return nil }
    return Rect(x: x, y: y, width: w, height: h)
}

/// F8's model half: the on-screen list spans every *visible* Space on every display at
/// once (measured: 81 entries across all three), so each window is routed to the display
/// it overlaps most. A window that overlaps nothing gets no tag, which by I1 leaves its
/// cached display untouched rather than moving it nowhere.
func onScreenTags(_ windows: [ListedWindow], displays: [DisplayFrame]) -> [OnScreenTag] {
    windows.compactMap { w in
        var best: (id: DisplayNumber, area: Double)?
        for d in displays {
            let area = w.bounds.intersectionArea(d.bounds)
            if area > 0, area > (best?.area ?? 0) { best = (d.id, area) }
        }
        return best.map { OnScreenTag(wid: w.wid, displayID: $0.id) }
    }
}

/// The one `CGWindowList` call per pass. It exists only to tag on-screen membership and
/// display; enumeration is `kAXWindows` (finding 50).
func copyOnScreenWindows() -> [[String: Any]] {
    CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
}

// MARK: - Fullscreen Spaces (§3.3)

/// The app's second private-symbol group, and its only route to the one question §3.3 asks:
/// **is the Space *currently showing* on display X a fullscreen Space.** Every obvious
/// alternative is wrong, and each was established by observation rather than inference:
///
/// - `collectionBehavior` cannot express it. Measured 2026-08-09 against a genuinely
///   fullscreen window on the 1920×1080 display: `[.canJoinAllSpaces, .stationary,
///   .ignoresCycle]` leaves the bar **visible** over fullscreen, and so does that list **plus
///   `.fullScreenPrimary`** — Apple's *documented* opt-out, which is not one.
/// - `"AXFullScreen"` (already in this codebase, finding 72) answers a *different* question.
///   "This window is a fullscreen window" stays true after the user switches that display to
///   another Space, where the bar **must** show. Reusing it would hide the bar over an
///   ordinary desktop.
///
/// Three shipping bars reach for three private routes and none for a public one: Ice uses
/// `CGSSpaceGetType`, SketchyBar `SLSSpaceGetType(…) != 4`, AltTab a space-type mask.
///
/// **PLAN §3.3 names one symbol; three are required, and that is a plan defect not a
/// preference.** `CGSSpaceGetType` takes a Space id, and there is no public way to get the id
/// of the Space showing on a *given display* — that needs `CGSManagedDisplayGetCurrentSpace`,
/// which needs a connection from `CGSMainConnectionID`. All three resolve on macOS 26.5.
private typealias CGSConnectionID = Int32
private typealias CGSSpaceID = UInt64
private typealias CGSMainConnectionIDFn = @convention(c) () -> CGSConnectionID
private typealias CGSManagedDisplayGetCurrentSpaceFn =
    @convention(c) (CGSConnectionID, CFString) -> CGSSpaceID
private typealias CGSSpaceGetTypeFn = @convention(c) (CGSConnectionID, CGSSpaceID) -> Int32

/// Measured, not inferred: with one window fullscreen on one of three displays, that
/// display's current Space reported **4** and the other two reported 0; exiting fullscreen
/// returned it to 0. Matches all three prior-art apps.
private let cgsSpaceTypeFullscreen: Int32 = 4

private struct CGSSpaceQuery {
    /// Called per pass rather than cached: a connection id read before AppKit has one would
    /// be 0 forever, and 0 fails *closed* (no Space id, so nothing is ever hidden) — which
    /// would silently disable the feature for the process lifetime.
    let mainConnection: CGSMainConnectionIDFn
    let currentSpace: CGSManagedDisplayGetCurrentSpaceFn
    let spaceType: CGSSpaceGetTypeFn
}

/// Resolved once, the same shape as `_AXUIElementGetWindow`. `@convention(c)` function types
/// are Sendable (SE-0302), so this global needs no concurrency annotation.
private let cgsSpaceQuery: CGSSpaceQuery? = {
    guard let handle = dlopen(nil, RTLD_LAZY),
          let connection = dlsym(handle, "CGSMainConnectionID"),
          let current = dlsym(handle, "CGSManagedDisplayGetCurrentSpace"),
          let type = dlsym(handle, "CGSSpaceGetType")
    else { return nil }
    return CGSSpaceQuery(
        mainConnection: unsafeBitCast(connection, to: CGSMainConnectionIDFn.self),
        currentSpace: unsafeBitCast(current, to: CGSManagedDisplayGetCurrentSpaceFn.self),
        spaceType: unsafeBitCast(type, to: CGSSpaceGetTypeFn.self)
    )
}()

/// §3.3's degradation policy, and it is **deliberately not** `_AXUIElementGetWindow`'s
/// (finding 88). If these symbols go, exactly one cosmetic feature degrades — the bar stays
/// visible over fullscreen, which is the status quo the user has lived with — so the caller
/// logs once, sets a flag, and never retries. Routing this through `.identityUnavailable`
/// "so both private symbols behave the same" would take the whole app down over a cosmetic
/// problem. That refactor is the obvious wrong move; do not make it.
var cgsSpaceTypeAvailable: Bool { cgsSpaceQuery != nil }

/// Which of these displays is currently showing a fullscreen Space.
///
/// **Every failure direction returns "not fullscreen"** — symbols missing, no display UUID,
/// Space id 0 — because a bar that vanishes over an ordinary desktop is a far worse bug than
/// a bar that shows over fullscreen content.
func fullscreenSpaceDisplays(_ displays: Set<DisplayNumber>) -> Set<DisplayNumber> {
    guard !displays.isEmpty, let query = cgsSpaceQuery else { return [] }
    let connection = query.mainConnection()
    return displays.filter { id in
        // `CGDisplayCreateUUIDFromDisplayID` is the public half: the CGS call is keyed by the
        // display's UUID string, not by its `CGDirectDisplayID`.
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let name = CFUUIDCreateString(nil, uuid)
        else { return false }
        let space = query.currentSpace(connection, name)
        return space != 0 && query.spaceType(connection, space) == cgsSpaceTypeFullscreen
    }
}

/// Displays are enumerated through `NSScreen` but measured with `CGDisplayBounds`, which
/// is deliberate on both halves:
///
/// - §3.2 says intersect with `screen.frame`, but `NSScreen.frame` is bottom-left origin
///   while `kCGWindowBounds` is top-left. `CGDisplayBounds` is already in the window
///   list's coordinate space, so there is no flip to get the sign wrong on.
/// - `CGGetActiveDisplayList` — the obvious enumerator — returns **zero displays** in a
///   process with no window-server GUI connection (measured: it reports success with
///   count 0 while `CGMainDisplayID` still answers). Zero displays means zero tags, which
///   means no window is ever on-screen: I1's failure mode through a new door. Hence the
///   `NSScreen` enumeration plus a main-display floor that can never be empty.
@MainActor
func activeDisplayFrames() -> [DisplayFrame] {
    let key = NSDeviceDescriptionKey("NSScreenNumber")
    let ids = NSScreen.screens.compactMap { number($0.deviceDescription[key])?.uint32Value }
    return (ids.isEmpty ? [CGMainDisplayID()] : ids).map { id in
        let bounds = CGDisplayBounds(id)
        return DisplayFrame(
            id: id,
            bounds: Rect(x: bounds.origin.x, y: bounds.origin.y,
                         width: bounds.width, height: bounds.height)
        )
    }
}
