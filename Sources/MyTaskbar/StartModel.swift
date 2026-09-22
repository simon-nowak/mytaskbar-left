import Foundation

/// §12 (M5) — everything the Start menu knows that is **not** AppKit, kept here so it can be
/// asserted without a running app. The split is CONTRIBUTING's layer rule applied to a new
/// feature: `StartMenu.swift` is allowed to touch NSPanel and NSWorkspace, this file is not.
///
/// Deliberately *not* routed through `WindowSource`. That seam exists so `WindowCoordinator` can
/// be driven without Accessibility; the Start menu reads the filesystem, which a test can supply
/// directly, and putting it behind the seam would grow the protocol every coordinator test has to
/// satisfy for a feature the coordinator never touches.

/// One launchable application, as the left column renders it.
struct AppEntry: Equatable {
    let name: String
    let url: URL
}

/// One row of the right column. `exists` is a *display* fact, not a filter: an entry whose folder
/// is missing stays on the list, dimmed. Dropping it silently is the failure mode that loses a
/// perfectly good external-volume folder because the volume happens to be unplugged today.
struct FolderEntry: Equatable {
    let name: String
    let url: URL
    let isUserAdded: Bool
    let exists: Bool
}

// MARK: - Applications

/// One row of the All Apps menu: an application, or a folder carrying its own rows. This is XP's
/// Programs tree, and the mapping is exact — a directory under `/Applications` becomes a submenu,
/// an `.app` becomes an item.
indirect enum AppMenuNode: Equatable {
    case app(AppEntry)
    case group(String, [AppMenuNode])

    var name: String {
        switch self {
        case .app(let entry): return entry.name
        case .group(let name, _): return name
        }
    }
}

/// Where macOS actually keeps applications. There is **no public API that enumerates installed
/// applications** — `NSWorkspace.urlsForApplications(toOpen:)` answers "who can open this URL",
/// which is a different question — so a directory scan is not laziness here, it is the only
/// mechanism.
///
/// Three roots, not five: `Utilities` is a *subdirectory* of two of them and the scan below
/// recurses, so listing it separately would flatten a folder that should be a submenu.
/// `~/Applications` is on the list because Setapp and several installers use it, and it is the one
/// root a scan written from memory always forgets.
func applicationRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
    [
        URL(fileURLWithPath: "/Applications"),
        URL(fileURLWithPath: "/System/Applications"),
        home.appendingPathComponent("Applications"),
    ]
}

/// **Recursive, depth-capped, and never inside a bundle.** The three rules are each a failure this
/// would otherwise have: without recursion the Adobe and Office suites are invisible; without the
/// cap a deep tree under `/Applications` is walked on a hover; and without the `.app` rule the
/// menu fills with the helper bundles inside `Contents/Library` — four copies of "Updater" is how
/// that looks. Descending only into directories that are not themselves `.app` packages gets the
/// suites without the helpers, structurally rather than by a name filter.
///
/// A directory that cannot be read contributes nothing and stops nothing: one unreadable folder
/// must not empty the whole menu.
///
/// ponytail: read when the menu is first opened, never cached beyond that and never watched. An
/// `FSEvents` stream over `/Applications` would be a permanent background cost (I2's spirit) to
/// save one scan per menu opening.
func scanAppMenu(roots: [URL], fileManager: FileManager = .default, depth: Int = 3) -> [AppMenuNode] {
    var apps: [AppEntry] = []
    var groups: [(String, [AppMenuNode])] = []
    for root in roots {
        let level = scanLevel(root, fileManager: fileManager, depth: depth)
        apps += level.apps
        groups += level.groups
    }
    return appMenuNodes(apps: apps, groups: groups)
}

private func scanLevel(
    _ directory: URL, fileManager: FileManager, depth: Int
) -> (apps: [AppEntry], groups: [(String, [AppMenuNode])]) {
    guard depth > 0, let items = try? fileManager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
    ) else { return ([], []) }
    var apps: [AppEntry] = []
    var groups: [(String, [AppMenuNode])] = []
    for item in items {
        if item.pathExtension == "app" {
            apps.append(AppEntry(name: item.deletingPathExtension().lastPathComponent, url: item))
            continue
        }
        guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { continue }
        let level = scanLevel(item, fileManager: fileManager, depth: depth - 1)
        let children = appMenuNodes(apps: level.apps, groups: level.groups)
        // A folder with no applications anywhere under it is not a submenu. This is what keeps
        // `/Applications/.../Resources`-shaped directories out of the menu without naming them.
        if !children.isEmpty { groups.append((item.lastPathComponent, children)) }
    }
    return (apps, groups)
}

/// One level, ordered the way XP ordered it: **folders first, then applications**, each sorted the
/// way Finder sorts.
///
/// Same-named folders from different roots merge into one submenu — `Utilities` exists under both
/// `/Applications` and `/System/Applications`, and two adjacent "Utilities" rows would read as a
/// bug rather than as two roots.
func appMenuNodes(apps: [AppEntry], groups: [(String, [AppMenuNode])]) -> [AppMenuNode] {
    var merged: [String: [AppMenuNode]] = [:]
    for (name, items) in groups { merged[name, default: []] += items }
    let folders = merged.keys
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        .map { AppMenuNode.group($0, merged[$0] ?? []) }
    return folders + appEntries(from: apps.map(\.url)).map(AppMenuNode.app)
}

/// Wrap one level of the Programs tree column by column. Folder nodes stay folders: selecting
/// one shows its children in another level, rather than flattening every app into the first list.
func appMenuColumns(nodes: [AppMenuNode], rowsPerColumn: Int) -> [[AppMenuNode]] {
    guard !nodes.isEmpty else { return [] }
    let rows = max(1, rowsPerColumn)
    return stride(from: 0, to: nodes.count, by: rows).map {
        Array(nodes[$0..<min($0 + rows, nodes.count)])
    }
}

/// The pure half: filter, de-duplicate, sort. Split from the scan so the rules are assertable
/// with a list of paths instead of a machine.
///
/// De-duplication is by **resolved path**, not by bundle identifier: `/System/Applications` and a
/// symlink into it are the same app and must appear once, but two builds of the same app that the
/// user installed deliberately (a beta beside a release) share a bundle id and must both show.
///
/// `localizedStandardCompare` rather than `<`: it is the Finder's ordering, so "Xcode" sorts
/// beside "xScope" and numbers sort as numbers.
func appEntries(from urls: [URL]) -> [AppEntry] {
    var seen: Set<String> = []
    return urls
        .filter { $0.pathExtension == "app" }
        .compactMap { url in
            guard seen.insert(url.resolvingSymlinksInPath().path).inserted else { return nil }
            return AppEntry(name: url.deletingPathExtension().lastPathComponent, url: url)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

// MARK: - Pinned and most-used (Windows 7's left column)

/// An entry for a path already stored, without a scan: for pinned and most-used rows the stored
/// path *is* the app, and re-scanning five directories to find out its name would make opening the
/// menu depend on a filesystem walk it does not need.
func appEntry(path: String) -> AppEntry {
    let url = URL(fileURLWithPath: path)
    return AppEntry(name: url.deletingPathExtension().lastPathComponent, url: url)
}

/// **Windows 7's rule, and it is the one that makes the column useful: a pinned app is never
/// repeated in the most-used list below it.** Otherwise the six apps you use constantly occupy
/// both halves and the column shows six apps instead of twelve.
///
/// Ties break by name so the order is stable — a list that reshuffles between two openings because
/// two apps are both on 4 launches is a list nobody can build muscle memory for.
func mostUsedPaths(usage: [String: Int], excluding: [String], limit: Int) -> [String] {
    let excluded = Set(excluding)
    return usage
        .filter { $0.value > 0 && !excluded.contains($0.key) }
        .sorted {
            $0.value == $1.value
                ? appEntry(path: $0.key).name.localizedStandardCompare(appEntry(path: $1.key).name)
                    == .orderedAscending
                : $0.value > $1.value
        }
        .prefix(limit)
        .map(\.key)
}

/// A drop into the pinned list: insert at `index`, and **an app already pinned moves rather than
/// duplicating** — which is what makes dragging within the list a reorder for free, with no second
/// code path.
///
/// The `old < index` correction is the whole reason this is a tested function and not three lines
/// in a drop handler. Removing the app first shifts every later position up by one, so a drop
/// *below* its own old slot lands one row too far without it. That exact arithmetic is what
/// finding 103 got wrong for the bar's own reordering.
///
/// Only `.app` bundles pin: the same pasteboard carries a folder drag from Finder, and a pinned
/// folder would be a row that launches nothing.
func pinnedPaths(adding path: String, at index: Int, to existing: [String]) -> [String] {
    let standard = URL(fileURLWithPath: path).standardizedFileURL.path
    guard standard.hasSuffix(".app") else { return existing }
    var list = existing
    let old = list.firstIndex(of: standard)
    if let old { list.remove(at: old) }
    let shifted = old.map { $0 < index ? index - 1 : index } ?? index
    list.insert(standard, at: min(max(0, shifted), list.count))
    return list
}

func pinnedPaths(removing path: String, from existing: [String]) -> [String] {
    existing.filter { $0 != path }
}

// MARK: - Uninstall

/// **What an app leaves behind, and the safety rules are the feature.** "Uninstall" means the
/// bundle *and* its droppings, or the user does it by hand in Finder afterwards and wonders what
/// the menu item was for.
///
/// Three rules, each preventing a way this could destroy something it must not:
///
/// 1. **Only under the user's own `~/Library`.** Never `/Library`, never `/System`, never anything
///    outside the home directory. A shared support folder can belong to another user or to macOS.
/// 2. **A bundle identifier must look like one.** An empty or malformed id would compose
///    `~/Library/Caches/` — the whole folder — as a candidate, and it exists, so it would be
///    offered up for deletion. The dot check is what stands between a missing `Info.plist` and
///    that.
/// 3. **Existing paths only**, so the confirmation lists exactly what will move and nothing
///    hypothetical. The caller shows that list; a user who does not recognise a line can cancel.
///
/// The name-matched `Application Support/<app name>` entry is the one that can collide with an
/// unrelated app of the same name. It stays, because that is where most apps actually put their
/// data, and the listed confirmation is what makes it safe to offer.
func supportFiles(
    bundleID: String, appName: String, home: URL, exists: (String) -> Bool
) -> [URL] {
    guard bundleID.contains("."), !bundleID.hasPrefix("."), !appName.isEmpty else { return [] }
    let library = home.appendingPathComponent("Library")
    return [
        "Preferences/\(bundleID).plist",
        "Caches/\(bundleID)",
        "Containers/\(bundleID)",
        "Application Support/\(bundleID)",
        "Application Support/\(appName)",
        "Saved Application State/\(bundleID).savedState",
        "HTTPStorages/\(bundleID)",
        "WebKit/\(bundleID)",
        "Logs/\(appName)",
    ]
    .map { library.appendingPathComponent($0) }
    .filter { exists($0.path) }
}

// MARK: - Folders

/// The right column's built-in rows: the places XP put there, in that order, spelled with
/// `FileManager`'s search paths rather than `~/Documents` string-building so a localised or
/// relocated home directory still resolves.
func defaultFolderURLs(fileManager: FileManager = .default) -> [URL] {
    let home = fileManager.homeDirectoryForCurrentUser
    let kinds: [FileManager.SearchPathDirectory] = [
        .desktopDirectory, .documentDirectory, .downloadsDirectory,
        .picturesDirectory, .musicDirectory, .moviesDirectory,
    ]
    return [home] + kinds.compactMap {
        try? fileManager.url(for: $0, in: .userDomainMask, appropriateFor: nil, create: false)
    }
}

/// Defaults first, then what the user added, in the order they added it.
///
/// **Only user-added rows are persisted, and the defaults are recomputed every time.** That is
/// what keeps the stored state one flat array of paths: persisting the whole list instead would
/// need a "the user deleted a default" tombstone, and deleting Documents from the Start menu is
/// not a feature anyone asked for.
func folderEntries(
    defaults: [URL], userAdded: [String], exists: (String) -> Bool
) -> [FolderEntry] {
    let defaultPaths = Set(defaults.map(\.path))
    let rows = defaults.map { ($0, false) }
        + userAdded.filter { !defaultPaths.contains($0) }
            .map { (URL(fileURLWithPath: $0), true) }
    return rows.map { url, added in
        FolderEntry(
            // `lastPathComponent` and not `displayName(atPath:)`: the display name of a missing
            // folder is the raw path, which would make one broken row as wide as the column.
            name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
            url: url, isUserAdded: added, exists: exists(url.path)
        )
    }
}

/// Adding is append-with-dedupe, on the **standardised** path — `/Users/x/Docs/`, `/Users/x/Docs`
/// and a path with a `..` in it are one folder, and `NSOpenPanel` is perfectly capable of handing
/// back the second spelling of a folder already on the list.
func folderPaths(adding path: String, to existing: [String]) -> [String] {
    let standard = URL(fileURLWithPath: path).standardizedFileURL.path
    guard !existing.contains(standard) else { return existing }
    return existing + [standard]
}

func folderPaths(removing path: String, from existing: [String]) -> [String] {
    existing.filter { $0 != path }
}
