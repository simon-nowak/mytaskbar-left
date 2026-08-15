import AppKit
import os

/// §12 (M5) — the Start button and its two-column menu.
///
/// **The button is a sibling of `BarView` inside the same `BarPanel`, not a panel of its own.**
/// One panel per display is a rule with a lifecycle attached to it — ordering, `orderOut` on
/// unplug, the fullscreen alpha, mouse suppression, resurrection on replug — all of it centralised
/// in `BarController.place()`. A second panel would be a second copy of that. Splitting the
/// panel's *content* instead costs one container view and leaves `BarView` addressing its own
/// bounds from zero, which is what keeps `BarLayout`'s hit-testing and M4's drop arithmetic
/// exactly as they were.
///
/// The left column follows Windows 7 rather than XP: pinned apps on top, most-used below, and the
/// full list behind an `All Apps` row that flies out on hover (that part is XP's). The right
/// column is folders throughout.
enum StartLayout {
    /// Dots only, no label — the button is 44 pt instead of the 76 a label needs, and every point
    /// saved here is a point the bar gets back. The tooltip carries the word "Start".
    static let buttonWidth: CGFloat = 44
    static let menuWidth: CGFloat = 500
    static let menuHeight: CGFloat = 420
    static let pad: CGFloat = 10
    static let leftWidth: CGFloat = 260
    static let rightWidth: CGFloat = 210
    static let rowHeight: CGFloat = 24
    static let footerHeight: CGFloat = 26
    /// The pinned area grows with its contents up to this, so an empty one costs a single row
    /// rather than a fixed block of nothing.
    static let maxPinnedRows = 6
    static let mostUsedLimit = 16
}

/// The button: three traffic lights, drawn rather than an `NSButton` for the same reason the bar
/// is drawn — a 30 pt strip with one hover state has no control behaviour worth inheriting.
///
/// The dots keep their colours in every state, including while the menu is open over the accent
/// fill. A monochrome version was the obvious "correct" choice and it reads as a disabled control.
@MainActor
final class StartButtonView: NSView {
    var onPress: (() -> Void)?
    var isOn = false {
        didSet { if isOn != oldValue { needsDisplay = true } }
    }
    private var hovered = false {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }
    private var hoverArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The only place the word appears now that the label is gone.
        toolTip = "Start"
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// I4's structural half, and it must be repeated here: the override on `BarView` protects
    /// `BarView` only. Without it the first click on the button while another app is frontmost is
    /// swallowed as an activation click, and the menu would need two clicks every time the user
    /// comes from another app — which is every time.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        // `.activeAlways` for the same reason as the bar's: MyTaskbar is never the active
        // application, so any other option delivers nothing, ever.
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    // Mouse **down**, like every real menu: a Start button that waited for mouse-up would feel
    // half a beat slower than the one it is imitating.
    override func mouseDown(with event: NSEvent) { onPress?() }

    override func draw(_ dirtyRect: NSRect) {
        let chip = bounds.insetBy(dx: 1, dy: 3)
        // Same semantic-colour rule as the bar (§11a): no hand-composited alpha anywhere, so both
        // appearances work for free and finding 40's theme trigger keeps applying.
        let fill: NSColor =
            isOn ? .selectedContentBackgroundColor
            : hovered ? .unemphasizedSelectedContentBackgroundColor
            : .controlColor
        fill.setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()

        let dot: CGFloat = 8
        let gap: CGFloat = 4
        var x = chip.midX - (3 * dot + 2 * gap) / 2
        for colour in [NSColor.systemRed, .systemYellow, .systemGreen] {
            colour.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: chip.midY - dot / 2, width: dot, height: dot)).fill()
            x += dot + gap
        }
    }
}

/// The panel's content on a display that shows the button: Start on the left, bar on the right.
/// On every other display the button is hidden and the bar gets the whole width, which is why
/// `showsStart` is a property rather than two different panel types.
@MainActor
final class BarContentView: NSView {
    let start = StartButtonView(frame: .zero)
    let bar = BarView(frame: .zero)
    var showsStart = false {
        didSet { if showsStart != oldValue { layout() } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // **The button goes in ABOVE the bar, and this order is load-bearing — measured, after the
        // button spent an afternoon drawing nothing at all.** `BarView` reports `isOpaque = true`
        // (deliberately: §6.10 depends on it, or AppKit widens every dirty rect into "redraw what
        // is behind you too"). With the button added *first*, its `draw` was called with correct
        // bounds, on a non-hidden view, correctly framed and parented — and none of its pixels ever
        // reached the screen, because AppKit skips compositing a sibling that sits under an opaque
        // one. **Their frames do not even overlap**, which is what makes this so hard to see: a
        // 10000×10000 magenta fill from inside `draw` was invisible below the bar and covered the
        // whole display above it. Do not "tidy" this back into declaration order.
        addSubview(bar)
        addSubview(start)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    /// The panel resizes its content view directly — a display's width changes on every
    /// resolution change — and manual layout gets no automatic pass out of that. Without this the
    /// bar keeps the old width and draws its last item into empty space.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layout()
    }

    override func layout() {
        let width = showsStart ? StartLayout.buttonWidth : 0
        start.isHidden = !showsStart
        start.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        // The bar's own origin stays 0 in its own coordinates — that is the entire point of the
        // container. `BarView.update` already forces a full redraw when its width changes.
        bar.frame = NSRect(
            x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
    }
}

/// Key-capable and cancellable, which the bar panel deliberately is not: a menu that cannot become
/// key cannot be dismissed with Escape and cannot be navigated with the arrow keys.
/// `.nonactivatingPanel` keeps I4 intact — becoming key does not make MyTaskbar the active app.
@MainActor
final class StartPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// A table that offers a per-row context menu. Subclassed rather than given a delegate hook
/// because `menu(for:)` is the only AppKit seam that knows which row the cursor is over at the
/// moment of the right-click.
@MainActor
final class RowMenuTableView: NSTableView {
    var menuForRow: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        return menuForRow?(row)
    }
}

/// A view that reports the cursor arriving. Two of these drive the flyout: entering `All Apps`
/// opens it, entering the lists above closes it — which is exactly XP's behaviour and is why the
/// flyout needs no timer to decide it has been abandoned (I2).
@MainActor
class HoverView: NSView {
    var onEnter: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let new = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(new)
        area = new
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
}

/// The `All Apps ▸` row. Drawn like a menu row rather than made an `NSButton`, so it can carry the
/// hover highlight that tells the user the flyout is about to appear.
@MainActor
final class AllAppsRowView: HoverView {
    var onClick: (() -> Void)?
    private var hovered = false {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        NSString(string: "All Apps").draw(
            at: NSPoint(x: 6, y: bounds.midY - 8), withAttributes: attributes)
        NSString(string: "\u{203A}").draw(
            at: NSPoint(x: bounds.maxX - 14, y: bounds.midY - 9), withAttributes: attributes)
    }
}

/// One app row inside the All Apps tree, as a **custom menu-item view** rather than a plain
/// `NSMenuItem`.
///
/// The reason is measured, not stylistic: `NSMenu` runs its own tracking loop that consumes events
/// before `NSApp.sendEvent`, so `NSEvent.addLocalMonitorForEvents` never sees a right-click inside
/// a menu (verified — the monitor did not fire once), and `NSMenuItem` has no context-menu hook of
/// its own. A view inside the item is the one place AppKit still delivers mouse events, so it is
/// the only way a right-click on a row in the tree can mean anything.
///
/// What it costs, stated plainly: this row draws its own highlight and its own hover tracking, and
/// AppKit's type-select and arrow-key navigation do not apply to custom views. Folder rows are
/// left as ordinary items, so the tree's structure still behaves natively.
@MainActor
final class AppMenuRowView: NSView {
    private let entry: AppEntry
    private let onOpen: (URL) -> Void
    private let onContext: (URL) -> Void
    private var hovered = false {
        didSet { if hovered != oldValue { needsDisplay = true } }
    }
    private var area: NSTrackingArea?

    init(entry: AppEntry, width: CGFloat, onOpen: @escaping (URL) -> Void,
         onContext: @escaping (URL) -> Void) {
        self.entry = entry
        self.onOpen = onOpen
        self.onContext = onContext
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let new = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(new)
        area = new
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseUp(with event: NSEvent) { onOpen(entry.url) }
    override func rightMouseDown(with event: NSEvent) { onContext(entry.url) }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.selectedContentBackgroundColor.setFill()
            bounds.insetBy(dx: 4, dy: 0).fill()
        }
        let icon = NSWorkspace.shared.icon(forFile: entry.url.path)
        icon.draw(in: NSRect(x: 20, y: bounds.midY - 8, width: 16, height: 16))
        NSString(string: entry.name).draw(
            at: NSPoint(x: 42, y: bounds.midY - 8),
            withAttributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .foregroundColor: hovered ? NSColor.selectedMenuItemTextColor : .labelColor,
            ])
    }
}

/// Owns the menu: its panel, its lists, the flyout, and the state that decides when it closes.
@MainActor
final class StartMenu: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    /// M5's persisted state, alongside M4's `barAppOrder`. Absolute paths, standardised on the way
    /// in — this app is not sandboxed, so a security-scoped bookmark would buy access it already
    /// has, at the price of resolution machinery on every launch.
    /// ponytail: a path does not survive the app or folder being renamed or moved; the row goes
    /// dim, or the pin stops launching, and the user re-adds it. Bookmark data is the upgrade if
    /// that ever actually happens.
    private static let foldersKey = "startFolders"
    private static let pinnedKey = "startPinned"
    private static let usageKey = "startUsage"

    private let panel = StartPanel(
        contentRect: NSRect(x: 0, y: 0, width: StartLayout.menuWidth, height: StartLayout.menuHeight),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let pinnedTable = RowMenuTableView()
    private let usedTable = RowMenuTableView()
    private let foldersTable = RowMenuTableView()
    private let lists = NSView(frame: .zero)
    private let allAppsRow = AllAppsRowView(frame: .zero)
    private let pinHint = NSTextField(labelWithString: "Drag apps here to pin")
    private var pinnedScroll = NSScrollView()
    private var usedScroll = NSScrollView()

    private var pinned: [String] = UserDefaults.standard.stringArray(forKey: StartMenu.pinnedKey) ?? []
    private var usage: [String: Int] =
        UserDefaults.standard.dictionary(forKey: StartMenu.usageKey) as? [String: Int] ?? [:]
    private var userAdded: [String] =
        UserDefaults.standard.stringArray(forKey: StartMenu.foldersKey) ?? []

    private var pinnedApps: [AppEntry] = []
    private var usedApps: [AppEntry] = []
    private var folders: [FolderEntry] = []
    /// Built the first time All Apps is opened and dropped when the menu closes: the directory
    /// scan is the one expensive thing here, and the common case — click Start, click a pinned app
    /// — must not pay for it.
    private var allAppsMenu: NSMenu?
    private var allAppsTracking = false
    private var actionMenuTracking = false
    private static let actionMenuID = NSUserInterfaceItemIdentifier("start.actions")
    private var clickMonitor: Any?
    private var rightClickedApp: URL?
    private var pendingRestart: (pid: pid_t, url: URL)?
    private let log = Logger(subsystem: "io.gitlab.dave3991.mytaskbar", category: "start")

    /// Set by `BarController` so the button can be drawn pressed while the menu is up.
    var onOpenChanged: ((Bool) -> Void)?

    var isOpen: Bool { panel.isVisible }

    override init() {
        super.init()
        buildPanel()
        // **The most-used ranking, and the only signal worth ranking on.** Counting launches made
        // *from this menu* would rank the apps the user already pinned; counting activations ranks
        // the apps they actually work in, however those were started. Notification-driven, so I2
        // holds — there is nothing here that wakes up on its own.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Restart's second half. Registered once rather than per restart: the handler returns
        // immediately unless a restart is actually pending, and a permanent subscription cannot
        // leak the way a per-request one can when the app never quits.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
    }

    // MARK: - Presentation

    /// `anchor` is the Start button in screen coordinates; the menu sits directly above its left
    /// edge, clamped into the visible frame. Computed from the anchor rather than from an assumed
    /// origin because a display's coordinates are routinely negative.
    func toggle(anchor: NSRect, on screen: NSScreen) {
        isOpen ? close() : open(anchor: anchor, on: screen)
    }

    func open(anchor: NSRect, on screen: NSScreen) {
        reloadLists()
        let visible = screen.visibleFrame
        let x = min(max(visible.minX, anchor.minX), visible.maxX - StartLayout.menuWidth)
        let y = min(anchor.maxY, visible.maxY - StartLayout.menuHeight)
        panel.setFrameOrigin(NSPoint(x: x, y: max(visible.minY, y)))
        panel.makeKeyAndOrderFront(nil)
        installClickMonitor()
        onOpenChanged?(true)
        log.notice(
            "start menu opened: \(self.pinnedApps.count, privacy: .public) pinned, \(self.usedApps.count, privacy: .public) most-used, \(self.folders.count, privacy: .public) folders"
        )
    }

    func close() {
        guard isOpen else { return }
        allAppsMenu?.cancelTracking()
        // Dropped rather than kept: an app installed since must show up next time.
        allAppsMenu = nil
        removeClickMonitor()
        panel.orderOut(nil)
        onOpenChanged?(false)
    }

    /// A click in **another application** — the one dismissal that no responder chain reports to a
    /// background app. `BarController` closes the menu on any gesture on the bar itself, Escape
    /// goes through `cancelOperation`, and this covers the rest.
    ///
    /// Event-driven, so I2 holds: no timer, and the monitor exists only while the menu is up.
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // **Never while one of our own menus is tracking.** A menu's tracking loop takes
                // the mouse outside the normal window routing, so a right-click on a row inside
                // the All Apps tree can reach this monitor as though it had landed in another
                // application — and closing here means the action menu never appears, because the
                // presentation loop checks `isOpen` first. Reported as "I right-click an app and
                // the whole thing disappears", and this guard is the whole of it.
                guard !self.allAppsTracking, !self.actionMenuTracking else { return }
                self.close()
            }
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    // MARK: - All Apps

    /// **XP's Programs tree, and it is an `NSMenu` because that is what an `NSMenu` is.** Folders
    /// become submenus that open on hover, arrow keys and type-select work, a list taller than the
    /// display scrolls itself, and dismissal is AppKit's problem — every one of which would be
    /// hand-rolled machinery in a panel of tables. The same call presents the bar's own right-click
    /// menus from this same non-activating panel, so it is a proven path here (I4 intact).
    ///
    /// ponytail: no hover-*close*. A tracking menu owns the mouse, so moving back into the lists
    /// cannot be noticed the way it was with a panel; the menu closes on a click, on Escape, or on
    /// picking something. That is native behaviour, and the alternative is re-implementing menu
    /// tracking.
    private func popUpAllApps() {
        // `popUp` is synchronous — it runs a tracking loop and returns when the menu is dismissed
        // — so this flag is what stops a second hover of the row, delivered while the first menu is
        // still up, from stacking another one on top of it.
        guard isOpen, !allAppsTracking else { return }
        let menu = allAppsMenu ?? buildAppMenu(scanAppMenu(roots: applicationRoots()))
        allAppsMenu = menu
        log.notice("all-apps menu: \(menu.numberOfItems, privacy: .public) rows at the top level")
        allAppsTracking = true
        // **The tree is re-shown after every context menu, and that loop is the feature.** A
        // right-click has to end the tree's tracking — AppKit will not present a second menu from
        // inside the first one's loop — so without this, right-clicking one app closes the whole
        // list and the user has to hover `All Apps` again to reach the next one. Each `popUp` is
        // synchronous, so "afterwards" is simply the next line.
        //
        // The two exits are the two things that should end the list: no right-click happened (the
        // user dismissed or launched something), or an action closed the Start menu underneath us
        // — Open, Restart, Quit, Show in Finder and Uninstall all do. Pin and Unpin deliberately do
        // not, so the tree comes back and a second app can be pinned without starting over.
        while true {
            rightClickedApp = nil
            // Top-left of the menu at the row's top-right corner, so it flies out to the side
            // exactly like the submenus inside it.
            menu.popUp(
                positioning: nil,
                at: NSPoint(x: allAppsRow.bounds.maxX, y: allAppsRow.bounds.maxY), in: allAppsRow)
            guard let url = rightClickedApp, isOpen else { break }
            appActionMenu(for: appEntry(path: url.path), isPinned: pinned.contains(url.path))
                .popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            guard isOpen else { break }
        }
        rightClickedApp = nil
        allAppsTracking = false
    }

    private func buildAppMenu(_ nodes: [AppMenuNode]) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        for node in nodes {
            switch node {
            case .app(let entry):
                let item = NSMenuItem()
                item.representedObject = entry.url
                item.view = AppMenuRowView(
                    entry: entry, width: 260,
                    onOpen: { [weak self] url in
                        self?.allAppsMenu?.cancelTracking()
                        self?.launch(url)
                    },
                    onContext: { [weak self] url in
                        // Recorded and deferred, never presented from here: a second menu opened
                        // inside the first one's tracking loop is a menu that cannot be dismissed.
                        // `popUpAllApps` presents it once `popUp` has returned.
                        self?.rightClickedApp = url
                        self?.allAppsMenu?.cancelTracking()
                    })
                menu.addItem(item)
            case .group(let name, let items):
                let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                item.submenu = buildAppMenu(items)
                menu.addItem(item)
            }
        }
        return menu
    }

    /// Icons for **the one submenu about to be shown**, not for all 162 apps at build time. Same
    /// rule the tables follow, and the same reason: `icon(forFile:)` is a LaunchServices round trip
    /// and a few hundred of them land between the hover and the menu appearing.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu.identifier != StartMenu.actionMenuID else {
            actionMenuTracking = true
            return
        }
        for item in menu.items where item.image == nil {
            if let url = item.representedObject as? URL {
                let icon = NSWorkspace.shared.icon(forFile: url.path)
                icon.size = NSSize(width: 16, height: 16)
                item.image = icon
            } else if item.submenu != nil {
                item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu.identifier == StartMenu.actionMenuID { actionMenuTracking = false }
    }

    // MARK: - Actions

    @objc private func appActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let url = app.bundleURL, app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        usage[url.standardizedFileURL.path, default: 0] += 1
        UserDefaults.standard.set(usage, forKey: StartMenu.usageKey)
    }

    private func launch(_ url: URL) {
        // Closed **first**: launching activates the other app, and a still-visible key panel would
        // be left floating over it.
        close()
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func appClicked(_ sender: Any?) {
        guard let table = sender as? NSTableView, let apps = entries(for: table) else { return }
        let row = table.clickedRow
        guard row >= 0, row < apps.count else { return }
        launch(apps[row].url)
    }

    @objc private func folderClicked(_ sender: Any?) {
        let row = foldersTable.clickedRow
        guard row >= 0, row < folders.count else { return }
        let folder = folders[row]
        close()
        guard folder.exists else {
            log.notice("start folder missing: \(folder.url.path, privacy: .private)")
            return
        }
        // **The whole of "reuse the existing Finder window".** Measured on macOS 26.5: opening a
        // folder Finder already shows raises that window and creates nothing; opening one it does
        // not show makes a window. Finder's own tab preference decides window-versus-tab, which is
        // the user's setting to make and not ours to defeat.
        NSWorkspace.shared.open(folder.url)
    }

    /// **I4's one sanctioned exception, and it is deliberate.** A file chooser that cannot come to
    /// the front is unusable, so this activates MyTaskbar — the only place in the app that does.
    /// It is safe where the invariant is aimed: I4 exists so that *clicking a taskbar button*
    /// never steals focus from the window being raised. This is a modal chooser the user asked for
    /// by name, and the panel that owns it is closed before it opens.
    @objc private func addFolderClicked(_ sender: Any?) {
        close()
        let chooser = NSOpenPanel()
        chooser.canChooseFiles = false
        chooser.canChooseDirectories = true
        chooser.allowsMultipleSelection = false
        chooser.prompt = "Add to Start"
        NSApp.activate()
        chooser.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, response == .OK, let url = chooser.url else { return }
                self.userAdded = folderPaths(adding: url.path, to: self.userAdded)
                UserDefaults.standard.set(self.userAdded, forKey: StartMenu.foldersKey)
                self.reloadLists()
            }
        }
    }

    private func pin(path: String, at index: Int) {
        pinned = pinnedPaths(adding: path, at: index, to: pinned)
        UserDefaults.standard.set(pinned, forKey: StartMenu.pinnedKey)
        reloadLists()
    }

    private func unpin(path: String) {
        pinned = pinnedPaths(removing: path, from: pinned)
        UserDefaults.standard.set(pinned, forKey: StartMenu.pinnedKey)
        reloadLists()
    }

    @objc private func pinClicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        pin(path: path, at: pinned.count)
    }

    @objc private func unpinClicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        unpin(path: path)
    }

    @objc private func removeFolderClicked(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        userAdded = folderPaths(removing: path, from: userAdded)
        UserDefaults.standard.set(userAdded, forKey: StartMenu.foldersKey)
        reloadLists()
    }

    // MARK: - State

    private func reloadLists() {
        pinnedApps = pinned.map(appEntry(path:))
        usedApps = mostUsedPaths(
            usage: usage, excluding: pinned, limit: StartLayout.mostUsedLimit
        ).map(appEntry(path:))
        folders = folderEntries(
            defaults: defaultFolderURLs(), userAdded: userAdded,
            exists: { FileManager.default.fileExists(atPath: $0) })
        pinHint.isHidden = !pinnedApps.isEmpty
        pinnedTable.reloadData()
        usedTable.reloadData()
        foldersTable.reloadData()
        layoutLeftColumn()
    }

    private func entries(for table: NSTableView) -> [AppEntry]? {
        switch table {
        case pinnedTable: return pinnedApps
        case usedTable: return usedApps
        default: return nil
        }
    }

    // MARK: - Tables

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries(for: tableView)?.count ?? folders.count
    }

    /// Icons are fetched **here**, per row AppKit actually asks for, and that is load-bearing:
    /// 153 `icon(forFile:)` calls up front would be paid on the main thread between the click and
    /// the menu appearing, which is exactly how a Start button comes to feel broken.
    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("start.cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? StartCellView
            ?? StartCellView(identifier: id)
        if let apps = entries(for: tableView) {
            guard row < apps.count else { return cell }
            cell.configure(title: apps[row].name, path: apps[row].url.path, dimmed: false)
        } else {
            guard row < folders.count else { return cell }
            cell.configure(
                title: folders[row].name, path: folders[row].url.path,
                dimmed: !folders[row].exists)
        }
        return cell
    }

    // MARK: - Drag to pin

    /// Every app list is a drag source, so an app can be pinned from the most-used list or from
    /// the flyout — and the payload is a plain file URL, which means **a `.app` dragged out of
    /// Finder pins too**, with no second code path.
    func tableView(
        _ tableView: NSTableView, pasteboardWriterForRow row: Int
    ) -> NSPasteboardWriting? {
        guard let apps = entries(for: tableView), row < apps.count else { return nil }
        return apps[row].url as NSURL
    }

    func tableView(
        _ tableView: NSTableView, validateDrop info: NSDraggingInfo,
        proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard tableView === pinnedTable, droppedApps(info).count > 0 else { return [] }
        // Always *between* rows: dropping "on" a row in a launcher would suggest the drop does
        // something to that app.
        tableView.setDropRow(row, dropOperation: .above)
        return .copy
    }

    func tableView(
        _ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
        row: Int, dropOperation: NSTableView.DropOperation
    ) -> Bool {
        let apps = droppedApps(info)
        guard tableView === pinnedTable, !apps.isEmpty else { return false }
        // Inserted in order, each after the last, so a multi-app drop keeps the order it was
        // dragged in rather than reversing.
        for (offset, url) in apps.enumerated() { pin(path: url.path, at: row + offset) }
        return true
    }

    private func droppedApps(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return urls.filter { $0.pathExtension == "app" }
    }

    // MARK: - Construction

    private func buildPanel() {
        style(panel)
        panel.onCancel = { [weak self] in self?.close() }

        let content = NSView(frame: NSRect(
            x: 0, y: 0, width: StartLayout.menuWidth, height: StartLayout.menuHeight))
        rounded(content)

        let pad = StartLayout.pad
        // Left column: the two lists live in their own container so that entering it — anywhere in
        // it — is what closes the flyout.
        lists.frame = NSRect(
            x: pad, y: pad + StartLayout.footerHeight + 4,
            width: StartLayout.leftWidth,
            height: StartLayout.menuHeight - 2 * pad - StartLayout.footerHeight - 4)
        pinnedScroll = scroller(for: configure(pinnedTable, action: #selector(appClicked(_:))))
        usedScroll = scroller(for: configure(usedTable, action: #selector(appClicked(_:))))
        pinnedTable.registerForDraggedTypes([.fileURL])
        pinHint.font = .systemFont(ofSize: 11)
        pinHint.textColor = .tertiaryLabelColor
        lists.addSubview(pinnedScroll)
        lists.addSubview(pinHint)
        lists.addSubview(usedScroll)
        content.addSubview(lists)

        allAppsRow.frame = NSRect(
            x: pad, y: pad, width: StartLayout.leftWidth, height: StartLayout.footerHeight)
        // Hover opens it, exactly like XP; the click is for anyone who does not know that.
        allAppsRow.onEnter = { [weak self] in self?.popUpAllApps() }
        allAppsRow.onClick = { [weak self] in self?.popUpAllApps() }
        content.addSubview(allAppsRow)

        let right = pad + StartLayout.leftWidth + pad
        let addTop = pad + StartLayout.footerHeight + 4
        let foldersScroll = scroller(for: configure(foldersTable, action: #selector(folderClicked(_:))))
        foldersScroll.frame = NSRect(
            x: right, y: addTop, width: StartLayout.rightWidth,
            height: StartLayout.menuHeight - 2 * pad - StartLayout.footerHeight - 4)
        content.addSubview(foldersScroll)

        let add = NSButton(
            title: "Add Folder…", target: self, action: #selector(addFolderClicked(_:)))
        add.bezelStyle = .rounded
        add.frame = NSRect(
            x: right, y: pad, width: StartLayout.rightWidth, height: StartLayout.footerHeight)
        content.addSubview(add)

        pinnedTable.menuForRow = { [weak self] row in
            guard let self, row < self.pinnedApps.count else { return nil }
            return self.appActionMenu(for: self.pinnedApps[row], isPinned: true)
        }
        usedTable.menuForRow = { [weak self] row in
            guard let self, row < self.usedApps.count else { return nil }
            return self.appActionMenu(for: self.usedApps[row], isPinned: false)
        }
        foldersTable.menuForRow = { [weak self] row in
            guard let self, row < self.folders.count, self.folders[row].isUserAdded else { return nil }
            let folder = self.folders[row]
            let item = NSMenuItem(
                title: "Remove \u{201C}\(middleTruncated(folder.name))\u{201D}",
                action: #selector(self.removeFolderClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = folder.url.path
            let menu = NSMenu()
            menu.addItem(item)
            return menu
        }
        panel.contentView = content
    }

    /// The pinned list grows with its contents and the most-used list takes what is left. Called
    /// on every pin change, because a fixed split would leave a block of nothing above a list that
    /// had room for it.
    private func layoutLeftColumn() {
        let rows = max(1, min(StartLayout.maxPinnedRows, pinnedApps.count))
        let pinnedHeight = CGFloat(rows) * StartLayout.rowHeight
        let width = lists.bounds.width
        pinnedScroll.frame = NSRect(
            x: 0, y: lists.bounds.height - pinnedHeight, width: width, height: pinnedHeight)
        pinHint.frame = NSRect(
            x: 6, y: lists.bounds.height - pinnedHeight + 4, width: width - 12, height: 16)
        usedScroll.frame = NSRect(
            x: 0, y: 0, width: width, height: max(0, lists.bounds.height - pinnedHeight - 6))
    }

    /// **What you can do with an app, built against what is true of it right now.** Rows that
    /// cannot work are not offered: Quit and Restart only exist while the app is running, and
    /// Move to Trash only where the file system will actually allow it — `/System/Applications` is
    /// protected by SIP and a `.app` owned by an installer is not ours to delete. An action that
    /// fails silently teaches the user the menu is a lie.
    private func appActionMenu(for app: AppEntry, isPinned: Bool) -> NSMenu {
        let menu = NSMenu()
        // Tagged so the shared delegate can tell this menu from the All Apps tree: one needs its
        // icons filled in as it opens, the other needs the click monitor held off while it is up.
        menu.identifier = StartMenu.actionMenuID
        menu.delegate = self
        // Required: with autoenabling on, AppKit re-enables items by validating their action, and
        // the disabled Trash row below would come back to life.
        menu.autoenablesItems = false
        let running = runningApp(for: app.url)
        menu.addItem(
            item(running == nil ? "Open" : "Bring to Front", #selector(openAppClicked(_:)), app))
        if running != nil {
            menu.addItem(item("Restart", #selector(restartAppClicked(_:)), app))
            menu.addItem(item("Quit", #selector(quitAppClicked(_:)), app))
        }
        menu.addItem(.separator())
        menu.addItem(
            isPinned
                ? item("Unpin from Start", #selector(unpinClicked(_:)), app)
                : item("Pin to Start", #selector(pinClicked(_:)), app))
        menu.addItem(item("Show in Finder", #selector(showInFinderClicked(_:)), app))
        if FileManager.default.isDeletableFile(atPath: app.url.path) {
            menu.addItem(.separator())
            let trash = item("Uninstall…", #selector(trashAppClicked(_:)), app)
            if running != nil {
                // Uninstalling a running app leaves a process with no bundle underneath it. The
                // reason lives in the title, because a disabled row with no explanation is worse
                // than one that is missing.
                trash.title = "Uninstall… (quit it first)"
                trash.isEnabled = false
            }
            menu.addItem(trash)
        }
        return menu
    }

    private func item(_ title: String, _ action: Selector, _ app: AppEntry) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = app.url
        return item
    }

    private func runningApp(for url: URL) -> NSRunningApplication? {
        let target = url.standardizedFileURL
        return NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.standardizedFileURL == target
        }
    }

    @objc private func openAppClicked(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        launch(url)
    }

    @objc private func quitAppClicked(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        close()
        // `terminate`, never `forceTerminate`: this is Quit, and the app gets its chance to ask
        // about unsaved work. The same call the bar's own Quit uses (§9).
        runningApp(for: url)?.terminate()
    }

    /// Quit, then relaunch **when the process is actually gone** — driven by the termination
    /// notification rather than by waiting for it, so I2 holds and a slow quit (an app with a
    /// sheet up, an app saving on exit) is not a race we lose.
    ///
    /// Selector-based observer with the target in a property, not a block: AppKit's `Notification`
    /// is not `Sendable`, and this is the same shape `BarController` uses for exactly that reason.
    ///
    /// ponytail: one restart in flight at a time. An app that refuses to quit leaves the request
    /// parked until the next one replaces it — it relaunches nothing and costs nothing.
    @objc private func restartAppClicked(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, let app = runningApp(for: url) else { return }
        close()
        pendingRestart = (pid: app.processIdentifier, url: url)
        app.terminate()
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let pending = pendingRestart,
              let gone = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              gone.processIdentifier == pending.pid
        else { return }
        pendingRestart = nil
        NSWorkspace.shared.openApplication(at: pending.url, configuration: .init())
        log.notice("restarted pid \(pending.pid, privacy: .public)")
    }

    @objc private func showInFinderClicked(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        close()
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// **The one destructive action in the whole app.** Three things make it safe enough to offer
    /// from a menu: everything goes to the **Trash** rather than being deleted, so a mistake is
    /// recoverable by anyone who can open a Finder window; the confirmation **lists every path**
    /// that will move, so a support folder the user does not recognise is a reason to cancel; and
    /// the candidate list itself is fenced to `~/Library` by `supportFiles` (read its rules before
    /// changing anything here).
    ///
    /// I4's chooser exception applies for the same reason it applies to Add Folder: an alert that
    /// cannot come to the front is not a confirmation.
    @objc private func trashAppClicked(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        close()
        let name = url.deletingPathExtension().lastPathComponent
        let leftovers = supportFiles(
            bundleID: Bundle(url: url)?.bundleIdentifier ?? "", appName: name,
            home: FileManager.default.homeDirectoryForCurrentUser,
            exists: { FileManager.default.fileExists(atPath: $0) })
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Uninstall \u{201C}\(name)\u{201D}?"
        alert.informativeText = ([
            "These move to the Trash, so you can put them back:",
            abbreviate(url),
        ] + leftovers.map(abbreviate)).joined(separator: "\n")
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var failures: [String] = []
        // The bundle first: if that fails there is no point trashing the app's settings, and
        // stopping leaves the installation intact rather than half-gone.
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            report("Could not uninstall \u{201C}\(name)\u{201D}.", error.localizedDescription)
            return
        }
        for leftover in leftovers {
            do { try FileManager.default.trashItem(at: leftover, resultingItemURL: nil) } catch {
                failures.append(abbreviate(leftover))
            }
        }
        // The app is gone, so its rows go with it — a pin pointing at a trashed bundle is a row
        // that launches nothing.
        pinned = pinnedPaths(removing: url.path, from: pinned)
        UserDefaults.standard.set(pinned, forKey: StartMenu.pinnedKey)
        usage.removeValue(forKey: url.standardizedFileURL.path)
        UserDefaults.standard.set(usage, forKey: StartMenu.usageKey)
        reloadLists()
        log.notice(
            "uninstalled an application plus \(leftovers.count - failures.count, privacy: .public) support items"
        )
        // Partial success is reported rather than swallowed: the app is gone but something of it
        // is still on disk, and only the user can decide whether that matters.
        if !failures.isEmpty {
            report(
                "\u{201C}\(name)\u{201D} was moved to the Trash.",
                "These could not be moved and are still on disk:\n"
                    + failures.joined(separator: "\n"))
        }
    }

    private func abbreviate(_ url: URL) -> String {
        url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    private func report(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.runModal()
    }

    private func menu(_ title: String, _ action: Selector, _ app: AppEntry) -> NSMenu {
        let item = NSMenuItem(
            title: "\(title) \u{201C}\(middleTruncated(app.name))\u{201D}", action: action,
            keyEquivalent: "")
        item.target = self
        item.representedObject = app.url.path
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    private func style(_ window: StartPanel) {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .popUpMenu
        // Not `.canJoinAllSpaces`, unlike the bar: a menu that follows the user to another Space is
        // a menu they did not open there. `BarController` closes it on the Space change.
        window.collectionBehavior = [.transient, .ignoresCycle]
    }

    private func rounded(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
    }

    private func configure(_ table: NSTableView, action: Selector) -> NSTableView {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("start.column"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = StartLayout.rowHeight
        table.style = .plain
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        // Single click, like a menu — `doubleAction` would be a file browser's idiom, not this one.
        table.action = action
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        return table
    }

    private func scroller(for table: NSTableView) -> NSScrollView {
        let scroll = NSScrollView(frame: .zero)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }
}

/// One row: icon plus label. A hand-built `NSTableCellView` rather than a nib, since the whole
/// project has no nibs and this is two subviews.
@MainActor
final class StartCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(icon)
        addSubview(label)
        imageView = icon
        textField = label
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func configure(title: String, path: String, dimmed: Bool) {
        label.stringValue = title
        // `secondaryLabelColor` and an icon fade, never a composited alpha — the same dimming rule
        // the bar arrived at the hard way (§11a).
        label.textColor = dimmed ? .secondaryLabelColor : .labelColor
        icon.image = NSWorkspace.shared.icon(forFile: path)
        icon.alphaValue = dimmed ? 0.5 : 1
        needsLayout = true
    }

    override func layout() {
        icon.frame = NSRect(x: 2, y: bounds.midY - 8, width: 16, height: 16)
        label.frame = NSRect(x: 24, y: bounds.midY - 9, width: bounds.width - 28, height: 18)
    }
}
