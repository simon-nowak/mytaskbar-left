import ApplicationServices
import Foundation
@testable import MyTaskbar

/// finding 91's scripted platform. Everything `WindowCoordinator` can ask the system is answered
/// from plain stored state a test writes, so the failure classes that produced nine I1 breaches
/// and three I5 breaches become setup lines: AX dark for every app (finding 90), an app that
/// answers `invalidUIElement` while alive (89), an element replaced between two passes (82), a
/// stale element in `kAXWindows` (26).
///
/// Two fidelity rules, because a fake that is wrong in these two places would make its tests
/// worthless:
///
/// 1. **Notifications are only delivered where they were registered.** That is the whole of
///    finding 24: the three window-element notifications, put on the app element, are never
///    delivered by AX at all — silently, with no error anywhere. `deliverFromWindow` refuses an
///    element nobody registered, so a coordinator that registered them on the app element cannot
///    pass those tests.
/// 2. **Nothing is dropped on detach.** A real app can quit with a callback already queued
///    (finding 33), so registrations survive here exactly as a queued callback does.
///
/// The clock is virtual. Every debounce and every step of §3.1's bounded backoff runs in `drain()`
/// instead of in real time, which is what makes an 80-app cold start with three retries each a
/// millisecond test rather than a four-second flaky one.
@MainActor
final class FakeWindowSource: WindowSource {
    struct App {
        var name: String
        /// §11b: `nil` by default, and that is fidelity rather than convenience — a process that is
        /// not bundled genuinely has none, and an app is unpinnable until this resolves. A test that
        /// means to pin an app has to name its identifier out loud.
        var bundleID: String?
        var isTerminated = false
        var isProhibited = false
        /// finding 89's corroboration answer, independent of `isTerminated` on purpose: the two
        /// disagreeing is exactly the state the guard exists for.
        var isRunning = true
        /// finding 97: ⌘H state as the *world* holds it, independent of any notification — which
        /// is the whole point, since a hide that happened before launch sends none. `nil` is "did
        /// not answer" (a pid that is not a registered application), modelled because guessing
        /// `false` there is the direction that breaks I1.
        var isHidden: Bool? = false
        /// What `kAXWindows` answers with. A locked screen answers something that maps to
        /// `.unknown` (measured, finding 90) while observer creation still succeeds.
        var windowsFailure: AXFailure?
        /// Number of remaining failing reads; the read after that succeeds. `.max` is "forever".
        var windowsFailuresLeft = Int.max
        /// The elements `kAXWindows` lists. A test rewrites this between passes — that is how an
        /// element swap (finding 82) and a closed window are expressed.
        var listed: [ElementRef] = []
        var focused: ElementRef?
    }

    // MARK: - Scripted state

    var apps: [pid_t: App] = [:]
    var trusted = true
    var windowIdentityAvailable = true
    var spaceTypeAvailable = true
    var frontmostPID: pid_t?
    var onScreen: [ListedWindow] = []
    var displays: [DisplayFrame] = [
        DisplayFrame(id: 1, bounds: Rect(x: 0, y: 0, width: 1920, height: 1080))
    ]
    /// Which displays the CGS query calls fullscreen. Filtered to the live displays on read, so a
    /// stale id can never leak into the coordinator's set.
    var fullscreen: Set<DisplayNumber> = []
    /// §11d / I7: which displays have a bar, and where its edges are. **Empty by default, i.e.
    /// auto-resize is opt-in per test**, so the fifty tests written before §11d keep asserting
    /// exactly what they were written for — and so a test that means to exercise a write into
    /// another process has to say so out loud.
    var barStrips: [DisplayNumber: BarStrip] = [:]
    var mainDisplayID: DisplayNumber = 1
    /// Deliberately not the test process's pid: the own-pid guard must not depend on which pid the
    /// test runner happened to get.
    let ownPID: pid_t = 999_999
    var createObserverFailure: AXFailure?
    /// Registration failures by notification name. A real AX server can refuse one notification
    /// while granting the rest — measured for `kAXWindowMoved` on non-cooperative servers — and
    /// `adopt` treats that name differently from the other three, which is only testable if a
    /// *named* registration can be made to fail.
    var addNotificationFailure: [String: AXFailure] = [:]

    /// Per-element facts. Flat dictionaries rather than fields on a window struct, because a test
    /// needs to change exactly one of them mid-run (a role that starts failing, a wid that stops
    /// resolving) without rebuilding anything.
    var wids: [ElementRef: WindowNumber] = [:]
    var widFailure: [ElementRef: AXFailure] = [:]
    var roleFailure: [ElementRef: AXFailure] = [:]
    var titles: [ElementRef: String] = [:]
    var minimized: [ElementRef: Bool] = [:]

    // MARK: §11d / I7 — the write into another process

    /// Every `kAXSize` write **attempted**, in order — a refused one counts, because the thing I7
    /// bounds is the round trip into another process, not its success. Auto-resize changes no model
    /// state at all, so this list *is* the feature's observable behaviour and every §11d assertion
    /// is made against it.
    private(set) var sizeWrites: [(element: ElementRef, width: Double, height: Double)] = []
    /// What the app does with the height we asked for. Nil is a well-behaved app: it ends up exactly
    /// the size requested. A clamp models an app that answers with something else — iTerm2 rounds a
    /// window's height to whole character cells — which is the only shape the resize loop has.
    var resizeClamp: ((Double) -> Double)?
    var resizeFailure: AXFailure?
    /// How many `kAXWindowResized` notifications one write delivers. AX guarantees no number, and a
    /// guard that only holds for exactly one is not a guard.
    var resizeEchoCount = 1
    /// How many times the on-screen list has been read, i.e. how many tag passes have run. Pinned
    /// by §11d's echo test: feeding our own write back into the pass that made it is the shape the
    /// loop starts from, and it is invisible in the write count for a well-behaved app.
    private(set) var onScreenReads = 0

    private var pendingEchoes: [ElementRef] = []

    var onEvent: ((WindowSourceEvent) -> Void)?

    private var owner: [ElementRef: pid_t] = [:]
    private var observers: [pid_t: ObserverRef] = [:]
    private var nextToken = 0

    struct Registration: Hashable {
        let observer: ObserverRef
        let element: ElementRef
        let name: String
    }

    private(set) var registrations: Set<Registration> = []

    // MARK: - Scripting helpers

    func addApp(_ pid: pid_t, name: String? = nil, bundleID: String? = nil) {
        apps[pid] = App(name: name ?? "App\(pid)", bundleID: bundleID)
        owner[appElement(pid: pid)] = pid
    }

    /// Mints a window element, lists it in that app's `kAXWindows` answer, and gives it a wid.
    @discardableResult
    func addWindow(
        pid: pid_t, wid: WindowNumber, title: String? = nil, isMinimized: Bool = false
    ) -> ElementRef {
        nextToken += 1
        let element = ElementRef(token: 1_000_000 + nextToken)
        owner[element] = pid
        wids[element] = wid
        minimized[element] = isMinimized
        if let title { titles[element] = title }
        apps[pid]?.listed.append(element)
        return element
    }

    /// Marks every listed window of every app as on-screen on `display`, so the tag pass puts them
    /// on a bar. Bounds are the display's, which is all §3.2's attribution needs.
    func markAllOnScreen(display: DisplayNumber = 1) {
        guard let frame = displays.first(where: { $0.id == display }) else { return }
        onScreen = apps.flatMap { pid, app in
            app.listed.compactMap { element in
                wids[element].map { ListedWindow(wid: $0, pid: pid, bounds: frame.bounds) }
            }
        }
    }

    func send(_ event: WindowSourceEvent) { onEvent?(event) }

    /// A notification registered on a **window** element (finding 24's right column). Returns
    /// false when nothing registered it there — which is what a real system does silently.
    @discardableResult
    func deliverFromWindow(_ notification: String, _ element: ElementRef) -> Bool {
        guard let pid = owner[element], let observer = observers[pid],
              registrations.contains(
                  Registration(observer: observer, element: element, name: notification))
        else { return false }
        send(.axNotification(name: notification, element: element))
        return true
    }

    /// A notification registered on the **app** element (finding 24's left column). Real AX
    /// delivers these with the child element that changed — `kAXTitleChanged` arrives with the
    /// window — so the element carried and the element registered are different things here.
    @discardableResult
    func deliverFromApp(_ notification: String, pid: pid_t, with element: ElementRef) -> Bool {
        guard let observer = observers[pid],
              registrations.contains(
                  Registration(observer: observer, element: appElement(pid: pid), name: notification))
        else { return false }
        send(.axNotification(name: notification, element: element))
        return true
    }

    // MARK: - Virtual clock

    private var scheduled: [(at: Double, seq: Int, body: @MainActor @Sendable () -> Void)] = []
    private var clock = 0.0
    private var scheduleSeq = 0

    func after(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) {
        scheduleSeq += 1
        scheduled.append((at: clock + seconds, seq: scheduleSeq, body: body))
    }

    /// Runs every pending block in virtual-time order, including blocks scheduled while draining,
    /// until nothing is left. The cap is also an I2 assertion: a repeating timer never settles.
    func drain(limit: Int = 100_000) {
        var steps = 0
        while !scheduled.isEmpty {
            steps += 1
            precondition(steps < limit, "the scheduler never settled — something repeats (I2)")
            var next = 0
            for i in scheduled.indices
            where (scheduled[i].at, scheduled[i].seq) < (scheduled[next].at, scheduled[next].seq) {
                next = i
            }
            let due = scheduled.remove(at: next)
            clock = max(clock, due.at)
            due.body()
        }
    }

    // MARK: - WindowSource

    func setMessagingTimeout(_ seconds: Float) {}
    func isTrusted(prompt: Bool) -> Bool { trusted }
    // No real observer is ever registered, which is the point: the coordinator suite is hermetic
    // and a real app activating mid-test cannot touch the model.
    func subscribeAvailability() {}
    func subscribeWorkspace() {}
    func observeRunningApps() {}
    func startWatchingGrant() {}
    func stopWatchingGrant() {}

    /// finding 92: the order `runningApps` answers in, for a test that needs it to differ from
    /// sorted pid order. Bar order comes from this list, so without an order that is neither
    /// sorted nor hash order, a pass that iterates `tracked` by hash cannot be told apart from one
    /// that sorts. A pid listed here but absent from `apps` is skipped, exactly as a process that
    /// exited between two reads.
    var runningAppOrder: [pid_t]?

    var runningApps: [RunningApp] {
        // Sorted so discovery order — and therefore I5's sequence — is deterministic.
        (runningAppOrder ?? apps.keys.sorted()).compactMap { pid in
            apps[pid].map {
                // `name` **and** `bundleID` nil here, mirroring the real source exactly: both are
                // bundle lookups that §3.1 keeps off the once-a-second churn path. A coordinator that
                // read the identifier from this list instead of from `runningApp(pid:)` would find
                // nil and no app would ever be pinnable — which is why the fake must not be generous.
                RunningApp(pid: pid, isTerminated: $0.isTerminated,
                           isProhibited: $0.isProhibited, name: nil, bundleID: nil)
            }
        }
    }

    func runningApp(pid: pid_t) -> RunningApp? {
        guard let app = apps[pid] else { return nil }
        return RunningApp(pid: pid, isTerminated: app.isTerminated,
                          isProhibited: app.isProhibited, name: app.name, bundleID: app.bundleID)
    }

    func isRunning(pid: pid_t) -> Bool { apps[pid]?.isRunning ?? false }
    func isHidden(pid: pid_t) -> Bool? { apps[pid].flatMap { $0.isHidden } }

    func createObserver(pid: pid_t) -> Result<ObserverRef, AXFailure> {
        if let failure = createObserverFailure { return .failure(failure) }
        let observer = observers[pid] ?? ObserverRef(token: Int(pid))
        observers[pid] = observer
        return .success(observer)
    }

    func addNotification(
        _ observer: ObserverRef, _ element: ElementRef, _ name: String
    ) -> AXFailure? {
        // A refused registration delivers nothing, so it must not be recorded: fidelity rule 1
        // is what makes "adopted but never told about moves" observable.
        if let failure = addNotificationFailure[name] { return failure }
        registrations.insert(Registration(observer: observer, element: element, name: name))
        return nil
    }

    func activate(_ observer: ObserverRef) {}
    // finding 33: registrations deliberately survive this, so a queued callback can still be
    // delivered to a coordinator that has already detached the pid.
    func deactivate(_ observer: ObserverRef) {}

    func appElement(pid: pid_t) -> ElementRef { ElementRef(token: Int(pid)) }

    func windows(of app: ElementRef) -> Result<[ElementRef], AXFailure> {
        guard let pid = owner[app], var state = apps[pid] else { return .failure(.gone) }
        if let failure = state.windowsFailure, state.windowsFailuresLeft > 0 {
            state.windowsFailuresLeft -= 1
            apps[pid] = state
            return .failure(failure)
        }
        return .success(state.listed)
    }

    func probeRole(of element: ElementRef) -> Result<Void, AXFailure> {
        if let failure = roleFailure[element] { return .failure(failure) }
        return .success(())
    }

    func windowNumber(of element: ElementRef) -> Result<WindowNumber, AXFailure> {
        if let failure = widFailure[element] { return .failure(failure) }
        guard let wid = wids[element] else { return .failure(.gone) }
        return .success(wid)
    }

    func title(of element: ElementRef) -> String? { titles[element] }
    func isMinimized(_ element: ElementRef) -> Bool? { minimized[element] }

    func focusedWindow(of app: ElementRef) -> Result<ElementRef, AXFailure> {
        guard let pid = owner[app], let focused = apps[pid]?.focused else { return .failure(.unknown) }
        return .success(focused)
    }

    func pid(of element: ElementRef) -> pid_t? { owner[element] }

    /// §11d: the write, plus the two things a real AX write also does — it changes the world the
    /// next `CGWindowList` read sees, and it makes the window's own AX server post
    /// `kAXWindowResized`.
    ///
    /// The echo is **scheduled, never delivered synchronously**, because a real observer delivers on
    /// the run loop after the write returns. Delivering it inline would re-enter the coordinator in
    /// the middle of the pass that made the write and would test a situation that cannot happen.
    func setWindowSize(_ element: ElementRef, width: Double, height: Double) -> AXFailure? {
        sizeWrites.append((element: element, width: width, height: height))
        if let failure = resizeFailure { return failure }
        let applied = resizeClamp?(height) ?? height
        if let wid = wids[element], let index = onScreen.firstIndex(where: { $0.wid == wid }) {
            let old = onScreen[index]
            onScreen[index] = ListedWindow(
                wid: old.wid, pid: old.pid,
                // Origin untouched: I7 says shorten, never move, and a fake that moved the window
                // itself would make that assertion vacuous.
                bounds: Rect(x: old.bounds.x, y: old.bounds.y, width: width, height: applied)
            )
        }
        // The element cannot be captured by a `@Sendable` closure (it holds a CF handle), so the
        // echoes queue here and one scheduled flush drains them in order.
        pendingEchoes.append(contentsOf: repeatElement(element, count: resizeEchoCount))
        after(0) { [weak self] in self?.flushResizeEchoes() }
        return nil
    }

    private func flushResizeEchoes() {
        let echoes = pendingEchoes
        pendingEchoes = []
        for element in echoes { _ = deliverFromWindow(kAXWindowResizedNotification, element) }
    }

    func onScreenWindows() -> [ListedWindow] {
        onScreenReads += 1
        return onScreen
    }

    func displayFrames() -> [DisplayFrame] { displays }

    /// finding 88's degradation modelled where it actually happens: a missing symbol answers
    /// "nothing is fullscreen", it does not raise anything.
    func fullscreenDisplays(_ displays: Set<DisplayNumber>) -> Set<DisplayNumber> {
        guard spaceTypeAvailable else { return [] }
        return fullscreen.intersection(displays)
    }
}
