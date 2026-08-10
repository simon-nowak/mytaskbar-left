#!/usr/bin/env python3
"""§11d / I7 (auto-resize) mutation check, same shape as mutate.py / 93 / 94 / 96 / 97.

Ten probes. The ones worth reading before the rest:

  * Probe 1 is the loop, and it is the reason the plan's rule 1 is not implemented literally.
    Deleting the (target, observed-geometry) ledger does not make a test fail politely: against an
    app that clamps our write, the fake's scheduler never settles and its own I2 precondition
    trips. That is the failure this feature exists inside I7 to prevent.
  * Probe 2 is the half of rule 1 the plan *does* specify (suppress our own echo), and note what
    it costs: with the echo suppression gone the **write** count still stays at one for a
    well-behaved app, because the shortened window no longer reaches the display bottom. Only the
    pass count moves. A test that asserted writes alone would have passed against a deleted guard
    — the no-op class findings 90 and 94 both shipped.
  * Probe 4 is the feature's whole social contract: widen the trigger from "already reaches the
    bottom" to "overlaps the bar at all" and we start shoving windows the user placed deliberately.
  * Probe 8 is the coordinate-space sign error §3.2 warns about three times, injected on purpose:
    treat a top-left display origin as its bottom edge.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"
PANEL = ROOT / "Sources/MyTaskbar/BarPanel.swift"

LEDGER = "            guard app.resizeAttempts[element] != attempt else { continue }\n"
ECHO_GUARD = "            guard app.resizeEchoes.remove(element) == nil else { return }\n"
ECHO_RECORD = "            app.resizeEchoes.insert(element)\n"
TRIGGER = "            guard w.bounds.y + w.bounds.height >= displayBottom - strip.bottom else { continue }\n"
TARGET = "            let height = displayBottom - strip.top - w.bounds.y\n"
STRIP_GATE = "            guard let displayID = onDisplay[w.wid], let strip = strips[displayID],\n"
FULLSCREEN_GATE = "                  !fullscreenDisplays.contains(displayID), let display = bounds[displayID],\n"
DISPLAY_BOTTOM = "            let displayBottom = display.y + display.height\n"
RESIZED_REGISTRATION = (
    "        if let failure = source.addNotification(app.observer, element, "
    "kAXWindowResizedNotification) {\n"
)
RESIZED_CASE = "        case kAXWindowResizedNotification:\n"
STRIP_INSETS = (
    "        strips[id] = BarStrip(\n"
    "            bottom: bar.minY - screen.frame.minY, top: bar.maxY - screen.frame.minY\n"
    "        )\n"
)

CLAMP = "testAnAppThatClampsOurResizeIsWrittenToABoundedNumberOfTimes"
ECHO = "testOurOwnResizeEchoDoesNotFeedBackIntoThePassThatMadeIt"
SHORTEN = "testAWindowAtTheDisplayBottomIsShortenedToTheBarsTopEdgeAndNeverMoved"
LEFT_ALONE = "testAWindowTheUserPlacedOverTheBarIsLeftAlone"
NO_BAR = "testAWindowOnADisplayWithNoBarIsNeverTouched"
FULLSCREEN = "testAWindowOnADisplayShowingAFullscreenSpaceIsNeverTouched"
REFUSED = "testAnAppThatRefusesTheResizeIsAskedOnceAndNotOnEveryPass"
STRIP = "testTheBarStripIsTheBarsHeightAboveEachDisplaysBottomEdge"

MUTATIONS = [
    # 1. The loop itself. Against a clamping app this never settles rather than failing an
    #    assertion, which is exactly what the fake's drain precondition is for (I2).
    ("I7: the one-attempt-per-(target, geometry) ledger deleted — the write loop",
     COORD, LEDGER, "", CLAMP),

    # 2. Rule 1 as the plan states it: our own echo fed straight back into the pass that made it.
    ("rule 1: our own kAXWindowResized echo is not suppressed",
     COORD, ECHO_GUARD, "", ECHO),

    # 3. The echo expectation is never recorded, so the suppression above can never fire. Same
    #    observable as probe 2, reached from the other end.
    ("rule 1: the echo is never recorded, so nothing is ever suppressed",
     COORD, ECHO_RECORD, "", ECHO),

    # 4. The trigger widened to "overlaps the bar at all" — the version of this feature the user
    #    would hate, and the one §11d rule 2 exists to forbid.
    ("rule 2: any window overlapping the bar is shoved, not only a full-height one",
     COORD, TRIGGER,
     "            guard w.bounds.y + w.bounds.height >= displayBottom - strip.top else { continue }\n",
     LEFT_ALONE),

    # 5. Shortened to the bar's *bottom* edge, i.e. still completely covered. The feature appears
    #    to work — a window is resized on cue — and fixes nothing.
    ("rule 2: shortened to the bar's bottom edge, so the bar still covers the content",
     COORD, TARGET,
     "            let height = displayBottom - strip.bottom - w.bounds.y\n",
     SHORTEN),

    # 6. The bar gate reads "is there a bar anywhere" instead of "does *this* display have one".
    ("gate: a bar on any display licenses resizing on every display",
     COORD, STRIP_GATE,
     "            guard let displayID = onDisplay[w.wid], let strip = strips.values.first,\n",
     NO_BAR),

    # 7. The fullscreen gate — not in §11d at all. Without it a fullscreen window is shortened for
    #    a bar that §3.3 has already hidden on that display.
    ("gate: fullscreen displays are resized too (§11d omits this one)",
     COORD, FULLSCREEN_GATE,
     "                  let display = bounds[displayID],\n",
     FULLSCREEN),

    # 8. §3.2's sign error injected: a top-left display origin treated as its bottom edge.
    ("§3.2: display bottom read as its top-left origin (the sign error)",
     COORD, DISPLAY_BOTTOM, "            let displayBottom = display.y\n", SHORTEN),

    # 9. Rule 3's registration missing — the shipped state before this change.
    ("rule 3: kAXWindowResized never subscribed",
     COORD, RESIZED_REGISTRATION,
     "        if false, let failure = source.addNotification(app.observer, element, "
     "kAXWindowResizedNotification) {\n",
     ECHO),

    # 10. The notification arrives and reaches nothing.
    ("rule 3: a resize notification schedules no pass",
     COORD, RESIZED_CASE, "        case kAXWindowResizedNotification where false:\n", ECHO),

    # 11. The bar strip measured from the display's *top* edge — the same bottom-left/top-left
    #     confusion one file over, where it is a real NSScreen read rather than arithmetic.
    ("§3.2: the bar strip measured down from the display's top edge",
     PANEL, STRIP_INSETS,
     "        strips[id] = BarStrip(\n"
     "            bottom: screen.frame.maxY - bar.minY, top: screen.frame.maxY - bar.maxY\n"
     "        )\n",
     STRIP),

    # 12. A refused write retried on every pass: an AX round trip into a hung app forever, which is
    #     I7's "never more than once per external event" read as "as often as you like".
    ("I7: a refused write is re-attempted on every pass",
     COORD, "            app.resizeAttempts[element] = attempt\n", "", REFUSED),
]


def run(test):
    p = subprocess.run(["swift", "test", "--filter", test], cwd=ROOT,
                       capture_output=True, text=True, timeout=900)
    out = p.stdout + p.stderr
    # A mutant that reintroduces the write loop does not fail an assertion: the fake's virtual
    # clock never empties and its own I2 precondition traps, so the test process dies by signal
    # before XCTest can print a summary. The other scripts' classifier reads that as BUILD-ERROR.
    # It is the strongest possible catch, and it gets its own verdict rather than a wrong one.
    if "the scheduler never settled" in out:
        return "NEVER-SETTLED"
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
    verdict = {"FAIL": "caught", "NEVER-SETTLED": "caught (looped)",
               "PASS": "!!! NOT CAUGHT"}.get(outcome, outcome)
    print(f"{verdict:>16}  {name}")
    if outcome != "FAIL":
        print(f"{'':16}  -> {test}")
