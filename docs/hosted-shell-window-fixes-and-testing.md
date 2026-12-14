# Hosted shell ownership and verification

A visible browser window slot owns one Swift `ShellWindow`. Each Space session
retains its browser state and content trees. Once its Browser exists, the
session also has a hidden framework lifecycle window.
Switching Spaces changes the presentation inside the shell; it must not reveal
or activate a backing window.

The current detailed ownership and close rules live in
[Space runtime behavior](../Sources/States/Space/README.md). This guide supplies
the contribution boundary and reusable regression scenarios, not historical
per-fix acceptance results.

## Ownership

The shell owns the visible window, sidebar width/collapse geometry, the docked
sidebar and the floating panel with its sidebar (each one header, Spaces strip
and bottom bar). Sessions retain their own page of each sidebar (pinned tabs
and tab list) and their page trees, hidden while inactive. A shared sidebar
does not imply a shared tab model or Profile.
`BrowserState.sidebarCollapsed` and `sidebarWidth` project the owning shell state.

Window presentation and browser lifecycle identity are distinct. Native UI needs
the visible shell; browser actions still need the owning session's `windowId`.
Close a session through `closeChromiumWindow()`, not its presented `window`, which
can be the shared shell. A shell close must handle all sessions and cancellation
by before-unload rather than tearing down the visible window prematurely.

A dormant session may exist before a framework Browser has been created. Cold
switches must retain their requested target and queued action through creation.
Account/store replacement also needs the originating store identity; see
[store lifetime](architecture/space-store-lifetime.md).

## Why this ownership model

A framework Browser belongs to one Profile. Spaces can select different Profiles,
including an off-the-record Profile for Incognito, so a single Browser and tab
model cannot simply replace all Space sessions in a slot. Keeping a Browser per
Space preserves the existing Profile isolation, session restore, window/Space
registry and command-routing identities. Sharing presentation does not require
redesigning those models.

Swift creates the shell because the visible host belongs to the native UI, not
to any one Browser. A framework-created window without a Browser would introduce
a new exception to window-to-Browser lookup. Retaining multiple visible windows,
or making each Space a child window, would also retain competing key-window,
fullscreen and window-server lifecycles. The shared native shell avoids those
presentation problems while keeping each session's browser lifecycle intact.

## Regression scenarios

Use two visibly different Spaces, an unvisited Space after restart, two shells,
and separate Profiles. Exercise expanded and floating sidebar modes.

| Area | Required observation |
| --- | --- |
| Warm and cold switches | Correct content and sidebar appear without a visible backing window; queued commands target the requested Space |
| Create Space draft | Preview a theme in the docked form, then switch by keyboard or menu with and without animation. The form closes and the source Space retains its original theme. |
| Geometry | Resize/collapse state survives a switch, while a second shell retains independent geometry |
| Floating sidebar | Remains complete across visited/unvisited Spaces; dismissal and invisible hit areas do not block the page; opens and takes clicks over a page in content fullscreen, in a standalone Incognito window too, whose host sits on the window's content view over the page area as the shell's does |
| Floating sidebar warm-up | Present a Space before the panel exists, then warm a background Space. Collapse the sidebar and open the panel. Its controls and rows belong to the presented Space. |
| Close and before-unload | Closing one session or the entire shell respects the correct scope and veto recovery |
| Incognito and agent sessions | Existing isolation and lifecycle rules remain independent of regular Space presentation |
| Find, omnibox and tab search | Keyboard focus and overlay coordinates belong to the visible host |
| Framework popups | Permission, authentication and page UI attach to the presenting shell and do not wait on hidden UI animations |
| Inactive-session popup | Delayed UI does not appear over an unrelated Space; eligible UI can return with its owner |
| Extension window APIs | Focus, initial geometry and requested fullscreen display match the addressed browser window |
| Popup over a fullscreen shell | With the shell in native fullscreen, an extension popup (Bitwarden popout or unlock) or a page's `window.open` popup appears over the shell in the same fullscreen Space, on the shell's display, at its requested size, and stays above the shell when the shell is clicked; the display does not switch to a desktop Space. The shell is the popup's opener (a popup opened from such a popup, e.g. OAuth from the Bitwarden popout, follows the same shell). When the shell exits fullscreen, the popup becomes a normal window on that display. When the shell closes while the popup is up, the popup becomes a normal desktop window and no new fullscreen Space appears for it. A fullscreen requested inside the popup (HTML5 fullscreen, or `chrome.windows.update` with state `fullscreen`) works, and on exit the popup returns over the still-fullscreen shell; View › Enter Full Screen, ⌃⌘F and the zoom button do nothing on a floating popup, because AppKit ignores `toggleFullScreen:` on a fullscreen-auxiliary window. A PWA window's `window.open` popup with a fullscreen shell on another display stays on the PWA's display and is not floated. A popup whose page or extension placed it on another display with explicit left/top stays there as a normal window and is not floated (Chromium likewise keeps such a `window.open` popup a window rather than a tab while the browser is fullscreen); a popup without an explicit position that lands on another display is moved onto the shell's display. A Kiosk window opened while the shell is fullscreen is unchanged (it does not join the fullscreen Space). Expected trade-off: the floating popup covers the shell's dialogs, bubbles and permission prompts where they overlap, and cannot be sent behind the shell. Logs: launch with `--vmodule=browser_native_widget_mac=1` and grep `[PhiPopupFullscreen]` |
| Kiosk closed with no Phi window on the desktop | A Kiosk opens on the desktop the user is on, also over another app's fullscreen window (Chromium orders a Kiosk in without activating Phi, `BrowserNativeWidgetMac`). When such a Kiosk closes and Phi shows no other window on that desktop, focus goes to an application whose window is there, so the keys typed next reach a window: the application the link came from if the user stayed in the Kiosk, otherwise the one whose window is in front on the Kiosk's display (`KioskCloseFocusHandoff`). Minimizing the Kiosk does the same, always to the application in front. With another Phi window on the desktop (a second Kiosk, the shell) focus stays with Phi unless the user stayed in a Kiosk an external link opened. Moving the page into a Space (zoom button, Open in Space) and a tab-archive close keep focus with Phi. Sign-in Kiosks are not covered |
| Fullscreen and crash pages | Switching away withdraws session-owned presentation and leaves the AppKit fullscreen that Space's page put the shell in (the user's own fullscreen — the green button, View › Enter Full Screen and its ⌃⌘F, which go to AppKit, not Chromium — stays; a browser fullscreen Chromium requests for a Space belongs to that Space and stays on a switch too; a quit from a page in fullscreen reopens windowed); actions still target that session |
| Dock reopen | Reopen selects a valid visible shell |
| Reopen with a fullscreen shell | With one shell in native fullscreen and another on the desktop, click the desktop one, quit and reopen: the fullscreen shell on screen has key, so ⌘F opens the find bar there without a click first and ⌘L does not switch the macOS Space. Quitting from the fullscreen shell behaves the same. Switching to another app or macOS Space during the fullscreen animation is not undone, and a key window still in view (Settings, a shell on another display) keeps key. Log: `restored fullscreen settled` |
| Hosted capture | Give two Spaces distinct addresses and tabs. Capture the background Space, then capture it again as it slides in. Both captures must exclude the shared controls and the other Space's rows. After landing, a full capture includes the presented Space's controls. |
| Window title | The Window menu, the Dock menu and Mission Control list the shell under the presented Space's active tab title, following tab switches, navigations and Space switches; a Space whose Browser is not up yet, or one on the placeholder page after its last tab closes, shows its Space name, and the tab opened there takes over |
| Content surface | Pages, split panes, the AI Chat panel, docked and undocked DevTools and the placeholder page keep their corners, borders and gap colors; Peek, Reader, the extension side panel, content fullscreen, Kiosk windows, a tab dragged to another window, and the crash page, login, agent and progress overlays work, Peek, Reader, the side panel and Kiosk windows showing blank until their first frame when hidden and shown again (chromium ADR 0016); warm switches (to a recent tab, the fifth to twelfth most recent, a resized window, after five idle minutes or a Space switch), rapid switch cycles, cross-site navigation, entering, leaving and switching within a split, and switching from a tab with docked DevTools to a tab never shown show no blank frame and no other tab's page; a switch to a tab that has not painted keeps the previous page for at most four frames, then shows the page-area backdrop until its first frame; "Add Tab to New Split View" keeps the other pane shown; closing the active tab keeps the closed page on screen until its successor appears (chromium ADR 0014, close clone), and a cold successor that has not painted four frames after the mount shows the page-area backdrop until its first frame; a standalone Incognito window behaves the same on its switches and closes; entering and leaving native fullscreen (the green button, View › Enter Full Screen, ⌃⌘F) with one page or a split of two to four panes shows each page only inside its own card throughout the animation, in a standalone Incognito window too, and the pages lay out at the new size when it ends |

OS permission state, camera/microphone availability and account eligibility are
separate prerequisites. Reset a test site's permission when testing its prompt;
a remembered decision can correctly suppress presentation.

### Content surface

On New Tab, `WebContentHostView` fills fractional AppKit bounds with an enclosing
whole-DIP content frame, both at mount and during layout. Chromium's integer viewport
otherwise rounds the page down, leaving a narrow unpainted strip beside the
native header when a sidebar divider sits on a half point. The host keeps its
original clipping bounds. Navigating away restores exact host-sized frames;
manually docked DevTools bounds remain exempt from the automatic frame sync.

With the framework's `PhiContentSurface` feature on, Chromium hands each hosted
session or standalone Incognito window one content surface view right after
creating its window (`contentSurfaceCreated`, through `BrowserState` like the
extension side panel). The window's page container installs it once, above its
zero-tab backdrop and below every tab's view, and from then on every web view
mounted in that container draws there instead of in its own NSView, which
stays the input and accessibility carrier. The fills behind web views (page
card, left container, split pane cards and host, AI Chat panel, placeholder
page) go clear, so a gap where no page has drawn shows the page-area backdrop;
in a standalone Incognito window, whose container paints its own vibrancy
backdrop, the pages and the placeholder shell stop painting theirs once the
surface is installed, since they would cover it. Once per run-loop pass
`ContentSurfaceHosting` tells Chromium each web view's corner radii and
stacking order (`setContentHosting`), addressing each by its bridge wrapper,
or docked DevTools, which has none, by the NSView the bridge handed over.
Web views mounted outside the container (Peek, Reader, the extension side
panel, Kiosk windows, shadow windows) draw themselves as
upstream's do (chromium ADR 0016): each builds its compositor while shown and
drops it when hidden, so one hidden and shown again (Peek or Reader switched
away from and back, the side panel or a Kiosk window after a Space switch or
a minimize and restore) shows blank until its first frame. A page lifted into
content fullscreen takes the surface's view with it into the fullscreen
overlay and stays on the surface, square and on top while up there (mac ADR
0010). With the feature off no window receives a surface.

A tab switch is the page container's mount: it mounts the current tab's view
and removes every other tab view in the same turn, with or without a surface
(ADR 0011). The tab "Add Tab to New Split View" opens and focuses is mounted
once its split reaches the tab model, so its partner, the outgoing tab, never
leaves the window. A split that dissolves, or a pane entering content
fullscreen, moves the focused pane's page out of the split within the window
before the split goes, so the page keeps the keyboard and mouse moves.
Over a surface viz keeps the previous frame until the new tab's is
ready or four frames pass. With the feature off the tabs draw themselves and
a hidden tab holds no compositor, so every switch and every close shows
blank until its first frame; that configuration is a diagnostic fallback.

Expected differences with the feature on: of more than five hidden tabs the
oldest loses its frame, as does a tab idle for more than five minutes.
Switching back to one, its renderer usually draws a new frame before the
mount, as Chromium makes the tab visible on activation; a frame later than
four frames after the mount shows the page-area backdrop until it lands.
While the AI Chat panel or the extension side panel slides, in or out, the
page resizes with its card on every frame and keeps the card's rounded
corners, as self-drawn ones do: the client tells the surface each web
view's rect and visible part on every pass (ADR 0010, "Radii, stacking,
position and clip"). While the extension side panel slides in, the client
also holds the surface's view at its old frame so the narrowing page keeps
room (ADR 0010). Switching between the two panels, the page card, with
its header, only moves toward its settled width: from AI Chat to the
extension side panel, it takes that width at once under the outgoing chat;
the other way, the chat slides in to meet it, and it narrows only once the
chat needs the room.

AppKit snapshots the window for its native fullscreen animation in the pass
that resizes it, before Chromium draws the pages at the new size. Between
will- and did-Enter/ExitFullScreen the page container therefore masks the
surface's view to each page's new card, cut to where that page drew as the
transition started (ADR 0010): the animation shows each page's last frame
cropped to its card, a part of a card that frame does not reach shows the
backdrop, and the live window, laid out anew, takes over when the animation
ends. The mask comes off at the did-notification, or after 2 s when AppKit
fails the transition. A page in content fullscreen is not cut, since its card
is the fullscreen overlay: the animation out of content fullscreen still shows
the page filling the window.

The feature is on by default. Run the content-surface row as is, then once
with `--disable-features=PhiContentSurface` as a smoke test: no crash, and no
blank frame on a switch to a recent tab.

### Single-page remote presentation

On 2026-12-14 the paired client gained a single-page lease in
`WebContentHostView`. Only the sole visible direct page in a host with
automatic frame synchronization can begin a lease. The shared content
surface stays with its window. The marker travels with the individual
page and prevents a second lease if that page moves. The surface skips
the leased page during placement and full-screen masking. A return
invalidates cached placement even when layout has not changed.

The caller must validate the profile and live tab, use a matching
framework that can detach one page from the shared surface, and execute
the framework detach inside `finish(restore:detach:)`. An unrelated
unmount invalidates the lease. A stale return cannot put the old view over
a new tab or reset DevTools layout. Do not substitute the whole shared
surface or a sibling view for the selected page.

Run `ContentSurfaceHostingTests` and check repeated attach and return,
a switch or close during preview, and an adjacent page that must never
appear in the remote view. Verify both window and page size after return.

## Verification boundary

Framework UI routing changes require the matching framework artifact. Rebuilding
Swift alone cannot validate a framework fix. Record app/framework identities and
whether either contains local changes. Run native suites using [testing](testing.md),
then execute the relevant real-window scenarios above.

`--user-data-dir` can isolate browser/native account storage, but does not isolate
Keychain, app-group services or global macOS preferences. Use disposable data and
report blocked prerequisites separately from behavior failures.

Source entry points:

- [Shell window](../Sources/UserInterface/MainBrowserWindow/ShellWindowCoordinator.swift)
- [Browser window base class](../Sources/UserInterface/MainBrowserWindow/BrowserWindowController.swift)
- [Space session](../Sources/UserInterface/MainBrowserWindow/SpaceSessionWindowController.swift)
- [Session actions](../Sources/UserInterface/MainBrowserWindow/SpaceSessionWindowController+Actions.swift)
- [Window slots and Space routing](../Sources/States/Space/SpaceManager.swift)
- [Content surface hosting](../Sources/UserInterface/WebContent/ContentSurfaceHosting.swift)
