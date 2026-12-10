import AppKit
import ApplicationServices
import CoreGraphics

/// finding 91's seam. Every platform call `WindowCoordinator` used to make directly — AX reads,
/// observer plumbing, `CGWindowList`, the CGS Space query, `NSRunningApplication`, the
/// `NSWorkspace` subscriptions and the one-shot scheduler — arrives through this one protocol,
/// with `RealWindowSource` below doing exactly what the coordinator did before and a scripted
/// fake standing in for tests.
///
/// **Why a protocol at all, given "no interface with one implementation":** the coordinator is
/// where every silent-model-corruption finding landed (nine I1 breaches, three I5) and it had no
/// tests, because there is no way to make the live window server produce "AX fails for all 80
/// apps" or "an app replaces a window element between two passes" on demand. The second
/// implementation is the point.
///
/// Two rules this seam keeps:
///
/// - **No AX or CG type appears in any signature here.** A fake mints `ElementRef(token:)`
///   rather than fabricating an `AXUIElement`, so tests need no AX at all. I6 (no AX types in
///   the *reducer*'s signature) is unaffected — `WindowModel` still sees plain data only.
/// - **The coordinator keeps every policy decision.** Which notification is registered on which
///   element (finding 24), which failures retry, what may remove a window — all still in
///   `WindowCoordinator`. This protocol only makes the calls. A source that decided policy would
///   move the bugs out of reach of the tests rather than into it.
@MainActor
protocol WindowSource: AnyObject {
    /// Set once, by `WindowCoordinator.start()`. Every platform event arrives here, which is why
    /// the coordinator has no `@objc` selector, no KVO and no C callback of its own any more.
    var onEvent: ((WindowSourceEvent) -> Void)? { get set }

    // MARK: Launch-time facts

    /// §3.2: skipping our own pid in the **AX** layer is mandatory (own-process AX answers
    /// `-25208` for everything and re-enters our own AppKit synchronously).
    var ownPID: pid_t { get }
    /// §4: `_AXUIElementGetWindow` resolved.
    var windowIdentityAvailable: Bool { get }
    /// §3.3 / finding 88: the CGS Space-type group resolved. Missing costs one cosmetic feature.
    var spaceTypeAvailable: Bool { get }
    func setMessagingTimeout(_ seconds: Float)
    /// `prompt: true` is §5's launch prompt; `false` is `recheckGrant`'s silent re-read.
    func isTrusted(prompt: Bool) -> Bool

    // MARK: Subscriptions — the lifecycle is the coordinator's, one call each

    /// finding 90's two triggers. Registered from `start()`, so they are reachable from every
    /// status and not only from `.running`.
    func subscribeAvailability()
    func subscribeWorkspace()
    func observeRunningApps()
    func startWatchingGrant()
    func stopWatchingGrant()

    // MARK: Apps

    /// finding 39's filter inputs for every running app. Deliberately without `name`.
    var runningApps: [RunningApp] { get }
    /// `attach`'s guard, and the one place the localized name is worth a bundle lookup.
    func runningApp(pid: pid_t) -> RunningApp?
    /// finding 89's corroboration: is this pid a live application.
    func isRunning(pid: pid_t) -> Bool
    /// finding 97: `NSRunningApplication.isHidden` — ⌘H state read **from the world**, because
    /// `didHideApplicationNotification` cannot report a hide that happened before we launched.
    /// Nil is "did not answer", exactly like `isMinimized`, and for a sharper reason: guessing
    /// `false` for an app that really is hidden takes every one of its windows off the bar (I1),
    /// since a hidden app's windows are absent from `CGWindowList` and are not minimized either.
    ///
    /// Keyed by pid rather than added to `RunningApp`: the seed is read on the discovery pass,
    /// which holds no `RunningApp` — obtaining one there means `runningApp(pid:)`, i.e. the
    /// `localizedName` bundle lookup §3.1 deliberately keeps off the per-app path.
    func isHidden(pid: pid_t) -> Bool?
    /// M3: half of "exactly one focused item" — the other half is that app's focused window.
    var frontmostPID: pid_t? { get }

    // MARK: Observers

    func createObserver(pid: pid_t) -> Result<ObserverRef, AXFailure>
    func addNotification(_ observer: ObserverRef, _ element: ElementRef, _ name: String) -> AXFailure?
    /// finding 13: adds the observer's run-loop source in `.commonModes`.
    func activate(_ observer: ObserverRef)
    func deactivate(_ observer: ObserverRef)
    func appElement(pid: pid_t) -> ElementRef

    // MARK: Element reads

    /// `kAXWindows` — §3.1's enumeration source, and the only one that includes minimized and
    /// hidden windows.
    func windows(of app: ElementRef) -> Result<[ElementRef], AXFailure>
    /// finding 26's liveness probe: one `kAXRole` read. Only the failure is used — `gone` ⇒ drop,
    /// `unknown` ⇒ retry — so the role string itself is not returned.
    func probeRole(of element: ElementRef) -> Result<Void, AXFailure>
    /// `_AXUIElementGetWindow` (§4).
    func windowNumber(of element: ElementRef) -> Result<WindowNumber, AXFailure>
    /// `kAXTitle`. Nil covers both "no such attribute" and "app did not answer" (finding 30).
    func title(of element: ElementRef) -> String?
    /// `kAXMinimized`. Nil is "did not answer" — never guessed at (finding 59).
    func isMinimized(_ element: ElementRef) -> Bool?
    func focusedWindow(of app: ElementRef) -> Result<ElementRef, AXFailure>
    /// `AXUIElementGetPid` — a local struct read, valid even for an element that has died.
    func pid(of element: ElementRef) -> pid_t?

    // MARK: Element writes — §11d / I7, and this is the whole surface

    /// `kAXSize` then `kAXPosition`. **The only call on this seam that mutates another
    /// application's window without a user action.** I7 says we move a window that sits against
    /// the display's left edge clear of the left bar, and never anything else: the caller passes the
    /// whole frame, keeps `y` and the height as read, and never writes a window that is not at the
    /// bar's edge. Size is written first so the window never extends past the display mid-write.
    /// Nil is success; a failed size write skips the position write.
    func setWindowFrame(_ element: ElementRef, x: Double, y: Double, width: Double, height: Double)
        -> AXFailure?

    // MARK: Window list and displays

    /// One `CGWindowListCopyWindowInfo` pass, already through §3.2's predicate. I1: a positive
    /// tag only.
    func onScreenWindows() -> [ListedWindow]
    func displayFrames() -> [DisplayFrame]
    func fullscreenDisplays(_ displays: Set<DisplayNumber>) -> Set<DisplayNumber>
    var mainDisplayID: DisplayNumber { get }
    /// §11d / I7: the bar's edges per display, and **only for displays that have a bar** — a
    /// missing entry is what stops auto-resize touching a window on a barless display.
    var barStrips: [DisplayNumber: BarStrip] { get }

    /// I2: one-shot only, never anything that repeats. On the seam so a test owns the clock
    /// instead of sleeping through three real backoffs per app.
    func after(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void)
}

/// Everything the platform can tell the coordinator, as one stream. §3.1's source list, plus the
/// AX observer callback.
enum WindowSourceEvent {
    /// KVO on `runningApplications` — not `didLaunchApplication`, which fires for only some apps
    /// (finding 12), and not `isFinishedLaunching`, which lies.
    case appsChanged
    case appTerminated(pid: pid_t)
    case appActivated(pid: pid_t)
    case appHidden(pid: pid_t)
    case appUnhidden(pid: pid_t)
    case activeSpaceChanged
    case screenParametersChanged
    /// finding 90: `didWake` or `com.apple.screenIsUnlocked` — AX plausibly works again.
    case axMayBeUsableAgain
    /// `com.apple.accessibility.api`.
    case grantMayHaveChanged
    /// One AX observer notification, with the element it was delivered with.
    case axNotification(name: String, element: ElementRef)
}

/// What `scanApps`'s finding-39 filter and `attach`'s guard need from `NSRunningApplication`, and
/// nothing more — which is also what lets a fake supply it, since `NSRunningApplication` has no
/// public initialiser.
struct RunningApp {
    let pid: pid_t
    let isTerminated: Bool
    /// `activationPolicy == .prohibited`: cannot own a window, so finding 39 never pays the ~7
    /// AX round trips for it.
    let isProhibited: Bool
    /// `localizedName`. **Nil from `runningApps`, filled by `runningApp(pid:)`**, deliberately:
    /// the list is walked on every `runningApplications` churn — about once a second on a busy
    /// machine per finding 39's own evidence — and a bundle lookup per app there would be a new
    /// background cost in the app whose one design principle is having none. `attach` needs the
    /// name once per app.
    let name: String?
    /// M4 (§11b): `bundleIdentifier` — the only app identity that survives a relaunch, and
    /// therefore the only thing the user's order can be keyed by. **Pids change every launch**, so a
    /// stored order naming them would be worthless the first time the user rebooted.
    ///
    /// Nil from `runningApps` and filled by `runningApp(pid:)`, on exactly the same reasoning as
    /// `name` above and through exactly the same call. Nil is also a real answer — a process that is
    /// not bundled has no identifier — and §11b's order simply never names such an app, which ranks
    /// it as unpinned rather than first.
    let bundleID: String?
}

/// An opaque handle to a platform UI element.
///
/// **Identity is the entire contract.** finding 82's removal is *element*-keyed, and the
/// element→wid cache is looked up by identity on every notification, so two handles must compare
/// equal exactly when the platform says they name the same element. For AX that is `CFEqual` and
/// **not** `===`: an app can hand back a distinct `AXUIElement` object for one window, and
/// pointer equality would miss it — a destroy notification would then find no entry and the
/// button would linger for the app's lifetime.
///
/// The AX case and the fake case are separate stored properties rather than one `CFTypeRef`, so
/// nothing needs an unchecked cast to get an `AXUIElement` back out.
struct ElementRef: Hashable {
    fileprivate let ax: AXUIElement?
    private let token: Int?

    fileprivate init(_ ax: AXUIElement) {
        self.ax = ax
        self.token = nil
    }

    /// A handle with no platform behind it, for a fake. Never mixed with the AX case: two refs
    /// from different worlds are never equal.
    init(token: Int) {
        self.ax = nil
        self.token = token
    }

    static func == (a: ElementRef, b: ElementRef) -> Bool {
        if let x = a.ax, let y = b.ax { return CFEqual(x, y) }
        return a.token != nil && a.token == b.token
    }

    func hash(into hasher: inout Hasher) {
        if let ax { hasher.combine(CFHash(ax)) } else { hasher.combine(token) }
    }
}

/// One `AXObserver` per pid, held by the coordinator's `TrackedApp` so that finding 33's
/// teardown stays exactly as it was: dropping the entry releases the observer, and every element
/// it retained goes with it.
/// ponytail: the same six lines as `ElementRef`. A generic `CFRef<Tag>` would delete the
/// duplication and add a phantom type parameter to a dozen signatures; two plain structs read
/// better at 3am.
struct ObserverRef: Hashable {
    fileprivate let ax: AXObserver?
    private let token: Int?

    fileprivate init(_ ax: AXObserver) {
        self.ax = ax
        self.token = nil
    }

    init(token: Int) {
        self.ax = nil
        self.token = token
    }

    static func == (a: ObserverRef, b: ObserverRef) -> Bool {
        if let x = a.ax, let y = b.ax { return CFEqual(x, y) }
        return a.token != nil && a.token == b.token
    }

    func hash(into hasher: inout Hasher) {
        if let ax { hasher.combine(CFHash(ax)) } else { hasher.combine(token) }
    }
}

// MARK: - The real thing

/// The platform, unchanged. Every body here was `WindowCoordinator`'s before finding 91's seam;
/// the only thing that moved is where it lives.
@MainActor
final class RealWindowSource: NSObject, WindowSource {
    /// note 2: the AX C callback cannot capture context, so it finds its way back here. One
    /// source per process. Set in `init` rather than at subscribe time — no observer exists
    /// before `createObserver`, so nothing can be delivered earlier.
    fileprivate static weak var current: RealWindowSource?

    var onEvent: ((WindowSourceEvent) -> Void)?

    private var appsObservation: NSKeyValueObservation?
    private var grantObserver: NSObjectProtocol?

    let ownPID = ProcessInfo.processInfo.processIdentifier
    var windowIdentityAvailable: Bool { axWindowIdentityAvailable }
    var spaceTypeAvailable: Bool { cgsSpaceTypeAvailable }
    var mainDisplayID: DisplayNumber { CGMainDisplayID() }
    var frontmostPID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    override init() {
        super.init()
        Self.current = self
    }

    func setMessagingTimeout(_ seconds: Float) {
        axSetGlobalMessagingTimeout(seconds)
    }

    func isTrusted(prompt: Bool) -> Bool {
        guard prompt else { return AXIsProcessTrusted() }
        // §5: prompt at launch. The key is spelled out because HIServices imports
        // kAXTrustedCheckOptionPrompt as a mutable global `var`, which Swift 6 rejects as
        // shared mutable state; the string is its documented value.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    // MARK: - Subscriptions

    func subscribeAvailability() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(axMayBeUsableAgain),
            name: NSWorkspace.didWakeNotification, object: nil)
        // Not an `NSWorkspace` notification: screen lock/unlock is only published on the
        // distributed centre. `object:` must be nil here — a distributed notification's object
        // is a string, not a sender.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(axMayBeUsableAgain),
            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    func subscribeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        // Selector-based: NSWorkspace posts these on the main thread, and a selector target
        // keeps AppKit's non-Sendable Notification out of a @Sendable closure entirely.
        // Deliberately absent: kAXApplicationHidden/Shown, which duplicate didHide/didUnhide
        // (finding 45) — one Cmd-H would otherwise deliver two events and two reconciles.
        center.addObserver(self, selector: #selector(appDidTerminate(_:)),
                           name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidActivate(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidHide(_:)),
                           name: NSWorkspace.didHideApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidUnhide(_:)),
                           name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(activeSpaceDidChange),
                           name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        // Posted by NSApplication, not NSWorkspace.
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// §3.1: app discovery is KVO on runningApplications. The block captures nothing, so no
    /// isolation question arises; KVO delivery thread is undocumented, hence the hop.
    func observeRunningApps() {
        appsObservation = NSWorkspace.shared.observe(\.runningApplications, options: []) { _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { RealWindowSource.current?.emit(.appsChanged) }
            }
        }
    }

    /// The AX grant has no notification of its own that we can rely on other than this
    /// distributed one; without it a fresh grant needs an app relaunch. Not a poll (I2).
    func startWatchingGrant() {
        guard grantObserver == nil else { return }
        grantObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { RealWindowSource.current?.emit(.grantMayHaveChanged) }
        }
    }

    func stopWatchingGrant() {
        guard let token = grantObserver else { return }
        DistributedNotificationCenter.default().removeObserver(token)
        grantObserver = nil
    }

    @objc private func axMayBeUsableAgain() { emit(.axMayBeUsableAgain) }
    @objc private func activeSpaceDidChange() { emit(.activeSpaceChanged) }
    @objc private func screenParametersDidChange() { emit(.screenParametersChanged) }

    @objc private func appDidTerminate(_ note: Notification) {
        guard let pid = pid(of: note) else { return }
        emit(.appTerminated(pid: pid))
    }

    @objc private func appDidActivate(_ note: Notification) {
        guard let pid = pid(of: note) else { return }
        emit(.appActivated(pid: pid))
    }

    @objc private func appDidHide(_ note: Notification) {
        guard let pid = pid(of: note) else { return }
        emit(.appHidden(pid: pid))
    }

    @objc private func appDidUnhide(_ note: Notification) {
        guard let pid = pid(of: note) else { return }
        emit(.appUnhidden(pid: pid))
    }

    private func pid(of note: Notification) -> pid_t? {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
            .processIdentifier
    }

    fileprivate func emit(_ event: WindowSourceEvent) { onEvent?(event) }

    // MARK: - Apps

    var runningApps: [RunningApp] {
        NSWorkspace.shared.runningApplications.map {
            RunningApp(pid: $0.processIdentifier, isTerminated: $0.isTerminated,
                       isProhibited: $0.activationPolicy == .prohibited, name: nil, bundleID: nil)
        }
    }

    func runningApp(pid: pid_t) -> RunningApp? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return RunningApp(pid: pid, isTerminated: app.isTerminated,
                          isProhibited: app.activationPolicy == .prohibited,
                          name: app.localizedName, bundleID: app.bundleIdentifier)
    }

    func isRunning(pid: pid_t) -> Bool { processIsRunning(pid) }

    /// finding 97. Nil for a pid that is not a registered application — the same nil
    /// `processIsRunning` documents — never a guessed `false`.
    func isHidden(pid: pid_t) -> Bool? { NSRunningApplication(processIdentifier: pid)?.isHidden }

    // MARK: - Observers

    func createObserver(pid: pid_t) -> Result<ObserverRef, AXFailure> {
        var observer: AXObserver?
        let created = AXObserverCreate(pid, axNotificationCallback, &observer)
        guard created == .success, let observer else { return .failure(axFailure(created)) }
        return .success(ObserverRef(observer))
    }

    func addNotification(
        _ observer: ObserverRef, _ element: ElementRef, _ name: String
    ) -> AXFailure? {
        guard let observer = observer.ax, let element = element.ax else { return .gone }
        let error = AXObserverAddNotification(observer, element, name as CFString, nil)
        guard error != .success, error != .notificationAlreadyRegistered else { return nil }
        return axFailure(error)
    }

    func activate(_ observer: ObserverRef) {
        guard let observer = observer.ax else { return }
        // finding 13: .commonModes, not .defaultMode. A default-mode source is starved for
        // the whole duration of any menu, live drag or scroll — exactly when a stale window
        // list looks like a broken app.
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func deactivate(_ observer: ObserverRef) {
        guard let observer = observer.ax else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(),
                              AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func appElement(pid: pid_t) -> ElementRef { ElementRef(AXUIElementCreateApplication(pid)) }

    // MARK: - Element reads

    // Every `guard let` below unwraps the AX case of an `ElementRef`. It cannot fail in this
    // process: this class is the only thing that mints an AX-backed ref and the only thing that
    // unwraps one, so a fake's token ref never arrives here. `.gone` / nil rather than a trap,
    // so a future mistake degrades instead of crashing the bar.

    func windows(of app: ElementRef) -> Result<[ElementRef], AXFailure> {
        guard let app = app.ax else { return .failure(.gone) }
        let result: Result<[AXUIElement], AXFailure> = axValue(app, kAXWindowsAttribute)
        return result.map { $0.map(ElementRef.init) }
    }

    func probeRole(of element: ElementRef) -> Result<Void, AXFailure> {
        guard let element = element.ax else { return .failure(.gone) }
        // Typed as String so a non-string answer stays `.unknown` rather than becoming a pass,
        // exactly as when this read was spelled out at the two call sites.
        let result: Result<String, AXFailure> = axValue(element, kAXRoleAttribute)
        return result.map { _ in () }
    }

    func windowNumber(of element: ElementRef) -> Result<WindowNumber, AXFailure> {
        guard let element = element.ax else { return .failure(.gone) }
        return axWindowNumber(element)
    }

    func title(of element: ElementRef) -> String? {
        guard let element = element.ax else { return nil }
        return axString(element, kAXTitleAttribute)
    }

    func isMinimized(_ element: ElementRef) -> Bool? {
        guard let element = element.ax else { return nil }
        return axBool(element, kAXMinimizedAttribute)
    }

    func focusedWindow(of app: ElementRef) -> Result<ElementRef, AXFailure> {
        guard let app = app.ax else { return .failure(.gone) }
        let result: Result<AXUIElement, AXFailure> = axValue(app, kAXFocusedWindowAttribute)
        return result.map(ElementRef.init)
    }

    func pid(of element: ElementRef) -> pid_t? {
        guard let element = element.ax else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    /// §11d / I7. `AXValueCreate` returning nil is not a platform failure worth its own case —
    /// it can only mean the process is out of memory — so it maps to `.unknown`, i.e. "the write
    /// did not happen, try again on some later event", which is the safe direction here: the
    /// caller's ledger then re-attempts once, and never in a loop.
    func setWindowFrame(_ element: ElementRef, x: Double, y: Double, width: Double, height: Double)
        -> AXFailure?
    {
        guard let element = element.ax else { return .gone }
        var size = CGSize(width: width, height: height)
        var origin = CGPoint(x: x, y: y)
        guard let sizeValue = AXValueCreate(.cgSize, &size),
              let originValue = AXValueCreate(.cgPoint, &origin)
        else { return .unknown }
        if case .failure(let failure) = axSet(element, kAXSizeAttribute, sizeValue) { return failure }
        guard case .failure(let failure) = axSet(element, kAXPositionAttribute, originValue)
        else { return nil }
        return failure
    }

    // MARK: - Window list and displays

    func onScreenWindows() -> [ListedWindow] { filterListedWindows(copyOnScreenWindows()) }
    func displayFrames() -> [DisplayFrame] { activeDisplayFrames() }

    func fullscreenDisplays(_ displays: Set<DisplayNumber>) -> Set<DisplayNumber> {
        fullscreenSpaceDisplays(displays)
    }

    /// Read per pass rather than cached, exactly like `displayFrames()`: the Dock can move and a
    /// display can be unplugged, and a stale strip would put a window's bottom edge somewhere the
    /// bar no longer is.
    var barStrips: [DisplayNumber: BarStrip] { barStripInsets() }

    /// I2: one-shot only. Every construct on §3.0's ban list is absent from this app, and the
    /// ban is grep-enforced by §6's criterion 5 — which is why this comment does not spell the
    /// banned names out.
    func after(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated(body) }
    }

    fileprivate func deliver(name: String, element: ElementRef) {
        emit(.axNotification(name: name, element: element))
    }
}

/// note 2: a plain file-scope `func`. A C function pointer cannot be formed from a closure
/// with any capture list, nor from a method, and a `static let` inside a `@MainActor` type
/// inherits global-actor isolation and is then unreferenceable from a nonisolated context.
/// No `@Sendable`: C function pointers are already Sendable (SE-0302) precisely because
/// they cannot capture. The refcon is deliberately unused (note 1).
private func axNotificationCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    // The observer's source is on the main run loop in .commonModes, so this is
    // main-thread by construction. Handling it synchronously here — rather than hopping —
    // is also what keeps delivery strictly ordered: the reducer distinguishes
    // created-then-destroyed from destroyed-then-created.
    //
    // Region isolation sees `element` as task-isolated and refuses to send it to the main
    // actor. `nonisolated(unsafe)` on this one local is the narrowest available escape: it
    // opts out one declaration rather than asserting — via `@unchecked Sendable` — that
    // AXUIElement is thread-safe in general, which it is not. Sound here because the
    // element arrives on the main thread and is only ever touched from main afterwards.
    nonisolated(unsafe) let element = element
    let name = notification as String
    MainActor.assumeIsolated {
        RealWindowSource.current?.deliver(name: name, element: ElementRef(element))
    }
}
