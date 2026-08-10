# Contributing

Small project, no ceremony: open a merge request. This document exists to save you the two days it
takes to work out *why* the code is shaped like this, because the shape is the interesting part and
several obvious-looking changes break it.

## The mental model

Three layers, one direction of flow:

```
macOS  ──events──▶  WindowCoordinator  ──WindowEvent──▶  WindowModel  ──BarItem──▶  BarView
                    (everything that          (pure reducer,           (draws, diffs,
                     can fail)                 no I/O, no AppKit)       invalidates rects)
```

**`WindowModel.swift` is a pure reducer.** It imports only Foundation. Given a list of events it
produces the bar's contents. No Accessibility types, no AppKit, no clock, no I/O. This is why the
tests can drive twenty-six windows across three displays in 0.1 seconds with no windows open.

**`WindowCoordinator.swift` owns everything that can fail** — Accessibility observers, per-app
registration, retries, quarantine of misbehaving apps, and reconciliation with reality. If something
is timing-dependent or can return `.gone` or `.unknown`, it lives here.

**`WindowSource.swift` is the seam between them.** A 26-member protocol wrapping every system call
the coordinator makes. `RealWindowSource` talks to the Accessibility API; `FakeWindowSource` (in
`Tests/`) is scriptable. Tests drive real coordinator logic against a fake world, including the
cases you cannot reproduce on demand: an app that stops answering, a revoked Accessibility grant, a
window destroyed between two reads, a display disappearing.

If you are adding behaviour, ask which layer it belongs to *before* writing it. Logic in the
coordinator that could have been in the reducer is logic that cannot be tested cheaply.

## Run the checks

```sh
make check     # release build + swift test + structural invariant checks
make mutate    # inject 107 known defects, assert each is caught by a test
```

**There is no CI, deliberately.** The tests need macOS, and GitLab's hosted macOS runners are a paid
tier — a pipeline that can never run is worse than no pipeline, because a permanently pending job reads
as a broken project. `make check` is the gate; please run it before opening a merge request and say in
the MR that you did. If someone wires up a macOS runner, `make check` is the whole job.

`make check` is the one to run before every commit. `make mutate` takes several minutes and is worth
running when you touch the reducer, the ordering rules, or the layout.

**On mutation testing:** the scripts patch a source line, run the suite, and assert it *fails*. A
probe whose target line no longer exists is an inert probe, and an inert probe reads exactly like a
passing one — so the runner treats `PATTERN-MISSING` as a hard failure. If you change a line a probe
targets, update the probe. Three of them went stale during development and one would have silently
reported nothing.

## Manual smoke test

The automated suite drives a fake world, by design — that is what makes it fast and deterministic. It
therefore cannot tell you that the *real* Accessibility pipeline still works. Before shipping a change
that touches the coordinator, `WindowSource`, or the panels, walk this list. It takes about five
minutes and covers every integration surface that has broken at least once.

| # | Do this | Expect |
| --- | --- | --- |
| 1 | Launch with Accessibility **not** yet granted | One button that opens the correct Settings pane — not an empty bar, not a crash |
| 2 | Grant it while the app is running | Bar populates without a restart |
| 3 | Revoke it while the app is running | Falls back to the grant button; re-granting recovers |
| 4 | Count the buttons against your open windows | Equal. A window missing from the bar is an I1 violation and the most serious bug class here |
| 5 | Minimize, then restore, from the bar | Button dims, then undims; position never changes |
| 6 | ⌘H an app, then unhide it | Same as above |
| 7 | Drag a window to another display | Its button moves to that display's bar and lands **last**; dragging it back restores its previous slot |
| 8 | Take a window fullscreen | Bar disappears on that display only, and returns on exit |
| 9 | Open a window tall enough to sit under the bar | Shortened once by the bar's height; it must not creep or oscillate |
| 10 | Drag a button to reorder, then quit and relaunch the app | Order preserved |
| 11 | Click a button | The window raises and MyTaskbar never becomes the active app (I4) |
| 12 | Plug or unplug a display | A correctly sized bar on each display, no duplicates, nothing stranded |

For step 8 on a Mac where the private fullscreen symbols are unavailable, expect the bar to *stay
visible* and log that it has — that is the documented degradation, not a failure.

## The invariants

Seven rules the implementation has to hold. `PLAN.md` states each one properly along with the cases
that broke it; this is the short version. `scripts/check-invariants.sh` enforces the ones that can be
checked structurally — the rest are enforced by tests, and by you.

| | Rule | Why it is easy to break |
| --- | --- | --- |
| **I1** | The Accessibility/CoreGraphics pipeline may never be the reason a window is *absent* from the bar. | Eight separate code paths could delete a live window. Two rules close them: the CoreGraphics window list is a **positive tag only** — it may add, confirm or place a window, never remove one — and any model flag that gates whether a window appears must be **seeded from the world at discovery**, not only from a notification that may already have fired. |
| **I2** | No self-generated wakeups. | No repeating timer, anywhere. One-shot `asyncAfter` with token invalidation is fine. Adding a 1 Hz "just to be safe" refresh would quietly discard the whole idle-cost property. |
| **I3** | Titles and subroles are read at discovery, then only on `kAXTitleChanged`. | Reading titles on every pass is the expensive thing, and `kCGWindowName` is not a substitute — hence the check that forbids it. |
| **I4** | Clicking the bar must never make MyTaskbar the active application. | It is a `.nonactivatingPanel` and must stay one. If the bar steals focus, clicking a button raises the wrong window. |
| **I5** | A window's position on the bar is a monotonic first-seen sequence, and bar order is `runningApps` order. | **Any code that iterates apps while discovering them is defining bar order.** Four separate defects came from a removal path handing back a *new* sequence number on re-adoption, which teleports an app to the end of the bar. |
| **I6** | Accessibility types never appear in the reducer's signature. | This is what keeps the reducer testable. Enforced by `check-invariants.sh`. |
| **I7** | Another app's window is mutated without user action only to shorten a full-height window overlapping the bar — never to move it. | Bounded by: the set of (element, observed geometry) pairs written against is finite, and we never write twice for the same pair. Without that bound, resizing reacts to the geometry it just wrote and oscillates. |

## Traps, learned the hard way

- **A decision computed from state the action itself mutates will oscillate.** Derive it from the
  gesture's own input instead. This has bitten twice: drag-to-reorder deriving its step from where the
  dragged app currently sits, and auto-resize re-triggering on the geometry it had just written.
- **The same family, one step out: state that is *global* where the gesture had a *context*.** A drop
  on display B must be computed against the order display B renders, not the global order. Also bitten
  twice.
- **Change what a rule *means* and you must enumerate that rule's readers.** Grep every caller of the
  concept, not of the function. One refactor changed the ordering rule, reasoned carefully about the
  function it lived in, and missed that drag-to-reorder was the rule's only other consumer.
- **Confirming presence is not confirming correctness.** "The button appeared on the other display"
  was reported as a fix while the button was landing in the wrong *position* — which was the next bug.
- **A test can pass without discriminating.** Before trusting a test, ask what result the *bug* would
  have produced. If it is the same result, the test proves nothing. This is not hypothetical: the
  first two live verifications of the display-ordering fix were both non-discriminating.

## Debugging a running bar

The app logs to subsystem `io.gitlab.dave3991.mytaskbar`, categories `bar`, `render`, `model`:

```sh
/usr/bin/log stream --level debug --predicate 'subsystem == "io.gitlab.dave3991.mytaskbar"'
```

Application names are logged `privacy: .private`, so they are redacted and cannot end up in a
sysdiagnose. Note that this is not a flag you can flip while debugging — revealing `.private` values
requires installing a `com.apple.system.logging` configuration profile with `Enable-Private-Data`. So
the annotation is a real cost, and the rule reflects that rather than being applied blanket:

- **`.notice` and above → `.private` for anything user-identifying.** These messages persist.
- **`.debug` → `.public` is acceptable**, because debug messages are not persisted and never reach a
  sysdiagnose. The model summary (`model [3: Finder×2 Safari×1]`) is deliberately `.public` for this
  reason — it is the only view of bar composition, and it is what exposed the per-display ordering bug.
  If it is ever promoted to `.notice`, it must become `.private` in the same change.

What is never `.private`: failure descriptions, pids, display ids, geometry, and fixed action labels
like `"close"` — none of that is user data, and redacting it just makes failures unreadable.

Use the absolute path — `log` is a shell builtin or function in some setups, and the resulting error
goes to stderr while your pipeline reports nothing, which reads convincingly like "the app logs
nothing."

`log show` only replays messages the system persisted, and `.debug` messages generally are not. If
you need past debug output you needed the stream running at the time.

## Style

Match the surrounding code. Two habits worth keeping:

- **Comments explain *why*, and especially why not.** Several comments exist to stop a future reader
  deleting a guard that looks redundant. Where a trap is known, prefer spending the effort on a
  mutation probe over a paragraph — a probe fails; a paragraph gets skimmed.
- **State honest limits.** Where a check cannot catch something, the code says so rather than
  implying coverage it does not have.
