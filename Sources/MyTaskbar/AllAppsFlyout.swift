import AppKit
import os

/// All Apps keeps the scanned folder tree. Each visible folder level wraps into columns; hovering
/// a folder adds its children to the right. If the parent and child cannot fit beside Start, the
/// child takes the panel with a Back button instead. The finish uses the Start menu's native colors.
@MainActor
final class AllAppsFlyout: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowHeight = StartLayout.rowHeight
    private static let pad: CGFloat = 6
    private static let backHeight: CGFloat = 32
    private static let font = NSFont.systemFont(ofSize: 12)
    private static let log = Logger(subsystem: "io.gitlab.dave3991.mytaskbar", category: "start")

    private struct ColumnSpec {
        let nodes: [AppMenuNode]
        let level: Int
        let offset: Int
        let width: CGFloat
    }

    private struct Column {
        let table: AllAppsTableView
        let nodes: [AppMenuNode]
        let level: Int
        let offset: Int
    }

    private let panel = AllAppsPanel(
        contentRect: NSRect(x: 0, y: 0, width: 250, height: 200),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let scroll = NSScrollView(frame: .zero)
    private let columnsView = AllAppsColumnsView(frame: .zero)
    private let backButton = NSButton(title: "‹ Back", target: nil, action: nil)
    private var columns: [Column] = []
    private var rootNodes: [AppMenuNode] = []
    private var activeGroups: [Int] = []
    private var hovered: (level: Int, index: Int)?
    private var visibleFrame = NSRect.zero
    private var anchor = NSRect.zero
    private var startFrame = NSRect.zero
    private var onOpen: ((URL) -> Void)?
    private var onContextMenu: ((AppEntry) -> NSMenu?)?

    var isVisible: Bool { panel.isVisible }

    override init() {
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Row-to-row hover tracking needs mouseMoved events even while MyTaskbar is inactive.
        panel.acceptsMouseMovedEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.transient, .ignoresCycle]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 200))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.layer?.cornerRadius = 10
        content.layer?.masksToBounds = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = columnsView
        content.addSubview(scroll)
        backButton.bezelStyle = .rounded
        backButton.target = self
        backButton.action = #selector(goBack)
        backButton.isHidden = true
        content.addSubview(backButton)
        panel.contentView = content
    }

    func show(
        nodes: [AppMenuNode], anchor: NSRect, beside startMenuFrame: NSRect, on screen: NSScreen,
        onOpen: @escaping (URL) -> Void,
        onContextMenu: @escaping (AppEntry) -> NSMenu?
    ) {
        guard !panel.isVisible else { return }
        guard !nodes.isEmpty else {
            Self.log.notice("all-apps flyout: app tree is empty, not shown")
            return
        }
        rootNodes = nodes
        activeGroups = []
        hovered = nil
        self.anchor = anchor
        startFrame = startMenuFrame
        visibleFrame = screen.visibleFrame.insetBy(dx: 2, dy: 2)
        self.onOpen = onOpen
        self.onContextMenu = onContextMenu
        layoutColumns()
        panel.orderFrontRegardless()
    }

    func close() {
        panel.orderOut(nil)
        for view in columnsView.subviews { view.removeFromSuperview() }
        columns.removeAll()
        rootNodes = []
        activeGroups = []
        hovered = nil
        onOpen = nil
        onContextMenu = nil
    }

    func contains(_ point: NSPoint) -> Bool { panel.isVisible && panel.frame.contains(point) }

    /// Enough room for the longest name, icon and folder chevron. Very long names can only be
    /// shortened when the screen itself is too narrow; there is no arbitrary 180-pt text limit.
    private func columnWidth(for nodes: [AppMenuNode]) -> CGFloat {
        let longest = nodes.map {
            NSString(string: $0.name).size(withAttributes: [.font: Self.font]).width
        }.max() ?? 0
        return min(max(240, ceil(longest + 60)), max(1, visibleFrame.width - 2 * Self.pad))
    }

    private func levels() -> [[AppMenuNode]] {
        var result = [rootNodes]
        for index in activeGroups {
            guard index < result[result.count - 1].count,
                  case .group(_, let children) = result[result.count - 1][index]
            else { break }
            result.append(children)
        }
        return result
    }

    private func layoutColumns() {
        let allLevels = levels()
        let rightSpace = max(0, visibleFrame.maxX - startFrame.maxX + 1)
        let leftSpace = max(0, startFrame.minX - visibleFrame.minX + 1)
        let fullRows = max(1, Int((visibleFrame.height - 2 * Self.pad) / Self.rowHeight))
        let fullWidth = 2 * Self.pad + allLevels.reduce(CGFloat.zero) { total, nodes in
            total + CGFloat((nodes.count + fullRows - 1) / fullRows) * columnWidth(for: nodes)
        }
        let toRight = fullWidth <= rightSpace || (fullWidth > leftSpace && rightSpace >= leftSpace)
        let sideSpace = toRight ? rightSpace : leftSpace
        // Prefer shifting over Start to introducing a scrollbar when the complete list fits on
        // the display but not entirely beside the Start panel. The position clamp below keeps
        // every column visible; Escape or the Start button still closes the flyout.
        let budget = fullWidth <= visibleFrame.width ? max(sideSpace, fullWidth) : sideSpace

        // When even the full display cannot hold the parent and child, show the child with Back.
        let drillIn = allLevels.count > 1 && fullWidth > budget
        let shown = drillIn ? [allLevels[allLevels.count - 1]] : allLevels
        let firstLevel = drillIn ? allLevels.count - 1 : 0
        let header = drillIn ? Self.backHeight : 0
        let maxRows = max(1, Int((visibleFrame.height - 2 * Self.pad - header) / Self.rowHeight))
        let widths = shown.map(columnWidth(for:))
        let wanted = shown.map { ($0.count + maxRows - 1) / maxRows }
        let shownWidth = 2 * Self.pad + zip(widths, wanted).reduce(CGFloat.zero) {
            $0 + $1.0 * CGFloat($1.1)
        }
        let columnBudget = shownWidth <= visibleFrame.width ? max(sideSpace, shownWidth) : sideSpace
        var counts = Array(repeating: 1, count: shown.count)
        var used = 2 * Self.pad + widths.reduce(CGFloat.zero, +)
        // Give spare horizontal space to the levels with the most rows before allowing any
        // vertical overflow. The scroller is a last resort when the display cannot fit the tree.
        while let candidate = counts.indices
            .filter({ counts[$0] < wanted[$0] && used + widths[$0] <= columnBudget })
            .max(by: { (shown[$0].count + counts[$0] - 1) / counts[$0]
                     < (shown[$1].count + counts[$1] - 1) / counts[$1] }) {
            counts[candidate] += 1
            used += widths[candidate]
        }

        var descriptors: [ColumnSpec] = []
        var tallest = 0
        for (localLevel, nodes) in shown.enumerated() {
            let rows = max(1, (nodes.count + counts[localLevel] - 1) / counts[localLevel])
            let slices = appMenuColumns(nodes: nodes, rowsPerColumn: rows)
            for (part, slice) in slices.enumerated() {
                descriptors.append(ColumnSpec(nodes: slice, level: firstLevel + localLevel,
                                              offset: part * rows, width: widths[localLevel]))
                tallest = max(tallest, slice.count)
            }
        }
        let naturalWidth = 2 * Self.pad + descriptors.reduce(CGFloat.zero) { $0 + $1.width }
        let width = min(naturalWidth, visibleFrame.width)
        let height = min(visibleFrame.height, CGFloat(tallest) * Self.rowHeight + 2 * Self.pad + header)
        let desiredX = toRight ? startFrame.maxX - 1 : startFrame.minX - width + 1
        let originX = min(max(desiredX, visibleFrame.minX), visibleFrame.maxX - width)
        let originY = min(max(anchor.maxY - height, visibleFrame.minY), visibleFrame.maxY - height)

        rebuildColumns(descriptors)
        backButton.isHidden = !drillIn
        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: false)
        if let content = panel.contentView {
            content.frame = NSRect(origin: .zero, size: panel.frame.size)
            backButton.frame = NSRect(x: Self.pad, y: height - header,
                                      width: min(170, width - 2 * Self.pad), height: header)
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: height - header)
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        updateHighlights()
        Self.log.notice("all-apps flyout: \(self.rootNodes.count, privacy: .public) top-level rows, \(descriptors.count, privacy: .public) columns")
    }

    private func rebuildColumns(_ descriptors: [ColumnSpec]) {
        for view in columnsView.subviews { view.removeFromSuperview() }
        columns.removeAll()
        var originX = Self.pad
        for descriptor in descriptors {
            let table = AllAppsTableView(frame: NSRect(
                x: originX, y: Self.pad, width: descriptor.width,
                height: CGFloat(descriptor.nodes.count) * Self.rowHeight))
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("all-apps.column"))
            column.width = descriptor.width
            table.addTableColumn(column)
            table.headerView = nil
            table.rowHeight = Self.rowHeight
            table.style = .plain
            table.backgroundColor = .clear
            table.selectionHighlightStyle = .regular
            table.columnAutoresizingStyle = .noColumnAutoresizing
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.action = #selector(rowClicked(_:))
            table.setDraggingSourceOperationMask(.copy, forLocal: true)
            table.menuForRow = { [weak self, weak table] row in
                guard let self, let table, let node = self.node(for: table, row: row),
                      case .app(let app) = node else { return nil }
                return self.onContextMenu?(app)
            }
            table.onHover = { [weak self, weak table] row in
                guard let self, let table, let column = self.columns.first(where: { $0.table === table })
                else { return }
                self.hover(level: column.level, index: column.offset + row)
            }
            table.onLeave = { [weak self, weak table] in
                guard let self, let table, self.columns.contains(where: { $0.table === table })
                else { return }
                self.hovered = nil
                self.updateHighlights()
            }
            columns.append(Column(table: table, nodes: descriptor.nodes, level: descriptor.level,
                                  offset: descriptor.offset))
            columnsView.addSubview(table)
            table.reloadData()
            originX += descriptor.width
        }
        columnsView.frame = NSRect(x: 0, y: 0, width: originX + Self.pad,
                                   height: CGFloat(descriptors.map { $0.nodes.count }.max() ?? 0)
                                       * Self.rowHeight + 2 * Self.pad)
    }

    private func node(for table: NSTableView, row: Int) -> AppMenuNode? {
        guard let column = columns.first(where: { $0.table === table }),
              row >= 0, row < column.nodes.count else { return nil }
        return column.nodes[row]
    }

    private func hover(level: Int, index: Int) {
        let current = levels()
        guard level < current.count, index >= 0, index < current[level].count else { return }
        hovered = (level, index)
        var newPath = Array(activeGroups.prefix(level))
        if case .group = current[level][index] { newPath.append(index) }
        if newPath != activeGroups {
            activeGroups = newPath
            layoutColumns()
        } else {
            updateHighlights()
        }
    }

    private func updateHighlights() {
        for column in columns {
            let index = hovered?.level == column.level ? hovered?.index :
                (column.level < activeGroups.count ? activeGroups[column.level] : nil)
            if let index, column.offset <= index, index < column.offset + column.nodes.count {
                column.table.selectRowIndexes(IndexSet(integer: index - column.offset),
                                               byExtendingSelection: false)
            } else {
                column.table.deselectAll(nil)
            }
        }
    }

    @objc private func rowClicked(_ sender: NSTableView) {
        guard let column = columns.first(where: { $0.table === sender }),
              let node = node(for: sender, row: sender.clickedRow) else { return }
        switch node {
        case .app(let app): onOpen?(app.url)
        case .group: hover(level: column.level, index: column.offset + sender.clickedRow)
        }
    }

    @objc private func goBack() {
        guard !activeGroups.isEmpty else { return }
        activeGroups.removeLast()
        hovered = nil
        layoutColumns()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        columns.first(where: { $0.table === tableView })?.nodes.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let node = node(for: tableView, row: row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("all-apps.cell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? AllAppsCellView
            ?? AllAppsCellView(identifier: id)
        cell.configure(node: node)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        AllAppsHighlightRowView()
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let node = node(for: tableView, row: row), case .app(let app) = node else { return nil }
        return app.url as NSURL
    }
}

@MainActor
private final class AllAppsTableView: NSTableView {
    var menuForRow: ((Int) -> NSMenu?)?
    var onHover: ((Int) -> Void)?
    var onLeave: (() -> Void)?
    private var area: NSTrackingArea?
    private var lastRow = -1

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
        area = tracking
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row != lastRow else { return }
        lastRow = row
        onHover?(row)
    }
    override func mouseExited(with event: NSEvent) {
        lastRow = -1
        onLeave?()
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? menuForRow?(row) : nil
    }
}

@MainActor
private final class AllAppsHighlightRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.unemphasizedSelectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 4, yRadius: 4).fill()
    }
}

@MainActor
private final class AllAppsCellView: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let chevron = NSTextField(labelWithString: "›")
    private var isFolder = false

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingMiddle
        chevron.font = .systemFont(ofSize: 14)
        chevron.textColor = .secondaryLabelColor
        addSubview(icon)
        addSubview(label)
        addSubview(chevron)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func configure(node: AppMenuNode) {
        label.stringValue = node.name
        label.textColor = .labelColor
        switch node {
        case .app(let app):
            isFolder = false
            icon.image = NSWorkspace.shared.icon(forFile: app.url.path)
        case .group:
            isFolder = true
            icon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")
        }
        chevron.isHidden = !isFolder
        needsLayout = true
    }

    override func layout() {
        icon.frame = NSRect(x: 6, y: bounds.midY - 8, width: 16, height: 16)
        label.frame = NSRect(x: 30, y: bounds.midY - 9,
                             width: max(0, bounds.width - (isFolder ? 51 : 38)), height: 18)
        chevron.frame = NSRect(x: bounds.maxX - 19, y: bounds.midY - 10, width: 12, height: 20)
    }
}

@MainActor
private final class AllAppsColumnsView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class AllAppsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
