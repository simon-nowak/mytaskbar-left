import ApplicationServices
import CoreGraphics
import Foundation

/// §3.1's error taxonomy. The plan says three outcomes, not two; five is what the codes
/// actually mean. Collapsing `cannotComplete` into "gone" is how a busy app loses its
/// windows from the bar (I1) — and collapsing "never will work" into `unknown` is how a
/// Java or non-AX helper gets retried forever (finding 58).
enum AXFailure: Error, Equatable {
    /// `kAXErrorInvalidUIElement` (-25202) — the element is gone. Drop it.
    case gone
    /// `kAXErrorCannotComplete` — messaging failed / app unresponsive. Unknown, retry
    /// later, *never* "gone". The one code that is genuinely transient.
    case unknown
    /// `kAXErrorNotImplemented` (-25208) / `kAXErrorNotificationUnsupported` (-25207) —
    /// this process has no usable AX server and never will. Retrying is pure waste; the
    /// pid gets quarantined until it exits.
    case unsupported
    /// `kAXErrorAPIDisabled` (-25211) — grant revoked. Tear down, do not retry.
    case apiDisabled
    /// `_AXUIElementGetWindow` did not resolve, so no window can ever be correlated to a
    /// `CGWindowID`. Process-wide, not per element — §4's single disabled item.
    case identityUnavailable
}

func axFailure(_ error: AXError) -> AXFailure {
    switch error {
    case .invalidUIElement, .invalidUIElementObserver: return .gone
    case .apiDisabled: return .apiDisabled
    case .notImplemented, .notificationUnsupported: return .unsupported
    // Everything else — chiefly `cannotComplete`, plus the attribute-shaped codes an app
    // can answer with while perfectly healthy — is transient until proven otherwise.
    default: return .unknown
    }
}

func axValue<T>(_ element: AXUIElement, _ attribute: String) -> Result<T, AXFailure> {
    var raw: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
    guard error == .success else { return .failure(axFailure(error)) }
    guard let value = raw as? T else { return .failure(.unknown) }
    return .success(value)
}

/// Nil covers both "no such attribute" and "app did not answer". For titles that is
/// exactly right: finding 30's bounded retry, then the app-name fallback.
func axString(_ element: AXUIElement, _ attribute: String) -> String? {
    guard case .success(let value) = axValue(element, attribute) as Result<String, AXFailure>
    else { return nil }
    return value
}

func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
    guard case .success(let value) = axValue(element, attribute) as Result<Bool, AXFailure>
    else { return nil }
    return value
}

/// §9's menu actions go through these two rather than calling AX directly, so the result
/// lands in the taxonomy above instead of being discarded. A bare `AXUIElementPerformAction`
/// with `_ =` in front of it is indistinguishable from correct until something else changes,
/// and the distinction that matters here is `.gone` (silent no-op — the window is already
/// closed, which is the outcome the user asked for) against `.unknown` (the app is busy: log
/// once, never remove the item, which is I1).
func axPerform(_ element: AXUIElement, _ action: String) -> Result<Void, AXFailure> {
    let error = AXUIElementPerformAction(element, action as CFString)
    guard error == .success else { return .failure(axFailure(error)) }
    return .success(())
}

func axSet(_ element: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> Result<Void, AXFailure> {
    let error = AXUIElementSetAttributeValue(element, attribute as CFString, value)
    guard error == .success else { return .failure(axFailure(error)) }
    return .success(())
}

private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

/// §4: private `_AXUIElementGetWindow`, resolved once. Not a performance trick — it is the
/// only AX element → `CGWindowID` mapping, and there is no public inverse, which is why
/// `kAXWindows` has to be the enumeration source (finding 50).
/// `@convention(c)` function types are Sendable (SE-0302), so this global needs no
/// concurrency annotation.
private let axGetWindowFn: AXGetWindowFn? = {
    guard let handle = dlopen(nil, RTLD_LAZY),
          let symbol = dlsym(handle, "_AXUIElementGetWindow")
    else { return nil }
    return unsafeBitCast(symbol, to: AXGetWindowFn.self)
}()

/// §4: on `dlsym` failure the app renders one disabled item — there is no `(pid,title,frame)`
/// heuristic and no pid-only degraded mode (finding 43).
var axWindowIdentityAvailable: Bool { axGetWindowFn != nil }

func axWindowNumber(_ element: AXUIElement) -> Result<WindowNumber, AXFailure> {
    // finding 61: a missing symbol is not a dead element. `.gone` means "drop this window",
    // so returning it here would silently discard *every* window instead of surfacing §4's
    // disabled item. `start()` guards this today, which makes the distinction latent — and
    // latent is exactly how it would be reintroduced.
    guard let resolve = axGetWindowFn else { return .failure(.identityUnavailable) }
    var wid: CGWindowID = 0
    let error = resolve(element, &wid)
    guard error == .success else { return .failure(axFailure(error)) }
    guard wid != 0 else { return .failure(.gone) }
    return .success(wid)
}

/// §3.1: once at launch, on the system-wide element. Setting it on any other element sets
/// it only for that element, so a per-app call would leave every window read on the
/// undocumented inherited default.
func axSetGlobalMessagingTimeout(_ seconds: Float) {
    _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
}
