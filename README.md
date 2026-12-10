# MyTaskbar (left-column fork)

> **This is a fork of [MyTaskbar by David Bauer](https://gitlab.com/Dave3991/mytaskbar)**, who wrote
> the app and the design described below. The fork changes where the bar goes: a **240 pt wide
> column on the left edge** of each display, one row per window and stacked top to bottom, instead of
> a strip along the bottom. The Start button is the first row, and its menu opens to the right.
>
> **Differences from upstream**
>
> - The left-edge placement and vertical layout (`BarLayout`, `BarView`, `BarPanel`, the Start
>   button and its menu).
> - **Windows are moved clear of the column instead of shortened above a bottom bar.** A window
>   that ends up against the display's left edge — a double-click zoom, a drag to the edge, a
>   left-half tile — has its left edge moved to the column's right edge, keeping its top, height and
>   right edge. A narrower window is shifted right without being narrowed. Windows you placed
>   yourself, even partly under the column, are left alone. To restore the old size, drag a window's
>   edge. This writes a window's *position* as
>   well as its size, which upstream's invariant I7 ruled out, so `setWindowSize` became
>   `setWindowFrame`. The gates and the one-write-per-geometry ledger around it are upstream's.
> - The tests are ported to the vertical layout and the move behaviour (156 pass under Xcode).
>   `swift test` needs full Xcode, not just the Command Line Tools.
> - **Not updated:** `make mutate`'s probes still target upstream's source lines (at least one names
>   the old horizontal hit-test), and it has not been run against this fork. `PLAN.md` and `CONTRIBUTING.md` still
>   describe the bottom bar and the original I7.
>
> Everything else, including the licence, is upstream's. The rest of this README is upstream's text,
> corrected where it no longer holds.

![The left-edge column: Start button on top, one row per window](docs/left-column.png)

---

# MyTaskbar

A Windows-style taskbar for macOS. One button per **window**, on **every** display.

![The bar on a desktop](docs/desktop.jpg)

Swift 6 + AppKit, SwiftPM, zero third-party dependencies, no `.xcodeproj`. Built with a hard rule
against polling: no repeating timers anywhere, so an idle bar costs nothing.

---

## What it does

**One button per window, grouped by app.** Not one per application — if you have three Finder
windows you get three buttons, sitting together.

![Close-up of the bar](docs/bar.png)

**Visual states, Windows-XP style.** The focused window is drawn in the accent colour with a bold
label. Minimized and ⌘H-hidden windows are dimmed. Hovering lights a button up.

![A minimized window is dimmed](docs/bar-minimized.png)

**A right-click menu that tells you what you're about to act on.** Window actions name the
*window*; application actions name the *application*.

![The context menu](docs/menu.png)

**Drag to reorder.** An app's buttons move as a group, and the position is pinned by bundle
identifier — so it survives the window closing, the app quitting, and a reboot.

![Dragging a button to a new position](docs/reorder.gif)

**A bar on every display.** A window's button lives on the display the window is on, and follows it
across. Arriving on a new display puts the button at the *end* of that bar, so moving a window never
reshuffles the bar you were looking at; going back restores the slot it had.

**It gets out of the way.** The bar hides itself over fullscreen Spaces. A window that lands against
the left edge of the display — zoomed, for instance — is moved to the right of the column, once, so
nothing is stuck behind it.

---

## Requirements

- macOS 14 (Sonoma) or later
- A Swift 6 toolchain (Xcode 16+)

macOS 14 is the *declared* minimum (`Package.swift`, `LSMinimumSystemVersion`) and nothing in the code
knowingly needs more. Be aware what has actually been exercised, though: development and all
verification happened on **macOS 26.5.2, Apple Silicon, three displays**. macOS 14 and 15, and Intel
Macs, are expected to work but are untested. The private symbols the bar uses for fullscreen detection
and for mapping Accessibility elements to window ids are resolved with `dlsym` at runtime, and their
absence is handled explicitly — if a macOS release moves them, the bar stays up and logs that it has
stopped hiding over fullscreen Spaces, rather than crashing. Reports from other configurations are
welcome.

## Build and run

```sh
make app
make run
```

Then grant **Accessibility** in System Settings → Privacy & Security → Accessibility. Until you do,
the bar shows a single button that opens the right settings pane. Nothing else is requested — no
Screen Recording, no Full Disk Access.

> **Signing matters more than you'd expect.** `make app` signs the bundle, auto-selecting your
> `Apple Development` identity **if you have exactly one**. With none or several it stops and tells
> you what to pass, rather than guessing — if you have both a personal and an employer identity,
> "the first one" is not a safe choice. List yours with:
>
> ```sh
> security find-identity -v -p codesigning
> ```
>
> then `make app SIGN_IDENTITY=<SHA1>`.
>
> Ad-hoc signing (`make app SIGN_IDENTITY=-`) builds and runs, but macOS keys the Accessibility
> grant to the binary's *designated requirement*, which for an ad-hoc build is a per-build cdhash —
> so every rebuild silently revokes the grant and you re-approve it forever. A certificate-backed
> identity gives a requirement based on the certificate chain, which survives rebuilds.

`make launch` starts the bundle you already built, without a rebuild. `make clean` removes the build
directory and the bundle. `make` on its own lists every target.

## Tests

```sh
make check     # release build + swift test + structural invariant checks
make mutate    # inject 107 known defects, assert each is caught by a test
```

156 tests, no simulator or app bundle needed. The Accessibility layer sits behind a `WindowSource`
protocol with a scriptable fake, so window creation, destruction, minimize, display moves, app
termination and permission revocation are all driven deterministically in-process.

`make mutate` is the suite's own test: it injects 107 deliberate one-line defects across the reducer,
coordinator, layout and menu code and asserts each one is caught. A probe whose target line has
changed is an *inert* probe that reads exactly like a passing one, so the runner fails on a missing
pattern rather than warning about it.

`make check` also enforces the structural invariants that can be checked by inspection — no repeating
timers, no window titles from CoreGraphics, and a reducer that imports nothing but Foundation.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the architecture, the seven invariants, and the traps that
are easy to walk into.

---

## How it stays idle

The design constraint was that a bar doing nothing should cost nothing, and the way to get that is
to have no source of work of its own:

- **No repeating timers.** No `Timer`, no `DispatchSourceTimer`, no `CADisplayLink`, no run loop
  observer. Every wake-up traces back to an external event: an Accessibility notification, a
  workspace notification, or KVO on `runningApplications`. Delays exist, but they are one-shot and
  token-invalidated.
- **One debounce, one path.** Every trigger that could need a window-list pass goes through a single
  250 ms coalescing point, so twelve windows closing at once costs one pass, not twelve.
- **Repaint only what changed.** The view diffs the previous button list against the new one and
  invalidates only the differing rectangles. Button width doesn't depend on the title, which is what
  makes that guarantee hold rather than merely usually hold.
- **Titles are read once.** At discovery, and then only when the system says the title changed.

Measured 0.00% CPU at idle with 26 windows open across three displays.

## Layout

| Path | What lives there |
| --- | --- |
| `Sources/MyTaskbar/WindowModel.swift` | Pure reducer — events in, bar contents out. Imports only Foundation; no AppKit, no Accessibility types. |
| `Sources/MyTaskbar/WindowCoordinator.swift` | Accessibility observers, app tracking, reconciliation, and everything that can fail. |
| `Sources/MyTaskbar/WindowSource.swift` | The protocol seam between the two, plus the real implementation. |
| `Sources/MyTaskbar/BarView.swift`, `BarPanel.swift`, `BarController.swift`, `BarMenu.swift` | Drawing, the non-activating panel, per-display placement, and the context menu. |
| `Sources/MyTaskbar/AXBridge.swift`, `WindowList.swift` | Accessibility and CoreGraphics window-list plumbing. |
| `PLAN.md` | Design document and findings log — every defect found during development, with its disposition. |

`PLAN.md` is worth a look if you're interested in *why* the code is shaped this way. It names seven
invariants the implementation has to hold and records the cases where an apparently reasonable change
broke one.

## Known limitations

- **macOS has no public API to reserve screen space.** Only the Dock can inset other apps'
  `visibleFrame`. So a window that would sit under the column gets moved clear of it instead, after
  the fact. Upstream verified this three ways before settling on it, including against four shipping
  macOS bars — all of which either float over windows or hide themselves.
- **Only windows against the left edge are moved.** A window you drag partway under the column stays
  there, and an app that moves a window back after we move it is left alone after one attempt.
- **Display identifiers are recycled by macOS.** After a display reconfiguration (unplugging a
  monitor, opening a laptop lid), a `CGDirectDisplayID` can be reassigned to a different physical
  screen, and per-display ordering can be inherited across that change. Documented in `PLAN.md`
  §11j, deliberately not "fixed" — the obvious fix makes every replug reshuffle the bar, which is
  worse.
- **The first drag pins everything.** Reordering writes a single global order, so the first drag pins
  every app running at that moment. Apps launched later append to the end as expected.

## Credits

Inspired by [lawand.io/taskbar](https://lawand.io/taskbar/), a commercial macOS app doing the same
job. **This project is not affiliated with, endorsed by, or derived from it.**

It is an independent implementation. The original ships no source code, so none was available to copy
and none was copied. To work out *which* actions a taskbar of this kind should offer, two things were
used: the app's observable behaviour, and the names of the exported symbols in the shipped bundle
(`closeHighlightedWindow`, `fullscreenHighlightedWindow`, and similar — these name the actions
directly). That is inspection of an installed binary's symbol table to learn what features exist, not
reuse of its implementation. Everything here was written from scratch; `PLAN.md` records the process
in full, including this.

A note on motivation, since it would be easy to imply otherwise: this project started from a
suspicion that the original was expensive in `WindowServer`. **Measurement did not support that** —
the original sat around 0.9% of one core, and its effect on `WindowServer` was within noise. The
no-polling design here is a constraint the project kept because it is a good property, not a fix for
someone else's problem.

## License

[MIT](LICENSE).
