import XCTest

@testable import MyTaskbar

/// §12 (M5). The Start menu's AppKit half is a manual surface like every other panel in this
/// project; what is testable is the part that decides *what* the two columns contain, and that is
/// exactly what this file pins. No filesystem is touched: every function under test takes the
/// world as an argument.
final class StartModelTests: XCTestCase {
    private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

    // MARK: - The app column

    /// Sorting is `localizedStandardCompare`, i.e. Finder's, so case does not split the list into
    /// two alphabets and a number sorts as a number rather than as a character.
    func testAppsAreSortedTheWayFinderSortsThem() {
        let entries = appEntries(from: [
            url("/Applications/Xcode.app"),
            url("/Applications/iTerm.app"),
            url("/Applications/1Password.app"),
            url("/Applications/Audio Hijack 10.app"),
            url("/Applications/Audio Hijack 9.app"),
        ])
        XCTAssertEqual(
            entries.map(\.name),
            ["1Password", "Audio Hijack 9", "Audio Hijack 10", "iTerm", "Xcode"],
            "9 before 10, and iTerm between Audio Hijack and Xcode rather than after both"
        )
    }

    /// De-duplication is by resolved path. The same bundle reached twice — a root that is a
    /// symlink into another, or a scan that visited a directory and its parent — is one row.
    func testTheSameBundleReachedTwiceIsOneRow() {
        let entries = appEntries(from: [
            url("/Applications/Mail.app"),
            url("/Applications/Mail.app"),
        ])
        XCTAssertEqual(entries.count, 1)
    }

    /// **Two builds of one app are two rows**, which is why de-duplication is not by bundle
    /// identifier: a beta installed beside its release shares the id and both were installed on
    /// purpose. Hiding one would look like the scan is broken.
    func testTwoBuildsOfTheSameAppBothAppear() {
        let entries = appEntries(from: [
            url("/Applications/Safari.app"),
            url("/Applications/Safari Technology Preview.app"),
        ])
        XCTAssertEqual(entries.map(\.name), ["Safari", "Safari Technology Preview"])
    }

    func testNonBundlesAreNotApps() {
        XCTAssertTrue(appEntries(from: [url("/Applications/README.txt"), url("/Applications")]).isEmpty)
    }

    // MARK: - The All Apps tree

    /// XP's ordering: folders first, then applications, each sorted the way Finder sorts.
    func testFoldersComeBeforeAppsInTheAllAppsMenu() {
        let nodes = appMenuNodes(
            apps: [AppEntry(name: "Ada", url: url("/Ada.app"))],
            groups: [("Zed Suite", [.app(AppEntry(name: "Zed", url: url("/Zed Suite/Zed.app")))])]
        )
        XCTAssertEqual(nodes.map(\.name), ["Zed Suite", "Ada"], "the folder is first even though Z > A")
    }

    /// `Utilities` exists under both `/Applications` and `/System/Applications`. Two adjacent
    /// "Utilities" rows read as a bug, so same-named folders merge into one submenu.
    func testSameNamedFoldersFromTwoRootsBecomeOneSubmenu() {
        let nodes = appMenuNodes(
            apps: [],
            groups: [
                ("Utilities", [.app(AppEntry(name: "Terminal", url: url("/a/Terminal.app")))]),
                ("Utilities", [.app(AppEntry(name: "Console", url: url("/b/Console.app")))]),
            ]
        )
        XCTAssertEqual(nodes.count, 1)
        guard case .group(let name, let items) = nodes[0] else { return XCTFail("expected a group") }
        XCTAssertEqual(name, "Utilities")
        XCTAssertEqual(items.map(\.name).sorted(), ["Console", "Terminal"], "both roots' apps are in it")
    }

    /// **The one test that touches a filesystem, because the two rules worth pinning are both
    /// structural**: a suite folder becomes a submenu, and the scan never descends into an `.app`.
    /// Without the second, every bundle's `Contents` contributes its helper apps and the menu fills
    /// with four copies of "Updater".
    func testTheScanNestsSuitesAndNeverDescendsIntoABundle() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("start-scan-\(UUID().uuidString)")
        let fm = FileManager.default
        for path in [
            "Top.app", "Suite/Inner.app", "Suite/Deep/Deeper.app", "Empty",
            "Top.app/Contents/Library/Helper.app",
        ] {
            try fm.createDirectory(
                at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: root) }

        let nodes = scanAppMenu(roots: [root], fileManager: fm)

        XCTAssertEqual(nodes.map(\.name), ["Suite", "Top"], "the folder first, then the loose app")
        guard case .group(_, let suite) = nodes[0] else { return XCTFail("Suite must be a submenu") }
        XCTAssertEqual(suite.map(\.name), ["Deep", "Inner"], "and it nests further")
        XCTAssertFalse(
            nodes.contains { $0.name == "Empty" }, "a folder with no apps under it is not a submenu")
        XCTAssertFalse(
            nodes.contains { $0.name == "Helper" },
            "the helper inside Top.app must be invisible — the scan never enters a bundle")
    }

    // MARK: - All Apps columns

    /// A folder remains a folder in the visible column. Its children are not flattened into
    /// the top level; they remain available for the next column or drill-in view.
    func testFolderSurvivesColumnWrapping() {
        let nested = AppMenuNode.app(AppEntry(name: "Ada", url: url("/Suite/Ada.app")))
        let nodes: [AppMenuNode] = [
            .group("Suite", [nested]),
            .app(AppEntry(name: "Zed", url: url("/Zed.app"))),
        ]
        let columns = appMenuColumns(nodes: nodes, rowsPerColumn: 1)
        XCTAssertEqual(columns.map(\.count), [1, 1])
        guard case .group(let name, let children) = columns[0][0] else {
            return XCTFail("first row must still be a folder")
        }
        XCTAssertEqual(name, "Suite")
        XCTAssertEqual(children, [nested])
    }

    /// Each column fills top to bottom before the next starts to its right, with no dropped or
    /// reordered rows — including folders.
    func testColumnSplitIsColumnMajorAndComplete() {
        let nodes: [AppMenuNode] = (1...7).map {
            .app(AppEntry(name: "A\($0)", url: url("/A\($0).app")))
        }
        let columns = appMenuColumns(nodes: nodes, rowsPerColumn: 3)
        XCTAssertEqual(columns.map(\.count), [3, 3, 1])
        XCTAssertEqual(columns.flatMap { $0 }, nodes)
    }

    func testColumnSplitDegradesSafelyAtTheEdges() {
        XCTAssertTrue(appMenuColumns(nodes: [], rowsPerColumn: 3).isEmpty)
        XCTAssertEqual(appMenuColumns(
            nodes: [.app(AppEntry(name: "A", url: url("/A.app")))], rowsPerColumn: 0
        ).count, 1)
    }

    // MARK: - Pinned and most-used

    /// **The drop arithmetic, which is the one piece of this feature that has already shipped as a
    /// bug elsewhere** (finding 103, on the bar's own reordering). Removing the app first shifts
    /// every later slot up by one, so a drop *below* the app's own old position must be corrected
    /// or it lands one row too far.
    func testDraggingAPinnedAppDownLandsWhereItWasDropped() {
        let pinned = ["/A.app", "/B.app", "/C.app"]
        XCTAssertEqual(
            pinnedPaths(adding: "/A.app", at: 2, to: pinned), ["/B.app", "/A.app", "/C.app"],
            "dropped before C, so it lands between B and C — not after C")
        XCTAssertEqual(
            pinnedPaths(adding: "/A.app", at: 3, to: pinned), ["/B.app", "/C.app", "/A.app"],
            "dropped past the end, so it lands last")
        XCTAssertEqual(
            pinnedPaths(adding: "/C.app", at: 0, to: pinned), ["/C.app", "/A.app", "/B.app"],
            "dragging upward needs no correction and must not get one")
    }

    /// An app already pinned **moves**; it is never listed twice. That is what makes dragging
    /// inside the list a reorder without a second code path for it.
    func testPinningAnAlreadyPinnedAppMovesItRatherThanDuplicating() {
        let once = pinnedPaths(adding: "/A.app", at: 0, to: ["/A.app", "/B.app"])
        XCTAssertEqual(once, ["/A.app", "/B.app"])
        XCTAssertEqual(once.count, 2, "no duplicate row")
    }

    /// The same pasteboard carries a folder dragged from Finder, and a pinned folder would be a
    /// row that launches nothing.
    func testOnlyAppBundlesCanBePinned() {
        XCTAssertEqual(pinnedPaths(adding: "/Users/x/Documents", at: 0, to: []), [])
        XCTAssertEqual(pinnedPaths(adding: "/Applications/Mail.app", at: 0, to: []), ["/Applications/Mail.app"])
    }

    /// Windows 7's rule: a pinned app never appears again in the most-used list below it, or the
    /// six apps you use constantly fill both halves of the column.
    func testPinnedAppsAreNotRepeatedInMostUsed() {
        let used = mostUsedPaths(
            usage: ["/A.app": 90, "/B.app": 40, "/C.app": 10], excluding: ["/A.app"], limit: 10)
        XCTAssertEqual(used, ["/B.app", "/C.app"])
    }

    /// Ties break by name, so a list does not reshuffle between two openings just because two apps
    /// are level on count — a launcher whose order moves under the cursor is worse than useless.
    func testMostUsedIsRankedByCountThenStablyByName() {
        let used = mostUsedPaths(
            usage: ["/Zed.app": 5, "/Ada.app": 5, "/Top.app": 9], excluding: [], limit: 10)
        XCTAssertEqual(used, ["/Top.app", "/Ada.app", "/Zed.app"])
    }

    func testMostUsedIsCappedAndSkipsAppsNeverActivated() {
        let usage = ["/A.app": 3, "/B.app": 2, "/C.app": 1, "/D.app": 0]
        XCTAssertEqual(mostUsedPaths(usage: usage, excluding: [], limit: 2), ["/A.app", "/B.app"])
        XCTAssertFalse(
            mostUsedPaths(usage: usage, excluding: [], limit: 10).contains("/D.app"),
            "a zero count is not a use")
    }

    // MARK: - Uninstall
    //
    // The only code in this project that can destroy something the user cares about, so its rules
    // are asserted rather than reasoned about. Every case below is a way it could go wrong.

    /// **The one that matters most.** An app with no readable `Info.plist` yields an empty bundle
    /// identifier; composing paths from it produces `~/Library/Caches/` — the whole folder, which
    /// exists — and the uninstall would offer to trash it.
    func testAnAppWithNoBundleIdentifierContributesNoSupportFiles() {
        for id in ["", ".", "notabundleid"] {
            XCTAssertTrue(
                supportFiles(
                    bundleID: id, appName: "Thing", home: url("/Users/x"), exists: { _ in true }
                ).isEmpty,
                "\u{201C}\(id)\u{201D} must produce nothing to delete")
        }
    }

    func testAnAppWithNoNameContributesNoSupportFiles() {
        XCTAssertTrue(
            supportFiles(
                bundleID: "com.valve.cs", appName: "", home: url("/Users/x"), exists: { _ in true }
            ).isEmpty)
    }

    /// Everything offered is inside the user's own `~/Library`. A path outside it could belong to
    /// another user or to macOS itself.
    func testEverythingOfferedIsUnderTheUsersOwnLibrary() {
        let files = supportFiles(
            bundleID: "com.valve.cs", appName: "Counter-Strike", home: url("/Users/x"),
            exists: { _ in true })
        XCTAssertFalse(files.isEmpty)
        for file in files {
            XCTAssertTrue(
                file.path.hasPrefix("/Users/x/Library/"),
                "\(file.path) escapes the home library")
        }
    }

    /// Only paths that exist are offered, so the confirmation lists exactly what will move and the
    /// user can recognise — or fail to recognise — every line of it.
    func testOnlyExistingPathsAreOffered() {
        let present = "/Users/x/Library/Preferences/com.valve.cs.plist"
        let files = supportFiles(
            bundleID: "com.valve.cs", appName: "Counter-Strike", home: url("/Users/x"),
            exists: { $0 == present })
        XCTAssertEqual(files.map(\.path), [present])
    }

    /// Both spellings of an app's support folder are found: by identifier and by name. Missing the
    /// name-matched one is what leaves a gigabyte of game data behind after an "uninstall".
    func testSupportFoldersAreFoundByIdentifierAndByName() {
        let paths = Set(
            supportFiles(
                bundleID: "com.valve.cs", appName: "Counter-Strike", home: url("/Users/x"),
                exists: { _ in true }
            ).map(\.path))
        XCTAssertTrue(paths.contains("/Users/x/Library/Application Support/com.valve.cs"))
        XCTAssertTrue(paths.contains("/Users/x/Library/Application Support/Counter-Strike"))
        XCTAssertTrue(paths.contains("/Users/x/Library/Containers/com.valve.cs"))
    }

    // MARK: - The folder column

    /// Defaults first and always, user folders after, in the order they were added. Only the
    /// user's are marked removable — that is what keeps the persisted state one flat array with no
    /// "the user deleted Documents" tombstone.
    func testDefaultsComeFirstAndOnlyAddedFoldersAreRemovable() {
        let rows = folderEntries(
            defaults: [url("/Users/x"), url("/Users/x/Documents")],
            userAdded: ["/Volumes/Work/src"],
            exists: { _ in true }
        )
        XCTAssertEqual(rows.map(\.name), ["x", "Documents", "src"])
        XCTAssertEqual(rows.map(\.isUserAdded), [false, false, true])
    }

    /// A folder that is also a default must not appear twice — `NSOpenPanel` will happily hand
    /// back `~/Documents`.
    func testAddingAFolderThatIsAlreadyADefaultDoesNotDuplicateIt() {
        let rows = folderEntries(
            defaults: [url("/Users/x/Documents")],
            userAdded: ["/Users/x/Documents"],
            exists: { _ in true }
        )
        XCTAssertEqual(rows.count, 1)
    }

    /// **A missing folder stays on the list, dimmed.** The failure this prevents is an unplugged
    /// external drive silently erasing a folder the user deliberately added; `exists` is a display
    /// fact, never a filter.
    func testAMissingFolderIsKeptAndMarkedRatherThanDropped() {
        let rows = folderEntries(
            defaults: [], userAdded: ["/Volumes/Backup/src"],
            exists: { _ in false }
        )
        XCTAssertEqual(rows.count, 1, "an unmounted volume must not delete the user's row")
        XCTAssertFalse(rows[0].exists)
    }

    func testAddingIsAppendAndDedupedOnTheStandardisedPath() {
        var paths = folderPaths(adding: "/Users/x/src", to: [])
        paths = folderPaths(adding: "/Users/x/notes", to: paths)
        XCTAssertEqual(paths, ["/Users/x/src", "/Users/x/notes"], "added order is kept")

        XCTAssertEqual(
            folderPaths(adding: "/Users/x/src/", to: paths), paths,
            "a trailing slash is the same folder")
        XCTAssertEqual(
            folderPaths(adding: "/Users/x/notes/../src", to: paths), paths,
            "and so is a path with a traversal in it")
    }

    func testRemovingTakesOutOnlyThatPath() {
        XCTAssertEqual(
            folderPaths(removing: "/a", from: ["/a", "/b", "/ab"]), ["/b", "/ab"],
            "a prefix match is not a match")
    }
}
