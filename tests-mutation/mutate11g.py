#!/usr/bin/env python3
"""Mutation check for §11g / finding 103 — per-display arrival order (PLAN:1280).

Named for the section, not the finding: `mutate103.py` is M4/§11b's script and the finding
numbering collides with it.

Fourteen probes over the two surfaces this change adds: the mint loop inside `.onScreenSnapshot`, and
`orderKey`'s second component now being *this display's* arrival number. Probe 1 is the reported
defect reverted verbatim; probe 4 is finding 92 re-committed on the new loop; probes 8 and 9 are the
first-placement defect this implementation actually shipped and had to fix (`swift test` failure
recorded in the report, not paraphrased); probe 14 covers the one pre-existing line the change
restructured.

One probe is probabilistic and says so rather than pretending otherwise: probe 4 leaves the mint
order to `windows.keys` hash order, which is seeded per process, so it could coincide with the
asserted order once in 8! ≈ 40320 runs. That is exactly why that fixture carries eight apps rather
than the two the report describes — with two apps it would report NOT CAUGHT half the time, and a
probe that only asserted *stability* rather than a specific order would be worthless at any size.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODEL = ROOT / "Sources/MyTaskbar/WindowModel.swift"

KEY = (
    "        return (app?.bundleID.flatMap { ranks[$0] } ?? Int.max,\n"
    "                displaySeqs[display]?[pid] ?? app?.seq ?? 0)"
)
BAR_SORT = (
    "            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }"
)
ARRIVALS = (
    "                windows.values\n"
    "                    .compactMap { w in\n"
    "                        byWid[w.wid].map { (seq: w.seq, wid: w.wid, pid: w.pid, display: $0) }\n"
    "                    }\n"
    "                    .sorted { $0.seq < $1.seq }"
)
RETAIN = "                guard displaySeqs[a.display]?[a.pid] == nil else { continue }\n"
FIRST_PLACEMENT = (
    "                if let discovered = apps[a.pid]?.seq,\n"
    "                   !displaySeqs.contains(where: { $0.value[a.pid] != nil }) {\n"
    "                    displaySeqs[a.display, default: [:]][a.pid] = discovered\n"
    "                } else {\n"
    "                    displaySeqs[a.display, default: [:]][a.pid] = nextSeq\n"
    "                    nextSeq += 1\n"
    "                }"
)
CLEAR = "            displaySeqs = displaySeqs.mapValues { $0.filter { $0.key != pid } }\n"
OFFSCREEN = "            for wid in windows.keys { windows[wid]?.isOnScreen = false }\n"

# The bug as shipped: one global first-seen number ordering every bar.
GLOBAL_SEQ = (
    "        return (app?.bundleID.flatMap { ranks[$0] } ?? Int.max,\n"
    "                app?.seq ?? 0)"
)

MUTATIONS = [
    ("§11g: the reported defect reverted — one global first-seen number orders every bar",
     MODEL, KEY, GLOBAL_SEQ,
     "testAnAppArrivingOnANewDisplayLandsLastOnThatBar"),

    ("…and the same revert puts the arrival order back to global first-seen (8-app probe)",
     MODEL, KEY, GLOBAL_SEQ,
     "testAppsArrivingInOneSnapshotAreOrderedByDiscoveryNotByHashOrder"),

    # The bar is sorted by *a* display's arrival order, just not its own. One wrong argument.
    ("every bar sorted by the main display's arrival order instead of its own",
     MODEL, BAR_SORT,
     "            .sorted { orderKey($0.pid, on: mainDisplayID, ranks) "
     "< orderKey($1.pid, on: mainDisplayID, ranks) }",
     "testAnAppArrivingOnANewDisplayLandsLastOnThatBar"),

    # finding 92, re-committed on the loop §11g adds. Probabilistic: see the module docstring.
    ("finding 92 again: the mint order left to `windows.keys` hash order",
     MODEL, ARRIVALS,
     "                windows.values\n"
     "                    .compactMap { w in\n"
     "                        byWid[w.wid].map { (seq: w.seq, wid: w.wid, pid: w.pid, display: $0) }\n"
     "                    }",
     "testAppsArrivingInOneSnapshotAreOrderedByDiscoveryNotByHashOrder"),

    # The naive fix: mint while walking the snapshot itself. `tags` is `CGWindowList`'s
    # front-to-back z-order, so the bar would reshuffle on every click — I5's original clause.
    ("the mint driven from the `tags` array, i.e. from `CGWindowList` z-order",
     MODEL, ARRIVALS,
     "                tags.compactMap { t in\n"
     "                    windows[t.wid].map {\n"
     "                        (seq: $0.seq, wid: t.wid, pid: $0.pid, display: t.displayID)\n"
     "                    }\n"
     "                }",
     "testAppsArrivingInOneSnapshotAreOrderedByDiscoveryNotByHashOrder"),

    ("the mint order reversed — newest-discovered arrives first",
     MODEL, ARRIVALS, ARRIVALS.replace("$0.seq < $1.seq", "$0.seq > $1.seq"),
     "testAnAppSpanningTwoDisplaysAtColdStartIsOrderedByArrivalOnEachBar"),

    ("…and the same reversal on the eight apps that arrive together",
     MODEL, ARRIVALS, ARRIVALS.replace("$0.seq < $1.seq", "$0.seq > $1.seq"),
     "testAppsArrivingInOneSnapshotAreOrderedByDiscoveryNotByHashOrder"),

    # Retention is the half of the report that already worked: re-mint on every pass and an app
    # that comes home lands at the end of the bar it started on.
    ("retention dropped — the arrival number is re-minted on every snapshot",
     MODEL, RETAIN, "",
     "testReturningToItsOriginalDisplayRestoresThePreviousSlot"),

    # My own defect, found by writing the test rather than by reading §11g, which does not mention
    # this branch at all: treat an app's first placement as an arrival and restoring a window that
    # was minimized since before launch sends its app to the end of the bar it already sat on.
    ("an app's first placement treated as an arrival — a restored window moves its app",
     MODEL, FIRST_PLACEMENT,
     "                displaySeqs[a.display, default: [:]][a.pid] = nextSeq\n"
     "                nextSeq += 1",
     "testRestoringAWindowMinimizedSinceBeforeLaunchDoesNotMoveItsApp"),

    # ...and the same branch collapsed the other way, which is the reported bug back again: every
    # placement keeps the discovery number, so the oldest app leads every bar it ever reaches.
    ("...and the same branch collapsed the other way — no arrival ever draws a fresh number",
     MODEL, FIRST_PLACEMENT,
     "                displaySeqs[a.display, default: [:]][a.pid] = apps[a.pid]?.seq ?? nextSeq",
     "testAnAppArrivingOnANewDisplayLandsLastOnThatBar"),

    ("the `.appTerminated` clear deleted — a recycled pid inherits the dead app's slot",
     MODEL, CLEAR, "",
     "testANewAppUnderARecycledPidDoesNotInheritTheOldAppsSlot"),

    # A constant fallback gives every never-tagged app the same key, and Swift's sort is not
    # stable: finding 62's reshuffle through the one branch with no arrival to sort by.
    ("the fallback made a shared constant instead of the app's own first-seen sequence",
     MODEL, KEY,
     "        return (app?.bundleID.flatMap { ranks[$0] } ?? Int.max,\n"
     "                displaySeqs[display]?[pid] ?? 0)",
     "testAppsWithNoArrivalOnTheirBarKeepFirstSeenOrder"),

    ("§11g's boundary breached: the pin rank dropped, so arrival order decides everything",
     MODEL, KEY,
     "        return (0, displaySeqs[display]?[pid] ?? app?.seq ?? 0)",
     "testAPinnedAppKeepsItsPinnedPositionOnEveryDisplay"),

    # The one pre-existing line this change restructured (the branch became a blanket clear plus
    # the arrivals loop), so it is re-proven rather than assumed.
    ("invariant I1's negative half lost in the restructure — nothing ever goes off-screen",
     MODEL, OFFSCREEN, "",
     "testWindowOnAnotherSpaceIsOffTheBarButStaysInTheModel"),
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
