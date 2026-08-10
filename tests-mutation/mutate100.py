#!/usr/bin/env python3
"""Menu-label mutation check (window actions name the window), same shape as the others.

Six probes. The first is the variant the user considered and rejected — `Minimize TextEdit` — which
is worth a probe precisely because it is the plausible wrong answer: it compiles, it reads fine with
one window open, and it is ambiguous exactly when the user has three.
"""
import subprocess, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
MENU = ROOT / "Sources/MyTaskbar/BarMenu.swift"

MINIMIZE = '        case .minimize: return "Minimize\\(quotedWindow(windowTitle, appName))"\n'
QUOTES = '    return " \\u{201C}\\(middleTruncated(name))\\u{201D}"\n'
FALLBACK = "    let name = windowTitle.isEmpty ? appName : windowTitle\n"
TRUNCATE = '    return "\\(text.prefix(head))\\u{2026}\\(text.suffix(limit - 1 - head))"\n'
HEAD = "    let head = (limit - 1) / 2\n"
GUARD = "    guard text.count > limit else { return text }\n"

SPLIT = "testWindowActionsNameTheWindowAndAppActionsNameTheApp"
EMPTY = "testAnEmptyWindowTitleFallsBackToTheAppNameAndNeverRendersEmptyQuotes"
TRUNC = "testALongWindowTitleIsMiddleTruncatedKeepingBothEnds"

MUTATIONS = [
    # The rejected variant: the row names the app, so with three Finder windows it reads as
    # "minimize the app" while minimizing only one of them.
    ("window action labelled with the app name instead of the window title",
     MINIMIZE, '        case .minimize: return "Minimize \\(appName)"\n', SPLIT),

    # ASCII quotes: reads as code in a menu, and is the "correction" an editor or a reviewer makes.
    ("straight quotes instead of U+201C / U+201D",
     QUOTES, '    return " \\"\\(middleTruncated(name))\\""\n', EMPTY),

    # No fallback: an AX-titleless window renders `Minimize “”`.
    ("the empty-title fallback removed, so a nameless window renders empty quotes",
     FALLBACK, "    let name = windowTitle\n", EMPTY),

    # Head-truncated: several rows of one project then read identically, because the tail is the
    # distinguishing part.
    ("truncated from the head only, losing the end of the title",
     TRUNCATE, '    return "\\(text.prefix(limit - 1))\\u{2026}"\n', TRUNC),

    # Off by one: the limit stops counting the ellipsis, so every truncated row is one over.
    ("the truncation limit stops counting the ellipsis",
     TRUNCATE, '    return "\\(text.prefix(head))\\u{2026}\\(text.suffix(limit - head))"\n', TRUNC),

    # Truncation applied to titles that fit, which would put an ellipsis in `scratch.txt`.
    ("a title that already fits is truncated anyway",
     GUARD, "    guard text.count > 0 else { return text }\n", TRUNC),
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
for name, old, new, test in MUTATIONS:
    original = MENU.read_text()
    if old not in original:
        results.append((name, test, "PATTERN-MISSING"))
        continue
    try:
        MENU.write_text(original.replace(old, new, 1))
        results.append((name, test, run(test)))
    finally:
        MENU.write_text(original)

print()
for name, test, outcome in results:
    verdict = "caught" if outcome == "FAIL" else ("!!! NOT CAUGHT" if outcome == "PASS" else outcome)
    print(f"{verdict:>16}  {name}")
    if outcome != "FAIL":
        print(f"{'':16}  -> {test}")
