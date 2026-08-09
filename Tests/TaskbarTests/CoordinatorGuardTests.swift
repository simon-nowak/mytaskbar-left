import AppKit
import XCTest
@testable import MyTaskbar

/// finding 89's guard rests entirely on one platform fact: that `NSRunningApplication` can
/// tell a running app from a pid that is gone. If it ever answered nil for live apps, the
/// guard would silently become a no-op and one spurious `invalidUIElement` would again clear
/// every window of a live app from the bar (I1) and move that app to the end on
/// re-attachment (I5). That is a regression with no error message, so it gets a CI signal.
///
/// What this does **not** cover: the wiring in `attach` / `reconcile`, which needs an app whose
/// AX server lies. Those two call sites are `case .failure(.gone) where isSpuriousGone(pid)`
/// placed ahead of the bare `.gone` case, and they are verified by reading.
@MainActor
final class CoordinatorGuardTests: XCTestCase {
    func testLivenessProbeSeparatesARunningAppFromAPidThatIsGone() throws {
        let app = try XCTUnwrap(
            NSWorkspace.shared.runningApplications.first { $0.activationPolicy == .regular },
            "no regular app is running, so the true-direction cannot be asserted"
        )
        XCTAssertTrue(
            processIsRunning(app.processIdentifier),
            "a live app must corroborate as live, or the guard never fires (finding 89)"
        )
        // Above pid_max (99998 on macOS), so it cannot be recycled into existence: a genuinely
        // absent process must still be detachable, or a quitting app would never be removed.
        XCTAssertFalse(processIsRunning(Int32.max))
    }
}
