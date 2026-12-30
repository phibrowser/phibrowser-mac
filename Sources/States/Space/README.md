# Space window close behavior

Defines what happens when a Space's NSWindow closes, depending on how the close was triggered. Owner: `SpaceWindowSlot.unregisterWindow(for:)` in `SpaceManager.swift`. Every Chromium-side `[NSWindow close]` and AppKit-side `performClose:` funnels into `windowWillClose` → `unregisterWindow`, so this is the single decision point. In hosted-window mode (below) the window whose close is observed is the session's `lifecycleWindow` — its hidden Chromium window — never the shared shell.

## The shell window

For each Browser managed by Phi, `BrowserWindowController` owns the Browser's
identity, `BrowserState` and window lifecycle. Shadow windows use this base
class directly. Two subclasses handle the other window types.

- `KioskBrowserWindowController` manages a Kiosk window and its commands.
- `SpaceSessionWindowController` owns a Space's page tree and sidebar pages.
  It can join a slot before Chromium creates its Browser (a dormant session).
  A standalone Incognito window uses the same subclass in its own window.

A `SpaceWindowSlot` owns one visible `ShellWindow` through `ShellWindowCoordinator`.
The shell's `ShellSplitViewController` owns the page area, the sidebar column
(including its vibrancy backdrop, width and collapsed state) and the docked
`SidebarViewController`. The header, Spaces strip and bottom bar follow the
presented Space through `PresentedSession`.

Each session contributes a `SidebarSpacePageViewController` for its pinned
tabs and tab list. That page and the session's page tree
(`MainSplitViewController.view`) stay mounted in the shell while inactive,
hidden until needed. A hosted `MainSplitViewController` builds no split of
its own.

In vertical layout, `HostedBandSlide` slides the entering and leaving bands
side by side. The entering page tree starts transparent. When the slide lands,
the shell reveals that tree and updates the shared sidebar controls. Chromium
work (`setPresented:` and spawning a dormant session's Browser) runs one
turn after the first frame.

Each live session's hidden Chromium window mirrors the shell's frame and
carries the Browser's lifecycle. The Dock menu, Window menu and Mission Control
list the shell. `SpaceWindowSlot.retitleShell` uses the presented session's
active tab title, falling back to the Space name while the session has no
Browser or shows the placeholder page.

`unregisterWindow` classifies the close and hands off to `unregisterHostedSession`.

- **Window-driven close of the shell** (red ✕, ⇧⌘W on the shell): `ShellWindowCoordinator.windowShouldClose` → `slot.shellRequestedClose()`, which starts the same cascade a window-driven close does — Chromium closes every session as one group — and refuses the AppKit close. The shell is closed by `removeSlot` → `closeShellIfPresent` once the last session has unregistered, or kept, with every Space intact, when the user stays on a page whose `beforeunload` prompts. Once drained, the shell is taken off screen first (`ShellWindowCoordinator.hideForTeardown`: `orderOut` and a flushed transaction) and the dormant sessions are discarded after, so the window does not wait on screen for a teardown the user cannot see; a fullscreen or miniaturized shell, or one changing displays, skips early hiding. If a native fullscreen transition is in flight when the last session drains, the shell waits for it to finish or fail before closing. The shell leaves the screen earlier still, once no session's close is waiting on the user: each is past its beforeunload phase or delete-scheduled (`windowCloseState` is `.unloading` or `.gone`; checked when Chromium reports that every page agreed and the group is closing, and as each session unregisters). `hideAheadOfTeardown` orders it out with its delegate intact while the slot keeps draining as before. A Dock click that finds only such hidden shells is answered once they are gone (`SpaceManager.deferReopenDuringHiddenClose`), and a drain that stops making progress puts the shell back on screen. Each such close logs its steps under one id (`[WindowClose]`).
- **A session's Chromium window closing** (⌘W on the last tab, `window.close()`, an Incognito Space reap, a Space deleted): `windowWillClose` on the hidden window → `unregisterWindow` → `unregisterHostedSession`. Presented + tab-driven with a sibling that has tabs → `activate(sibling)`. Presented otherwise → cascade the rest, as above. A background session → dropped from the map with no side effects (it was never on screen). When the map empties, `removeSlot` closes the shell.
- **The shell closing with no live session left** (a vetoed cascade whose survivor then closed on its own, a presented dormant session whose spawn never landed): `shellDidClose` removes the slot itself, so a windowless slot never lingers in the registry.
- **A shell with a tab lent to Athena**: the close button hides the shell and keeps the Chromium window and tab registered. Athena owns the WebContents during the loan, so destroying the source window would disconnect the sidebar. A Dock reopen presents the retained shell again.
- **Dormant sessions** (`dormantSessionsBySpaceId`, built ahead of their Browser under a reserved window id) have no Chromium window and never reach `unregisterWindow`; `discardDormant` retires them when their Space leaves the slot or the slot closes.

Retiring a Space's window from code must go through `BrowserWindowController.closeChromiumWindow()`, never `window?.close()`: in hosted mode `window` is the shell, and closing it would tear the whole slot down.

## What leaves the shell with a Space

A Space's page tree and sidebar content stay resident in the shell, hidden,
between its turns. Three things belong to a Space but do not live in its
tree, and each is handled at the moment the Space withdraws
(`SpaceSessionWindowController.removeSessionViewFromShell`):

- A page in HTML fullscreen sits under the shell's content view, above
  every Space. The withdrawing session puts it back under its tree first
  (`WebContentContainerViewController.collapseContentFullscreenForConcealment`),
  and Chromium's `UnpresentHostedBrowser` leaves tab fullscreen with the
  Space, as a tab switch does in a real window. The leaving Space is a
  background session for `sessionRequestedShellFullscreen` from the moment
  `concealFromShell` runs, whether or not the slot has moved
  `visibleController` on yet, and the shell keeps its fullscreen state for
  the Space replacing it, with one exception: when the leaving Space's
  request put the shell into fullscreen (`shellFullscreenOwner`), Chromium
  asks for the window to leave fullscreen with the tab, and the shell does,
  as a real window does. Fullscreen the user entered through AppKit — the
  green button, or View › Enter Full Screen and its ⌃⌘F, which send
  AppKit's `toggleFullScreen:` rather than Chromium's fullscreen command and
  reach the slot as `shellFullScreenWillChange`, not as a request — has no
  owner and stays. A browser fullscreen Chromium requests for a Space (an
  extension or agent changing the window's state, through
  `windowRequestedFullscreen:`) belongs to that Space, but no tab brought
  it, so it stays too when the Space leaves.
  The slot's restore record leaves out a fullscreen whose owner's page is
  still in it (`snapshotIsFullScreen`), so quitting from a video in
  fullscreen reopens windowed.
- A crash page reloads and opens help through its own session
  (`BrowserState.windowController`), never through the shell's window
  controller, which is whichever Space is presented.
- Anything that needs the window the user sees — the Dock's reopen, an
  agent's whole-window capture or page-area measurement — maps a hosted
  Browser to the shell presenting it (`GetBrowserWindows` in the app
  controller) or lays the Space's resident trees out in the shell's layout
  (`AgentSpaceRouter.renderWindow`, `AgentSpaceRouter.pageAreaSize`),
  because the Browser's own NSWindow is never shown and a hidden tree draws
  nothing into a bitmap.
  Only a presented session with no switch in progress can capture the entire
  shell. For background sessions and during a switch, `renderWindow` draws
  the requested session's page tree and, if mounted and expanded, its docked
  sidebar page. The shared header, address bar and bottom bar can still show
  another Space and must stay out of that capture.

## Sidebar geometry ownership

`ShellSplitViewController` owns the sidebar's width and collapsed state and
places the column through `ShellSplitView`
([design](../../../docs/architecture/custom-shell-split.md)). Space sessions
have no stored copy of either value.
`BrowserState.sidebarCollapsed` and `sidebarWidth` are read-only projections of
the owning split; their publishers observe that split even while the session is
dormant or concealed. Sidebar commands mutate the owning split directly.
Creating, attaching, presenting, or switching sessions never applies sidebar
geometry. Spawn contexts carry frame placement only. Standalone Incognito
windows use their own `MainSplitViewController` split; Kiosk surfaces always
report a collapsed, zero-width sidebar.

The window has two Spaces strip rows (`SpacesStripRowView`, AppKit): one in
the docked sidebar and one in the floating panel's. A row follows the manager
and slot only while it is shown: a hidden row skips the switch and catches up
without animation when it is shown again, so it costs nothing per switch. Each
row keeps its own sliding viewport and re-centers it on the active pip at the
width it has on screen. Only the row on screen animates a switch: its
chip, viewport and edge fades move as Core Animation animations added in the
turn that flips the active Space, so they keep playing while the switch blocks
the main thread. The Comfortable layout's `SpaceChipView` follows the same
shown-only rule. The band slide's animations set no begin time: Core Animation
starts them all when their transaction is committed, so the commit's own
window-level layout and display delay the slide instead of being cut out of its
100 ms. The window theme ramp, which is driven from the main thread, starts
from that same moment.

A band slide in motion gives way to the next user switch. Going back to the
Space it is leaving turns it around in place: both bands head back from where
they show, the backdrops ramp back, and the slide lands on the Space it was
leaving, whose page never left the screen; the interrupted switch's
`onSwapSettled` runs at the turn. Any other Space lands the slide at once and
starts its own. A slide still waiting for a cold session, a swipe under the
fingers and the Comfortable layout's page slide stay atomic: further user
switches are dropped until they settle. A Space never shown in the window
(no tabs yet) slides in without waiting for its first tab; its rows fill in
when Chromium reports that tab.

The shell also owns one `FloatingSidebarHostViewController`: its hover trigger,
panel container, width, dismissal timers and the panel's one sidebar
(`FloatingSidebarViewController`, whose header, Spaces strip and bottom bar
follow the presented Space) survive Space switches. While the panel is hidden,
a switch only records the presented Space; the sidebar's turn to that Space's
page, with its activation, layout and row realization, waits for the
collapse-time activation or the first hover. If a background session creates
the panel during warm-up, the host still installs the presented session's
page before showing it. The panel
opens at the shell split's last expanded column width (seeded from the
account's saved width), so docked and floating widths share one source; the
presented Space's floating page stays hosted and is realized off screen when
the column collapses, before the hover trigger enables. Each hosted session keeps its page of the floating sidebar hosted, hidden
while another Space is presented, just like its page of the docked one. A page is
evicted only when the session leaves the shell. The same `HostedBandSlide` animates the
pinned/tab band in the docked and floating surfaces (when both Spaces show one shared
pinned collection — the same pinned rows, per the Pinned Tab Scope — only the tab list
slides: the leaving pinned strip stays put and the entering one takes over at landing); it retains outgoing floating
content until landing and holds pointer-driven dismissal during the transition.
Both modes retain their band backing layers between switches. Live targets
reconcile pending native row changes before motion. A dormant target forms the
available native rows (pinned tabs, bookmarks, New Tab) before motion starts;
its normal tabs appear when its Browser reports them, after the slide. The
host lays out each floating page when it first mounts it and reuses the page
on return visits.

The docked column and floating panel each own a single backdrop. During a
slide the floating panel animates its current fill toward the entering Space's
theme in the same transaction as the rows. The pages paint no background. At
landing the panel follows the presented Space's theme again.

Standalone windows mount a separate host in their own content controller.

## Native startup preparation

After launch restores settle, `SpaceManager` prepares one incognito tree and
one agent tree, without an NSWindow, Chromium Browser, task registration or
published Space. Both spares remain outside window/Space registries and
persistence. The agent spare has no profile: its bookmark store binding is
also deferred. An accepted agent request claims the spare's runtime id, then
publishes the Space and records the task through the normal ownership checks.
Adoption binds the requested profile once and installs the same native tree
in the requested shell. Agent Browser creation passes the reserved window id
so the existing dormant-session attachment path reuses that tree while keeping
the window hidden. Adoption accepts both ephemeral and persistent agent
Spaces (either agent signature). Failed creation discards the claimed native
session.

Incognito creation similarly claims and adopts its spare before the existing
Browser spawn. One replacement of each consumed kind is prepared outside the
request's animation. Profile permissions are checked when claiming/adopting
an agent spare; store transitions and quit discard all unused content.
Persistent agent reattachment keeps its existing Space identity and follows
the existing reuse/spawn path. Chromium creation still happens only on demand.

## Space switch timing

Resident switches reuse the pinned collection snapshot when its identifiers
and backing content are unchanged. Pending state changes still reconcile
synchronously before presentation. The floating host lays out its outer panel
only when its geometry changes or a hide must be reversed; showing resident
content lays out that content alone. Snapshot capture stays on the UI thread,
while PNG encoding and atomic persistence run on the cache's utility queue so
they do not hold up subsequent input. Dormant prefetch decodes disk images
into pixels; the slide uses a layer-hosted image with the cached point size and
top-left clipping rather than asking NSImageView to draw it again.

Page trees also remain resident while concealed. Hiding their ancestor invokes
Chromium's `WebContentsViewCocoa.viewDidHide`, which reports `kHidden` just as
removing the page from its window does. Switching back only unhides and sorts
the tree; closing, rebinding and dropping a session still evict it. Hidden page
trees follow shell resizing, avoiding stale geometry on the next switch.

`[SpaceSwitchTiming]` info logs record each switch with a request ID, the
presented sidebar (`pinned`, `floating`, `collapsed`, or `traditional`), target
kind, and preparation path (`live`, `dormant`, `cold`, `spare_hit`, or
`spare_miss`). `operation=new_incognito` starts before descriptor creation and
continues through the same activation trace. No Space names, URLs, or profile
identifiers are included.

Each step has `t` (milliseconds from request creation) and `delta` (milliseconds
since the previous recorded step). An input event, when available, precedes the
request and has a negative `t`. The summary includes input/request-to-animation
submission, sidebar preparation, profile loading, and Browser creation. Missing
stages report `n/a`, including switches that do not animate. Async work can
overlap other stages; nested durations must not be added together.

The timeline covers state publication/persistence, incognito spare claim and
binding, outgoing concealment, native presentation, pinned/floating mounting,
row refresh/layout/realization/display, page installation, animation setup and
submission, deferred Chromium visibility, profile loading, Browser creation or
ghost reconstruction, native window attachment, initial-tab seeding, and
animation completion/cleanup. A forced settle or failure has its own marker.
`animation.commit.begin` to `animation.clock_start` is what the slide's commit
cost; `animation.clock_start` is the begin time Core Animation gave the slide,
read back after the commit. Both are CPU-side milestones, not a
measurement of the first frame displayed by the render server. Initial-tab
seeding does not measure page-load completion.

Timestamps are buffered on the UI thread; formatting and logging happen on a
later turn after settlement or spawn completion. Later asynchronous stages may
append another line with the same ID. For Canary, inspect the app's `PhiLogs`
directory under `~/Library/Application Support/com.phibrowser.canary.Mac/Phi/`:

```sh
rg '\[SpaceSwitchTiming\]' "$HOME/Library/Application Support/com.phibrowser.canary.Mac/Phi/PhiLogs"
```

Compare repeated switches in each sidebar mode and keep spare hits separate
from misses. Native tests validate stage coverage and ordering; they do not
replace measurements from actual clicks in a running Canary build.

## Why two paths exist

A `SpaceWindowSlot` hosts a `SpaceSessionWindowController` for each resident
Space and presents one session at a time. The close trigger determines which
sessions should close.

- **Tab-driven close** — the user closed the last tab in the active Space through the tab UI. Chromium used to auto-close the Browser, which closed the NSWindow; today it enters placeholder mode instead and the window stays (see "The tag is cancelled…" below). The user is saying "I'm done with this Space," not "I'm done with this window."
- **Window-driven close** — the user explicitly closed the window itself (red ✕, ⇧⌘W, which `CommandDispatcher` turns into the shell's `performClose:` before Chromium can close the presented Space alone, ⌘W on the last tab, Chromium's internal `BrowserWindowCocoa::Close`). The user is saying "I'm done with this whole window."

⌘W on the last tab is deliberately window-driven, not tab-driven: closing a Space's last tab with the keyboard tears the whole slot down like ⇧⌘W / the red ✕, rather than switching to a sibling Space.

By the time `windowWillClose` fires, tab strip state is identical in both cases (Chromium has torn the tabs down already), so the slot needs an out-of-band signal to tell them apart.

## How tab-driven close is tagged

Only one entry point tags a tab-driven close:

- `Tab.close()` (`Sources/UserInterface/Common/Tabs/Tab.swift`) — reached from the tab-row ✕ button and every other UI path that closes a tab through the `Tab` object: the tab context menu's Close, the split-pane close, the sidebar tab list, the tab-search palette, the group overview, AppleScript.

It checks `browserState.tabs.count <= 1` and, if true, calls `slot.markTabDrivenClose(for: spaceId)`. The marker is a spaceId → expiration-deadline entry in `pendingTabDrivenCloseDeadlines` on the slot. Any close path that does NOT tag the slot is treated as window-driven by default.

**The tag is cancelled when the window survives the last-tab close — on any of three signals.** Closing a Space's last tab in a normal, non-Incognito window no longer closes the window: Chromium keeps it alive showing the placeholder page (`Browser::TabStripEmpty` → `ShouldEnterPlaceholderMode` → `ShowPlaceholder`) and reports that over the bridge, which `PhiChromiumCoordinator.windowDidEnterPlaceholderMode` turns into `slot.cancelTabDrivenClose(for: spaceId)` — dropping the marker and the pre-captured composite together, before any fallible work in that callback. The second signal is the Space's tab list going from **empty back to non-empty**: `BrowserState.handleNewTabFromChromium` (and its peek-adoption twin, `adoptPeekTabIntoStrip`) runs the same cancel just before appending a tab to an emptied list. Today that transition is a tab opened into a placeholder window or a peek adopted after its sole opener closed; the signal is deliberately source-agnostic, so any flow that re-fills the strip in place of placeholder entry — such as a refill quota absorbing the clear — cancels through the same path. The third signal is a pending peek candidate settling: `resolvePeekCandidate` and `finishPeekCandidate` cancel in their prologs — before the outcome branches (presented, adopted, or discarded) and before `peekCandidate` is cleared — because settlement proves the armed close resolved against the candidate machinery while the window stays alive, and cancelling pre-outcome makes it independent of whether the async URL/timeout resolve or the queued close event applies first (a resolve that wins the race and presents would otherwise route the later close through the presented-peek cleanup branch, past every other signal). `adoptPeekTabIntoStrip` additionally cancels on every adoption, covering non-candidate adoptions such as expanding a presented peek. (The empty → non-empty judgment lives where the Mac-side list actually mutates — at event-apply time in `BrowserState` — not at bridge-callback time: inside Chromium's synchronous close→insert turn the queued close event has not been applied yet, so the coordinator would still see the closing tab in the list.) The auto-close the marker predicts never happens, so leaving it armed would make the user's *next* close of that same window — the one they mean as "close this window" — read as a tab-driven hand-off and switch to a sibling Space instead of closing the slot.

Consequence: **no user gesture reaches `unregisterWindow` with a live tab-driven marker**, so the hand-off row of the matrix below is currently unreachable, as are the helpers only it uses (`firstSiblingWithTabs`, `pendingTabDrivenCloseSnapshots`, `activate`'s `leavingSnapshotOverride`). The one remaining way in is the vetoed-close residual below — a known defect, not a behavior.

Keyboard ⌘W (`CommandDispatcher.dispatchCommand(.IDC_CLOSE_TAB, …)`) deliberately does **not** tag. Closing a Space's last tab with ⌘W is intended to tear the whole slot down like ⇧⌘W, so it dispatches `IDC_CLOSE_TAB` untagged and reaches `unregisterWindow` as a window-driven close. (⌘W is still swallowed by `handleCloseTab()` when the omnibox is open, which returns `true` without dispatching anything — no tag is involved either way.)

**Incognito Spaces bypass the tag entirely on a last-tab close.** Both `Tab.close()` and the ⌘W dispatch intercept it up front and route into `SpaceManager.requestCloseIncognitoSpace(spaceId:)`: a confirmation ("This will also close this Incognito Space, are you sure?", suppressible via "Do not ask again") followed by `closeIncognitoSpace(spaceId:)`, which closes the Space's windows in every slot retreat-first (evict-then-close, like `deleteSpace`) and removes the runtime Space itself. Close paths that never reach the interception — a window-driven slot cascade, a scripted `window.close()` — are mopped up by `reapIncognitoSpaceIfWindowless(_:)`, called one turn deferred from `unregisterWindow`, which retires an Incognito Space once no slot holds a window for it.

One robustness rule applies to the tag:

- **Markers have a TTL (`tabDrivenCloseTTL`, currently 2s).** When a dispatched `IDC_CLOSE_TAB` is vetoed — typically an `onbeforeunload` prompt the user cancels — the tab stays put: the window enters no placeholder, no insertion re-fills an emptied strip, and no `unregisterWindow` fires, so nothing cancels or drains the marker. The TTL caps the stale window so a later window-driven close on the same Space is still correctly classified; inside that window it is still misclassified.

`unregisterWindow` reads `Date() < deadline` to decide `isTabDriven`. Expired markers are drained but not honored.

## Decision matrix

`unregisterWindow(for: spaceId)` decides between three outcomes from `wasVisible` (`visibleController === controller`) and `isTabDriven`:

| `wasVisible` | `isTabDriven` | sibling Space with tabs? | result |
|---|---|---|---|
| true | true | yes | `activate(spaceId: sibling)` — slot stays alive on the sibling. `visibleController` is left pointing at the closing controller so `activate` captures its frame as the inherited frame for the target. **Currently unreachable** except through the vetoed-close residual above. |
| true | true | no | cascade — `cascadeCloseRemainingWindows` closes every remaining sibling through Chromium. |
| true | false | (ignored) | cascade. |
| false | false | (ignored) | cascade. |
| false | true | (ignored) | drop only — the controller leaves the map with no side effects. |

The `wasVisible == false && isTabDriven == false` row is why the cascade is **not** gated on `wasVisible` alone: in the slot's native tab group `visibleController` can lag AppKit's actually-selected tab, so a real window-driven close can arrive on a controller that isn't the tracked visible one. Gating the cascade on `wasVisible` only let that close slip through and strand the slot's other Spaces with live tabs. Background closes that must NOT cascade (`deleteSpace` / `changeProfile` / `respawnWindow`) evict the controller first, so they early-return on the identity guard and never reach this branch.

**A respawn whose replacement never registered is retried by the pairing reset.** `respawnWindow` evicts the old window and keeps it on screen until the replacement registers. When the activation is dropped or the spawn fails, the slot stays on the Space with no registered window and the old window waits in the pending-close map. The pairing reset's `default-space` rebind treats such a slot as one to replace: `respawnWindow(retryingStalledReplacement: true)` activates the Space again, keeping the old window queued for close. A spawn still marked in flight (`pendingSpawnSpaceIds`) is given up first with `abandonStalledSpawn`: a spawn whose profile load never calls back or whose window never registers leaves the mark set, and the rebind only retries after waiting its whole timeout, so a spawn still marked in flight is a stalled one. Abandoning removes the mark and moves the slot's per-Space spawn generation on; the stalled attempt's late profile-load callback then creates no window and leaves the new attempt's mark alone, and a window of it that registers anyway is queued for close like any replaced window. A slot that left the Space after such a failure (the user chose "Finish later" and switched Spaces) still holds the old window in the pending-close map; the rebind closes it with `closePendingReplacement`, and the Space spawns on its new Profile when the user returns to it. The profile-change path never passes the flag and leaves both states alone. A Retry after `windowsNotSettled` can therefore settle the windows.

**A profile change keeps the tabs a materialized parked window displaces.** A Space can have a live window and a parked one. `changeProfile` materializes the parked one first, and registering it closes the live window of the same slot, which Chromium leaves out of Recently Closed. The live window's tabs are read at that moment (`onDisplaced`) and lead the list the change reopens on the new Profile. When the change does not go on (a guard refuses it, a second parked window cannot be rebuilt, or the data core does not take the rebind) they reopen in the materialized window instead. If the account switched meanwhile, nothing reopens.

**The pairing reset's deletion checks the abandon state before any window closes** (the legacy pairing reset; its entry points are removed on the data core's branch, `docs/phi-data-core.md`, "The removal of the legacy layers"). `deleteSpaceForPairingReset` passes `proceed` to `closeSpaceWindows`, which asks it after every retreat has settled and before it evicts or closes a window of the Space. Once the timeout abandoned the deletion, the late retreat closes nothing and deletes nothing, so a timed-out deletion changes neither windows nor store rows.

After the body, if `windowsBySpaceId.isEmpty` the slot removes itself from `SpaceManager.slots`. Emptying the last slot does **not** quit the app: it stays alive with no windows on screen, so the Dock icon can reopen the group. `removeSlot` shrinks the restore snapshot on its way out, and that write is a no-op when this was the last slot — `persistSlotsSnapshot` never overwrites a saved snapshot with an empty one, which is exactly what freezes the final layout for the reopen to restore from.

Because that final write is a no-op, the snapshot a reopen restores from is whichever one landed *before* the close — which is why `unregisterWindow` opens with `flushPendingSlotsSnapshotPersist()`, before it touches the window map. Window moves and resizes persist on a debounce (they fire far too often to write per event), and this is the last moment such a pending write can still describe a whole, live slot. It is a no-op unless a frame change is actually outstanding, and mid-cascade it writes nothing at all — `persistSlotsSnapshot` refuses while any slot is tearing down, and likewise while quitting or while a windowless reopen is still replaying its session (`mayPersistSlotsSnapshot` holds all three). A refused flush leaves the frame change on record for the next write rather than dropping it, so the only case that really loses one is closing a window inside the debounce *during* a reopen replay — where keeping the last complete snapshot is the deliberate trade.

## How the cascade closes windows (`cascadeCloseRemainingWindows`)

The cascade closes the remaining windows **through Chromium, all of them or
none**, via `bridge.closeWindowGroup(_:completion:)` →
`phi::PhiWindowGroupClose`:

- **Asking comes before closing.** Chromium runs `beforeunload` for every page
  of every Space, the presented Space first, and closes the first window only
  once all of them agreed. This is how it handles a quit too. Staying on one
  page reports `closing == false`, and `recoverFromVetoedCascade` ends the
  cascade with every Space still open. A background Space that prompts is
  presented for its prompt (`adoptSessionForDisplayDuringCascade`) and stays
  presented if the user stays. The warning about downloads an incognito or
  guest profile would lose is asked at the same stage.
- **A late prompt can still keep one Space.** After `closing == true`, only a
  page that took its `beforeunload` handler after it was asked can stop its
  window. `scheduleCascadeVetoRecovery` polls for that.
- **A quit takes over.** ⌘Q while a prompt is up reports `closing == false`;
  the quit then asks every window itself.
- **Why not `NSWindow.close()`.** An earlier version poked each sibling's
  `NSWindow.close()` directly. The slot's windows live in one native tab
  group, and closing several of them — even serialized one per runloop turn —
  raced AppKit's tab-bar selection promotion, dropping some programmatic
  closes and stranding background Spaces with live tabs (with 7 Spaces, ~2
  routinely survived). Driving the close through Chromium tears each `Browser`
  down deterministically and independently of the AppKit tab group.
- **Re-entrancy.** The `isCascadingSlotClose` flag makes each window's later
  `unregisterWindow` (fired when Chromium finishes its teardown) just drop
  from the map instead of re-running a hand-off/cascade; the last drop clears
  the flag and removes the slot.
- **Prompts need prior interaction.** Chromium suppresses the dialog for pages
  with no user gesture, so untouched background Spaces close silently.

## Sequence (matching log tags)

Window-driven close of a slot with N Spaces:

```
[SpaceWindowSlot] window-driven close of <visibleSpaceId>; cascading N-1 sibling(s) via Chromium
  → cascadeCloseRemainingWindows hands the remaining siblings to Chromium as one group;
    each closing sibling drains via the isCascadingSlotClose guard (no further log line),
    and the last drop removes the slot.
```

Tab-driven close with a viable sibling (currently unreachable — this line appearing after a plain last-tab close means the marker was not cancelled):

```
[SpaceWindowSlot] tab-driven close of <visibleSpaceId>; switching to sibling <siblingSpaceId>
```

(Slot stays alive; no further log line.)
