import AppKit

// ponytail: a menu-bar status item with Quit, the window model, and the bars. Nothing else
// belongs here — placement, drawing and clicks all live in BarController.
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

        let menu = NSMenu()
        menu.addItem(
            NSMenuItem(
                title: "Quit",
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"
            )
        )
        statusItem.menu = menu
    }
}
