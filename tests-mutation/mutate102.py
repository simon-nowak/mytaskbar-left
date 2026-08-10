#!/usr/bin/env python3
"""Mutation check for the NSStatusItem menu test (PLAN:622), same shape as mutate101.

Four probes. 1 is the shipped defect reverted verbatim, 2 is the ordering the spec states, and
3 and 4 are the copy-vs-call pair: they mutate the *shared* label source and the *shared* item
wiring, so they can only fail if the status menu is genuinely built from `buildMenu` rather than
hand-rolling its own row with the same string in it.

What no runtime probe here can catch, stated once: nothing invokes Restart — clicking it would
relaunch the test runner — so "restartSelf actually relaunches" is not covered by this test and no
mutation of `restartSelf`'s body will be caught. The test's claim is narrower and is what probes 3
and 4 pin: the row is wired to that one implementation, through the one dispatcher.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
DELEGATE = ROOT / "Sources/MyTaskbar/AppDelegate.swift"
CONTROLLER = ROOT / "Sources/MyTaskbar/BarController.swift"
MENU = ROOT / "Sources/MyTaskbar/BarMenu.swift"

BUILD = '    let menu = bars.buildMenu([.restartTaskbar], appName: "", windowTitle: "", wid: 0, pid: 0)\n'
QUIT = (
    "    menu.addItem(\n"
    "        NSMenuItem(\n"
    '            title: "Quit",\n'
    "            action: #selector(NSApplication.terminate(_:)),\n"
    '            keyEquivalent: "q"\n'
    "        )\n"
    "    )\n"
)
LABEL = '        case .restartTaskbar: return "Restart MyTaskbar"\n'
TARGET = "            mi.target = self\n"

TEST = "testTheStatusItemMenuCarriesRestartAboveQuit"

MUTATIONS = [
    # The shipped defect: the status item menu carries Quit and nothing else. This is what
    # AppDelegate did for 93 tests, and it is the row of PLAN's table that never shipped.
    ("the defect: the status item menu is built with no Restart row",
     DELEGATE, BUILD,
     '    let menu = bars.buildMenu([], appName: "", windowTitle: "", wid: 0, pid: 0)\n',
     TEST),

    # Present but below Quit. The spec states the order, and it matches the context menus.
    ("Quit is inserted above Restart",
     DELEGATE, QUIT,
     "    menu.insertItem(\n"
     "        NSMenuItem(\n"
     '            title: "Quit",\n'
     "            action: #selector(NSApplication.terminate(_:)),\n"
     '            keyEquivalent: "q"\n'
     "        ),\n"
     "        at: 0\n"
     "    )\n",
     TEST),

    # Copy vs call, on the label: mutate `WindowMenuAction`'s title. Fails only if the status
    # menu reads the shared label source instead of carrying its own literal.
    ("the shared Restart label changes — caught only if the status menu reads it",
     MENU, LABEL,
     '        case .restartTaskbar: return "Restart"\n',
     TEST),

    # Copy vs call, on the wiring: the shared builder stops targeting the controller, so the row
    # renders and does nothing. A hand-rolled item with its own target would survive this.
    ("buildMenu stops setting the item target — the row becomes dead",
     CONTROLLER, TARGET,
     "            mi.target = nil\n",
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
