#!/usr/bin/env python3
"""Mutation check for finding 104 — the drop edits the list its own bar draws (PLAN:1012 + PLAN:1297).

Named for the finding; `mutate103.py` is §11b's script and `mutate11g.py` is finding 103's, because the
numbering already collides.

Eight probes over one surface: `WindowModel.appOrder(moving:onto:after:on:)` and the tail it edits.
Finding 104 is the *junction* of two correct features — §11b stored the drop against global first-seen
order, §11g made the rendered tail per-display arrival order — so probes 1 and 2 are the defect
reverted verbatim, and probes 3 and 6 are the two wrong implementations that look right while reading.

Two things no probe here can catch, stated rather than implied:

  * **`BarController`'s `on: id` capture.** The display reaches the model from the closure `place()`
    installs per panel, and `place()` needs real `NSScreen`s; `handle(_:on:)` is private. So the wiring
    that decides *which* bar is named is not test-reachable — the same limit §11b's script records for
    `BarView.mouseDown/Dragged/Up`. What replaces the probe is that the parameter is **required**: a
    caller that does not know which bar it is dropping on does not compile. A defaulted `on:` would put
    this defect one forgotten argument away and no test would see it.
  * **`ranks` in `unpinnedBundleIDs`' comparator.** Passing `[:]` instead is an *equivalent* mutant, not
    an uncaught one: it changes only where the pinned apps sort, and they are then dropped by `seen`,
    which cannot disturb the relative order of the entries that survive. Recorded here for the same
    reason §11b's script records its `dragged != landing` clause.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODEL = ROOT / "Sources/MyTaskbar/WindowModel.swift"

TAIL_SORT = (
    "        return apps.values\n"
    "            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }"
)
IDS = "        var ids = appOrder + unpinnedBundleIDs(on: display)"
INSERT = "        ids.insert(dragged, at: after ? now + 1 : now)"

# The defect as it shipped: the tail ordered by the *global* first-seen sequence, which is what §11b
# wrote and what §11g then made disagree with the bar.
GLOBAL_SEQ = (
    "        return apps.values\n"
    "            .sorted { $0.seq < $1.seq }"
)

WORKED = "testADropIsComputedAgainstTheOrderTheDropsOwnBarDraws"
NO_REGRESSION = "testADropOnABarWhoseArrivalOrderMatchesFirstSeenOrderIsUnchanged"
PINNED = "testAPinnedAppLandsInTheSameSlotWhicheverBarTheDropHappenedOn"

MUTATIONS = [
    ("finding 104 reverted: the tail ordered by global first-seen, not by the drop's own bar",
     MODEL, TAIL_SORT, GLOBAL_SEQ, WORKED),

    ("…and the same revert on two bars whose tails genuinely differ",
     MODEL, TAIL_SORT, GLOBAL_SEQ, PINNED),

    # The brief's own hazard: a *second copy* of the ordering rule instead of `orderKey`, which is how
    # the desync happened in the first place — and the copy drifts at the fallback. A shared constant
    # ties every app with no arrival on this bar, so the sort has nothing to order them by (finding 62).
    ("a second copy of the ordering rule, with the fallback a constant instead of `app.seq`",
     MODEL, TAIL_SORT,
     "        return apps.values\n"
     "            .sorted { (displaySeqs[display]?[$0.pid] ?? 0) < (displaySeqs[display]?[$1.pid] ?? 0) }",
     WORKED),

    # One wrong argument, and the drop is computed against a bar the user is not looking at. This is
    # probe 3 of mutate11g on the other side of the same feature.
    ("the drop computed against display 1's order instead of its own bar's",
     MODEL, IDS, "        var ids = appOrder + unpinnedBundleIDs(on: 1)", WORKED),

    # §11g's boundary on the drop side: "make ordering per-display" reads as though it should reach the
    # pins too. It must not — a pinned app is pinned everywhere and the rank dominates.
    ("§11g's boundary breached on the drop side: arrival order reorders the pinned apps too",
     MODEL, IDS,
     "        var ids = apps.values.sorted {\n"
     "            (displaySeqs[display]?[$0.pid] ?? $0.seq) < (displaySeqs[display]?[$1.pid] ?? $1.seq)\n"
     "        }.compactMap { $0.bundleID }",
     PINNED),

    # The tempting narrowing: "order the tail by this display's arrival, and only include apps that are
    # on it". Then a drop on one bar silently drops every other bar's app from the stored list, so those
    # apps lose their slot — §11b's "ids for apps that are not running are kept" through a new door.
    ("the tail narrowed to apps on the drop's bar — apps on other bars lose their stored slot",
     MODEL, TAIL_SORT,
     "        return apps.values\n"
     "            .filter { displaySeqs[display]?[$0.pid] != nil }\n"
     "            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }",
     WORKED),

    # The two below prove the no-regression test is not inert: it is the only assertion that a bar where
    # arrival and first-seen agree still gets §11b's exact answer, so it has to fail for real reasons.
    ("the tail ordered newest-first, on the bar where arrival and first-seen agree",
     MODEL, TAIL_SORT,
     "        return apps.values\n"
     "            .sorted { orderKey($0.pid, on: display, ranks) > orderKey($1.pid, on: display, ranks) }",
     NO_REGRESSION),

    ("the drop side inverted, on the bar where arrival and first-seen agree",
     MODEL, INSERT, "        ids.insert(dragged, at: after ? now : now + 1)", NO_REGRESSION),
]


def run(test):
    p = subprocess.run(["swift", "test", "--filter", test], cwd=ROOT,
                       capture_output=True, text=True, timeout=900)
    out = p.stdout + p.stderr
    if "Build complete" not in out and "error:" in out:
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
