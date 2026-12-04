# URL rules

A URL rule sends matching links to a destination: a user Space, the generic
Incognito target, a new Kiosk, or "Ask every time". Users manage every rule in
one editor (Settings, Navigations, "Manage URL Rules…"; also the Spaces menu).

## Ownership

| Concern | Owner |
| --- | --- |
| Storage, normalization | `LocalStore+SpaceURLRule.swift` (SwiftData `SpaceURLRule`) |
| Editor | [SpaceURLRulesEditor.swift](../Sources/UserInterface/Sidebar/Spaces/SpaceURLRulesEditor.swift) |
| Sync | `URLRuleKind` (see [sync](sync.md#url-rules)) |
| Rule cache, push to Chromium, Space opens | `SpaceManager` |
| Host and URL rules at navigation time | Chromium: `PhiSpaceRoutingNavigationThrottle` and `phi::PhiURLRouter`, from the table Swift pushes |
| External opens, App rules, Ask prompt | `AppController.application(_:open:)` |
| Swift matcher (oracle and external opens) | [URLRouter.swift](../Sources/States/Space/URLRouter.swift) |

Host and URL rules are enforced inside Chromium because omnibox entries, in-page
link clicks and server redirects exist only there and must be re-homed before
the navigation commits. `URLRouter` mirrors the C++ semantics; change both
together.

## Rule encodings

The match kind is encoded in the stored `host` string. There is no kind column.

| Editor kind | Stored host | Path prefix | Matches |
| --- | --- | --- | --- |
| Domain | `github.com` | nil | that host only |
| Domain suffix | `*.github.com` | nil | the host and its subdomains |
| Domain contains | `*hub*` | nil | hosts containing the needle |
| URL | `github.com` | `/org` | the host plus a `/`-bounded path prefix |
| App | `app:com.tinyspeck.slackmacgap` | nil | external opens sent by that app |

An App rule host is `SpaceRoutingRule.sourceAppHostPrefix` plus the lowercased
bundle id. It is a normalization fixed point, so it needs no schema or proto
change and syncs as an ordinary host string.

## Where each kind applies

- **Host and URL rules** apply to every navigation, through Chromium, except
  where [Precedence and exemption](#precedence-and-exemption) says otherwise.
- **App rules** apply only to external opens that arrive through
  `application(_:open:)`. The URL matcher skips them, and
  `pushRoutingTableToChromium()` never sends them to Chromium. A link clicked
  inside Phi is never matched by an App rule.

## External open evaluation order

1. `application(_:open:)` captures the sender first (`ExternalOpenSender`).
   Each URL keeps its sender's bundle id through the browser-access queue and
   the cold-launch coalescing queue. Links the Phi Chat app opens join the
   same path, handed over by Chromium (`openPhiChatLinks:`, chromium ADR
   0019), with no sender. A Phi Chat link first activates Phi, before the
   login gate, because macOS has already done so for another application's
   link unless it was opened in the background (`open -g`, AppleScript
   `open location` without `activate`, `NSWorkspace.open` with `activates`
   false): Chromium picks the window by the profile that last became main
   while Phi was active. A batch holding one is forwarded only once Phi is
   active: at once on `didBecomeActive` if nothing else holds it, otherwise
   on a later retry, and on the retry timeout if activation never comes. With
   no window and none coming it does not wait for activation.
2. Authentication resume and deep links are handled as before, for opens from
   macOS only: a Phi Chat link is never either (`ExternalOpenSource.steps`).
3. Once rules are loaded, `forwardOpenURLsToChromium` gives every URL whose
   sender matches an App rule to that rule:
   - "Ask every time" is checked first, whatever the target, and shows the
     Space chooser with the rule's target (Kiosk included) as default;
   - otherwise a Space or Incognito target opens through
     `SpaceManager.openExternalURLs(_:inURLRuleTargetSpaceId:)`;
   - otherwise a Kiosk target opens a new Kiosk; if that fails, the URL
     continues to step 4.
4. Every other URL follows the existing path: the external-links-in-Kiosk
   preference with host rules evaluated in Swift
   (`ExternalKioskURLRuleResolver`), or a direct forward to Chromium, which
   routes it by host rules. The Swift resolver also checks "Ask every time"
   before the target, so a Kiosk rule set to ask prompts instead of opening a
   Kiosk silently.

A batch reaches step 3 once rules are loaded, a browser window is registered
(a Kiosk open needs none, but a cold one waits for a regular window to show)
and no windowless session restore is in flight
(`AppController.mayForwardExternalOpenNow`). Forwarded mid-restore, the link's
window request would be dropped and Chromium would pick its window before the
restored ones settle. Until then it waits on 0.5 s retries, at most 8 (30 for
a cold Kiosk open), and then goes out anyway. An open that arrives with
browser access while every window is closed and none is coming back goes out
at once, unless earlier opens are still queued: it then joins them. Otherwise
a batch holding a Phi Chat link also waits for Phi to be active (step 1).

While every window is closed and the restore switch is on, an open that a rule
sends to a Space (an App rule's Space or Incognito target, or, with the Kiosk
preference on, a host or URL rule's Incognito target) and every external ask
first restore the session, as a Dock click does, and go on once it settles
(`SpaceManager.runAfterWindowlessRestore`, chromium ADR 0020). The ask's
chooser then shows on a restored window. With the Kiosk preference off this
changes nothing: the batch already waited for that restore.

When an external ask still has no window to host the chooser, the URL opens in
the rule's default destination: a new Kiosk for a Kiosk default, otherwise that
Space.

Ask prompts queue per source window in the order the URLs arrived and are
shown one at a time; answering or declining one presents the next. This holds
for external opens (a batch of links, or a coalesced cold-launch batch) and for
in-browser navigations asked by Chromium while a chooser is already up. A
queued prompt is never replaced. If the source window closes, its queued
prompts are dropped with a warning log, because nothing is left to host them.
If the Space leaves a hosted shell unanswered, the open prompt and every queued
one resolve as declined (the URL stays in its Space).

Several App rules for one bundle id are ordered by lower sort order, then by the
same account-level tie-break host rules use. A rule whose target Space is
deleted or hidden is ignored, as it is for the Chromium table.

## Precedence and exemption

For an external open, an App rule wins over every host and URL rule and over
the Kiosk preference. Within any rule, "Ask every time" takes precedence over
the rule's target, Kiosk included: the target is only the chooser's default.
Swift (App rules and `ExternalKioskURLRuleResolver` for host rules) matches
Chromium's `PhiURLRouter`, which checks ask before the Kiosk target. The tab it opens is created with
`openTabBypassingSpaceRouting`, a one-shot exemption, so Chromium's host rules
do not re-route it. Later navigations in that tab are routed normally.

A pinned tab or Bookmark Tab stays in its Space: no navigation inside it is
routed, whatever the rule's destination (a Space, Incognito, a Kiosk or "Ask
every time"). Opening it, from the sidebar or from the address bar, a
same-site click, a server redirect, the page's own redirect, going back to its
saved URL and loading again as an Unloaded tab all stay in the tab. Chromium
(`PhiSpaceRoutingNavigationThrottle`) exempts a tab whose custom value is set
and is not a Peek marker, the same test `CrossDomainNewTabNavigationThrottle`
uses. That covers a pinned tab, each pane of a pinned split and a Bookmark
Tab. The panes of an open Split Bookmark carry no custom value, so the client
marks them bound instead (`setPhiBoundTab:`, Chromium's `PhiBoundTabMark`).
Only the routing throttle reads that mark: a cross-site navigation in such a
pane still loads in it. `BrowserState.syncSplitBookmarkPaneMarks()` derives
the marked tabs, the live panes of every split bound to a Split Bookmark plus
the panes still opening behind one, whenever the bindings, a split's panes or
the tab list change, and pushes only the changes. A pane is marked as it
arrives, in the same turn that clears its split-pending marker. The mark is
not saved with the session; a restored split is marked again once the
restore binds it to its bookmark, after the restore transaction. A Split
Bookmark reopened from the recently closed list comes back as an ordinary
split, unbound and routed. Breaking up the split, removing the Split Bookmark
or replacing a pane unmarks the panes that leave; while a pane is being
replaced, which Chromium does by removing the split and creating it again,
the remaining panes and the incoming tab stay marked. The test runs at each
navigation, so pinning, unpinning, bookmarking or removing the bookmark takes
effect on the tab's next navigation. Only the Mac client has this exemption.

What leaves such a tab is not exempt. A cross-site link that would load in
the tab opens in a new, unbound tab instead
(`CrossDomainNewTabNavigationThrottle` runs first), and that tab is routed
like any other. Chromium puts it in the window before starting its load, as
it does a `target=_blank` link's tab, so the rules see the load from its
first hop. A rule that sends the page elsewhere closes the new tab, so
nothing is left in the current Space. An automatic Peek is covered below.

A URL typed in the address bar while such a tab has focus depends on the
layout. In Balanced and Performance, a pinned tab, a pane of a pinned split, a
Bookmark Tab and a pane of a Split Bookmark open it in a new tab, which is
routed, and keep their own page. The client recognizes a Split Bookmark pane
by the marks it has pushed to Chromium
(`BrowserState.addressBarNavigationOpensNewTab(for:)`). In Comfortable, a
pinned tab navigates in place: a cross-site URL is split off into a new tab,
which is routed, and a same-site URL stays in the pinned tab, unrouted. The
Comfortable layout has no Bookmark Tab: a bookmark there is an ordinary link
and is routed, and so is a bookmark opened in a new tab, from the bookmark
manager or as a duplicate.

Separating a pinned tab or Bookmark Tab into a normal tab keeps its page in
the current Space, as a background tab, even when a rule matches it. The
client opens that tab with `openBackgroundTabBypassingSpaceRoutingWithUrl:`,
which Chromium opens as a link tab (`phi::PhiLinkTabMarker`, below), and then
returns the bound tab to its saved URL. The separated tab behaves like a
⌘-clicked link's: its load, every server redirect of it and the page's own
redirects without a user gesture stay in it, and the first other navigation
in it is routed.

The custom-value test also matches markers that are not bindings. This is
accepted. A transient creation marker is still on a tab when its first load
starts, so that load, and possibly its redirects, stays in the current Space
for a new split pane from any source, a page Travel Back reopens and a tab
group's seed tab. The AI connector authorization tab never loses its marker,
so it is never routed.

A link the user opens in a new tab stays in the current Space through its
redirects, until the user navigates in it. This covers ⌘-click, middle-click,
⌘⇧-click, "Open Link in New Tab", and a ⌘- or middle-click on a link whose
handler calls `window.open()`. Chromium marks such a tab
(`phi::PhiLinkTabMarker`) and lets its first load, every server redirect of
it, and any page redirect without a user gesture proceed, whatever rule
matches where they land. The first other navigation in the tab (a click, a
typed URL, a bookmark) removes the mark, and that navigation and every later
one are routed as in any other tab. Reload, back/forward and session restore
neither route nor remove it. A plain click, in the current tab or on a
`target=_blank` link, is routed at every hop.

A page in the Peek panel is not routed. An explicit Peek (Shift-click, "Open
Link in Peek View") opens with the one-shot exemption, which covers every
server redirect of its first load; once the client presents the Peek it marks
the tab (`phi::PhiPeekTabMarker`), and no navigation in it is routed. An
automatic Peek (a cross-site link of a pinned tab or Bookmark Tab, in the same
tab or `target=_blank`) is presented only after its load has started. Chromium
therefore asks the client as it creates the link's tab whether it will become
an automatic Peek (`opensAutoPeekForLinkFromTabId:url:windowId:`, answered by
`BrowserState.opensAutoPeek(forLinkFrom:urlString:)`, which applies the same
rule as the Peek pipeline), and if so marks the tab as a link tab: its first
load and every redirect of it stay in the current Space, whatever rule
matches. A Peek opened as a tab or split pane loses both marks and is routed
as any other tab. A link that does not become an automatic Peek (automatic
Peek off, a same-site link, an unbound tab) is not marked.

When a rule re-homes the jump a Redirector page makes, the tab that showed the
Redirector page is put back the way it was before it, so no blank page is left
in the Space. This holds for every rule kind and however the Redirector page
was reached (a click, the address bar, a bookmark, another app). Chromium
(`PhiSpaceRoutingNavigationThrottle`) counts a navigation as that jump when it
is a client redirect (`location.replace`, a meta refresh) with no user
gesture, started within 5 seconds of the page appearing. The tab then:

- goes back to the page it showed before, and the Redirector page's history
  entry is removed, so Forward cannot reach it. If that earlier page was the
  result of a submitted form, the tab is left on the Redirector page instead;
- with no earlier page, is closed, and does not enter the recently-closed
  list. It is reset to the New Tab page instead when the Redirector page's
  address was typed into it, or when it is its window's last tab. A pinned
  tab or Bookmark Tab is never routed (see above), so it is never closed or
  reset.

With "Ask every time" this happens before the chooser appears, and the pick
then opens as it does after a server redirect: in a new tab, or in place when
the tab is back on the New Tab page. A later jump, or one the user made, is
re-homed and the tab left on its page.

## Sender capture

`ExternalOpenSender.captureCurrent()` reads the Apple event AppKit is
dispatching, which is valid only during that call. It tries the sender process
id attribute, then the original address attribute (a process id or a bundle id
string). A result naming Phi itself is discarded. Each capture logs one
`[ExternalLinks] sender …` info line.

Limitation: opens relayed by another process, such as some sandboxed apps,
Shortcuts or the `open` command, may carry no usable sender or name the relay.
App rules then do not apply and the URL follows the existing path. The
frontmost application is never used as a fallback because it is often not the
sender.

## Native authentication windows

For an OS web authentication session, the framework asks the native client
to resolve the starting URL before it opens the authorization page. A host
rule for a user Space selects its Profile. An unmatched URL or an explicit
Kiosk target uses Chromium's usual startup Profile. An Incognito rule requires
the shared PhiIncognitoSpace off-the-record Profile. An OS ephemeral request
retains a selected off-the-record identity and otherwise follows Chromium's
existing policy handling. An Ask rule selects the identity in the existing
Space chooser. Every Ask prompt starts with its rule target highlighted and
scrolls it into view. With no visible browser window, authentication waits for
session restore, then brings back a minimized Space window or shows the same
chooser in a floating window titled “Choose a Space to sign in”. Both presentations
show the host of the initial sign-in URL when it has one. Clicking the dimmed
backdrop dismisses a hosted chooser. In the standalone window, margin clicks
leave the request pending. Escape or the close button declines the active
request and reveals the next queued choice. The user still chooses the identity.

Requests can wait up to five minutes for account access and URL rules. When
interactive Phi sign-in is required, Phi brings onboarding forward. Expiry or
loss of the selected account reports an invalid presentation context. Dismissing
the chooser or losing its host cancels the request. The OS can withdraw an
individual request during readiness, restore, or selection, including while it
is queued behind another prompt.

When the framework creates a Kiosk with presentation kind
`webAuthenticationSession`, Chromium owns the OS request, its WebContents,
and its completion or cancellation. The native location field shows the
committed document origin, including the origin of a blob document. It stays
empty during bootstrap. A committed opaque document displays `null`.
Authorization links that open a new browsing context get their own window.
Chromium preserves the page's opener policy and closes these windows with the
parent. Only the original WebContents handles the OS callback. The native
window displays the active Profile beside the origin. Choosing another Profile
restarts the original sign-in URL with that Profile's cookies and closes the
previous page and its popups. The OS request and its ephemeral preference
survive the switch. Dismissing the Profile menu leaves the page in place.
The omnibox and transfers to a Space stay disabled, including across account migration.

The framework checks for the native resolver that supports committed origins.
When that resolver is unavailable, Chromium presents its own read-only popup.
See [Native authentication Kiosk](architecture/native-authentication-kiosk.md).
