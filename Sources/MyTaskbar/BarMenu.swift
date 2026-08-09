import Foundation

/// One entry in the right-click menu. `.separator` is a case rather than a second type so a
/// whole menu is one `Equatable` array — the `barItems` shape, assertable without AppKit.
enum WindowMenuAction: Equatable {
    case minimize
    case restore
    case close
    case fullScreen
    case separator
    case hideApp
    case quitApp
    case restartTaskbar
    case quitTaskbar

    /// **The three window actions name the window; the two app actions name the app.** User
    /// request, and the split in the labels is the split in what the actions do: `Minimize Finder`
    /// with three Finder windows open reads as "minimize the app", which is not what the row does —
    /// it minimizes the one window that was right-clicked.
    ///
    /// **Recomputed every time a menu opens, and deliberately not cached.** Titles change under us:
    /// iTerm2's window title carries an animating spinner and rewrites itself about once a second
    /// (§6.10), so a cached label would be stale on the one app that changes most. Nothing is bound
    /// to the string — `MenuCommand` carries the wid — so a title that changes between the menu
    /// opening and the user picking a row cannot make that row act on a different window.
    func title(appName: String, windowTitle: String) -> String {
        switch self {
        case .minimize: return "Minimize\(quotedWindow(windowTitle, appName))"
        case .restore: return "Restore\(quotedWindow(windowTitle, appName))"
        case .close: return "Close\(quotedWindow(windowTitle, appName))"
        // §9: the button route cannot *report* fullscreen state, so the **verb** stays static. Do
        // not "improve" it to "Exit Full Screen" — that needs the undocumented `"AXFullScreen"`
        // attribute back, and `kAXFullScreenAttribute` does not exist (verified: `cannot find
        // 'kAXFullScreenAttribute' in scope`). Naming the window is orthogonal to that and safe:
        // it says which window the toggle applies to, not which way it will go.
        case .fullScreen: return "Full Screen\(quotedWindow(windowTitle, appName))"
        case .separator: return ""
        case .hideApp: return "Hide \(appName)"
        // Quit, never Force Quit — §9 leaves the data-loss action out deliberately.
        case .quitApp: return "Quit \(appName)"
        case .restartTaskbar: return "Restart MyTaskbar"
        case .quitTaskbar: return "Quit MyTaskbar"
        }
    }
}

/// The window's name as a menu label fragment: curly-quoted, middle-truncated, and carrying **its
/// own leading space** so the degenerate case degrades to a bare `Minimize` rather than to
/// `Minimize “”` or a row with a trailing space.
///
/// U+201C / U+201D, spelled as escapes so the requirement is greppable and cannot be quietly
/// "corrected" to ASCII quotes by an editor. This is the macOS convention — Finder's
/// `Compress “file”` — and straight quotes read as code in a menu.
///
/// finding 38 already resolves an empty AX title to the app name one layer up (Slack and every
/// other Electron window arrive here as `Slack`), so the fallback below is the belt to that
/// braces: only a window with no name *and* an app with no name loses the quoted part entirely,
/// which is a state no real item reaches — `BarItem.title` is never empty for a window row.
private func quotedWindow(_ windowTitle: String, _ appName: String) -> String {
    let name = windowTitle.isEmpty ? appName : windowTitle
    guard !name.isEmpty else { return "" }
    return " \u{201C}\(middleTruncated(name))\u{201D}"
}

/// Middle-truncated to `limit` characters **including the ellipsis**, because the end of a real
/// title is usually the part that distinguishes it: this machine's own windows include
/// `Riverbit – API.Clie…` and `#error-awful-arch…`, and head-truncation would leave several menu
/// rows reading identically. 40 keeps the longest window row about as wide as `Restart MyTaskbar`
/// plus a word, so one absurd title cannot set the width of the whole menu.
func middleTruncated(_ text: String, limit: Int = 40) -> String {
    guard text.count > limit else { return text }
    let head = (limit - 1) / 2
    return "\(text.prefix(head))\u{2026}\(text.suffix(limit - 1 - head))"
}

/// What a picked item does, carried **on the item** rather than in a controller property.
/// A menu can outlive the state that built it (finding 74: the window may die while the menu
/// is open), so the target travels with the item and a second right-click cannot make a still
/// open menu act on the newer target.
struct MenuCommand {
    let action: WindowMenuAction
    let wid: WindowNumber
    let pid: pid_t
}

/// §9's menu contents as a pure function of what the AX probe found. It takes booleans, not
/// AX handles — I6's reasoning applied to the menu: the whole branch table is assertable with
/// no running app, and it cannot read AX even by mistake because it has nothing to read with.
///
/// `kind == nil` is empty bar space. `.grantAccess` and `.disabled` are right-clickable too
/// and both carry `pid: 0`, so they take the same branch (finding 73); leaving that
/// unspecified is the shape that produced findings 29 and 51 on the click path.
/// finding 83: `Restart MyTaskbar` closes every menu; `Quit MyTaskbar` appears **only in menus
/// that do not already contain a `Quit <other app>`.** A window menu ending in `Quit TextEdit`
/// with `Quit MyTaskbar` three rows below is the adjacency hazard that got Force Quit cut, and
/// Quit stays reachable from the always-present status item. The old "empty bar space only"
/// placement was **unreachable**: measured `slot=133` at 24 items means the 3200 px bar is
/// packed edge to edge, so there is no empty space to right-click.
func contextMenuActions(
    kind: BarItem.Kind?,
    hasWindowElement: Bool,
    isMinimized: Bool,
    hasMinimizeButton: Bool,
    hasCloseButton: Bool,
    hasFullScreenButton: Bool
) -> [WindowMenuAction] {
    // No leading separator here: with nothing above them these two are the whole menu, and a
    // separator in the first row draws as a stray blank line.
    guard let kind, case .window = kind else { return [.restartTaskbar, .quitTaskbar] }
    // §3.2: an Electron window has no AX element at all. App-level only, rather than window
    // items that would silently do nothing — the same degradation rule as the click path.
    guard hasWindowElement else { return [.hideApp, .quitApp, .separator, .restartTaskbar] }
    var actions: [WindowMenuAction] = []
    // finding 80: gated on the *button*, exactly like Full Screen below. Measured on TextEdit's
    // `Open` panel: `axSet(kAXMinimized, true)` **returns success and the panel does not
    // minimize**, so the setter's own answer cannot be the gate. `kAXMinimizeButtonAttribute`
    // is a structural fact and is absent there (-25212), while a real document window has it
    // whether it is minimized or not — which is what keeps Restore on every minimized window.
    if hasMinimizeButton { actions.append(isMinimized ? .restore : .minimize) }
    // Gated for the same measured reason as Minimize: TextEdit's `Open` panel reports
    // `kAXCloseButtonAttribute` absent (-25212), so `Close` there is a provable no-op — the
    // press helper has nothing to press and returns silently.
    if hasCloseButton { actions.append(.close) }
    // Hidden, not disabled, when the app exposes no fullscreen button: a documented
    // attribute check standing in for the state read the SDK does not offer.
    if hasFullScreenButton { actions.append(.fullScreen) }
    // A window that exposes *no* buttons contributes no rows, and then the leading separator
    // would draw as a stray blank first line — same reason the non-window branch has none.
    // Gating Close is what made this reachable: before it, `.close` was always present.
    let appBlock: [WindowMenuAction] = [.hideApp, .quitApp, .separator, .restartTaskbar]
    return actions.isEmpty ? appBlock : actions + [.separator] + appBlock
}
