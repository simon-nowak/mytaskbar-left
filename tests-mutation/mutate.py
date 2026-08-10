#!/usr/bin/env python3
"""Mutation check: break one invariant at a time, prove the matching test catches it, restore."""
import subprocess, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"

BLOCK = (
    '        var remaining = Set(tracked.keys)\n'
    '        for app in source.runningApps where remaining.contains(app.pid) {\n'
    '            remaining.remove(app.pid)\n'
    '            scheduleAttach(app.pid)\n'
    '        }\n'
    '        for pid in remaining.sorted() { scheduleAttach(pid) }'
)

MUTATIONS = [
    ("90 second half: rediscoverAll without the per-tracked-pid retry loop",
     COORD,
     BLOCK,
     "",
     "testLockedColdStartTracksEveryAppWithNoWindowsAndTheUnlockTriggerCompletesTheModel"),

    ("92: retry loop driven from dictionary hash order again",
     COORD,
     BLOCK,
     "        for pid in Array(tracked.keys) { scheduleAttach(pid) }",
     "testTheUnlockPassRebuildsTheBarInRunningAppsOrderNotDictionaryHashOrder"),

    ("92: hash order swapped for sorted pids — deterministic, still not runningApps order",
     COORD,
     BLOCK,
     "        for pid in tracked.keys.sorted() { scheduleAttach(pid) }",
     "testTheUnlockPassRebuildsTheBarInRunningAppsOrderNotDictionaryHashOrder"),

    ("60: reaper removes on the first confirmation",
     COORD,
     "        let confirmed = failing.intersection(app.reapCandidates)",
     "        let confirmed = failing",
     "testTheReaperNeedsTwoConsecutiveConfirmationsBeforeRemovingAWindow"),

    ("60: reaper removes on absence alone, without the probe",
     COORD,
     "            if case .failure(.gone) = source.probeRole(of: element) {\n                failing.insert(wid)\n                deadElements.append(element)\n            }",
     "            failing.insert(wid)\n            deadElements.append(element)",
     "testAWindowAbsentFromKAXWindowsIsNotRemovedWhileItsProbeSaysUnknown"),

    ("82: removal keyed by wid instead of element",
     COORD,
     "            confirmed.contains(entry.wid) && deadElements.contains(entry.element)",
     "            confirmed.contains(entry.wid)",
     "testACrossPassElementSwapRemovesNothingAndChangesNoSequence"),

    ("89: reconcile drops the spurious-gone guard",
     COORD,
     "        case .failure(.gone) where isSpuriousGone(pid): scheduleTagPass()",
     "        case .failure(.gone) where false: scheduleTagPass()",
     "testSpuriousGoneFromALiveAppRemovesNothingAndDoesNotMoveItAlongTheBar"),

    ("89: attach drops the spurious-gone guard",
     COORD,
     "        case .failure(.gone) where isSpuriousGone(pid): scheduleAttach(pid, attempt: attempt + 1)",
     "        case .failure(.gone) where false: scheduleAttach(pid, attempt: attempt + 1)",
     "testGoneFromALiveAppIsRetriedWithinTheBoundedBackoff"),

    ("24: the three window notifications registered on the app element",
     COORD,
     "            if let failure = source.addNotification(app.observer, element, notification) {",
     "            if let failure = source.addNotification(app.observer, app.element, notification) {",
     "testDestroyAndMinimizeAreRegisteredOnTheWindowElementNotTheAppElement"),

    ("26: adopt without the liveness probe",
     COORD,
     "        if case .failure(let failure) = source.probeRole(of: element) {\n            return .failure(failure)\n        }",
     "",
     "testAStaleElementIsNotAdoptedWhenItsRoleProbeSaysInvalidUIElement"),

    # `bundleID:` was added to TrackedApp by M4 (§11b); without it this probe no longer compiles
    # and reports BUILD-ERROR rather than a verdict, which is how the staleness was found.
    ("33: handle() without the tracked-pid guard is not expressible; assert the guard's effect",
     COORD,
     "        guard let pid = source.pid(of: element), let app = tracked[pid] else { return }",
     "        guard let pid = source.pid(of: element) else { return }\n        let app = tracked[pid] ?? TrackedApp(pid: pid, element: source.appElement(pid: pid), observer: ObserverRef(token: 0), name: \"x\", bundleID: nil)",
     "testAQueuedNotificationForATerminatedPidNeitherCrashesNorResurrectsTheApp"),

    ("58: quarantine never cleared by the live set",
     COORD,
     "        quarantined.formIntersection(live)",
     "",
     "testUnsupportedQuarantinesThePidAndTheQuarantineClearsWhenItLeavesTheLiveSet"),

    ("58: terminate does not clear the quarantine",
     COORD,
     "            quarantined.remove(pid)\n            detach(pid)",
     "            detach(pid)",
     "testTerminationClearsTheQuarantine"),

    ("58: .unsupported is retried instead of quarantined",
     COORD,
     "        case .failure(.unsupported): detach(pid); quarantine(pid, reason: .unsupported)\n        // finding 89",
     "        case .failure(.unsupported): detach(pid)\n        // finding 89",
     "testUnsupportedQuarantinesThePidAndTheQuarantineClearsWhenItLeavesTheLiveSet"),

    ("88: the two private symbols made consistent (the warned-against wrong move)",
     COORD,
     "        guard source.windowIdentityAvailable else {",
     "        guard source.windowIdentityAvailable, source.spaceTypeAvailable else {",
     "testAMissingSpaceTypeSymbolNeverHidesTheBarAndChangesNoStatus"),

    ("87: fullscreen asked globally instead of per live display",
     COORD,
     "        fullscreenDisplays = source.fullscreenDisplays(liveDisplays)",
     "        fullscreenDisplays = source.fullscreenDisplays([99])",
     "testTheFullscreenQueryNamesOnlyTheDisplayThatIsFullscreen"),

    # §11d hoisted `listed` and `tags` into locals so one CGWindowList read feeds both the model
    # and the auto-resize pass, so this keys on the emit alone now. Same mutation, same semantics.
    ("I1: the on-screen snapshot allowed to remove",
     COORD,
     "        emit([.onScreenSnapshot(tags)])",
     "        emit(tags.isEmpty ? [] : [.onScreenSnapshot(tags)])\n        for w in model.windows.values where !tags.contains(where: { $0.wid == w.wid }) {\n            emit([.windowDestroyed(pid: w.pid, wid: w.wid)])\n        }",
     "testTheOnScreenListNeverRemovesAWindowFromTheModel"),

    ("90 first half: rediscoverAll without scanApps",
     COORD,
     "        scanApps()\n        // The set semantics",
     "        // The set semantics",
     "testAnAppThatNeverAttachedIsRecoveredByTheUnlockTriggerWithNoAppListChurn"),
]


def run(test):
    p = subprocess.run(["swift", "test", "--filter", test], cwd=ROOT,
                       capture_output=True, text=True)
    out = p.stdout + p.stderr
    if "error:" in out and "Executed" not in out:
        return "BUILD-ERROR"
    if " with 0 failures" in out and "Executed 1 test" in out:
        return "PASS"
    return "FAIL"


results = []
for name, path, old, new, test in MUTATIONS:
    original = path.read_text()
    if old not in original:
        results.append((name, test, "PATTERN-MISSING"))
        continue
    try:
        path.write_text(original.replace(old, new, 1))
        results.append((name, test, run(test)))
    finally:
        path.write_text(original)

print()
for name, test, outcome in results:
    verdict = "caught" if outcome == "FAIL" else ("!!! NOT CAUGHT" if outcome == "PASS" else outcome)
    print(f"{verdict:>16}  {name}")
    if outcome != "FAIL":
        print(f"{'':16}  -> {test}")
