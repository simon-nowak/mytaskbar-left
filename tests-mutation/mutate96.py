#!/usr/bin/env python3
"""Findings 94 / 95 / 96 mutation check, same shape as mutate.py / 93 / 94 / 97.

Eight probes. The three worth having above the rest:

  * 94 needs **both** halves. The plan's own wording ("carry the owning pid on windowDestroyed and
    remove only when windows[wid]?.pid == pid") is a no-op on its own scenario, because the
    reducer's re-discovery guard refuses to overwrite the stale entry — so at the moment the
    delayed destroy arrives the model still attributes the wid to the *old* owner and the pid check
    passes. Probe 2 is that no-op.
  * 95's part 1 (moving the activation-policy filter off the removal decision) is **not
    separately observable** once part 2 is in: a `.prohibited` app is a live registered
    application, so the corroboration answers "still alive" and refuses the detach either way.
    Probe 3 therefore reverts finding 95 whole. Part 1 is kept anyway — it is what makes `live`
    mean live for the next consumer of that set — but no test distinguishes it, and that is
    recorded here rather than dressed up as a proof.
  * 95's literal wording ("build `live` from all running pids minus our own") drops `isTerminated`
    from `live` as well, which stops `quarantined.formIntersection(live)` from ever clearing. Probe
    5 shows the pre-existing suite catches it, which is why only `isProhibited` moved.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"
MODEL = ROOT / "Sources/MyTaskbar/WindowModel.swift"

PID_GUARD = "            guard windows[wid]?.pid == pid else { return }\n"
EVICT = ("            if let stale = windows[wid], stale.pid != pid {\n"
         "                windows.removeValue(forKey: wid)\n"
         "                // The highlight must not be inherited by whatever now holds the number (M3).\n"
         "                clearFocus(ifWid: wid)\n"
         "            }\n")
LEDGER_LOOKUP = "            let seq = windowSeqs[pid]?[wid] ?? minted\n"
LEDGER_CLEAR = "            windowSeqs.removeValue(forKey: pid)\n"
LIVE_FILTER = "            guard pid > 0, pid != ownPID, !app.isTerminated else { continue }\n"
SWEEP = "        for pid in Array(tracked.keys) where !live.contains(pid) && !source.isRunning(pid: pid) {\n"
RESYNC_OWNER = "            guard let known = model.windows[wid], known.pid == app.pid,\n"

CROSS_PID_WRITE = "testAReconcileOfTheOldOwnerCannotMutateTheWindowThatReusedItsWid"
REUSED_WID = "testADelayedDestroyFromOneAppMayNotRemoveAnotherAppsWindowThatReusedTheWid"
PROHIBITED = "testAnAppThatFlipsToProhibitedWhileTrackedKeepsItsWindowsAndItsBarPosition"
CORROBORATE = "testATrackedPidMissingFromOneRunningAppsReadIsCorroboratedBeforeAnythingIsRemoved"
LEDGER = "testARediscoveredWindowKeepsItsPositionButARelaunchedAppDoesNot"
QUARANTINE = "testUnsupportedQuarantinesThePidAndTheQuarantineClearsWhenItLeavesTheLiveSet"

# Each mutation is (name, [(path, old, new), ...], test): finding 95 needs two edits at once,
# because its two halves overlap — see the note on probe 3.
MUTATIONS = [
    # 94, half 1: the shipped bug — a bare wid-keyed removal with no owner check.
    ("94: windowDestroyed removes by wid with no owner check (the shipped bug)",
     [(MODEL, PID_GUARD, "            _ = pid\n")], REUSED_WID),

    # 94, half 2: the plan's fix implemented literally and nothing else. The stale entry keeps the
    # wid, so the pid check passes on the delayed destroy and B loses its window anyway.
    ("94: pid check kept but the stale owner is never evicted (the plan's fix as a no-op)",
     [(MODEL, EVICT, "")], REUSED_WID),

    # 94, one layer up: the same keying question inside `resyncExistingWindows`, which walks the
    # *old* app's element cache and writes to the model by wid.
    ("94: resyncExistingWindows writes across pids (one app's element mutates another's window)",
     [(COORD, RESYNC_OWNER, "            guard let known = model.windows[wid],\n")], CROSS_PID_WRITE),

    # 95 reverted whole, i.e. the state that shipped. Both halves at once **on purpose**: with the
    # corroboration still in place the policy filter alone changes nothing observable, because a
    # `.prohibited` app is a live registered application and `isRunning` answers true for it. So the
    # corroboration is a strict superset of part 1 for *this* trigger; part 1 is kept because it is
    # what makes `live` actually mean live for any future third consumer of the set, not because a
    # test can tell. Stated here rather than left for someone to discover.
    ("95: reverted whole — policy filter on the removal decision *and* a one-strike sweep",
     [(COORD, LIVE_FILTER,
       "            guard pid > 0, pid != ownPID, !app.isTerminated, !app.isProhibited else { continue }\n"),
      (COORD, SWEEP, "        for pid in Array(tracked.keys) where !live.contains(pid) {\n")],
     PROHIBITED),

    # 95, second half: the sweep back to one strike.
    ("95: the sweep detaches on a single runningApps read, uncorroborated",
     [(COORD, SWEEP, "        for pid in Array(tracked.keys) where !live.contains(pid) {\n")],
     CORROBORATE),

    # 95's literal wording: isTerminated dropped from `live` too. Caught by the pre-existing
    # quarantine test, which is the reason it was not done.
    ("95 literal: isTerminated also dropped from `live`, so the quarantine never clears",
     [(COORD, LIVE_FILTER, "            guard pid > 0, pid != ownPID else { continue }\n")],
     QUARANTINE),

    # 96, half 1: mint on every discovery — i.e. no ledger at all.
    ("96: re-adoption mints a fresh seq instead of looking it up (no ledger)",
     [(MODEL, LEDGER_LOOKUP, "            let seq = minted\n")], LEDGER),

    # 96, half 2: the ledger outlives the app, so a relaunch under a recycled pid inherits a dead
    # app's layout.
    ("96: the ledger is not cleared on .appTerminated",
     [(MODEL, LEDGER_CLEAR, "")], LEDGER),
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
for name, edits, test in MUTATIONS:
    originals = {path: path.read_text() for path, _, _ in edits}
    if any(old not in originals[path] for path, old, _ in edits):
        results.append((name, test, "PATTERN-MISSING"))
        continue
    try:
        for path, old, new in edits:
            path.write_text(path.read_text().replace(old, new, 1))
        results.append((name, test, run(test)))
    finally:
        for path, text in originals.items():
            path.write_text(text)

print()
for name, test, outcome in results:
    verdict = "caught" if outcome == "FAIL" else ("!!! NOT CAUGHT" if outcome == "PASS" else outcome)
    print(f"{verdict:>16}  {name}")
    if outcome != "FAIL":
        print(f"{'':16}  -> {test}")
