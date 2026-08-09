import AppKit

// ponytail: a menu-bar status item with Restart and Quit, the window model, and the bars. Nothing
// else belongs here — placement, drawing and clicks all live in BarController.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let windows = WindowCoordinator()
    private var bars: BarController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        windows.start()   // chunk 2: model + AX events. Sets `status` before anything draws.
        // Started second, and that order matters: the first render then already sees
        // `.untrusted` / `.identityUnavailable` and paints §5's single item instead of
        // three empty bars.
        bars = BarController(coordinator: windows)
        bars.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.title = "T"
        // Built after `bars` on purpose. The Restart row targets the one relaunch implementation,
        // so the menu cannot exist before its target does — and moving `bars` earlier to "fix"
        // that would undo the ordering above, which is the point of the ordering.
        statusItem.menu = statusItemMenu(bars)
    }
}

/// §9's third menu, with the plan's own reason for it: **the status item is the only entry point
/// that survives the bars failing to render at all**, which makes `Restart MyTaskbar` — the action
/// most likely to fix that state — the row that matters most here. It shipped with `Quit` only, so
/// the recovery path led to the recovery action in two menus out of three (the sibling of finding
/// 85: a table row nobody asserted).
///
/// **Built through `BarController.buildMenu`, so there is nothing here to get wrong.** The label
/// comes from `WindowMenuAction.restartTaskbar` and the click goes through `performMenuCommand` to
/// the single `restartSelf` — the identical route as every context menu's Restart. The rejected
/// alternative was a second `NSMenuItem` wired straight at the relaunch: that needs either an
/// `@objc` zero-argument action or a shim on this class, and neither buys anything the shared
/// builder doesn't already have. What it would lose is the copy-vs-call property — mutating the
/// shared dispatcher now fails this menu's test too.
///
/// A free function, like `contextMenuActions`, so the rows the user reads are assertable with no
/// running `NSApplication` and no menu bar. `wid: 0, pid: 0` are the no-window dummies `makeMenu`
/// already passes on its non-window branch, and `performMenuCommand` handles our own two actions
/// *before* its pid guard, so they are ignored rather than trusted.
///
/// `Quit` stays exactly as it shipped — responder-chain `terminate(_:)`, ⌘Q, and the short label
/// the menu bar has always shown — and Restart goes above it, matching the context menus' order.
@MainActor
func statusItemMenu(_ bars: BarController) -> NSMenu {
    let menu = bars.buildMenu([.restartTaskbar], appName: "", windowTitle: "", wid: 0, pid: 0)
    menu.addItem(
        NSMenuItem(
            title: "Quit",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
    )
    return menu
}
