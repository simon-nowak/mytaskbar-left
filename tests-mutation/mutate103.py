#!/usr/bin/env python3
"""Mutation check for M4 / §11b — drag to reorder (PLAN:979).

Twenty-three probes over the three surfaces the feature adds: the reducer's amended I5 sort key, the
pure reorder arithmetic, and the press-versus-drag gesture. Each one is a defect that either has
shipped in this codebase before (probe 12 is the exact no-op this implementation made and had to
fix) or is one §11b's own hazard table names.

What no probe here can catch, stated once rather than implied:

  * `BarView.mouseDown/mouseDragged/mouseUp` themselves. They are coordinate conversion plus a
    hit-test, and driving them needs a synthesised `NSEvent` in a real `NSWindow` — unavailable
    under a locked screen. Every *decision* they delegate is probed; the delegation is not.
  * The two `UserDefaults` lines in `BarController` (read at `start()`, write on drop). Exercising
    them would write to the test runner's own defaults domain.
  * `WindowModel.appOrder(moving:onto:after:)`'s `dragged != landing` clause. Removing it changes no
    outcome: a same-identifier drop already returns nil one line later, because the dragged id is
    removed before the target is looked up again. Kept as documentation of the contract, and
    recorded here as not separately observable — the same honesty `scanApps`' `isProhibited` line
    carries.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODEL = ROOT / "Sources/MyTaskbar/WindowModel.swift"
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"
VIEW = ROOT / "Sources/MyTaskbar/BarView.swift"

# Re-pinned after §11g gave `orderKey` a display and made its second component that display's
# arrival number. Only the pattern moved: every mutation below still removes exactly the rank half.
KEY = (
    "        return (app?.bundleID.flatMap { ranks[$0] } ?? Int.max,\n"
    "                displaySeqs[display]?[pid] ?? app?.seq ?? 0)"
)
TAIL = "displaySeqs[display]?[pid] ?? app?.seq ?? 0)"
SANITISE = (
    "            var seen: Set<String> = []\n"
    "            appOrder = ids.filter { !$0.isEmpty && seen.insert($0).inserted }"
)
# Re-pinned again after finding 104 gave `unpinnedBundleIDs` a display and made its sort the shared
# `orderKey` rather than a second copy of the ordering rule. The mutation below is unchanged in intent:
# it still reverses the tail so a newly launched app prepends instead of appends.
UNPINNED_SORT = (
    "        return apps.values\n"
    "            .sorted { orderKey($0.pid, on: display, ranks) < orderKey($1.pid, on: display, ranks) }\n"
    "            .compactMap { app in"
)
RESYNC_GUARD = (
    "        guard let app = tracked[pid], let bundleID = app.bundleID, !app.windows.isEmpty,\n"
    "              model.apps[pid]?.bundleID != bundleID"
)
PRESSED_GUARD = (
    "        guard let origin, let pressed, case .window(_) = pressed.kind else { return .none }"
)
TARGET_GUARD = "        guard let target, target.pid != pressed.pid else { return .none }"
SPAN_WALK = (
    "    var first = index, last = index\n"
    "    while first > 0, items[first - 1].pid == pid { first -= 1 }\n"
    "    while last + 1 < items.count, items[last + 1].pid == pid { last += 1 }"
)
HIT_KIND = (
    "    guard let index = BarLayout.itemIndex(atX: x, slot: slot, count: items.count),\n"
    "          case .window(_) = items[index].kind"
)
INSERT = "        ids.insert(dragged, at: after ? now + 1 : now)"

# The rank is the whole feature, so it is probed against four separate tests: the reducer's own
# assertion plus each of the three findings (82/89/92) §11b names as the clause that matters.
RANK_TESTS = [
    ("I5/§11b: the user's rank dropped from the sort key — first-seen decides again (reducer)",
     "testUserOrderOverridesFirstSeenOrder"),
    ("…and the pinned app teleports to the end when it relaunches under a new pid (89's symptom)",
     "testAPinnedAppKeepsItsSlotWhenItQuitsAndRelaunchesUnderANewPid"),
    ("…and after a detach and re-adoption draws a fresh sequence (finding 89)",
     "testAPinnedAppKeepsItsSlotAcrossADetachAndReAdoption"),
    ("…and when the unlock recovery pass re-enumerates in a different order (finding 92)",
     "testAPinnedAppKeepsItsSlotWhenTheRecoveryPassReEnumeratesInADifferentOrder"),
]

MUTATIONS = [
    (name, MODEL, KEY, "        return (0, " + TAIL, test)
    for name, test in RANK_TESTS
] + [
    # `?? Int.max` is §11b's "an app not in the list sorts after those that are". Rank 0 is what a
    # `rank[bundleID ?? ""]` spelling would hand every unidentifiable app.
    ("§11b: an unpinned app ranked 0 instead of last — a nil identifier 'sorts first'",
     MODEL, KEY, "        return (app?.bundleID.flatMap { ranks[$0] } ?? 0,\n                " + TAIL,
     "testAnAppWithNoBundleIdentifierNeverSortsFirst"),

    ("…and the same rank puts an app the user never positioned in front of one they did",
     MODEL, KEY, "        return (app?.bundleID.flatMap { ranks[$0] } ?? 0,\n                " + TAIL,
     "testAnAppWithNoStoredOrderSortsAfterEveryAppThatHasOne"),

    # The stored list comes back from UserDefaults, which the user can edit. A duplicate gives two
    # apps the same rank, and Swift's sort is not stable: I5's reshuffle through a data file.
    ("the ingest sanitiser dropped — duplicate and empty entries reach a rank",
     MODEL, SANITISE, "            appOrder = ids",
     "testAnAppWithNoBundleIdentifierNeverSortsFirst"),

    ("the drop side inverted — the right half of a group lands the app before it",
     MODEL, INSERT, "        ids.insert(dragged, at: after ? now : now + 1)",
     "testTheDropSideComesFromTheCallerAndApplyingItTwiceIsANoOp"),

    # The oscillation defect, spelled out: derive the side from the *current* order rather than from
    # the cursor and every landed step flips the answer, so a stationary hand flickers the bar.
    ("the drop side derived from the current order instead of the cursor — the live drag oscillates",
     MODEL, INSERT, "        ids.insert(dragged, at: from < now ? now + 1 : now)",
     "testTheDropSideComesFromTheCallerAndApplyingItTwiceIsANoOp"),

    # A pinned app that has quit must keep its slot, or the next drag anywhere on the bar silently
    # unpins it — visible only to a user who had quit that app.
    ("stored ids for apps that are not running are regenerated away instead of kept in place",
     MODEL, "        var ids = appOrder + unpinnedBundleIDs(on: display)",
     "        var ids = unpinnedBundleIDs(on: display)",
     "testAnOrderEntryForAnAppThatIsNotRunningKeepsItsSlot"),

    # §11b's live-model rule rests on the unpinned tail being first-seen ordered: a newly launched
    # app then *appends*, and appending cannot move the two apps the drag is about.
    ("the unpinned tail ordered newest-first, so a mid-drag launch reorders the bar",
     MODEL, UNPINNED_SORT,
     "        return apps.values\n"
     "            .sorted { orderKey($0.pid, on: display, ranks) > orderKey($1.pid, on: display, ranks) }\n"
     "            .compactMap { app in",
     "testAMidDragInsertDoesNotChangeTheDropTarget"),

    ("the bundle identifier never emitted from the discovery pass — nothing is pinnable",
     COORD, "        events += bundleResync(pid: pid)\n", "",
     "testAPinnedAppKeepsItsSlotWhenItQuitsAndRelaunchesUnderANewPid"),

    # Probe 12: the defect this implementation actually made, reverted verbatim. The group does not
    # exist yet when `bundleResync` runs — this pass's discoveries are applied together, later — so
    # requiring it makes the seed a silent no-op on the one pass that creates the group.
    ("the no-op that shipped once: bundleResync requires the app group to already exist",
     COORD, RESYNC_GUARD,
     "        guard let app = tracked[pid], let bundleID = app.bundleID,\n"
     "              let group = model.apps[pid], group.bundleID != bundleID",
     "testAPinnedAppKeepsItsSlotWhenItQuitsAndRelaunchesUnderANewPid"),

    ("attach's late identifier fill deleted — an app unidentified at attach stays unpinnable",
     COORD,
     "        if tracked[pid]?.bundleID == nil { tracked[pid]?.bundleID = app.bundleID }\n", "",
     "testAnIdentifierThatDidNotResolveAtAttachIsPickedUpByALaterPass"),

    ("§11b threshold set to zero — every click on the bar becomes a drag",
     VIEW, "    static let threshold: CGFloat = 4", "    static let threshold: CGFloat = 0",
     "testAPressUnderTheDragThresholdIsStillAClick"),

    ("the threshold compared inclusively — a press exactly at 4 pt is a drag",
     VIEW,
     "            guard hypot(point.x - origin.x, point.y - origin.y) > Self.threshold",
     "            guard hypot(point.x - origin.x, point.y - origin.y) >= Self.threshold",
     "testAPressUnderTheDragThresholdIsStillAClick"),

    ("the click fallback inverted — a press that never moved releases as a drop",
     VIEW, "        guard dragging else {", "        guard !dragging else {",
     "testAPressUnderTheDragThresholdIsStillAClick"),

    ("…and the same inversion turns a completed drag into a click on the item it started from",
     VIEW, "        guard dragging else {", "        guard !dragging else {",
     "testAPressPastTheThresholdBecomesADragAndNeverAClick"),

    ("§5's grant item and §4's disabled item become draggable",
     VIEW, PRESSED_GUARD, "        guard let origin, let pressed else { return .none }",
     "testTheTwoSingleItemStatesAreNeitherDraggedNorADropTarget"),

    ("a drag inside one app group proposes a reorder — §11b moves groups, not windows",
     VIEW, TARGET_GUARD, "        guard let target else { return .none }",
     "testADragWithinOneAppGroupProposesNoReorder"),

    # §11b drags groups: the flip point has to be the middle of all of an app's windows, not of the
    # one the cursor is over. Without the outward walk, a three-window group flips two thirds early.
    ("the drop side measured from one window instead of the whole group's span",
     VIEW, SPAN_WALK, "    let first = index, last = index",
     "testTheDropSideFlipsAtTheMiddleOfTheWholeGroupsSpan"),

    ("the hit-test stops excluding non-app items, so §5's grant item becomes a drop target",
     VIEW, HIT_KIND,
     "    guard let index = BarLayout.itemIndex(atX: x, slot: slot, count: items.count)",
     "testTheTwoSingleItemStatesAreNeitherDraggedNorADropTarget"),

    ("a drop outside the source panel is applied instead of cancelled (cross-display, out of scope)",
     VIEW, "        return .finished(cancelled: !inBar)", "        return .finished(cancelled: false)",
     "testADropOutsideTheSourceBarIsCancelled"),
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
