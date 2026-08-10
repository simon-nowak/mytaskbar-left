#!/usr/bin/env python3
"""Mutation check for the kAXWindowMoved best-effort split and the hidden-app dimming.

Same shape as mutate.py / mutate93.py, except each mutation names its own test — the point of
this batch is an *asymmetry* (three fatal registrations, one best-effort), and an asymmetry needs
a probe in each direction or it collapses back to one list.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"
VIEW = ROOT / "Sources/MyTaskbar/BarView.swift"

FATAL_LOOP_HEAD = ("        for notification in [kAXUIElementDestroyedNotification,\n"
                   "                             kAXWindowMiniaturizedNotification,\n")
FATAL_LOOP_TAIL = "                             kAXWindowDeminiaturizedNotification] {\n"
BEST_EFFORT = ("        if let failure = source.addNotification(app.observer, element, "
               "kAXWindowMovedNotification) {\n")

MUTATIONS = [
    # Fix 2, direction 1: someone "tidies" the asymmetry away by folding moved back into the
    # all-or-nothing list. An app that refuses it then loses every window from the bar.
    ("moved folded back into the fatal list",
     COORD, FATAL_LOOP_TAIL,
     "                             kAXWindowDeminiaturizedNotification,\n"
     "                             kAXWindowMovedNotification] {\n",
     "testAWindowIsStillAdoptedWhenOnlyKAXWindowMovedRegistrationIsRefused"),

    # Fix 2, direction 2: best-effort spreads to a registration that must stay fatal. A window
    # adopted without kAXWindowMiniaturized is finding 59's seventh door.
    ("miniaturize made best-effort too",
     COORD, FATAL_LOOP_HEAD,
     "        _ = source.addNotification(app.observer, element, kAXWindowMiniaturizedNotification)\n"
     "        for notification in [kAXUIElementDestroyedNotification,\n",
     "testAMinimizeWhoseRegistrationWasRefusedIsNotSilentlyAdopted"),

    # Fix 2, control: finding 93's own test still has to notice moved never being registered.
    ("moved never registered at all (finding 93's shipped bug)",
     COORD, BEST_EFFORT,
     "        if false, let failure = source.addNotification(app.observer, element, "
     "kAXWindowMovedNotification) {\n",
     "testAWindowMovedToAnotherDisplayMovesToThatDisplaysBar"),

    # §11a's missing row: a hidden app's items must carry the flag, or the diff cannot repaint
    # them and the bar draws ⌘H'd windows as if they were on screen.
    ("hidden flag never reaches the item",
     VIEW, "                    isHidden: app.isHidden,\n",
     "                    isHidden: false,\n",
     "testHiddenAppMarksEveryOneOfItsItems"),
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
        results.append((name, "PATTERN-MISSING"))
        continue
    try:
        path.write_text(original.replace(old, new, 1))
        results.append((name, run(test)))
    finally:
        path.write_text(original)

print()
for name, outcome in results:
    label = ("caught" if outcome == "FAIL"
             else "!!! NOT CAUGHT" if outcome == "PASS" else outcome)
    print(f"{label:>16}  {name}")
