import ApplicationServices
import XCTest
@testable import MyTaskbar

/// The only test file allowed to see AX types. I6 constrains the *reducer* and its tests;
/// the bridge is where AX legitimately lives, and two things here are worth a CI signal
/// because the whole design rests on them.
final class AXBridgeTests: XCTestCase {
    /// §4: if this private symbol ever disappears, there is no AX element → CGWindowID
    /// mapping, `kAXWindows` enumeration cannot be correlated to the on-screen list, and
    /// the app degrades to a single disabled item. Cheaper to learn from CI than from a
    /// user. Needs no Accessibility grant — `dlsym` is a local lookup.
    func testPrivateWindowIdentitySymbolStillResolves() {
        XCTAssertTrue(
            axWindowIdentityAvailable,
            "_AXUIElementGetWindow is gone on this OS — see PLAN §4"
        )
    }

    /// Collapsing `cannotComplete` into "gone" is how a busy app silently loses its windows
    /// from the bar (I1). Collapsing "never will work" into `unknown` is how a non-AX process
    /// gets retried at ~1 Hz forever (finding 58). Both directions matter.
    func testErrorTaxonomySeparatesTransientFromPermanent() {
        XCTAssertEqual(axFailure(.invalidUIElement), .gone)
        XCTAssertEqual(axFailure(.apiDisabled), .apiDisabled)
        // Transient: retry. The one code that must stay retryable.
        XCTAssertEqual(axFailure(.cannotComplete), .unknown)
        // Permanent: quarantine the pid.
        XCTAssertEqual(axFailure(.notImplemented), .unsupported)
        XCTAssertEqual(axFailure(.notificationUnsupported), .unsupported)
        // An app can answer these while perfectly healthy, so they are not permanent.
        XCTAssertEqual(axFailure(.attributeUnsupported), .unknown)
        XCTAssertEqual(axFailure(.noValue), .unknown)
    }
}
