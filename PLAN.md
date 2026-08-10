# my_taskbar — PLAN v5

A Windows-style taskbar for macOS. **Swift 6 + AppKit, SwiftPM, no dependencies.**

> **Status.** Plan approved r2; chunk 1 (scaffold + CPU harness) approved. 49 review findings
> dispositioned — index in artifact `1ef1bc2de6c04872`. **v5 is denser than v4, not shorter** (337 lines
> vs 333): §2 went from ~40 lines to 6, thumbnails and the WindowServer gate are deleted, but 26 findings
> arrived as specification and ate the savings. The argument-to-spec ratio inverted, which is what finding
> 47 actually asked for. What remains is what chunks 2 and 3 must get right.

> **Note for readers of the public repository.** This is a working document, not documentation — it was
> written during development and kept in the shape it was used in. Two consequences worth knowing before
> you follow a cross-reference:
>
> - **Findings 1–49 are not in this file.** They were dispositioned in a review artifact that lives in a
>   private coordination system, and that index is not published. Findings from 50 onward are recorded
>   here in full. Source comments cite finding numbers freely, so a comment reading "finding 39" may
>   point at something you cannot look up — the comment itself always states the rule it is protecting,
>   which is the part that matters. `CONTRIBUTING.md` is the self-contained entry point; read that first.
> - **The invariants I1–I7 are the durable output.** If this document and the code disagree, the code and
>   its tests win, and the document is stale. Where a section has been superseded it says so in place.

## 0. What this is, and what it is not

Re-implementation of [lawand.io/taskbar](https://lawand.io/taskbar/) (v1.6.1, installed on this machine).
The project began on the premise that the original burned CPU in `WindowServer`. **Measurement retired
that premise.** On a quiet machine (`measurements/20260809-003612-compare.txt`):

```
WindowServer: 1.60 (quit) -> 1.85 (original running)   +0.25 pp  => WITHIN NOISE
original's own process: median 0.90% of one core       (~0.09% of a 10-core M1 Max)
```

The user's reported symptom — `WindowServer` at ~40 % — was an `ffmpeg` render pinning a core. When it
finished, `WindowServer` fell to **1.6 %** with nothing else changed. No taskbar was ever involved.

**So CPU is a design principle here, not an acceptance criterion** (user's explicit decision). We build
this because the user wants a taskbar they own and can change. §3's discipline is "build it well", not a
claim to be defended with numbers.

Two constraints follow, and they are binding:
- **Any CPU claim must be stated as "M1 scope at X", never "the same app at X".** The original at 0.9 %
  is feature-complete (pinned apps, drag-to-reorder, blacklist, auto-hide); M1 builds none of that. Part
  of any delta is that we do less. If deferred features land, the number is **re-measured, not inherited**.
- **Drop risk that isn't buying a feature.** Applied below: off-main AX deleted, thumbnails deleted, the
  pid-only degraded mode deleted, the WindowServer gate deleted.

## 1. Environment (measured)

macOS 26.5.2 (25F84) · Apple M1 Max · Swift 6.3.3 / Xcode 26.6 · **3 displays: 6400×3600 +
2× 1920×1080**, "Displays have separate Spaces" ON. Deployment target **macOS 14.0**, arm64 only.
(14.0 was formerly pinned by `SCScreenshotManager`; with thumbnails deleted nothing requires it —
retained as a round modern floor with zero legacy fallback code.)

Product is **MyTaskbar**, bundle id **`io.gitlab.dave3991.mytaskbar`** — deliberately distinct from the
original's `com.fpfxtknjju.wbgcdolfev`. **The bundle id is frozen**: TCC keys Accessibility grants on it,
and `UserDefaults.standard` keys the saved bar order on it.

> Changed from `local.mytaskbar` immediately before publication, and the reason is worth keeping: `local.*`
> is a generic namespace nobody owns, so two unrelated apps could collide in both TCC and `UserDefaults`.
> "Frozen" is exactly why it had to move *then* — the cost of changing it is one re-grant while the only
> user is the author, and every installed user's grant once there are strangers. If a decision is
> irreversible after release, the moment before release is not too late; it is the last time it is cheap.

## 2. Stack

Swift 6 + AppKit; SwiftPM; zero third-party deps; no `.xcodeproj` (a 27-line `Makefile` assembles the
`.app`). SwiftUI for Preferences only, never the bar. Verdict, settled and not reopened: this app is ~90 %
macOS system integration and ~10 % UI, single-platform by definition, so a cross-platform UI toolkit pays
abstraction cost for a benefit that can never be collected — and the original is *itself* Swift + AppKit,
so the stack was never where its cost lived. Codex concurred independently.

## 3. Architecture

### 3.0 Named invariants

These exist because each was violated in review at least once, several through multiple independent
doors. State them in code as `// invariant Ix:` comments.

- **I1 — The CG/AX pipeline may never be the reason a window is ABSENT from the bar.** *(Wording corrected:
  it previously said "disappears". Nothing disappeared in doors 7 or 8 — the window was in the model and was
  never **added** to a bar. "Absent" covers both removal and an unseeded flag.)*

  **Eight doors**, and they need **two** rules, which is why the original single rule kept failing:

  | Rule | Doors it closes |
  |---|---|
  | **`CGWindowList` is a positive tag only — it may add, confirm, or place a window, never remove one.** | 1 minimized excluded from `.optionOnScreenOnly` (F2) · 2 the title cache (F15) · 3 the subrole gate (A2, closed by *deleting* the gate — 56) · 4 notifications on the wrong element (24) · 5 no `kCGWindowBounds` to route by (27) · 6 seeding the cold-start model from `CGWindowList` (50) |
  | **Any model flag that gates `isOnBar` must be seeded from the world at discovery, not only from a notification** — because events that fired before we launched never arrive. | 7 `isMinimized` (59) · 8 `isHidden` (97) |

  **The first rule does not cover doors 7 and 8 at all**, which is why they were found by use rather than by
  review. Audited against the second rule, `isHidden` was the **only** unsafe flag: everything else gating
  visibility is either a full world re-read every pass (`isOnScreen`, `fullscreenDisplays`, `focusedWid`,
  `status`, `liveDisplays`) or has a fallback that fails toward **showing** (`lastSeenDisplayID` can misplace
  a window, never hide it). Known caveat: `isMinimized`'s seed is `?? false`, so a nil read *is* guessed at
  there — safe only because `resyncExistingWindows` re-reads exactly the set that guess can hide, and recovery
  is one reconcile late rather than immediate.

  **A corollary that has now cost three fixes:** a nil answer from the world must never be guessed. Finding 97's
  own fix, implemented with a non-optional `Bool`, would have answered `false` on a failed lookup, emitted
  `.appUnhidden`, cleared a genuine hide, and taken **every** window of that app off the bar — a ninth door
  opened by the eighth's repair.
- **I2 — No *repeating* timers.** Banned: `scheduledTimer`, `repeats: true`, `DispatchSourceTimer`,
  `CADisplayLink`. One-shot `asyncAfter` is permitted and required in several places below.
- **I3 — Titles and subrole are read only when a window is first discovered**, thereafter mutated only by
  `kAXTitleChangedNotification`. Exception (30): a title that comes back nil/empty is re-read on
  subsequent reconciles, bounded to 3 attempts, then falls back to the app name.
- **I4 — Clicking the bar must never make MyTaskbar the active application; the clicked window's app
  must become active.** Checked as `frontmostApplication == clicked window's app`.
- **I5 — Bar order is a monotonic first-seen sequence assigned at discovery** (apps ordered by their
  first window's sequence). **Never `CGWindowList` array order**, which is front-to-back z-order and
  would reshuffle the whole bar on every click. **And the order sequences are *drawn* in is
  `runningApps` order** — added after finding 92, which lived in this invariant's blind spot: nothing was
  reassigned, the sequence was drawn once, *from the wrong order*. "Assigned once and never reassigned" is
  only half the property; **any code that iterates apps while discovering them is defining bar order**, so
  its iteration source is an I5 concern, never an implementation detail.
- **I7 — We mutate another application's window without user action ONLY to shorten a full-height window
  overlapping a bar, never to move it, and never unboundedly. The bound, stated as a predicate a test can
  fail:**

  > **the set of (element, observed geometry) pairs we have written against is finite, and we never write
  > twice for the same pair.**

  Added before the code existed (finding 99). *"Convergent" as prose is unfalsifiable — it is satisfied by
  anything that eventually stops, including a loop that stops after four hundred writes. The predicate makes
  the iTerm2 case explicit: a clamped geometry is a **new** pair, so the second write is permitted; a third
  would repeat a pair, so it is not.*

  **"Never more than once per external event" was the original wording and it is wrong** — amended because
  implementation proved it unachievable, not to license sloppiness. It encoded a *mechanism* where a
  *property* was what mattered. An app that **clamps** our write (iTerm2
  rounds window height to whole character cells — the app in the original complaint) does not land where we
  asked, so it legitimately needs a second write against the geometry it actually chose. Bounded at **two**
  writes for such an app, **one** for a well-behaved or a refusing one, and then never again until something
  outside this app changes that geometry. The property that matters is *convergence*, which "exactly once"
  accidentally forbade.

  "Never to move" is **structural rather than checked**: the seam exposes exactly one write, `setWindowSize`.
  There is no position setter anywhere in `Sources/`, so a future author cannot move a window without first
  adding a seam method. Every prior mutation of another process happened in response to an explicit user action —
  a click or a menu selection. Auto-resize acts on windows the user never touched, on our own schedule. The
  failure mode is not a crash; it is an app that quietly rearranges someone's desktop, which is exactly the kind
  of thing that grows one scope-creep comment at a time.
- **I6 — AX types never appear in the reducer's signature.** This enforces I3 structurally: titles can
  only reach the reducer as data on a discovery event, so a reconcile *cannot* read AX even by mistake.

### 3.1 Event layer (no polling)

**Sources.** `NSWorkspace.shared.notificationCenter`: `didTerminateApplication`,
`didActivateApplication`, `didHide/didUnhideApplication`, `activeSpaceDidChangeNotification`. App
discovery is **KVO on `NSWorkspace.shared.runningApplications`** with a ~250 ms debounce — *not*
`didLaunchApplicationNotification`, which only fires for some apps (12), and *not* `isFinishedLaunching`,
which lies. AX-readiness edge = **first successful subscription**.

**Observers, and which element gets which notification (24 — this is the one that silently ships
nothing).** One `AXObserver` per pid, but the registrations split:

| Registered on the **app** element | Registered on each **window** element, at discovery |
|---|---|
| `kAXWindowCreated` | `kAXUIElementDestroyed` |
| `kAXFocusedWindowChanged` | `kAXWindowMiniaturized` |
| `kAXTitleChanged` | `kAXWindowDeminiaturized` |

Registering the right-hand three on the app element means **none of them ever arrive**: closed windows
linger, minimize is never observed, and with I3 forbidding reconcile reads there is no other source.
(Evidence: yabai registers exactly those three on `window->ref`, and created/focused/title on
`application->ref` — same observer, different element.)

**`kAXWindowMovedNotification` IS subscribed, on the window element (finding 93).** `kAXWindowResized` is not.

**This reverses a decision that survived from v1 through v5, and how it was wrong is instructive.** The plan said
*"the bar renders icons and titles — it does not need geometry."* **False:** display attribution is
`kCGWindowBounds` ∩ `CGDisplayBounds` (§3.2), so geometry is exactly what decides which of the three bars a window
belongs to. Move a window between displays and its bounds change — and **nothing told us**.

**User-reported:** *"when I move window app from one display to another, taskbar item doesn't move with the app."*

Why no existing trigger catches it: dragging a titlebar **activates** the app, so `didActivateApplication` →
`reconcile` → `scheduleTagPass()` fires at the **start** of the drag and tags the **old** bounds. Nothing fires when
the drag ends, so the item stays on the wrong bar until some unrelated event happens to run another pass — the same
"tap the window and it appears" shape as finding 90, reached from a different direction.

The original CPU objection is void: finding 19 established these are documented as **sent at the end of a move, not
continuously**, so it is one event per completed drag, feeding a pass that is already debounced and coalesced.

`kAXWindowResized` stays unsubscribed — a resize does not change which display a window's origin is on. Add it only
if a resize is *observed* to strand an item.

Also **dropped:**
`kAXApplicationHidden/Shown` (45) — duplicates `didHide/didUnhideApplication`, so one Cmd-H would deliver
two events, two reconciles, two renders and a re-entrancy window between them.

**Run-loop mode:** add the observer source in **`.commonModes`**, not `.defaultMode` (13). Default-mode
sources are starved while AppKit is in `.eventTracking` — menu open, live drag, scroll — i.e. exactly
when a stale window list looks like a broken app.

**Messaging timeout:** `AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)` **once at
launch**. Per-element calls do not propagate ("setting the timeout on another accessibility object sets
it only for that object"), so the v4 per-app call would have left every window read on the inherited
default. No documented default value exists; the often-quoted 6 s is folklore. `0` means "use the global
timeout", not "no timeout".

**AX reads stay on the main thread.** The off-main queue from v4 is deleted: its justification was
affording a 1.0 s timeout, and with I3 the exposure is one stall at discovery rather than a continuous
freeze. Deleting it removes a bounded queue, a thread-routing funnel, and an own-pid crash class
(own-process AX reads dispatch into AppKit on the calling thread and would race its teardown). Reinstate
only if a real stall is observed.

**Error taxonomy — three outcomes, not two:** `kAXErrorInvalidUIElement` (-25202) = element gone, drop
it. `kAXErrorCannotComplete` = messaging failed / app unresponsive ⇒ **unknown, retry later** (never
"gone"). `kAXErrorAPIDisabled` (-25211) = **grant revoked ⇒ tear down**, do not retry.

**Teardown is symmetric and mandatory (33).** An app can quit with a notification already queued; if
`didTerminateApplication` frees the refcon box first, the queued callback dereferences it and **quitting
Safari crashes the taskbar**. `CFRunLoopRemoveSource`, release observer and box, key the table by pid
only, and have the callback return immediately if the pid is gone.

**Cold start — AX enumerates, CG only tags (34, corrected by 50).** Every source above is a
notification, so a hand-launch with 12 apps already running attaches to none of them, and at login we
start before other apps' AX servers are ready.

**`kAXWindows` is the enumeration source. `CGWindowList` is not.** Two independent reasons:

- **I1, sixth door.** Seeding the model from `.optionOnScreenOnly` means a window absent from that list
  never enters the model at all — removal by omission. Minimize a window, quit MyTaskbar, relaunch: that
  window is invisible to the bar, and because it was never discovered we never registered its
  window-element `kAXWindowDeminiaturized` either, so nothing can ever bring it back. The user cannot
  restore the one window they most need.
- **Structural.** `_AXUIElementGetWindow` maps **AX element → `CGWindowID`**, and there is **no public
  inverse**. Given a wid from `CGWindowList` there is no way to obtain its AX element except by
  enumerating that app's `kAXWindows` and matching on the resolved wid. So the AX enumeration is
  mandatory for every app before anything in §3.2 can function — and `kAXWindows` is also the only source
  that includes minimized and hidden windows.

**The pass**, run at cold start *and* on every AX-readiness edge (windows that existed before subscription
send no `kAXWindowCreated`): for each app, enumerate `kAXWindows`; resolve each element's wid via
`_AXUIElementGetWindow`; **register the window-element notifications there** — that is the "at discovery"
moment the §3.1 table refers to; then make one `CGWindowList` call purely to **tag** which of those windows
are on-screen and on which display. Reuse the bounded backoff below.

Consequence to specify rather than discover: a window already minimized at cold start has no
`lastSeenDisplayID` and no bounds, so it gets a documented default — the display of another window of the
same app, else the main display.

**Reconcile triggers:** `didActivateApplication`, `activeSpaceDidChange`, and
`kAXFocusedWindowChanged` (37 — the only signal for a within-app tab switch). Plus a **bounded** retry
after a new app appears (3 attempts, backoff). No steady-state timer (I2). Debounce the
`activeSpaceDidChange` read with a one-shot `asyncAfter` (16): CGS still answers with the Space being
*left* during the transition.

**Don't track what can't have windows (39).** Per-pid observer setup is ~7 `AXObserverAddNotification`
round trips plus element creation, ×3 for retries — paid roughly once a second on a busy machine for
short-lived helpers that will never own a window. Defer tracking a new pid ~250 ms, skip if
`isTerminated`, skip `.prohibited` activation-policy processes.

### 3.2 The window set

`CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)` is authoritative for **existence and
visible-Space membership**. It does **not** require Screen Recording and does **not** trigger the prompt
— it silently omits `kCGWindowName`, which is why titles come from AX unconditionally. **Never depend on
`kCGWindowName`, not even opportunistically.**

**It is not a current-Space filter (F8).** Measured: 81 entries spanning **all three displays at once**.
It returns windows across all *visible* Spaces on all displays. Model visible Spaces as a **plural set**
and route each window to a bar by intersecting `kCGWindowBounds` with each `screen.frame`.

**Filter predicate (F7 as corrected by 14).** Keep `kCGWindowLayer == 0`; add `wid != 0` and a size floor
(`width > 100 && height > 50`). **Dropped as cargo cult:** `kCGWindowAlpha == 0` (nothing on-screen
measures 0, and a window mid-fade would flicker out of the bar) and the own-pid filter (our panels sit
above layer 0, so `layer == 0` already excludes them). Known false negative: apps that float windows
above layer 0 (IINA's video window) won't appear.

**The own-pid deletion is scoped to the CG predicate ONLY (chunk-2 defect 1).** In the **AX** layer,
skipping our own pid is *mandatory*: own-process AX returns **`-25208 kAXErrorNotImplemented`** for
`kAXWindows`, for observer registration, for everything — measured. Tracking our own pid costs ~7 failed
round trips × 3 retry attempts for nothing, and §3.1 separately identifies own-process AX as a crash class.
Finding 14 was about the window-list predicate and was over-generalised into a blanket deletion.

**Coordinate spaces do not match, and this was a latent bug in v5 (chunk-2 defect 3).** `kCGWindowBounds`
is **top-left origin**; `NSScreen.frame`/`visibleFrame` are **bottom-left**. "Intersect `kCGWindowBounds`
with `screen.frame`" — which read as obviously correct through three review rounds — is a sign error. Use
**`CGDisplayBounds(displayID)`** for attribution: same space as the window list, no flip to get wrong.
Chunk 3's *placement* legitimately uses `visibleFrame`, so the two spaces coexist — never compare a value
from one against a value from the other. Also: `CGGetActiveDisplayList` returns **success with count 0** in
a process without a window-server connection while `CGMainDisplayID()` still answers, silently zeroing every
display tag; enumerate via `NSScreen` with a main-display floor.

**No subrole gate in M1 (56 — cut).** `layer == 0` + `wid != 0` + the size floor already reduce a measured
81 entries to 29, removing wallpaper, the Dock, menu extras and the cursor. What a subrole check
additionally removes is the occasional palette or dialog showing up as a bar item — **cosmetic, not
broken**. It would cost an AX read per window at discovery, a cache field, and the special-case rule "may
only ever exclude a currently-visible window" (A2) that exists *solely* because the gate itself re-opens
I1 for minimized and hidden windows, which report `AXDialog`. **Dropping it deletes one of I1's doors
outright.** Add it only if junk actually appears in the bar, which is immediately visible.

**Liveness probe before adopting an element (26, rationale corrected by chunk-2 defect 2).** Read
`kAXRole` once before adopting: `invalidUIElement` ⇒ drop, `cannotComplete` ⇒ retry later.

v5 justified this with "the next reconcile re-adopts the stale wid as new", which presumed reconcile adopts
wids from `CGWindowList` — exactly what finding 50 forbids, and structurally impossible since there is no
public wid→element inverse. We corrected the mechanism in 50 and left the justification pointing at the old
one; both of us read past it. **The real reason the probe earns its place:** a stale `kAXWindows` array can
list an already-dead element, and the probe is what separates `cannotComplete` (retry) from
`invalidUIElement` (drop).

**Absence never removes; a positive probe authorises removal (chunk-2 finding 60).** This is the precise
boundary that keeps I1 intact while still reaping ghosts. `CGWindowList` absence may never remove a window.
**AX** absence from a *successful* `kAXWindows` read, **plus** a `kAXRole` probe returning
`invalidUIElement`, may. Anyone reading removal code here should find that sentence next to it.

**Minimized and hidden windows (F2, 15, 27).** Ordered-out covers four indistinguishable states —
minimized, app-hidden (Cmd-H), on another Space, and closing. They are absent from the on-screen list by
design, and they have **no `kCGWindowBounds`**, so the per-display rule would route them to zero of three
bars. Therefore: cache **`lastSeenDisplayID`** and the Space tag while a window is on-screen, and route
minimized/hidden windows by the cached value. `isMinimized`/`isHidden` are independent AX-sourced flags.
(`kCGWindowWorkspace` is deprecated "No longer supported" since 10.8 — there is no public Space
membership for a minimized window, and none exists even privately.)

**Titles.** From AX, at discovery only (I3). Slack, Teams and Electron apps return no `AXTitle` — fall
back to `NSRunningApplication.localizedName` (38), which is also the fallback after I3's bounded retries.

**`AXManualAccessibility` is deliberately NOT enabled (A3).** It would expose Electron window trees at
the cost of real CPU **inside the user's other apps** — the original's trade pointed outward. It is also
a measurement-integrity failure: the exported cost lands in a process our harness never samples, so we
would score *better* for making the machine worse. Consequence: those windows appear via `CGWindowList`
with the app name as title, and since there is no AX element to raise, their click degrades to
`runningApp.activate()`.

### 3.3 The bar panel

- **`NSPanel` with `.nonactivatingPanel`**, and **`hidesOnDeactivate = false` explicitly (10)** — the
  default is `true`, which would hide the bar the moment any other app activates, i.e. always.
  `acceptsFirstMouse(for:) -> true` on the content view so the first click registers while inactive.
  No `canBecomeKey`/`canBecomeMain` overrides — already false for panels, so they are no-ops.
- **Level (25 — a regression v1 had right and the F14 rewrite dropped):**
  `panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))`. `NSPanel` does not
  float by default, so without this the bar sits at `.normal` and any maximized window covers it —
  invisible on all three screens from first launch. Do **not** over-correct to `CGShieldingWindowLevel`
  or above: that leaks every window title onto the lock screen.
- `isOpaque = true`, solid `backgroundColor`, `hasShadow = false`, **no `NSVisualEffectView`** (vibrancy
  re-blurs its backdrop on every change behind it; across 6400 px that is the worst case).
- **Collection behavior is exactly `[.canJoinAllSpaces, .stationary, .ignoresCycle]`. Neither
  `.fullScreenAuxiliary` nor `.canJoinAllApplications` is set** — not because omission suffices (**it does
  not**, see below) but because setting either makes it worse. `ponytail:` comment says so.
- **Fullscreen handling IS REQUIRED. F1 is refuted by observation (2026-08-09).** The probe ran on the
  1920×1080 display against a genuinely fullscreen window (capture shows no menu bar and no traffic lights):

  | Config | On another app's fullscreen Space |
  |---|---|
  | **`a`** = `[.canJoinAllSpaces, .stationary, .ignoresCycle]` — **shipped** | **VISIBLE** (user-confirmed, then screenshot) |
  | **`b`** = `a` + `.fullScreenPrimary` — Apple's *documented* opt-out | **VISIBLE** |

  MyTaskbar's own item was visible beside the probe strip, so the real bar shows over fullscreen content too.
  `c` (`+.canJoinAllApplications`) not run — it could only make the bar more present.

  **`.fullScreenPrimary` is documented as the opt-out and is not one.** The reviewer's F1 said omission was
  sufficient, an independent Codex run agreed, and both were wrong; the four shipping bars that all carry this
  code were right. **A cheap observation outranked two confident inferences.**

  **Build:** hide with **`alphaValue`, not `orderOut`** (which costs level, position, all-Spaces membership and
  reliable reappearance), **per display** (32) — with separate Spaces per display, a global rule blanks the
  other two bars while the user is fullscreen on one.

  **The query goes INSIDE `tagOnScreen()`, not on a new `activeSpaceDidChange` handler (87).** Query *every*
  display each pass. `scheduleTagPass()` is already reached from `activeSpaceDidChange`,
  `screenParametersDidChange`, `appDidHide`/`appDidUnhide`, and via `reconcile` from `didActivateApplication`
  and `kAXFocusedWindowChanged` — a broader trigger set than anyone would design deliberately, already
  coalesced into one debounced pass, and it inherits every future trigger for free. It also sidesteps a
  question none of us can answer confidently: whether `activeSpaceDidChange` fires when a window goes
  fullscreen on a display the user isn't watching. Entering fullscreen almost always activates that app, which
  reaches the same pass by another route — so correctness without needing to know. Finding 64's lesson again:
  one path, one debounce, and routing everything through it is what exposed the 30-`CGWindowList`-calls bug.

  **Why not reuse `"AXFullScreen"`** (already in the codebase from finding 72, and not a private *symbol*):
  it answers a different question. We need *"is the active Space on display X a fullscreen Space"*;
  `AXFullScreen` says *"this window is a fullscreen window"*, which stays true after the user switches that
  display to another Space — and there the bar **should** be visible. Reusing it would hide the bar over an
  ordinary desktop. Three shipping apps reach for three private routes and none for a public one.

  **Degradation policy — deliberately NOT the same as `_AXUIElementGetWindow`'s (88).** These are the two
  private symbols, and the tidy-minded move is to route both through one status; that would take the whole app
  down over a cosmetic problem.

  | Symbol | If `dlsym` fails |
  |---|---|
  | `_AXUIElementGetWindow` | app cannot function ⇒ `.identityUnavailable`, one disabled item (§4) |
  | `CGSSpaceGetType` | **one feature degrades** — the bar stays visible over fullscreen, i.e. exactly the status quo the user has lived with. **Log once, set a flag, never retry, no status change.** |
- **Placement:** bottom of `NSScreen.visibleFrame`, **snapping to `frame.minY` when the gap is under
  ~10 pt** (17). ⚠️ **Finding 17's stated mechanism is unverified and the snap is currently a no-op.**
  Measured on this machine (chunk 3): `visibleFrame.minY - frame.minY` is **exactly 0.0 on all three
  displays**, so nothing is inset and the comparison never fires. But that measurement was taken with the
  Dock **on the left edge and auto-hidden**, where a bottom inset would not be expected regardless — so it
  does *not* falsify the "reveal hot zone" claim, which requires a bottom-edge Dock to test. Two open
  possibilities, deliberately not collapsed: either `visibleFrame` is never inset by a hidden Dock's trigger
  area (17 wrong), or it is only when the Dock is on the bottom (17 right, untested here). The snap is kept
  as one comparison of cheap insurance, and `BarPanel.swift`'s comment describes it as **cosmetic** rather
  than asserting the mechanism. `visibleFrame` tracks *reserved* space: the
  transient reveal of an already-hidden Dock changes nothing and **needs no handling** — keep this
  sentence, or the next reader will build something.
- **Panels live in a dict keyed by `CGDirectDisplayID` and are never destroyed and recreated (36).**
  `didChangeScreenParameters` also fires on **EDR headroom changes**, which HDR video does repeatedly;
  taken literally, v4 would tear down and rebuild three panels in bursts during video playback. `setFrame`
  only on a real difference, debounced with a one-shot `asyncAfter`. Re-place on `didWakeNotification`
  **plus one extra one-shot re-placement ~0.5–1 s later** (35) — the wake notification precedes the
  display layout change. *(F17's `com.apple.dock.prefchanged` observer is **cut (57)**: it is a second,
  private-name trigger for the same recompute, since `didChangeScreenParameters` already fires when the
  Dock's reserved area changes — that *is* a `visibleFrame` change. The frame diff earns its place
  independently via 36's EDR storm. Add the Dock observer only if a Dock resize is observed to leave a bar
  misplaced.)*
- **Theme:** observe `AppleInterfaceThemeChangedNotification` and invalidate each panel's full bounds
  once (40). With dirty-rect-only redraws there is otherwise no trigger, and the bars would keep light
  colours on a dark desktop until something unrelated repainted.
- Redraw only the dirty item rect. No idle animation, no hover fade.

## 4. AX ↔ CGWindowID identity

Resolve private `_AXUIElementGetWindow` via `dlsym`. It is not a performance trick — it is the only way
to correlate an AX window to a `CGWindowID`, which is what makes Space filtering possible, and per-Space
filtering is a feature of the app being replaced. **On `dlsym` failure: log once and render a single
disabled item.** No `(pid,title,frame)` heuristic *and no pid-only degraded mode* (43) — both are a second
window model, grouping rule and click semantic for a path that runs on no shipping macOS, and would be
broken on the one day it ran.

## 5. Scope — M1

One bar per screen at the bottom of `visibleFrame`; windows of the visible Space grouped by app, icon +
title, ordered per I5; follows system light/dark; `NSStatusItem` with Quit.

**Click behaviour — a branch, not a sequence (28, disambiguated by 51):**

- **If the clicked window is already focused** → minimize it. Nothing else.
- **Otherwise** → if the app is hidden, `unhide()`; if the window is minimized, set
  `kAXMinimizedAttribute = false` (**`kAXRaiseAction` does not clear it**, and restoring a minimized
  window is the single thing a taskbar exists for); then
  `AXUIElementPerformAction(axWindow, kAXRaiseAction)` **and** `runningApp.activate()`.

Written as a numbered 1–4 list in v5 this read as one sequence ending in "…and then minimize it", which
would minimize every window you clicked. It is two mutually exclusive branches.

Cross-app activation is **advisory** on macOS 14+ ("the framework does not guarantee that the app will be
activated at all"); AltTab falls back to private `_SLPSSetFrontProcessWithOptions`. Verify step 3
actually moves focus on 26.5; treat the private call as a known escape hatch, not a default.

**Accessibility permission:** `AXIsProcessTrustedWithOptions` with the prompt at launch; while untrusted
render a single **"Grant Accessibility access"** item, never three empty bars.

**Deleted from scope, not deferred:**
- **Thumbnails (42).** They existed as "the largest single CPU lever" against an original whose *entire*
  cost is 0.9 % of a core — a lever on nothing. Removing them also removes ScreenCaptureKit from an app
  whose identity is never touching Screen Recording, a hover-dwell timer, and a keyed cache with a TTL
  and three invalidation rules.
- **Screen-space reservation / auto-resizing other apps' windows.** No public strut API; it means watching
  every window's frame continuously and moving other apps' windows. `visibleFrame` placement plus Dock
  auto-hide covers the practical case.

**Deferred, with a trigger:** pinned apps, drag-to-reorder, start menu, blacklist, auto-hide,
transparency. Each re-measures its own cost when it lands.

## 6. Acceptance criteria

1. `swift build -c release` clean, zero warnings; `swift test` green (test target arrives with chunk 2).
2. Bars on all 3 screens listing the visible Space's windows; **order matches I5's first-seen sequence
   exactly** (asserted in the reducer test, not eyeballed).
3. **Click, per branch (51).** *Focus branch:* the target window is raised **and**
   `frontmostApplication == clicked window's app`. *Minimize branch* (clicking the already-focused
   window): the window minimizes, and the frontmost-app assertion **does not apply** — a correct
   implementation would otherwise fail this criterion on the second click. **Both branches:** MyTaskbar
   never becomes the active application (I4). Also check: minimize, then restore from the bar.
4. **CPU is one gate that can actually resolve (41): our own process's median %CPU < 0.5 %**, idle and
   under video load, via `scripts/cpu-check.sh sample`. **The WindowServer A/B gate is deleted** — its
   effect is smaller than the noise floor, which run 3 proved by returning WITHIN NOISE on a quiet
   machine before our app existed. WindowServer stays recorded as *informational*.
5. **No repeating timers** (I2), grep-enforced: `scheduledTimer`, `repeats: true`, `DispatchSourceTimer`,
   `CADisplayLink`. One-shot `asyncAfter` allowed. **The grep must exclude comment lines** — chunk 2's
   first draft failed this criterion and criterion 4 purely on comments *naming* the banned tokens, i.e. a
   gate that fails on its own documentation. Pipe through `grep -v '^\s*//'` or equivalent.
5a. **`kCGWindowName` appears nowhere in `Sources/`**, same grep discipline. *Added because a source comment
   already asserted that §6 enforced this and §6 did not. A comment claiming a gate that does not exist is worse
   than no comment — the next reader trusts a guard that isn't there. The behaviour was already correct (zero
   hits); now the claim is true.*
5b. **No `withAlphaComponent` in code** — §11a's rule that a semantic colour must never have an alpha applied to
   it, made checkable rather than advisory. Dark-aqua semantics are routinely white-at-low-alpha, so this
   *inverts* them; it shipped a minimized chip as the brightest thing on the bar.
6. Reducer tests (pure; **no AX types in scope, per I6**): event sequence ⇒ expected ordered model;
   junk-filter predicate over sample `CGWindowList` dictionaries; **a minimized window survives a
   Space-change round trip *and is attributed to exactly one display*** (52 — v5 asserted survival but
   not placement, which is the half finding 27 exists to fix); a Cmd-H'd app survives; a window with no
   title renders the app name.
   *(v4's "zero title reads" test is deleted (44) — a pure reducer has no AX handle, so the counter was
   structurally zero and the assertion could not fail. I6 enforces it structurally instead.)*
7. Untrusted-permission state renders the "Grant Accessibility access" item.

*(A `--dump-model` diagnostic flag was specified here and then **withdrawn (54)** — speculative test
machinery for a failure mode that running the app for thirty seconds catches better than a diffed text
dump. Build it only if a routing bug actually survives into chunk 3.)*
8. Manual, once: lock the screen and confirm **no bar and no window titles are visible** (25).
9. Manual, once: open six Safari tabs and confirm six buttons that each raise their own tab (37 — the
   least certain finding in the review, inferred rather than quoted).
10. **The spinner check — a real adversary, not a synthetic one.** iTerm2's window title contains an
    animating braille spinner (`⠂`→`⠐`), so it fires `kAXTitleChanged` continuously at the app's update
    rate. Measured in chunk 2: ~1 Hz of genuine title events with the model otherwise completely unchanged.
    That is a permanent, unavoidable input on this machine. **With iTerm2 running its spinner, confirm only
    that one item's rect is invalidated** — not the panel, and certainly not the 6400 px bar. §3.3's
    dirty-rect rule handles this correctly *if implemented literally*; one small item at 1 Hz is nothing,
    the whole bar at 1 Hz is precisely the class of thing this project exists not to do. Check it rather
    than trusting the rule.

## 7. The fullscreen probe — run before chunk 3

`scripts/fullscreen-probe.swift <a|b|c>` (throwaway, not a `Package.swift` target). Configs verified:
`a` = 81, `b` = `a` + `.fullScreenPrimary` = 209, `c` = `a` + `.canJoinAllApplications` = 262225.

Method: run a config, make any app fullscreen **on a 1920×1080 secondary** (the mechanism either engages
or it doesn't; the 6 K panel is not required), and **look at the display**. Not `CGWindowList` — by F8 it
reports windows across all displays' visible Spaces, so it would answer "present" in both the true and
false case. `screencapture -x -D <id>` is an optional record only, and needs a Screen Recording grant
that could itself produce a false negative.

**Also watch the other two bars** (32): a global fullscreen rule would blank them.

**If `b` stays off fullscreen Spaces, delete the entire fullscreen subsystem** — the private
`CGSSpaceGetType` call, the Space-change hook, the per-display branch and the `alphaValue` toggling — and
delete the probe with it. That is the highest-leverage five minutes remaining.

**Why this check exists, and why it must not be dropped as a formality:** v1 specified fullscreen hiding;
a reviewer argued it was dead code; an *independent* model verification agreed; it was deleted and marked
"confirmed". Reading four shipping codebases refuted it. **A cheap observation outranks a confident
inference, and two model opinions that never touched shipping code are not two sources.**

## 8. Chunks

| # | Scope | Tier | Carries |
|---|---|---|---|
| 1 ✅ | Scaffold, `Info.plist`, `Makefile`, `cpu-check.sh` | `coder-light` | approved |
| 2 | Window model: `kAXWindows` enumeration, AX event layer, **display attribution**, reducer + tests | `coder-deep` (opus/xhigh) | I1–I3, I5, I6, 24, 26, 27, 30, 33, 34, 37, 38, 39, 45, 50 + F3/F6/F7/F13/F15, **and F8's model half** |
| 3 | Bar panel: rendering, placement, click, permission item | `coder-standard` (opus/high) | I4, 25, 28, 29, 32, 35, 36, 40, 51 + F10/F14/F17, **and F8's render half only** |

### Chunk 3's contract with the model (written by chunk 2, not guessed)

- **Render input is `bars(mainDisplayID:liveDisplays:)`.** Pass your panel keys as `liveDisplays`; an empty
  set means "caller doesn't know", and the model then trusts its cached `lastSeenDisplayID`. This exists
  because display *removal* is an I1 door (chunk-2 defect 4): a minimized window can never be re-tagged, so
  unplugging its display would attribute it to a display with no panel and it would vanish from every bar.
- **`status` exposes `.untrusted` and `.identityUnavailable`** — the two single-item render states (the
  "Grant Accessibility access" item, and §4's `dlsym`-failure item).
- **There is no focus flag in the model, deliberately.** The click branch reads `kAXFocusedWindow` on the
  app *at click time*, which is authoritative, rather than caching a flag that goes stale between events.
- **`AXObserverRemoveNotification` is not called on destroyed window elements** (per the reviewer's note 4:
  the element must not be passed to AX after destruction). Registrations accumulate inside a long-lived
  app's observer and die with the pid. This is deliberate and commented in the source so nobody "fixes" it.
- **Do not validate by running the binary unbundled from a terminal.** It reports
  `AXIsProcessTrusted() == true`, returns `err=0` from every call, and hands back a `kAXWindows` array of
  the *right length* whose every element is a redacted `role=AXApplication` stub, while
  `AXObserverAddNotification` succeeds and delivers nothing. It looks exactly like a working system. Test
  the signed bundle with a real grant.

**Display attribution belongs to chunk 2 (52).** Deciding *which display a window is on* is model work —
it depends on `lastSeenDisplayID` caching (27) and the bounds∩`screen.frame` rule (F8), both of which are
reducer concerns. Chunk 3 keeps only "which panel draws what it is handed." Splitting it the other way
ships an untested routing rule from chunk 2 that chunk 3 then inherits as a rendering bug.

Chunk 2 carries every finding whose failure mode is **silent model corruption**; chunk 3 carries the ones
that are visible the moment you look at the screen.

`scripts/cpu-check.sh` is **frozen** (49): 553 lines sized for a CPU mandate that no longer exists.
`compare` and `sample` stay — `sample` is the design principle's feedback signal while writing chunk 2.
The 6-arm `guided` session is off the critical path: its one unique arm exercised thumbnail capture, which
finding 42 deleted. `compare` requires the original to be running (48).

## 9. M2 — right-click context menu

**Confirmed working by the user (2026-08-09): windows grouped by app, on the correct displays, in
first-seen order, real titles, app-name fallback for Electron apps.** M1 is done. This is the first M2
feature.

### What the original does, established from its own binary

`github.com/lawand-dot-io/taskbar` contains **no source** — README, appcast, release notes, screenshot only.
So this is reimplementation from observable behaviour, not a port. The installed bundle's symbols name the
actions directly:

| Symbol in `/Applications/Taskbar.app` | Action |
|---|---|
| `closeHighlightedWindow` | Close the window |
| `fullscreenHighlightedWindow` | Toggle full screen |
| `hideHighlightedWindowsApplication` | Hide the window's app |
| `pinOrUnpinHighlightedWindowsApplication` | Pin/unpin the app |
| `finderNewWindow` | New Window (Finder-specific) |

Also from its release notes, a **bug to not reproduce**: *"Right click context menus and chrome bookmark
menus are shown underneath Taskbar."* Their bar occludes other apps' popups. Ours sits at
`CGWindowLevelForKey(.dockWindow)` = 20 and NSMenu popups run far above that, so we should be immune — but
§9.4 checks it rather than assuming, because it is exactly the class of thing our level choice could regress.

### Menu contents — M2

On a **window item**, in order:

| Item | Mechanism | Notes |
|---|---|---|
| Minimize / Restore | toggle `kAXMinimizedAttribute`, **plus `unhide()` first if the app is hidden** | label reflects current state. **Deliberately duplicates left-click** (75): clicking a focused window already minimizes it and clicking a minimized one restores it, but that is not discoverable and the menu is where people look. Also the natural place to notice if the two paths ever diverge. |
| Close | `kAXCloseButtonAttribute` → `kAXPressAction`, **item hidden when the button is absent** | not `kAXCloseAction`, which does not exist. Gated for the same measured reason as Minimize: TextEdit's `Open` panel reports `closeBtn=absent(-25212)`, so an ungated Close is a **provable no-op** there. Same generalized `hasButton` helper. |
| Minimize / Restore | gated on `kAXMinimizeButtonAttribute` presence | See the gate note below |
| Full Screen | `kAXFullScreenButtonAttribute` → `kAXPressAction`; item hidden when the button attribute is absent | **Documented route, chosen over the undocumented state attribute (72)** — see below |
| — | | |
| Hide *AppName* | `NSRunningApplication.hide()`, **ungated, result deliberately unread** | See 81 below |
| Quit *AppName* | `NSRunningApplication.terminate()` | **not** `forceTerminate` |

**Gate note (80, measured).** Minimize/Restore and Close and Full Screen are all gated on **button presence**,
one mechanism. Measured on three window states: TextEdit's `Open` panel reports every button `absent(-25212)`;
a document reports them present **both when normal and when minimized** — so the gate cannot eat Restore, and
there is a test pinning that (`testMinimizedWindowKeepsRestoreWhenTheButtonIsPresent`) so nobody folds the gate
into `isMinimized`. `AXUIElementIsAttributeSettable(kAXMinimized)` was measured to discriminate **identically**
in all three states, contrary to expectation, so it is a viable alternative; button presence wins on code cost
(reuses the existing helper, no second AX idiom) rather than on trust.

**81 — `hide()` does NOT refuse when the app is active. The earlier claim is retracted.** Measured: TextEdit
active with one visible window, `hide()` returned `false` **and hid it** (`isHidden=true, isActive=false`);
same when inactive. The earlier "refused" reading came from checking `isHidden` in the **same run-loop turn**
as the call — `NSRunningApplication` properties update asynchronously via KVO, so it reported a stale value.
With an 800 ms re-fetch, every case hides. There is **no evidence `hide()` ever failed**, and the "all windows
minimized" variant is equally unsupported. ⌘H hiding the active app was the right instinct.

What survives, and is stronger: **both `hide()` and `unhide()` return `false` while succeeding.** `unhide()`
matters because Restore calls it. So both results are **deliberately unread** — a `refused` log would cry wolf
on a call that worked. Enforced by `grep -cE 'if !app\.(hide|unhide)'` → 0.

**Full Screen goes through the button, not a state attribute (72 — verified, not assumed).**
`kAXFullScreenAttribute` **does not exist**: the SDK's only fullscreen constants are
`kAXFullScreenButtonAttribute` / `kAXFullScreenButtonSubrole`, both `CFSTR("AXFullScreenButton")`, i.e. the
green traffic-light *element*. `swiftc -typecheck` on `print(kAXFullScreenAttribute)` fails with *"cannot
find 'kAXFullScreenAttribute' in scope"*. **The earlier version of this plan would not have compiled.**

The undocumented `"AXFullScreen" as CFString` state attribute exists in practice (AltTab uses it) but is
guaranteed by nobody, and an undocumented per-app attribute is *more* likely to vary across apps than a
documented one. So: **use the documented button route** — `kAXFullScreenButtonAttribute` → `kAXPressAction`,
the same shape as Close, which the plan already specifies. Pressing the button toggles in both directions, so
a single static "Full Screen" label is honest; hide the item when the button attribute is absent, which is
itself a documented check.

What this trades away: the label cannot read "Exit Full Screen", because the button route cannot *report*
state. Accepted — a menu item that reliably does the thing beats a stateful one that is missing half the
time. This also removes one undocumented string from the codebase, leaving `_AXUIElementGetWindow` as the
only private dependency.

**Presentation: `NSView.menu(for event:)` on `BarView`** — return the built menu and let AppKit present it.
Not `popUp(positioning:at:in:)`: no positioning arithmetic, no manual tracking call, and it is the path
AppKit optimises for right-click.

**App-control items appear at the bottom of every context menu**, after a separator — but **not the same items
in both cases (83)**:

| Menu | App-control section |
|---|---|
| **Window** item | `Restart MyTaskbar` **only** |
| **Non-window** (`.grantAccess`, `.disabled`, empty space) | `Restart MyTaskbar` **and** `Quit MyTaskbar` |
| `NSStatusItem` | **`Restart` and `Quit`** — Restart added, since this is the only entry point that survives the bar failing to render at all |

**Why `Quit MyTaskbar` is excluded from window menus (83).** A window menu already ends with
`Quit <that app>`; adding `Quit MyTaskbar` three rows below puts two items in one menu whose labels differ only
by which app they name and which do very different things. That is the same adjacency hazard that got Force
Quit cut, at menu scope instead of action scope. It is also unrequested — the ask was Restart — and Quit stays
reachable from the always-present status item.

The rule, so it isn't arbitrary: **`Quit MyTaskbar` appears only in menus that do not already contain a
`Quit <other app>`.**

| Item | Mechanism |
|---|---|
| Restart MyTaskbar | detached child that **waits for our pid to exit**, then plain `open` (below) + `NSApp.terminate(nil)` |
| Quit MyTaskbar | `NSApp.terminate(nil)` |

**Why every menu and not just empty space (user request, 2026-08-09).** v1 of §9 put these on "right-click
empty bar space" only, and the packed main display has none: 21–24 windows fill 3200 pt to within a 4 pt sliver.
An entry point that exists only when the user happens to have few windows open is not an entry point.

*Correction from live verification: the non-window menu is **not** unreachable machine-wide, only on the packed
display. Display 30's 1920 pt bar carries 4 items at a 180 pt slot, leaving ~1190 pt of genuine empty space, and
the menu was opened there and read: `Restart MyTaskbar` / `Quit MyTaskbar`. So finding 83's fix is confirmed on
the real menu rather than only on the pure function — and the earlier "unreachable" note overstated a
display-specific fact as a machine-wide one.*
They also live on the `NSStatusItem` menu, which is always reachable, but the bar is where the user looked.

**Restart mechanics (84 — the wait loop removes a decision rather than settling it):**

```sh
/bin/sh -c 'n=0; while kill -0 "$1" 2>/dev/null && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done; exec /usr/bin/open "$0"' "<bundlePath>" "<ourPid>"
```

- The relaunch must be a **detached child that outlives us**, because `NSWorkspace.openApplication` is async
  and would be cancelled by our own termination.
- **The child waits for our pid to actually exit** (5 s cap), rather than guessing with `sleep 1`. An earlier
  draft agonised over `open` vs `open -n`; both horns came from that guess. With the wait loop:
  *normal case* — we are gone, nothing is running, plain `open` launches fresh, unambiguous; *termination
  stalls* — the loop caps out and plain `open` merely activates the still-running instance, i.e. "restart
  didn't restart", the fail-closed outcome, reached automatically instead of by picking the right flag in
  advance; *two instances* — **structurally impossible**, because `-n` is never used.
- **`-n` is deliberately absent, and the wait loop is what makes that safe.** State this in the code comment:
  otherwise a later reader sees a bare `open` with no guard and "fixes" it to `-n`, reintroducing the
  two-taskbars-on-three-displays case precisely when termination is already misbehaving.
- **Pass the bundle path as `$0` and the pid as `$1`, never interpolated into the command string.** A path
  containing a quote or space would otherwise break or inject. Ours contains neither today; the fragile
  version costs the same to write.
- **`NSApp.terminate(nil)` is prompt here, verified from the source, not assumed:** there is no
  `applicationShouldTerminate` or `applicationWillTerminate` anywhere in the app, so termination takes the
  default path immediately. AX observers are CFRunLoop sources and don't block it; nor do the panels. The only
  realistic delay is the main thread inside a synchronous AX call, bounded by the 0.5 s messaging timeout — and
  the menu command *is* the main thread, so nothing is in flight at that moment. The wait loop means we don't
  have to depend on that remaining true.
- **The grant survives a restart** — the cdhash is unchanged, and after `make app` the designated requirement
  is identity-based (criterion F, proven). So Restart is also the natural way to pick up a rebuild, which is
  probably why it was asked for.

`.grantAccess` and `.disabled` items (both `pid: 0`) get **only** the app-control section — no window items
(73). Leaving that unspecified is the same shape as §5's click branch, which produced findings 29 and 51.

**The non-window menu is the recovery path, and that is its purpose (85).** It is the menu nobody exercises in
normal use and the one that matters most when it is needed: a stuck user has exactly two things there —
`.grantAccess`'s pane-opening behaviour (finding 67) and `Restart MyTaskbar`. That is why `Quit` belongs here
and not on window menus, and why this menu should not be treated as a symmetry artefact.

**Headroom note, measured:** `slot=133` at 24 items on the 3200 px display puts the bar **4 items from the
28 pt floor**, after which it clips (agreed behaviour, already carries a `ponytail:` comment). Worth knowing
that the machine this is built for runs that close to the edge.

**Expected and not to be chased:** keyboard navigation of the menu will not work, because the app is never
key. Mouse selection will. That is inherent to a non-activating owner, it is the trade every menu-bar utility
makes, and "fixing" it would mean activating — which is I4.

**Not included, deliberately:** Pin/Unpin (pinned apps are still deferred scope — a menu item for a feature
that does not exist is worse than no item), New Window (Finder-specific special-casing for one app), Force
Quit (a data-loss action one pixel from Quit).

### Constraints this feature must not break

- **I4 — the menu must not activate MyTaskbar.** `NSMenu.popUp(positioning:at:in:)` from a
  `.nonactivatingPanel` must be verified not to make us frontmost. This is the invariant most at risk: a
  menu is the one UI element that conventionally *does* activate its owner.
- **Windows with no AX element** (Electron, per §3.2's `AXManualAccessibility` decision) get an app-level-only
  menu — Hide and Quit — rather than window items that would silently do nothing. Same degradation rule as
  the click path.
- **Every action is a one-shot AX call on the main thread.** No new observers, no timers (I2), and the model
  is **never** mutated directly — the existing `kAXWindowMiniaturized` / `kAXUIElementDestroyed` /
  `didTerminateApplication` notifications report the outcome, so the menu **acts and lets the model observe**.

  **The case that makes this a requirement rather than a preference: Close on a document with unsaved
  changes.** The app raises a save sheet and the window **does not close**. An optimistic update removes it
  from the bar immediately, no `kAXUIElementDestroyed` ever arrives, and nothing brings it back — the user is
  left with a live window that has no button. That is I1, and it is not an edge case; it is the most common
  outcome of Close in any editor. `terminate()` has the identical shape.

  **If the latency ever reads badly on screen, the upgrade path is a *visual* pending state — dim the item,
  leave the model untouched. Never a speculative model write.** Named here so the next person reaching for
  responsiveness reaches for the safe one.
- **`kAXErrorCannotComplete` on an action is not failure** — the app may be busy. Log once, do not retry, do
  not remove the item.
- **A menu action can fire against a window that died while the menu was open (74).** Right-click → menu opens
  → the app quits → the user picks Close. Route every action through the existing error taxonomy so a stale
  target is a **silent no-op**: `.invalidUIElement` means the window is already gone, which is the outcome the
  user wanted anyway. Worth stating because the natural implementation is a bare `AXUIElementPerformAction`
  with the result discarded, and that is indistinguishable from correct until something else changes.

### Acceptance

1. Right-click a window item on each of the three displays → menu appears **above** the bar, correctly
   positioned.
2. **`frontmostApplication` is unchanged by opening and dismissing the menu** (I4) — **verified by
   mechanism, not by eye:** log `NSWorkspace.shared.frontmostApplication?.localizedName` immediately before
   returning the menu and again after it dismisses. Two lines, settles it in the same session it is written.
   Expectation is that it does *not* activate — `NSStatusItem` menus in `LSUIElement` apps demonstrably don't
   activate their owner and that is the same presentation mechanism — but that is an analogy, not a citation,
   and analogies of exactly this shape have been wrong three times in this project.
3. Minimize/Restore, Close, Hide, Quit each work, and **the bar updates from the resulting notification** —
   not from a local model write.
4. An Electron window's menu shows only Hide/Quit, with no dead window items.
5. A window whose app is hung: the menu still opens and a failed action leaves the item in place.
   **Worst case is `(2 + number of button probes) × messaging timeout`** — the `kAXWindows` walk, the
   `kAXMinimized` read for the label, and one probe per gated item. With three gated items (Minimize, Close,
   Full Screen) that is 5 × 0.5 s ≈ **2.5 s** against a hung app. *Stated as a formula deliberately: this
   number went stale three times as gates were added, because each gate adds a round trip.* The behaviour is right; the number in the earlier draft was wrong.
   If it ever reads badly, drop the live `kAXMinimized` read back to the model flag — but a mislabelled
   Minimize/Restore is the likelier defect, so the read is kept.
6. **Restore un-hides.** `kAXMinimizedAttribute = false` on a window whose app is Cmd-H'd un-minimizes a
   window that stays invisible — a menu item that visibly does nothing. The click path already calls
   `unhide()`; the menu must match it or the two paths diverge, which is what item 75's redundancy exists to
   surface.
7. **`.apiDisabled` from a menu action is logged, not escalated.** The coordinator reaches the same conclusion
   on its next AX read (any app activation triggers one), so routing it to `teardownAll()` would mean a new
   public entry point on `WindowCoordinator` for no behavioural gain. Recorded so the omission reads as a
   decision.
6. Right-clicking a *different* app's window while a context menu of ours is open does the sane thing rather
   than leaving an orphaned menu.
7. **Other apps' context menus still draw above our bar** — the original's known bug, checked not assumed.
8. Build clean, `swift test` green, no repeating timers, idle CPU unchanged.

## 9a. Finding 86 — finding 66's guard is one line too late, and it breaks I1 *and* I5

**`didTerminateApplication` is not the only path that removes an app** (this corrects an assumption I was about
to record as fact). `.appTerminated` is emitted from one place — `detach(pid)` — but `detach` has five call
sites, and **three can fire on a live app**:

| Site | Trigger | Live app? |
|---|---|---|
| `didTerminateApplication` | process exited | no |
| `scanApps` sweep, `!live.contains(pid)` | `live` excludes `activationPolicy == .prohibited` | **yes** — an app that flips to `.prohibited` while running is detached alive |
| `.unsupported` from `attach` / `reconcile` | AX never supported | **yes**, no liveness check on this path |
| `.gone` from `attach` / `reconcile` | one `invalidUIElement` | **yes** — see below |
| `detachAll()` | grant revoked / `dlsym` lost | n/a |

The sharp edge:

```swift
case .failure(.gone): detach(pid); quarantine(pid, reason: .gone)
```

**Finding 66's liveness guard lives inside `quarantine` — one line too late.** By the time it runs, `detach`
has already emitted `.appTerminated`, and the reducer drops the app *and*
`windows.filter { $0.value.pid != pid }`. So **a single spurious `.gone` from a live app removes every window of
that app from the bar** (I1) until the next scan re-attaches it — and re-attachment draws a fresh app `seq`, so
**the app jumps to the end of the bar** (I5).

That is finding 82's twin at app scope, with the same two-part structure: a removal that shouldn't have happened,
plus an ordering loss on re-adoption. It is also the third time this session a *fix* has been correct in
substance and misplaced by one line — 58's sweep, 82's wid-keyed removal, and now 66's guard.

**Fix (89, sharpened):** in the `.gone` branch, corroborate **before `detach`** — if
`NSRunningApplication(processIdentifier: pid)` is non-nil and not `isTerminated`, **treat it as `.unknown`** and
let the next pass retry. The app is alive; nothing should be removed. That makes finding 66's quarantine guard
redundant in the common case, which is fine — keep both, they are one comparison each.

**This is the third door onto the same shape: a removal path that hands back a new sequence number on
re-adoption.** The others are the window reaper across passes (82) and the within-pass case
`reaped.remove(wid)` already covers. **At three doors the right fix is still per-door.** If a fourth appears,
it becomes "re-adoption within N seconds restores the previous sequence" — but not yet, and not preemptively.

**Attribution, explicitly withheld:** the observed `Tailscale` 11 → 22 move is *consistent* with this path but
unproven — `.prohibited` is unlikely for an accessory app, which leaves the `.gone`/`.unsupported` arms. The
path is real; the instance is not attributed, and "almost certainly a real relaunch" must **not** be written
down.

## 10. Finding 90 — cold start while the screen is locked discovers almost nothing, and never recovers

**User-reported, then reproduced by controlled comparison (2026-08-09):**

| Process | Started | Windows discovered |
|---|---|---|
| 63693 | 17:12:21, **screen locked** | **8** |
| 77593 | 17:32:43, screen unlocked | **26** across all three displays |

The user's words: *"I have to tap into window to see app on taskbar."* Exactly right — the only apps present in
the broken process were ones that had been activated since unlock, because `didActivateApplication` →
`reconcile` re-discovers **one app**. There is no path that re-enumerates **all** apps once AX becomes usable
again.

**Mechanism.** AX is unavailable while the screen is locked (measured separately: `osascript` → System Events
returns `-25211 kAXErrorAPIDisabled` while locked, and `NSWindow.toggleFullScreen` is a no-op). §3.1's cold-start
pass runs **once**, from `beginIfTrusted()` at launch. If it runs during a lock, every app's `kAXWindows` read
fails, the bounded 3-attempt backoff exhausts, and the app is simply never tracked. I2 (no repeating timers)
means nothing sweeps later.

**This is a design gap, not a regression** — it predates the fullscreen and finding-89 work; those changes are
verified independently. It is the cost of "no polling" meeting a transient *global* AX outage, and the plan never
considered that AX availability could be temporarily false for reasons unrelated to the grant.

**Fix — event-driven, so I2 holds.** Triggers: **`com.apple.screenIsUnlocked`** (distributed notification, the
observed cause) and **`NSWorkspace.didWakeNotification`** (already observed for placement). Both events, no timer,
debounced together.

### ⚠️ The first version of this fix was a NO-OP. Measured under a real lock, not simulated.

The machine locked itself during implementation and the app was relaunched **41 s into a genuine lock**, giving
the failure state directly:

```
17:49:51 panel created for display 5 / 29 / 30
17:49:52 model                                    <- empty
17:52:57 finding 90: re-running the discovery pass over 80 tracked apps
```

**80 tracked apps, zero windows in the model.** So on a locked screen:

- `AXObserverCreate` **and** `AXObserverAddNotification` both **succeed** — all 80 pids entered `tracked`.
- Only the `kAXWindows` read fails.
- `scanApps()`'s entire gate is `tracked[pid] == nil`, so **it would have skipped all eighty and changed nothing.**

"Re-run the cold-start pass" was therefore insufficient as written, because that pass discovers *untracked* apps
and every app here was already tracked-but-empty. The fix needs a second half that retries the **tracked** pids —
and `scheduleAttach`, not `reconcile`, because `reconcile`'s `.unknown` branch has **no retry**, so a pass firing
while AX is still settling at unlock would leave the bug in place.

**Finding 92 — that loop's iteration source is an I5 decision, not an implementation detail.** The first version
iterated `Array(tracked.keys)`, i.e. **dictionary hash order** — and because app `seq` is drawn at discovery and
`bars()` sorts by it, **the recovered bar came back in random order** instead of launch order. Completeness is not
the whole property of this pass: **it also defines bar order.** Drive it from **`source.runningApps` order**, with
tracked pids absent from that second read appended last — reachable, because the real source reads
`runningApplications` twice and a process can exit between them.

The test for it must use a fixture whose `runningApps` order differs from *both* hash order and sorted order:
a naive `tracked.keys.sorted()` "fix" otherwise passes and pins **determinism** rather than I5.

Also measured in the same window: `CGWindowListCopyWindowInfo(.optionOnScreenOnly)` returns **91 entries, 28
passing §3.2's filter, while locked.** CG is fully alive; only AX is dark. So the failure is purely enumeration.

### The `.apiDisabled` edge: resolved, and my recovery claim was false

**It does not fire.** Across a locked cold start (80 apps × up to 3 attempts) plus a deliberately triggered pass
while locked, **zero** occurrences of revocation and status stayed `.running` for 29 minutes. A locked screen
answers AX reads with something that maps to `.unknown`, not `-25211`, so the bar does **not** falsely claim the
permission was revoked. The guard stays as insurance.

**But this plan's sentence "the same unlock trigger would recover it" was wrong.** Every recovery path is gated on
`status == .running`; the re-discovery pass returns immediately when `.untrusted`, and the
`com.apple.accessibility.api` watcher only fires on a *real* grant change, which never happens in this scenario.
Without an explicit trust recheck the bar would show "Grant Accessibility access" **forever**. A `recheckGrant()`
on the unlock/wake path closes it, and the grant watcher shares that one definition rather than duplicating it.

## 11. Finding 91 — the test suite the coordinator has never had

45 tests exist and cover the **reducer** thoroughly. Every finding whose failure mode was *silent model
corruption* landed in `WindowCoordinator.swift`, which has **no tests**, because its AX and CG calls are made
directly against the live system. Nine distinct I1 breaches and three I5 breaches say that is where the tests
need to be.

**The seam:** extract the coordinator's platform calls behind one protocol (`WindowSource` — `kAXWindows`,
attribute reads, button probes, `CGWindowList`, Space types, `NSRunningApplication` liveness), with the real
implementation as today and a scripted fake for tests. That makes the recurring failure classes expressible:

| Class | Test to write |
|---|---|
| **90** | all AX reads fail at cold start ⇒ empty model; then unlock ⇒ **full** model. This is the user's bug. |
| 24 | destroy/minimize registered on the **window** element, not the app element |
| 26 | a stale wid is not adopted when the `kAXRole` probe says `.invalidUIElement` |
| 33 | a queued notification for a terminated pid does not crash or resurrect |
| 58 | `.unsupported` quarantines; a quarantined pid is not retried; it clears on terminate **and** on `formIntersection(live)` |
| 60/82 | the reaper needs two consecutive confirmations, removal is **element**-keyed, and a cross-pass element swap changes no `seq` |
| 66/89 | `.gone` on a **live** pid removes nothing and retries |
| 87 | the fullscreen query runs per display, hides only that panel |
| 88 | a missing `CGSSpaceGetType` degrades to "never hide" with **no** status change |

**Scope discipline:** the seam is a refactor of verified, working code, so it lands as a **pure extraction with
no behaviour change** first, proven by the existing 45 tests staying green, and only then are the new tests
added. Anything that cannot be expressed even with the seam (real window-server behaviour, pixel results) stays
a documented manual check, not a fake-driven test that pins our own assumptions.

## 11a. M3 — item visual states (user request: "different color (bold)", Windows-XP-style behaviour)

Today every item renders identically, so nothing distinguishes the window you are looking at from twenty-five
you are not. XP's taskbar made the active button unmistakable (sunken, darker fill), and that is the behaviour
being asked for.

| State | Rendering | Source |
|---|---|---|
| **Focused** — the frontmost app's focused window | distinct filled background + **bold** label | `kAXFocusedWindowChanged` + `didActivateApplication` |
| Normal | flat background, regular label | default |
| **Minimized** | dimmed label (~60 %) + icon fade, **no fill** | `isMinimized`, already in the model |
| **Hidden (⌘H)** | identical treatment to Minimized | `app.isHidden`, on `BarItem` |
| **Hover** | subtle background change | `NSTrackingArea` — event-driven, no timer. Verified live: `updateTrackingAreas()` **does** fire for a borderless non-activating panel's content view, and enter/exit both work (mean luminance 85.6 → 70.0 → 85.6). |

**⚠️ Open question — hover reads as *recessed*, not *lifted*.** Measured: the hovered chip is **darker** than a
normal one (70.0 vs 85.6 in dark mode), because dark-aqua `unemphasizedSelectedContentBackgroundColor` sits *below*
`controlColor`. The spec said "subtle background **lift**", so this is a direction mismatch — and it is the same
*direction* class as the minimized-fill inversion, though not the same cause: this is a legitimate semantic colour
used as specified, not an alpha applied to one. In XP terms, darker reads as *pressed* rather than *hovered*.
Deliberately **not fixed** pending the user's preference, since it is visible, distinct, and arguably fine — it
identifies the item under the cursor either way.

*Test-harness note: a single jump `mouseMoved` from far away does **not** trigger hover; the cursor must be walked
in incrementally. That is a WindowServer/tracking-area quirk, not a product defect — a real hand always moves
incrementally.*

**⚠️ Semantic colours are not sufficient as a rule — never apply an alpha to one.** Dark-aqua semantic colours are
routinely **white at low alpha** (measured: `controlColor` resolves to white at ~0.25 α), so
`withAlphaComponent(0.45)` **replaces** that alpha instead of fading the composited colour and the result gets
*brighter*: `0.45·255 + 0.55·30 = 131` against a `(30,30,30)` bar, versus a normal chip's `(86,86,86)`. A minimized
chip shipped as **the most prominent background on the bar** — the exact inverse of "dimmed" — and light mode looked
fine, which is why review missed it and only pixel measurement caught it.

The minimized/hidden states therefore use **the same `NSColor` value as a normal chip** and carry their dimming in
`secondaryLabelColor` + a 0.55 icon fade. "Never brighter than a normal chip" is then true **by construction** in
dark, light, increased-contrast and any future appearance — there is no per-theme composite left to get wrong. Note
the plan already specified "dimmed label, no fill"; the fill was invented at implementation time.

**Exactly one item in the whole bar is Focused** — frontmost app **and** its focused window. Two items highlight
across three displays would be wrong; XP had one.

Styling uses semantic system colours (`controlAccentColor`, `selectedContentBackgroundColor`, `labelColor`,
`secondaryLabelColor`) so light and dark both work and finding 40's theme trigger keeps applying. **Not literal
Luna chrome** — sunken 3-D bevels would look alien on macOS 26. The *behaviour* is XP's; the finish is native.
Say so, because "XP was the peak" could reasonably mean the chrome too, and that is a one-line change of mind if
so.

### This reverses chunk 3's "no focus flag in the model" decision, deliberately

That decision was: **read `kAXFocusedWindow` at click time rather than cache a flag that goes stale.** It was
right for clicking and it stays. But rendering needs focus **continuously**, not at click time, so the flag has
to exist.

The resolution is not a contradiction, it is a distinction worth writing down: **a stale focus flag is cosmetic
when drawing and wrong when acting.** So — cache it for rendering, keep reading live at click time. Both, for
different reasons.

No polling is needed: `kAXFocusedWindowChanged` is already subscribed (finding 37) and
`didActivateApplication` already triggers a reconcile.

### Two constraints the existing architecture imposes

1. **`isFocused` must go on `BarItem`.** `changedBarItems` is exact *because* `BarItem` carries everything that
   affects appearance — that is what makes §6.10's one-item invalidation structural. A focus flag held anywhere
   else would make the diff silently wrong.
2. **A focus change dirties one or two items**, never a reflow. Bold is drawn inside a fixed slot, since slot
   width depends only on item count and bar width (finding F-F). *Corrected: "exactly two" holds only when loser
   and gainer both exist in an equal-count diff — `nil → focused` dirties **one**, and closing the focused window
   changes the item count and correctly reflows.*

### Three further corrections from implementation

- **§11a assigned the "exactly one focused item" computation to nobody, and the obvious implementation is
  wrong.** Marking the window from `kAXFocusedWindowChanged` lights **one item per app**, because an app answers
  `kAXFocusedWindow` while backgrounded — the same trap the click path already documents. It must be the
  coordinator reading `frontmostApplication` *and* that app's focused window, with an own-pid guard because §3.1
  names a self-read as a crash class.
- **The colour list was incomplete.** `controlAccentColor` has no documented text partner, and `labelColor` on an
  accent fill is unreadable in light mode. Use the documented pair **`selectedContentBackgroundColor` +
  `alternateSelectedControlTextColor`**, and **`unemphasizedSelectedContentBackgroundColor`** for hover — which is
  semantically "a subtle selection background" and needs no invented alpha.
- **Hover lives on the view, not `BarItem`** — a deliberate departure from constraint 1. `changedBarItems` answers
  "what did this *model update* change"; the cursor is not a model input, and folding it in would force every
  refresh to re-inject the flag and route mouse moves through the reducer. Hover invalidates its own rects.
  (Minimized dimming was already shipped — `secondaryLabelColor` is that dim by definition.)

## 11b. M4 — drag to reorder (user request)

The original lists this as *"Drag and Drop: Stay organized by arranging different windows according to
workflows."* It has been on the deferred list since M1.

### What is dragged: app groups, not individual windows

Windows are **grouped by app** (§5) and that grouping is load-bearing — three Finder windows render as three
adjacent items. Letting an individual window be dropped anywhere would fragment groups, so:

- **Drag moves an app's whole group.** Within a group, windows keep first-seen order.
- A drop between two groups reorders the groups.

If the intent was to move a *single window* out of its group, that is a different feature (it means abandoning
grouping) and should be asked for explicitly rather than inferred.

### This changes I5, and the change must be stated rather than absorbed

I5 is "bar order is a monotonic first-seen sequence, and the order sequences are drawn in is `runningApps`
order". A user-defined order overrides it. **New wording:** *bar order is the user's order where one exists for
that app, and first-seen order otherwise.* Everything I5 protects against — z-order reshuffles, hash-order
recovery (finding 92), re-adoption drawing a fresh sequence — still applies to apps the user has never dragged,
**and to apps the user has dragged the pinned order must survive all of it.** That last clause is the whole
point: an app the user positioned must not move because its AX element was replaced.

### Persistence keyed by bundle identifier, never pid

Pids change on every launch, so the stored order is a list of **bundle identifiers** in `UserDefaults`. An app
not in the list sorts after those that are, ~~by first-seen~~ — **corrected by finding 104: by arrival order on
the bar in question.** §11g made the rendered tail per-display, and this sentence is also the arithmetic a drop
edits, so leaving it as "by first-seen" both misdescribes the bar and forbids the correct drop. See §11i.
Consequence to accept: a user-ordered app that quits
and relaunches returns **to its chosen slot**, which is the desired behaviour and also incidentally immunises it
against findings 82/89/92.

### Interaction rules, each of which is a real hazard

| Hazard | Rule |
|---|---|
| Drag vs click-to-focus | A press becomes a drag only after a **threshold** (~4 pt). Below it, it is a click, and click semantics are unchanged. |
| I4 — never activate MyTaskbar | The drag happens inside a `.nonactivatingPanel`; `mouseDown`/`Dragged`/`Up` must not activate. Verify with the same before/after `frontmostApplication` logging finding 71's menu work used. |
| Cross-display drag | Out of scope for M4. Panels are per display and a window's display is model-derived (§3.2); dragging an item to another display would imply *moving the window*, which is a different feature. Drops outside the source panel are cancelled. |
| Dirty-rect discipline (§6.10) | A drag repaints many items per frame, which is the one place a full-bar repaint is acceptable — it is bounded by the user's hand and stops when they let go. **State it as an exception with that reason**, or the next reader treats §6.10 as violated. |
| Live model changes mid-drag | A window can open or close while the user is dragging. The drag operates on **app identity**, not on an index, so a concurrent insert must not make the drop land somewhere else. |

### Acceptance

1. Dragging an app group left/right reorders it; the order survives a Quit → relaunch of MyTaskbar.
2. A drag under the threshold still focuses the window (click semantics unchanged).
3. `frontmostApplication` is unchanged by a complete drag — press, move, release (I4).
4. A user-ordered app that quits and relaunches returns to its slot, not to the end.
5. An app never dragged still follows first-seen order, and findings 82/89/92 stay fixed for it.
6. Reducer tests: user order overrides first-seen; unknown apps sort after known ones; a mid-drag insert does not
   change the drop target.

## 11c. Findings 94–96 — from an independent opencode review

Three accepted, one claim rejected. Independent of the peer reviewer; run at the user's request.

### 94 [HIGH] — `windowDestroyed` is wid-keyed, and `CGWindowID`s are recycled

**The plan never named this door, and it is I1's exact failure mode with no recovery path.**

`windowDestroyed` carries only the wid and the reducer removes by wid. Sequence: app A's window (wid 42) dies;
**before** A's `kAXUIElementDestroyed` is delivered, wid 42 is reused by app B's new window, which is adopted
normally; the delayed destroy then deletes **B's** entry. Nothing brings it back — B's element is already in
`app.windows`, so `discoverWindows` never re-emits a discovery event for it, and resync only touches title and
minimized state. **B stays button-less until B quits.**

Probability is low (reuse must land inside the notification latency window); the consequence is permanent and
silent, which is precisely what I1 forbids. **Fix:** carry the owning pid on `windowDestroyed` and remove only when
`windows[wid]?.pid == pid`. One line per emit site.

### 95 [MED] — `scanApps`'s sweep is the last one-strike removal, and it was already documented

`scanApps` builds `live` from a **single** snapshot of `runningApps` and detaches every tracked pid missing from
it, with no corroboration — while every other removal path now has a two-strike or liveness guard (the reaper,
finding 89, finding 66). Two triggers: a transient omission from `NSWorkspace.runningApplications`, and — not
transient — **an app flipping its activation policy to `.prohibited` while tracked**, which excludes it from `live`
though it still has windows. Then: `detach` → `.appTerminated` → the reducer drops all its windows → KVO re-adds
the pid → re-attach draws a fresh `seq` → **the app teleports to the end of the bar.**

**§9a's own table already lists this path** ("`scanApps` sweep … an app that flips to `.prohibited` while running is
detached alive") and it was never fixed. An independent reviewer finding a door we had *written down* is worth more
than the door itself. **Fix:** corroborate with `source.runningApp(pid:)` before detaching, same style as 89.

### 96 [MED] — a seq ledger kills half the ordering class by construction

The four ordering doors (82, 89, 90, 92) are **two** classes, and conflating them is why per-door felt endless:

| Class | Doors | Structural fix? |
|---|---|---|
| **seq reassigned on re-adoption** | 82, 89, plus the reducer's re-discovery guard | **Yes** — a ledger |
| **discovery iteration order *defines* bar order** | 90, 92 | **No** — no data structure fixes which list you iterate |

The ledger: store window seqs in `[pid_t: [WindowNumber: UInt64]]`, surviving `windowDestroyed` and reap removal,
cleared only on `appTerminated`. Re-adoption then **looks up instead of minting**, so *any* future removal path —
including ones not yet written — is position-preserving by construction. ~15 lines plus a test.

**This matches the peer reviewer's own stated trigger.** They wrote: *"At three doors the right fix is still
per-door. If a fourth appears, it becomes 're-adoption restores the previous sequence' — but not yet."* We are at
four, and two independent reviewers now converge on the same mechanism.

**Keep the per-door guards anyway.** The ledger preserves *position*; finding 89's guard prevents the
`.appTerminated` **event**, which is an I1 loss (all windows vanish), not merely an I5 one. The ledger is a
backstop, not a replacement.

### I2's wording, tightened

The invariant is stated as "no repeating timers" and paired with "0.00 % idle CPU". The audit confirmed both — no
`Timer`, no `DispatchSourceTimer`, no `CADisplayLink`, every delay a one-shot `asyncAfter` with token invalidation,
and the fullscreen query riding the debounced funnel rather than polling. But the honest claim is
**"no self-generated wakeups"**: steady-state cost is bounded by *external* event rate, not zero by construction —
`runningApplications` KVO churns ~1 Hz on a busy machine, and the iTerm spinner drives ~1 Hz of AX callback → model
compare → one dirty rect. Both coalesced, both consistent with the invariant, neither zero.

## 11d. Screen space — the decision, now that three sources agree

**User: "app window (like iTerm) doesn't respect taskbar, so I can't see content behind taskbar."**

**There is no public API for a non-Dock process to reserve screen space on macOS 14–26.** `visibleFrame` is
read-only and computed by AppKit from the Dock's and menu bar's reserved areas. The Dock's reservation is a private
WindowServer conversation tied to Dock identity (`SLSSetDockRect`-class), and no third-party route is known to work
across releases — treat any claim otherwise as unverified.

Independent evidence, gathered three ways: **SketchyBar's source contains no reserve/strut code at all** (cloned and
grepped); an Apple Developer Forums thread asks this exact question with no API answer; yabai's `external_bar` makes
the *tiling manager* account for a bar, which only exists because the bar cannot reserve anything itself.

**DECISION REVERSED BY THE USER, confirmed directly: implement auto-resize.** Both reviewers recommended auto-hide;
the user chose the invasive side knowingly, with the trade-offs stated (we move their windows, we fight them on
resize, and the green zoom button re-covers the bar). Their desktop, their call. The review question changes from
*"should we"* to **"make the invasive thing least invasive"** — which is what I7 and the rules below are for.

*(A peer session reported this choice before the user confirmed it to me. I declined to act on that: a peer's report
of user consent is not user consent, and this feature autonomously rearranges windows. Confirmed directly, then
built.)*

### Auto-resize — the four rules, each of which is a real hazard

**1. Bound the writes, don't just suppress the echo — the original rule was insufficient AND its literal form made
the real case worse.** Corrected after implementation; this is the third time a fix specified here turned out to be a
no-op, and the first where the *test* for it would also have been vacuous.

- **The echo suppression I specified is unobservable for a well-behaved app.** After our write, the window's bottom
  sits at the bar's top, so the trigger is arithmetically false on the next pass. Delete the suppression entirely and
  **no second resize occurs** — so a loop test built on a well-behaved app **passes against the deleted guard**. That
  is a green test proving nothing.
- **The loop only exists for an app that doesn't land where we asked.** iTerm2 — *the app in the original bug
  report* — rounds height to whole character cells, so it still overlaps after our write, the next pass recomputes
  the same target, and we write again, forever.
- **And "ignore the next notification *when it matches*" makes precisely that case worse:** a clamped answer never
  matches the frame we set, so nothing is ever suppressed. Identity-based suppression alone doesn't save it either —
  AX guarantees no echo count, and with two echoes per write the second re-enters the pass unbounded.

**What is required:** a `ResizeAttempt` ledger of **one write per (target height, observed geometry)**, keyed by
element. A clamping app is written twice — once for the geometry we saw, once for the geometry it chose — then never
again until something outside that app changes it. A refusing app is written **once, ever**. Keep the echo
suppression as well (it holds one external event to one write and one pass in the common case), but it is the
ledger, not the suppression, that makes this terminate.

**2. Only shorten windows that already reach the screen bottom, and ONLY ever shorten (finding 98).** The entire
difference between "Windows-like" and "fights the user constantly" is the trigger condition:
- Act only when the window's bottom edge is at or below **the bar's own bottom edge**, i.e. zoomed or full-height. A
  window the user deliberately placed so it overlaps the bar by a few points **must be left alone** — shoving that one
  is what makes this feature hated. `>=` with **no tolerance**, deliberately: slack widens the set of windows we
  touch, and the failure mode of exactness is doing nothing.

  *Corrected from "the **display** bottom", which is a silent no-op with a bottom-edge Dock: the Dock reserves D
  points, so a zoomed window's bottom sits at `displayBottom − D`, the rule never fires, and the bar (above the Dock)
  covers content with nothing to fix it. Identical to the old wording on this machine — measured inset 0.0 on all
  three displays, Dock on the left — and correct with a bottom Dock. The finding 17/69 family again: the Dock's
  position keeps mattering to rules written as if it didn't.*
- **Never touch a window on a display whose bar is hidden for fullscreen.** Omitted originally, and without it the
  feature is **actively destructive**: a fullscreen window's bounds *are* the display's, so it passes the full-height
  trigger — while §3.3 hides the bar on that very display. Uncorrected, we cut 30 pt out of a fullscreen video for a
  bar nobody can see.
- **Shorten, never move.** Reduce the height so the bottom edge sits at the bar's top. Repositioning is far more
  disorienting than shortening, and is not what was asked for.
- Only windows on a display that actually has a bar.
- Route everything through the existing debounced pass — `kAXWindowMoved` (93), `kAXWindowResized` and
  `kAXWindowCreated` all already land there. No new trigger set (finding 87's lesson).

**3. Accept the zoom round-trip.** Green-button zoom re-covers the bar and we shorten it again, visible as a snap.
That is the cost the user accepted; fighting it harder makes it worse, not better.

**4. `kAXWindowResized` must now be subscribed** — finding 93 deliberately left it out because a resize cannot change
which *display* a window is on. Auto-resize needs it for a different reason: a resize is how a window comes to
overlap the bar. Same window-element registration, and **best-effort like `kAXWindowMoved`** (a refusal must not cost
an app its windows).

**One correction to the review that recommended it:** opencode stated "nobody pushes other apps' windows." That is
**false for the single most relevant app** — the original lists *"Auto-resize for overlapping windows"* as a
shipping feature, so it does exactly that. The recommendation survives on its merits (pushing is invasive, fights
the user, and macOS zoom re-covers the bar immediately), but "nobody does it" is not one of them.

## 11e. Finding 97 — an app already ⌘H-hidden at launch has NO windows on any bar

**I1-class, user-visible, and not introduced by any recent change.** Hide an app with ⌘H, restart MyTaskbar, and
that app is **entirely absent** from the bar until you unhide it.

The chain:
- `AppWindowGroup` is constructed with `isHidden: false` at discovery.
- `.appHidden` is emitted **only** from `NSWorkspace.didHideApplicationNotification`. Nothing seeds it at attach, and
  `RunningApp` carries no `isHidden` field, so `WindowSource` cannot even be asked.
- `isOnBar` is `isOnScreen || isMinimized || app.isHidden`. A pre-hidden app's window is **off** the on-screen list,
  is **not** minimized, and its app reads `isHidden == false` — **false on all three counts.**
- `resyncExistingWindows` cannot recover it: it re-reads the *window's* `kAXMinimized`, and a hidden app's window is
  not minimized. Only a hide→unhide cycle repairs it.

**The asymmetry that makes it obvious in hindsight:** `isMinimized` **is** read at adopt via
`source.isMinimized(element)`. `isHidden` has no equivalent seed. One state is initialised from the world, the
other only from an event — and events that happened before we launched never arrive.

This is finding 59's seventh door with `isHidden` substituted for `isMinimized`, which is the second time that exact
substitution has produced a bug (the first was §11a's missing state row).

**Fix, as implemented — three constraints this section originally got wrong:**

- **`isHidden(pid:) -> Bool?`, optional. A nil is never guessed.** This section said "backed by
  `NSRunningApplication.isHidden`", implying a non-optional `Bool`. Implemented literally, a failed lookup answers
  `false`, emits `.appUnhidden`, clears a genuine hide and removes **every** window of that app — a new I1 door
  opened by this fix. Mutation-tested.
- **Seeded in `discoverWindows`, not `attach`.** `attach` owns no event array (the `emit` lives in
  `discoverWindows`), so seeding there costs a second broadcast and repaint per attach *and* loses the `reconcile`
  path — i.e. loses the self-heal. In `discoverWindows` the same three lines are seed **and** resync, so a dropped
  `didUnhide` corrects itself, exactly as finding 59's minimize re-read does.
- **Ordering: the seed must be appended AFTER this pass's discoveries.** `.appHidden` mutates
  `apps[pid]?.isHidden`, and the app group does not exist until `.windowDiscovered` creates it. Emitted first — the
  natural instinct, since `resyncExistingWindows`' events go first — it compiles, passes review, and is a **silent
  no-op on the one pass that matters.** Same class as finding 90's first fix being a no-op.

**Two corrections to this section's own diagnosis:** "`RunningApp` carries no `isHidden` field, so `WindowSource`
cannot even be asked" is a non-sequitur — `WindowSource` is a protocol and the fix asks it directly. And "only a
hide→unhide cycle repairs it" overstates: the **unhide alone** repairs it, not by fixing the flag but because the
windows return to the on-screen list and the wrongly-`false` flag becomes accidentally correct. So **the bug is once
per launch per app** — re-hiding later in the session works, because by then the notification path is live.

**Visible consequence to expect:** apps *launched* hidden (login items, "Hide on launch") are indistinguishable from
⌘H'd ones — `NSRunningApplication.isHidden` is literally the same state — so any such app with a window passing the
size filter now contributes a **dimmed button where it previously contributed none.** Consistent with the intent that
a hidden app be reachable from the bar, but it lengthens the cold-start bar, and it is the first thing to check if
the bar comes back longer than expected.

## 11f. Two rules extracted from repeated mistakes, and the first-run order

### The geometry rule — compare against the BAR's frame, never the display's

Three separate rules have been written against the **display's** frame and been silently wrong with a bottom-edge
Dock: finding 17's `visibleFrame` inset, finding 69's snap rationale, and finding 98's auto-resize trigger. All three
looked obviously correct, and all three are no-ops on a machine whose Dock reserves space at the bottom. This
machine's Dock is on the **left**, so the failing case never surfaces while anyone is thinking about it.

**The fix is not more care. It is: compare against the bar's own frame.** The bar's position already encodes every
inset — Dock, menu bar, anything future — so a rule written against it *cannot* be wrong about the Dock. Any new
geometry rule that mentions a display's bounds should be read as suspect.

### The symbol rule — check a symbol's readers, not its local use

Twice now a definition was changed by reasoning about how it is used *here* rather than who else reads it: finding 58
(the `live`-set sweep that could not see quarantined pids) and finding 95 (redefining `live` would have broken
`quarantined.formIntersection(live)`, holding a terminated app forever). The useful distinction that came out of it:
**`isTerminated` is a liveness fact; `isProhibited` is a policy one** — a liveness filter belongs in a set called
`live`, a policy filter belongs at the decision that cares about policy.

### I1 has no duration qualifier

Finding 82's guard no longer does I5 work (the ledger restores the sequence). What remains is preventing a **264 ms
disappearance** — and that is an I1 event, not a cosmetic one resembling I1. The stronger wording matters because
*"it's only a flicker fix now"* is exactly how a guard gets deleted.

### Finding 100 [MED] — measure the cold-start write burst before declaring it fine

**Auto-resize turned "one read stall at discovery" into N synchronous cross-process *writes* on the drawing thread**,
and A1's rationale for deleting the off-main AX queue predates it: that deletion was justified by I3 reducing exposure
to a single stall at discovery. Each write is blocking, bounded by the 0.5 s messaging timeout.

**This is a measurement, not a code change.** On the first real run, record how long the cold-start burst takes. Tens
of milliseconds ⇒ note it and move on. If one unresponsive app makes launch visibly hang, the fix is to **spread the
burst across one-shot passes**, not to reinstate off-main AX. One number decides it.

### Finding 101 — first-run order: the fullscreen gate before anything else

When the screen is next unlocked, **check the fullscreen gate first.** Its failure is *destructive* rather than
merely wrong, it is newly written, and the natural setup — a screen locked for hours, then unlocked into whatever was
already open — is precisely the state most likely to have a fullscreen window sitting there. **If a video gets
shortened, stop and fix before looking at anything else on the list.**

## 11g. Finding 103 — a window dragged to another display lands FIRST on that bar, not last

**User-reported:** *"If I drag a window between displays, item should appear as last item of the taskbar, so it
doesn't change order, now it appears first. When I return window to its original display now, it works correct →
item appears at its previous position."*

**It was in my own verification output and I read past it.** Testing finding 93, I moved a Finder window to display 30
and got `[30: Finder×1 ChatGPT×1 DataGrip×1 TextEdit×1]` — Finder **first**, ahead of three windows already there. I
checked that the item *moved* and never checked *where*, then reported the fix verified. Confirming the presence of a
thing is not confirming its correctness.

**Cause.** `orderKey` is `(pinRank, app?.seq ?? 0)` and `AppWindowGroup.seq` is a **global** first-seen number, minted
once when the app is first discovered *anywhere*. So every bar sorts by the same global sequence:
- **Arriving on a new display:** the app carries its original seq, low for anything present at cold start, so it lands
  at the **front** — and the longer-established the app, the further forward.
- **Returning to its original display:** its seq relative to that bar never changed, so it drops back into its old
  slot. Also exactly what the user reports, and it is the behaviour they want.

I5 said "monotonic first-seen sequence assigned at discovery" and nobody asked **first seen *where***. With one display
the question does not exist; with three it is the whole bug.

**Fix:** order each bar by a **per-display arrival sequence** for unpinned apps —
`[DisplayNumber: [pid_t: UInt64]]`, minted from the same `nextSeq` counter the first time an app gets a window
attributed to that display, **retained when the app leaves**, cleared on `.appTerminated` (same lifecycle as the
window-seq ledger, same retention rule as dead pins). `orderKey` becomes
`(pinRank, perDisplaySeq[display][pid])`; `bars()` already knows the display, since it groups by display before
sorting.

Both halves of the report then follow **by construction**: a new display has no entry, so it mints a fresh high number
and the app lands **last**; the original display still holds the old entry, so returning restores the previous
position — the behaviour the user already likes is preserved rather than re-derived.

### Three corrections, all found by implementing it

**1. Only a *further* display draws a fresh number. As first written, this section was a REGRESSION.** The sort key
reads as though every arrival draws. It must not: a window minimized since before launch is never tagged, yet
`displayID(for:)` has **already** placed its app on a bar at its first-seen position. Treating its eventual tag as an
arrival draws a high number and sends the app to the **end of a bar it was already on** — I5's own forbidden symptom.
So an app's **first** placement stores its own discovery `seq`; only reaching a *second* display draws. Both branches
read the same clock, so they stay comparable. *(The implementing agent wrote the test first and watched the
literal version fail it.)*

**2. The fallback is load-bearing and must be `app.seq`, never a sentinel.** The per-display lookup is not total: two
reachable paths put a window on a display no snapshot ever named (§3.1's cold-start minimized default, finding 27's
unplug reroute). A constant fallback **ties** every never-tagged app, and Swift's sort is unstable — finding 62
arriving through the one branch with no arrival to sort by. This is also why "the same `nextSeq` counter" matters
beyond tidiness: it makes arrival and discovery numbers mutually unique, so a two-source key cannot collide.

**3. "Cold start is unaffected" is FALSE in one shape and cannot be made true.** It holds for any app whose windows
all live on one display — every app on a single-display machine. It fails for an app reaching a **second** display
*within* the cold-start pass: on that bar it now sorts by when it got there. Asserted rather than hidden. No fix short
of inventing a privileged "first pass", and the new answer is this feature's own direction — the user's reported
symptom in the shape that fits inside one pass.

*(Also: `bars()` "already knows the display", but `mapValues` does not hand the key to its closure, so the call site
needed restructuring into a keyed loop.)*

**The trap, and it is finding 92 exactly.** Minting happens while iterating newly-tagged windows, and
`onScreenSnapshot` iterates `windows.keys` — **hash order**. Two apps arriving on a display in one snapshot would get
per-display seqs in hash order, making bar order non-deterministic between runs. That is 92 verbatim
(`rediscoverAll` iterating `Array(tracked.keys)`), and amended I5 already names the rule: *any code iterating apps
while discovering them is defining bar order.* **Mint in a deterministic order** — sorting newly-tagged windows by
their existing window `seq` is the cheapest order that is already meaningful. The probe needs 92's shape too: two apps
arriving in one snapshot, asserting a **specific** order rather than merely a stable one, or a naive `.sorted()` passes.

**Pins stay global** — a pinned app is pinned everywhere, the pin rank dominates the key, and per-display sequence
orders only the unpinned tail. Stated because "make ordering per-display" reads as though it should apply to pins too.
**Not extended to windows within a group**: a group on the destination display normally holds the single dragged
window, so the within-group sort has nothing to decide.

## 11i. Finding 104 — the drop edited a list the user was not looking at

**Neither §11b nor §11g is wrong on its own; their junction was.** §11b computes a drop against
`appOrder + unpinnedBundleIDs()`, and that tail sorted by the **global** `app.seq` — its own wording, correct
at the time. §11g then made the *rendered* unpinned tail per-display **arrival** order. On any bar an app had
arrived on, the two lists differ, and the drop was editing the one nobody could see.

Bar 30 draws `[ChatGPT, DataGrip, Finder]`; global first-seen reads `[Finder, ChatGPT, DataGrip]`. Drag DataGrip
onto Finder's right half, wanting `[ChatGPT, Finder, DataGrip]`: you get `[Finder, DataGrip, ChatGPT]` stored and
drawn. **Two apps the user never touched moved, and the dragged app is not where they dropped it** — in the one
feature whose entire purpose is putting things where they want them.

**Invariant, in these words: the list a drop edits must be the list its own bar renders.** The fix threads the
drop's display into `appOrder(moving:onto:after:on:)` and orders the tail with the **shared `orderKey`** —
reused, not re-derived, because *two copies of an ordering rule is what produced this defect.* Apps with nothing
on that bar interleave by the same key's `app.seq` fallback and are carried through untouched, so restricted to
the apps the bar shows, the list *is* that bar.

**The display is a required parameter, and that is the substitute for a probe.** `BarController` learns which
bar a gesture came from only from the per-panel closure `place()` installs, which needs real `NSScreen`s — so
that wiring is not test-reachable, exactly as §11b records for `mouseDown/Dragged/Up`. A defaulted `on:` would
leave the defect one forgotten argument away with nothing to catch it; a required one does not compile.

**Accepted, and it is not new: a drop still globalises.** The stored order is one global list (§11b) while
arrival order is per bar (§11g), so the first drag on any bar pins every app in *that* bar's order, which then
overrides another bar's arrival tail. That was true before this fix too — the drop merely pinned everything in
global order instead. What changed is which bar pays: the one the user is dragging on now does exactly what they
asked. Per-bar stored order would be the only way to remove it, and §11g rejects that outright ("pins stay
global").

## 11h. Two heuristics from repeated defects, not new invariants

**A decision computed from state the action itself mutates will oscillate. Derive it from the gesture's own input.**
Hit twice in two rounds: §11b's drop side derived from "where the dragged app currently sits" (flips the instant a step
lands, so 1 pt of jitter flickers the bar forever), and auto-resize re-triggering on the geometry it just wrote. Both
fixed the same way — the cursor against the group's span; the observed geometry as a keyed pair. A third feature will
hit it.

**The same family, one step out: a decision computed from GLOBAL state where the gesture had a CONTEXT.** Finding 104
is this shape — the drop derived its input list from global model order instead of from *which bar the gesture happened
on*. Also hit twice now (finding 103 was the bar's own sort having no display; 104 was the drop's). So a third feature
will hit the wrong-context shape too. **Ask of any gesture: what does it know that the model doesn't?** — and pass
that, rather than looking it up globally afterwards.

**Change what a rule MEANS and you must enumerate that rule's readers.** §11g rewrote the ordering rule, reasoned
carefully about `orderKey` and the mint loop, and never asked what *else* consumed the concept. There was exactly one
other consumer and it was the whole of M4. Its own text even said *"`bars()` already knows the display"* and stopped
there. The mechanical check: **grep every caller of the concept, not of the function.** (Third instance of this
family, after findings 58 and 95 — see §11f's symbol rule, which was about a symbol; this is about a *meaning*.)

**And a plan sentence can BE the defect.** §11b's *"an app not in the list sorts after those that are, by first-seen"*
is simultaneously a description of what the bar draws and a specification of the arithmetic a drop performs. §11g
changed the first and left the second, so the sentence became false about the bar while still instructing the drop —
which means a future agent reading it would "fix" correct code back into the bug. **Prose that describes two things at
once cannot be half-updated.**

**Prose stops correct code being deleted; it does not stop incorrect code being written.** Demonstrated: an agent read
§11e's warning that a seed emitted before the discoveries *"compiles, passes review, and is a silent no-op"* — and then
wrote exactly that. Its own tests caught it. So keep comments that defend working code from a future simplifier
(`reapDeadWindows`' "absence alone must never remove; the probe is the whole authorisation"), and where a trap is
known, **spend the effort on the probe instead of the paragraph** — `mutate103` probe 13 is worth more than §11e and
cost about the same.

## 11j. Finding 105 — `displaySeqs` is keyed by a display ID that macOS RECYCLES. Documented, not fixed.

Observed live, not theorised: within one session the active set went from `{5: 3200×1800, 29: 1920×1080, 30: 1920×1080}`
to `{1: 1800×1169, 3: 3200×1800, 5: 1920×1080}` when the laptop lid opened. **ID 5 survived, attached to a different
physical monitor.** §11g's `displaySeqs` is `[DisplayNumber: [pid_t: UInt64]]` keyed on `CGDirectDisplayID`, retained
when an app leaves a display and cleared only on termination — so entries minted against old-display-5 now answer for
new-display-5, and an app returning there inherits an arrival slot earned on a monitor that is no longer that monitor.

Consequence is bounded and does **not** touch I1: nothing is removed from any bar, every seq is still a distinct draw
so no two apps tie, and the resulting order is deterministic and stable. It is simply not *arrival* order on the
recycled display.

**Not fixed, and the reason is the point.** The obvious fix — prune `displaySeqs` keys absent from the new active set on
reconfiguration — reintroduces the exact symptom this feature exists to remove. Unplug a monitor and plug it back in,
or close and reopen the lid, and every app on that display loses its slot and redraws: *"it changes order,"* which is
the user's original complaint verbatim. Trading a stale-but-stable order for a guaranteed reshuffle on every replug is
a worse deal than the defect.

A real fix needs a display identity stable across reconfiguration (`CGDisplayUnitNumber`, or serial+vendor) rather than
the ID, which is a wider change than the defect earns today. Recorded here so the next reader knows the key is unstable
**and** knows why the one-line prune is wrong — that is the trap, not the stale entry.

## 12. Record

Findings 1–49 with dispositions: artifact `1ef1bc2de6c04872`. Measurements: `measurements/*-compare.txt`
— **committed deliberately**; had they stayed gitignored, run 3 would not have existed to correct the
3.05 % figure that nearly justified this project on the wrong grounds.

17 verified macOS API corrections (several cases where the confident answer is wrong) are recorded in
Aletheia under tags `my_taskbar` + `verified-corrections`.

**The speculative-machinery cost, recorded because the shape generalises.** `scripts/cpu-check.sh` reached
553 lines — 18× the product it measured — to prove a claim that measurement had already retired. Finding 55
cut it to 35 (`sample` only). What nobody argued at the time: the deleted `compare`/`guided` modes drove
**`osascript` into System Events and into the app under test**, and on 2026-08-09 at 14:14:53 one of those
Automation prompts was denied, which cost the working process its inherited TCC attribution and blocked
`~/Documents` for every tool and both agents mid-chunk — an afternoon, recovered only because agents copy
output to `/private/tmp`. The cut removed that failure mode retroactively and by accident.
**The cost of speculative machinery is not only the lines.** It was also the only code in this project that
reached out through Apple Events to two other applications, for a metric that had stopped being a gate.

**Methodological note from diagnosing it.** Two peers on the same machine minutes apart saw *different*
permission states: in one, only `~/Documents` was denied and `TCC.db` was readable; in the other, every
protected path including the FDA-only `~/Library/Mail` was denied. So per-process observations
("Desktop works, therefore the ACL is fine"; "Mail is readable, therefore FDA is live") do not support
machine-level conclusions. TCC denials are attributed per responsible-process, and a binary with no rows of
its own returns `EPERM` rather than prompting when attribution breaks, because it cannot raise a dialog from
a background context.
