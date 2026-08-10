#!/usr/bin/env python3
"""Mutation check for the controller-side menu test, same shape as the others.

Three probes, and probe 3 is the one that earns the test its name: probes 1 and 2 only prove the
controller's *contents* are pinned, while probe 3 mutates `contextMenuActions` itself and so fails
only if the controller genuinely reads the function instead of carrying its own correct copy.

What no runtime probe can catch, stated once so nobody looks for it: re-hardcoding the branch as the
literal `[.restartTaskbar, .quitTaskbar]` is behaviourally identical to routing through the
function, so it passes. Only probe 3 distinguishes copy from call.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
CONTROLLER = ROOT / "Sources/MyTaskbar/BarController.swift"
MENU = ROOT / "Sources/MyTaskbar/BarMenu.swift"

ROUTED = (
    "            let actions = contextMenuActions(\n"
    "                kind: item?.kind, hasWindowElement: false, isMinimized: false,\n"
    "                hasMinimizeButton: false, hasCloseButton: false, hasFullScreenButton: false)\n"
    "            return buildMenu(actions, appName: \"\", windowTitle: \"\", wid: 0, pid: 0)\n"
)
FUNCTION = "    guard let kind, case .window = kind else { return [.restartTaskbar, .quitTaskbar] }\n"

TEST = "testTheControllerRoutesEmptyBarSpaceAndBothSingleItemStatesThroughOneSourceOfMenuContents"

MUTATIONS = [
    # The shipped defect, reverted verbatim: the recovery menu loses Restart while
    # `contextMenuActions` still answers with it, which is what stayed green for 92 tests.
    ("the defect: controller re-hardcodes [.quitTaskbar] for the non-window branch",
     CONTROLLER, ROUTED,
     "            return buildMenu([.quitTaskbar], appName: \"\", windowTitle: \"\", wid: 0, pid: 0)\n",
     TEST),

    # The half-fix: someone adds Restart by hand and drops Quit, which is the other direction the
    # same hardcode can be wrong in.
    ("controller hardcodes [.restartTaskbar] only, losing Quit",
     CONTROLLER, ROUTED,
     "            return buildMenu([.restartTaskbar], appName: \"\", windowTitle: \"\", wid: 0, pid: 0)\n",
     TEST),

    # Copy vs call: mutate the *function*. This can only fail if the controller reads it.
    ("contextMenuActions' non-window branch drops Restart — caught only if the controller calls it",
     MENU, FUNCTION,
     "    guard let kind, case .window = kind else { return [.quitTaskbar] }\n",
     TEST),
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
