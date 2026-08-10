#!/usr/bin/env python3
"""finding 93 mutation check, same shape as mutate.py."""
import subprocess, pathlib
ROOT = pathlib.Path(__file__).resolve().parent.parent
COORD = ROOT / "Sources/MyTaskbar/WindowCoordinator.swift"
TEST = "testAWindowMovedToAnotherDisplayMovesToThatDisplaysBar"

# kAXWindowMoved left the all-or-nothing array and became a best-effort call of its own, so the
# first two patterns key on that call rather than on the array. See mutate94.py for the asymmetry
# itself (fatal vs best-effort in both directions).
MOVED_CALL = 'if let failure = source.addNotification(app.observer, element, kAXWindowMovedNotification) {'

MUTATIONS = [
    ("93: kAXWindowMoved never subscribed at all (the shipped bug)",
     MOVED_CALL,
     'if false, let failure = source.addNotification(app.observer, element, kAXWindowMovedNotification) {'),

    ("24: kAXWindowMoved registered on the app element instead of the window element",
     MOVED_CALL,
     'if let failure = source.addNotification(app.observer, source.appElement(pid: app.pid), kAXWindowMovedNotification) {'),

    ("93: notification arrives but no tag pass is scheduled",
     '        case kAXWindowMovedNotification:',
     '        case kAXWindowMovedNotification where false:'),
]

def run():
    p = subprocess.run(["swift", "test", "--filter", TEST], cwd=ROOT, capture_output=True, text=True)
    out = p.stdout + p.stderr
    if "error:" in out and "Executed" not in out: return "BUILD-ERROR"
    if " with 0 failures" in out and "Executed 1 test" in out: return "PASS"
    return "FAIL"

results = []
for name, old, new in MUTATIONS:
    original = COORD.read_text()
    if old not in original:
        results.append((name, "PATTERN-MISSING")); continue
    try:
        COORD.write_text(original.replace(old, new, 1))
        results.append((name, run()))
    finally:
        COORD.write_text(original)
print()
for name, outcome in results:
    print(f"{('caught' if outcome=='FAIL' else '!!! NOT CAUGHT' if outcome=='PASS' else outcome):>16}  {name}")
