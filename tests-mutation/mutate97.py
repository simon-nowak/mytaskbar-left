#!/usr/bin/env python3
"""finding 97 mutation check: the hidden seed, same shape as mutate.py / mutate93.py / mutate94.py.

Four probes. The first is the shipped bug itself. The fourth is the one worth having: the seed's
*position* in the event array is load-bearing (`.appHidden` is `apps[pid]?.isHidden = true`, and the
app group does not exist until `.windowDiscovered` creates it), and a claim like that in a comment
is worth nothing until a mutation proves the test notices.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"

SEED_CALL = "        events += hiddenResync(pid: pid)\n"
ORDERED = "        events += discoveries\n" + SEED_CALL
GUARD = "        guard let hidden = source.isHidden(pid: pid),\n"
BOTH_DIRECTIONS = "        return [hidden ? .appHidden(pid: pid) : .appUnhidden(pid: pid)]\n"

FINDING_97 = "testAnAppAlreadyHiddenBeforeLaunchHasItsWindowsOnTheBar"
RESYNC = "testAStaleHiddenFlagIsResyncedFromTheWorldButNeverFromAnUnansweredRead"

MUTATIONS = [
    # The shipped bug: isHidden seeded from the notification only. This is finding 97 verbatim.
    ("97: nothing seeds isHidden at discovery (the shipped bug)",
     COORD, SEED_CALL, "", FINDING_97),

    # finding 59's rule dropped for the second state: a nil read guessed as `false`. The dangerous
    # direction — it clears a real hide and takes every one of that app's windows off the bar (I1).
    ("59/97: an unanswered isHidden guessed as false",
     COORD, GUARD,
     "        let hidden = source.isHidden(pid: pid) ?? false\n        guard\n",
     RESYNC),

    # Seed but do not resync: the flag can then only ever go true, so a dropped didUnhide dims
    # every one of that app's items for its lifetime.
    ("97: seeded one direction only, so a stale hidden flag never clears",
     COORD, BOTH_DIRECTIONS,
     "        return hidden ? [.appHidden(pid: pid)] : []\n",
     RESYNC),

    # The ordering trap named in the comment: the seed emitted before this pass's discoveries.
    # `.appHidden` then lands on an app group that does not exist yet and is a silent no-op on the
    # one pass that matters.
    ("97: seed emitted before the discoveries that create the app group",
     COORD, ORDERED, SEED_CALL + "        events += discoveries\n", FINDING_97),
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
