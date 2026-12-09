# Space switch stutter and the SpacesStrip rewrite: handoff

Investigation: 2026-12-02 on `release/2.20.0` (HEAD `7b31b645`). Rewrite: 2026-12-03 on `perf/space-stripe`, uncommitted. All numbers come from Debug-Canary builds, so treat them as relative. Release builds were not measured.

## TL;DR

- Hidden resident Spaces kept re-rendering their Space switchers on every switch. In top placement this was 85–90% of `sidebar.display`. **Fixed**: the AppKit row, chip and footer follow their models only while shown (see "Rewrite").
- Top placement still hitches. The visible `SpacesStripView` animates the switch with SwiftUI, which runs on the main thread frame by frame. A cold switch blocks the main thread, so the strip gets about one frame per 100 ms. Each frame also triggers window-level layout, display and drag-region work.
- Bottom placement looks smooth because its AppKit footer animates with Core Animation, which plays in the render server.
- When pips overflow the row, the existing CA chip flight (`beginSpacesChipFlight`) bails out. Users with many Spaces always get the full SwiftUI animation.
- **Decision:** no stopgap in 2.20.0. Rewrite the sidebar strip in AppKit, with switch motion driven by Core Animation, in the next version. **Done** on `perf/space-stripe`; see "Rewrite".
- **Separate problem:** on cold switches, both placements show only 1–3 frames of the content band slide, 380–550 ms after the click. The strip rewrite does not fix this.

## How to measure

- **Per-switch timing log.** Canary logs each switch as an Info `[SpaceSwitchTiming]` line with per-step deltas. The log is in `~/Library/Application Support/com.phibrowser.canary.Mac/Phi/PhiLogs/*.log`; `lsof -p <pid> | grep PhiLogs` finds the live file. Useful marks:
  - `sidebar.display.end`
  - `animation.transaction_submitted`
  - `request_to_submit`
  - `preparation=live|dormant`
- **Scripted switches.** Click Spaces → Next Space with System Events. No user input is needed:
  ```sh
  osascript -e 'tell application "System Events" to tell (first process whose unix id is <pid>) to click menu item "Next Space" of menu "Spaces" of menu bar item "Spaces" of menu bar 1'
  ```
  Warm up with about 20 switches so most Spaces become resident, then record 10.
- **Traces.** Attach with `xcrun xctrace record --template <name> --attach <pid> --time-limit 20s`, then export with `xctrace export --xpath '/trace-toc/run[@number="1"]/data/table[@schema="..."]'`.
  - `Time Profiler`: main-thread breakdown.
  - `Animation Hitches`: hitch count and duration, plus a time profile.
  - `SwiftUI`: the `swiftui-updates` table, with the view hierarchy for each update.
- **Forcing a layout.** Canary rewrites `sidebarSpaceStripPosition` at launch, so `defaults write` doesn't stick. Use launch arguments instead:
  ```sh
  open -a <app> --args -layoutMode balanced -sidebarSpaceStripPosition top
  ```
- **Pitfalls.**
  - Only one Canary bundle can run at a time. Quit the Xcode-launched Canary first.
  - Phi Sentinel may relaunch the Xcode build while tests run.
  - Runs under the Xcode debugger are slower.
  - The bottom placement detaches the header strip, so a top-only probe there reads zero.

## Findings

### 1. Hidden strips re-rendered on every switch (fixed)

- Each resident Space session keeps its sidebar, floating sidebar and tab strip mounted in the shell window and hidden. The shell held 25–26 `SpacesStripHostingView`s, and only one was on screen.
- Every strip observed `SpaceManager.shared` and the window slot directly. So every switch re-ran `body` and layout for all of them inside `prepareSpaceSwitchBand`'s `displayIfNeeded`.
- `SpacesStripPresence` existed but didn't gate updates. The TabStrip picker had no presence at all and re-ran `body` about 26 times per switch.

| Top placement, 30 switches | Before | After |
|---|---|---|
| `sidebar.display` median (live / dormant) | 91 / 85 ms | 11 / 10 ms |
| `request_to_submit` median (live / dormant) | 174 / 206 ms | 93 / 136 ms |
| Hidden strip bodies per switch | 25 | 0 |
| TabStrip picker bodies per switch | 26 | 0 |

In bottom placement, `sidebar.display` went from 13 / 10 ms to 4 / 5 ms, and `request_to_submit` from 90 / 124 ms to 82 / 109 ms.

### 2. The AppKit footer had the same problem (fixed)

`SidebarSpaceSwitcherView` only checked its own `isHidden`. Residents are hidden through an ancestor, so they still reloaded on every switch. Time spent in `activeSpaceChanged` over 10 switches went from 76 ms to 7 ms after the fix.

### 3. The visible top strip's animation is main-thread bound (open, the rewrite target)

These numbers come from the user's Debug Canary under the debugger, top placement, after fixes 1 and 2:

- **Latency.** `request_to_submit` is about 85 ms for live switches. After that, the main thread is about 100% busy for roughly 300 ms after the click.
- **Commit work during motion.** In the 100–300 ms window, `CA::Transaction::commit` takes about 118 ms per switch:
  - `NSWindow layoutIfNeeded` → `_layoutViewTree`: 36 ms, of which about 28 ms is `NSHostingView.layout`.
  - `NSWindow displayIfNeeded` → `NSViewBuildLayerTreeForDisplay`: 22 ms.
  - `_resetDragMargins`, the window drag regions recomputed every frame: about 15 ms.
  - Autorelease pool pops: about 9 ms. Constraint updates: about 5 ms.
- **SwiftUI updates.** The SwiftUI instrument counted about 22.6k updates per switch in the 100–450 ms window:

  | View | Updates per switch |
  |---|---|
  | `SpacesStripView` | 12.7k |
  | `WebContentHeaderView` | 2.2k |
  | `HoverableButton` | 2.1k |
  | `LottieAnimationView` | 1.9k |
  | `GeneralSettingView` (the Settings window was open) | 0.6k |

  The largest description is `Layout: AnimatableFrameAttribute`. Every pip's frame animates.
- **Hitches.** There were 3–4 hitches per switch, each 33–100 ms, labelled "Potentially expensive app update(s)".
- **A/B test.** This ran on my build in top placement, without the debugger, over 10 switches each. The only change was turning off the strip's switch animation (`switchAnimation` set to nil, plus a non-animated viewport re-anchor).

  | | Animation on | Animation off |
  |---|---|---|
  | Main-thread busy 100–450 ms after click (median) | 206 ms | 143 ms |
  | Hitch time per switch (median) | 67 ms | 0 ms |
  | Switches with no hitch | — | 7 of 10 |

  The remaining hitches line up with dormant switches.

So the cost isn't mainly "SwiftUI is slow". By leaf binary, SwiftUICore plus AttributeGraph account for only about 18 ms of the window. The problem is that the animation is driven per frame on the main thread. Each frame dirties a hosting view, and the shell window then pays for a full display cycle.

### 4. Overflow takes the most expensive path

- A pip is 24 pt wide with 4 pt spacing, and the row reserves one trailing slot for "+". See `SpacesStripView.allPipsFit` and `visiblePipCount`. A normal sidebar fits about 7–8 pips.
- With more Spaces than that, the row becomes a clipped viewport. It shows edge peeks, and "…" replaces "+".
- Each switch re-centers the viewport on the new active pip (`ensureActivePipVisible`, using `withAnimation`), so the whole row slides.
- The CA chip flight is a stand-in layer that flies between two fixed pip frames. It only works when the row holds still. `beginSpacesChipFlight` therefore returns false when the row overflows, and also when either pip is not wholly inside the clip.
- The strip then falls back to:
  - `matchedGeometryEffect` for the chip;
  - an animated viewport offset;
  - per-pip frame and dim animations.

  All of these are main-thread work every frame.
- Without overflow, the chip flies via CA, but the row-level `.animation(switchAnimation, value: stripSelectedSpaceId)` still cross-fades pip dimming in SwiftUI. That cost was not measured on its own.

### 5. Screen recordings, top vs bottom

Two recordings were compared frame by frame. Both were cold launches with the same Spaces.

- **Bottom footer.** It changes on every 16 ms frame from +17 ms to about +100 ms after the click. This is CA motion and it doesn't drop frames.
- **Top strip.** It changes at roughly +17, +83/100, +200 and +317 ms, which is about one frame per 100 ms.
- **Content band slide.** In both placements, the first slide frame appears 380–550 ms after the click and the slide shows only 1–3 frames. See finding 6.

The visible difference in smoothness is the switcher's own animation, and it is where the eye is looking at click time.

### 6. Cold switches block the band slide (open, not addressed by the rewrite)

On dormant switches the main thread is busy before the slide can start. The large marks are:

- `sidebar.pinned_items`: 15–85 ms
- `chromium.visibility.begin`: 30–110 ms
- `ghost.browser_rebuild`: 30–45 ms
- `window_callback.attributed`: 20–40 ms

On top of that, `startMotion`'s `CATransaction.flush()` runs a window-level layout. By the time the first frame commits, most of the slide's duration has passed. Chromium frames symbolicate only as `ChromeMain`, so about 50 ms per switch can't be attributed.

### Side observations, not investigated

- `LottieAnimationView` and `WebContentHeaderView` update thousands of times during a switch.
- `GeneralSettingView` updates on switches while Settings is open.
- `_resetDragMargins` runs on every animated frame.

## Rewrite

### What was built

- **`SpacesStripRowView`** (AppKit) replaces the SwiftUI pip row and its `NSHostingView` in the docked and floating sidebars.
  - Pips sit on a fixed grid inside a `content` view. The viewport scrolls by moving `content`, and the chip is a layer inside it, so the chip rides the row.
  - A switch does one model update and one layout. The chip, `content` and the edge-fade mask then move as Core Animation animations: additive `position.x` on the layers, and an implicitly animated gradient mask.
  - The row takes `slot.$activeSpaceId` in the turn that publishes it, so the motion is committed before the switch can block the main thread.
  - It animates only while it is on screen, and lands at rest when the caller's `CATransaction` has actions off (a swipe landing).
  - It follows its models only while shown, and catches up without animation when shown again.
- **`SpacesStripRowLayout`** holds the geometry as pure functions: fit, window start, peeks, fades and control-row placement.
- **`SpaceChipView`** (AppKit) is the Comfortable layout's chip. It used to be `SpacesStripView` with `showsEllipsisAffordance: false` and shared almost nothing with the row, so it is now its own small view. It replaces `SafeAreaIgnoringThemedHostingView`.
- **`SpacesStripIcon`** renders each icon once per look and shares it between every row and chip.
- **Slot API.** `holdSelection(on:until:)` / `releaseHeldSelection(for:duration:)` replace the prepared chip flight for a new Incognito Space. `setSwipeSelection` / `clearSwipeSelection` replace `SpacesStripGeometry.swipeSelection`.

### Deleted

- `SpacesStripView`, `SpacesStripHostingView`, `SpacesStripGeometry`, `SpacesStripPresence` and its tracker.
- The chip flight: `beginSpacesChipFlight`, `beginPreparedSpacesChipFlight`, `cancelSpacesChipFlight`, `SpaceWindowSlot.beginChipFlight`.
- `SpacesStripCenteringLayout` and the viewport modifiers.
- `SpaceWindowSlot.stripViewportStart` / `stripViewportWidth`. Each row keeps its own viewport and re-centers it on the active pip, so the leaving and entering rows agree at the hand-over.
- `SpacePickerPopup` / `SpacePickerRow`, which nothing presented any more.

### Differences from the plan

- No debug flag. The row replaced the SwiftUI strip in one step.
- The Comfortable chip moved to AppKit too. That removed the last user of `SpacesStripPresence`.
- The footer's hidden-switcher fix (finding 2) is unchanged and is part of this change.
- The one-turn hop before `startMotion` in `SpaceManager` is still there. It was added for the SwiftUI strip and is no longer needed for alignment. Removing it changes when the band starts, so it needs its own measurement.

### Behavior inventory

"Unit" means a test in `SpaceSwipeTransitionTests` or `SpacesStripRowLayoutTests`. "GUI" means driven on the remote E2E machine with real mouse events.

| Behavior | Checked by |
|---|---|
| Pip order from `slot.presentedSpaces` | GUI |
| Agent Spaces, group divider, driver badges | Source only (no agent task on the remote) |
| Active chip | Unit, GUI |
| Viewport clip, edge peeks, centering | Unit, GUI |
| Control-row placement | Unit (math only) |
| Trailing "+" (hover reveal) and "…" (menu) | GUI |
| Wheel stepping | Source only |
| Interactive swipe | Unit (the row follows progress) |
| Creation placeholder and shift | Unit, GUI (resting state) |
| New Incognito Space hold | Unit |
| Click to activate | GUI |
| Press-then-drag reorder across rows | GUI |
| Hover wash and hover cards | GUI |
| Icon picker | Unit (routing), GUI (row and chip) |
| Bottom-placement pagination hand-off | Source only |
| Single-Space hide | GUI |
| Store switch reset | Source only |
| Reduce Motion | Source only |
| Accessibility: label, "Page N of M", press, order | GUI (through System Events) |
| Accessibility: selection | Unit |
| Themes | GUI (light themes only) |
| Comfortable chip: icon, hover card, switcher menu, context menu | GUI |

### Verification

- **Unit tests, remote machine.** `SpacesStripRowLayoutTests` (12), `SpaceSwipeTransitionTests` (21) and `SpaceStoreLifetimeTests` (7) pass.
- **`HostedSidebarStateTests`, remote machine.** 12 of 53 fail, with the same 77 assertions as a `HEAD` baseline built and run the same way. `testPanelSizeAnswersTheNamedInstanceAndFallsBackToTheKeyWindow` fails in the suite on a varying line and passes alone, in both builds.
- **Recordings, remote machine, Debug, 9 Spaces, overflowing row.** After a cold launch, 12 scripted switches each moved the chip or the row on every 16.7 ms frame for the roughly 100 ms the motion lasts.
- **Timing log, same run.** `active_space.publish` (which now includes the row's update and layout) took 0.3–1.7 ms. `sidebar.display` took 3–6 ms.
- **Codex review.** Three rounds. All findings were fixed except the two under "Open questions".
- **17 Spaces with 6 loaded tabs each, remote machine, Debug, against `HEAD`.** Same profile for both builds. Each run was a cold launch, then 16 first-visit (dormant) switches and 18 repeat (live) switches. The machine was also running a Chromium build (load average 16–29), so compare the two builds, not the absolute numbers.

  | | `HEAD` | Rewrite (two runs) |
  |---|---|---|
  | `request_to_submit` median, dormant / live | 338 / 271 ms | 115 / 56 ms |
  | `sidebar.display` median, dormant / live | 182 / 193 ms | 8.5 / 5.1 ms |
  | `switch.settled` median, dormant / live | 725 / 433 ms | 330 / 170 ms |
  | Strip frames in its first 83 ms, dormant (6 possible) | median 2.5 | median 5–6 |
  | Last strip frame after the first, dormant | about 500 ms, with gaps of about 300 ms | about 100 ms |

  `HEAD` has neither the presence gating nor the rewrite, so the first three rows combine both effects. In the rewrite, the strip's first frame appears 100–130 ms before the band's first frame on dormant switches, so it moves while the main thread is still preparing the target. In 3–7 of 16 dormant and 4–5 of 18 live switches the recording skips one frame (a 33 ms step) during the strip's motion. The idle 9-Space run above had none. Whether the compositor or the recorder dropped it under load is not known.
- **Band slide on dormant switches, same runs.** Still 2–4 frames (finding 6). Its animation is now submitted about 115 ms after the request instead of about 340 ms.

### Not verified

- The acceptance scenario on a real profile and an idle machine. The remote run above had 17 Spaces with 6 tabs each and no pinned items or bookmarks, and shared the CPU with a Chromium build.
- An Animation Hitches trace, and a Time Profiler check that no `NSHostingView.layout` from the strip remains during motion.
- A Retina display. The remote screen is 1x, so the 2x icon rendering was not looked at.
- Dark themes, Reduce Motion, the floating sidebar's row, the control-row placement on screen, wheel stepping, trackpad swipe, a new Incognito Space, and bottom placement with the row detached.
- A Release build.

### Open questions

- **Keyboard focus.** The SwiftUI pips were `Button`s. The AppKit pips and the "+" / "…" button have no key-view or Space-key path, so Full Keyboard Access can't reach them. The bottom footer has the same gap. Accessibility press works.
- **Hit testing during a slide** uses the row's resting position, as SwiftUI did. A click in the roughly 100 ms a slide lasts can land on the neighboring pip.
- Whether the top row and the bottom footer should converge on one AppKit component with two visual styles.
- How to schedule finding 6 (cold-switch main-thread block), the one-turn hop before `startMotion`, and the side observations.
