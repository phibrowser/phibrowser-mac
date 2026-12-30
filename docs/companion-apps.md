# Companion apps

A companion app is a separate Phi-signed app that ships as part of the
product and talks to Phi only over the agent CDP socket — today Folio.app,
through its bundled helper. Phi admits it without the consent prompt, the way
it admits Sentinel's phi-agent, but holds it to a fixed allowlist on the
private `/phi-agent` channel. The interface it implements is the Folio
repository's `docs/contracts.md`.

## Identity

`AgentPeerIdentity.firstPartyCompanion` recognizes a connection after the
same-user check and the phi-agent pass, before the ancestry walk. All of these
must hold for one channel of an `AgentCompanion` entry:

1. the peer's audit token (`LOCAL_PEERTOKEN`) satisfies
   `anchor apple generic and certificate leaf[subject.OU] = "87DQ3HMK5G" and identifier "<helper id>"`;
2. the process macOS holds responsible for it
   (`responsibility_get_pid_responsible_for_pid`) is an app whose code
   satisfies the same requirement with the channel's app identifier;
3. the peer's executable lies inside that app's bundle;
4. it was started the way its app starts it (`AgentCompanion.launchIsUntampered`):
   argv is the helper alone (a native helper) or exactly the runtime plus the
   bundled script (`Contents/Resources/folio-service/folio-service.mjs`), and
   its exec-time environment has no `NODE_*` variable but `NODE_ENV` and no
   `DYLD_*`. A runtime helper's signature says nothing about the code it
   runs, and anyone can choose the app's environment (`open --env`,
   `launchctl setenv`); a `NODE_OPTIONS=--require …` would otherwise run
   their code as the signed helper.

Folio.app may also connect itself, with its backend in the app rather than a
helper: a peer whose audit token satisfies the requirement with the app
identifier and that runs as that bundle's main executable is admitted, whoever
launched it, as long as its exec-time environment has no `DYLD_*` (Node's
variables mean nothing to native code). So Phi and the Runner accept either
shape of Folio without further change.

| Phi bundle id | App identifier | Helper identifier |
| --- | --- | --- |
| `com.phibrowser.Mac` | `com.phibrowser.athena` | `com.phibrowser.athena.service` |
| `com.phibrowser.canary.Mac` | `com.phibrowser.canary.athena` | `com.phibrowser.canary.athena.service` |
| `com.phibrowser.Mac` | `com.phibrowser.folio` | `com.phibrowser.folio.service` |
| `com.phibrowser.canary.Mac` | `com.phibrowser.canary.folio` | `com.phibrowser.canary.folio.service` |

The app is Athena; it was called Folio until 2026-10-30 and signed with the
`folio` identifiers until 2026-11-11. Both sets are admitted, so a build from
before the rename keeps working.

A browser accepts the channels paired with its own bundle ID. An ordinary
Debug browser accepts all of them. Athena's page guest uses the same signed
parent channel and has no separate browser or Space identity.
The identity key is per app, not per channel:
`phi:companion:com.phibrowser.folio`. Its display name, used wherever Phi
names the driving peer, is "Athena". The responsibility lookup is resolved at
runtime and fails closed when unavailable.

A third shape is a process the app spawned that is signed as nothing of the
companion's: Folio drives Spaces through the phi-browser skill by running the
user's own `node` on the skill's runner, straight from the app. It is admitted
on the app's account when the process macOS holds responsible for it is an app
that passes the app shape above (the channel's app requirement, its bundle's
main executable, no `DYLD_*`), and its own exec-time environment has no
`DYLD_*` and no `NODE_*` but `NODE_ENV`. It is an agent the companion vouches
for, not the companion: its identity carries `companionLauncher` rather than
`companion`, so `evaluate` admits it without a prompt but it gets the agent
surface instead of the allowlist, is named in the driver roster, and is
severed with the other agents when agent CDP access is turned off. Its pid
is the app's, so every round the app runs shares one driver session, and its
key is the app's agent key (`phi:companion:com.phibrowser.folio:agent`), so
that session is never the app's own scoped one. Left to the
ancestry walk, the same connection would read as Phi's own code started
outside the browser and be refused without a prompt.

A helper that fails (2) or (3) gets no pass and resolves like any other peer.

## What a companion is exempt from

`AgentCDPListener.evaluate` admits a companion before standing denials, grants
and the prompt, and regardless of Developer mode and agent CDP access. Turning
agent CDP access off (`setEnabled(false)`) closes every `/phi-agent` channel
except companions'. Its stock CDP connections are still severed, because
Chromium closes injected connections all at once; the helper reconnects through
its pass. Companion connections are not recorded in `AgentCDPDriverRoster`.

The Settings ▸ Developer "Agent permissions" switch
(`userSpaceOperationsEnabled`) does not gate a companion's allowlisted
`/phi-agent` calls (`AgentSpaceRouter.userSpaceOperationsRefusal`). The
guest-transition block, the per-profile agent permission and Chromium's own
DevTools user-Space gate on stock CDP are unchanged.

## Allowlist

`AgentCompanion.allowedMessageTypes`, enforced in
`AgentDirectConnection.dispatchMessage` before anything is routed:

- `agentSpace.shadow.create|list|openTab|ping|close`
- `agentSpace.listProfiles`
- `agentSpace.spaces.list|listTabs|openTab`
- `notification.show`, `notification.working`, `notification.revoke`
- `pageActions.register`

Any other type gets `{"id": N, "error": "type_not_allowed"}` at once. Stock CDP
is not restricted. Adding a companion is one `AgentCompanion` entry in `all`.

## Page actions

Only a verified companion's channel can register menu actions
(`companion_required` otherwise): a consented third-party agent can drive the
browser, but it does not get rows that read as Phi's own. The mechanism is
generic, not Folio-shaped. `PageActionRegistry` owns the rows per channel.

`pageActions.register { actions: [{ id, title, menu, contexts, shortcut,
documentUrlPatterns, incognito }] }` replaces the channel's whole set and
replies `{ "registered": [ids] }`. `menu` defaults to `both`, `contexts` to
`["page"]`, `incognito` to false. Entries without an id or title, with an
unknown menu or context, or with a pattern that does not parse are skipped. A
shortcut needs one printable key and the `command` modifier, otherwise only
the shortcut is dropped. Registrations end when the channel closes. A request
from outside a direct channel gets `direct_channel_required`.

Actions with `menu` `file` or `both` become File menu rows after Save Page
(and Save to Folio when present), tagged `AppController.filePageActionItemTag`
and rebuilt with the menu. At validation a row is hidden in off-the-record
windows unless `incognito` is true, and disabled unless the active page
matches `documentUrlPatterns` (`chrome.contextMenus` match patterns; none
means every page). A shortcut becomes the row's key equivalent only when no
menu row or configured command already owns that key.

Actions with `menu` `context` or `both` also show in the web-content
right-click menu, after the extensions' items. That menu is Chromium's, so
the registry pushes those rows down on every change
(`setPageActionContextMenu:`, kept in `phi::PhiPageActionMenuRegistry`), and
Chromium shows a row when the menu was opened on one of its `contexts`
(`selection` for selected text, `link` on a link, `page` on the page itself),
the page matches its `documentUrlPatterns`, and the window is not off the
record unless `incognito` is true.

Choosing a row sends `pageActions.invoked` to the registering channel only:
`{ id, tabId, targetId?, url, title, profileId, windowId, isIncognito }`.
`targetId` is the tab's DevTools page target id, omitted when unavailable.
A right-click invocation also carries `selectionText` and `linkUrl` when the
menu was opened on them; File-menu invocations carry neither.

## Built-in Folio while Folio.app is connected

While at least one verified Folio companion channel is open,
`SaveForLaterService.featureEnabled` reads false
(`AgentDirectChannelRegistry.hasCompanionChannel`, thread-safe). The registry
posts `.agentCompanionsDidChange` when the first such channel opens or the last
one closes. On it, `AppController.reapplyFolioAvailability` rebuilds the menus
and re-broadcasts `saveForLater.armedChanged`, the same path a PostHog flag
load takes, and the Library, the General and Profiles settings panes and the
Shortcuts list re-read the flag. With no companion connected the flag and
every surface behave exactly as before.

## Athena Canary internal trial

Build the native client with the Release-Canary configuration and add
`ATHENA_CANARY_TRIAL` to its existing Swift compilation conditions. The same
code without `NIGHTLY_BUILD` is the [3.0 RC](#phi-30-rc-with-the-release-athena);
this section describes both unless the RC section says otherwise. Package
only `Phi Canary.app` at the ZIP root. Each trial build compiles Athena Canary
from the same Athena commit as the extensions. The signed browser carries
the resulting stapled ZIP as `Contents/Resources/Athena Canary.zip` and its
SHA-256 in `PhiAthenaPackageSHA256`. The builder verifies Athena's signature
and notarization before embedding the archive. Omit the Sentinel login item.
Both apps keep their Canary identifiers and shared sign-in. Quit regular Phi
Canary before replacing it in Applications.

Build the trial extensions in a fresh staging directory. They use the staging
backend, the script's default `--env`.

```sh
python3 build-scripts/build-athena-canary-extensions.py \
    "$ATHENA_CHECKOUT" "$ATHENA_REVISION" "$EXTENSION_VERSION" "$STAGING/Default Apps"
```

Keep the Canary launch switch `--phi-no-embed-extensions`. Both choices use
the same Canary user-data root and extension IDs. On every trial launch the
native bootstrap registers the four signed CRXs with Chromium's per-user
`External Extensions` provider before loading profiles. Chromium checks the
signature, ID and version and performs the install or upgrade as each profile
opens. Chromium can defer an in-use extension update until the next browser
launch. The default-app provider alone only seeds new profiles. Use an extension
version newer than the versions in the Canary profiles being upgraded.

The build script produces Sidecar, Lexington, Kensington and
Mirage from that Athena revision using its locked dependencies and staging
signing keys. Only Sidecar's `@sidecar/extension pack:crx` receives
`SIDECAR_ATHENA_TRIAL=1`; the browser separately enforces the
[sidebar broker boundary](service-broker-extension-boundary.md#athena-sidebar-internal-trial-2026-12-14).
The external install descriptors retain the existing Canary IDs.
The Athena staging builds append ` Athena` to their extension names. Hold
Option and open Help → Extension Info to see which builds the profile loaded.
The trial CRXs omit the regular staging update feed. Ship updates in a newer
trial bundle. Replace the staged framework's `Versions/Current/Default Apps`
directory with the output and sign the framework before the enclosing app.

On 2026-12-14 the trial added `sidecar.focusSelection` because opening an
already expanded chat leaves the keyboard on the web page. Only the built-in
Sidecar requests it on a web selection menu press, with the source `tabId`
and login generation `session`. Phi checks the sender, current authenticated
Athena session, key window and focused source tab before moving the keyboard
from its web view to its visible chat (shared by split panes). No panel is
opened by this message. Late or unsupported requests need no retry.

When a shortcut reopens an existing Full panel, the focused pane hands off
the keyboard once, as soon as the chat is visible. Waiting for the slide
to finish lost early keystrokes (2026-12-14). The normal animations and
Reduce Motion setting still apply. The request is bound to that window's
source tab, panel and login. AppKit
can leave the key window itself as first responder on collapse. Only the
native shortcut can also take focus from that idle window, never another
control. Page messages still require the source web view. A restored tab
or mirrored split expansion is not a shortcut.

On 2026-12-15 the trial added `sidecar.openAthena`, because a sidebar that
cannot reach Athena could only tell the person to open it: Athena starts its
own Runner and the Service Broker stands on that, so nothing an extension can
reach starts it. Only the built-in Sidecar may ask, with the login generation
`session`, from its notice that Athena is not reached. Phi checks the sender,
that the session is the current authenticated one and that the mode is
Athena, and answers `{}` at once, or `{"error":"unavailable"}`. An Athena
that is not running is prepared and started in the background, as at
sign-in, whatever the background startup preference says: the person asked.
One that is already running gets its main window, as Open Athena in Settings
does, since its window shows how its start is going. The answer does not say
whether Athena came up, and a failure shows no alert unless Settings is open;
Sidecar sees Athena by connecting and offers the request again after a
minute. A browser from before this message does not answer it at all.

On 2026-12-22 the trial added `sidecar.chatAttention`, because with the
sidebar closed nothing in the browser said that an Athena conversation had
a result or a request waiting. Only the built-in Sidecar sends it, from its
worker, with the login generation `session` and `count`: how many of the
account's conversations hold rows not read or cards waiting for an answer.
Athena's service owns that number and its rule; the browser only shows it.
Phi checks the sender, that the session is the current authenticated one and
that the mode is Athena, keeps the count in `ChatAttentionStore` and answers
`{}`, or `{"error":"unavailable"}` and keeps what it had. The Chat button, in the sidebar footer and in the
header, shows a red mark in its top trailing corner while the count is above
zero, drawn inside the button's own frame so no neighbor moves; it shows no
number. The count is cleared on sign-in, account switch and sign-out and on
leaving Athena mode, and is never stored: after a browser restart it is zero
until Sidecar reads it again, which it does when its worker starts. A
browser from before this message does not answer it at all.

Settings → Athena offers three modes for a signed-in user, stored as
`PhiAthenaMode`: Off (no browser AI), Cloud chat (Sidecar's basic mode) and
Athena (the companion runs and Sidecar shows its chat page, full mode). The
default is Cloud chat, and Athena in the [3.0 RC](#phi-30-rc-with-the-release-athena).
Trial builds from before the mode stored only `PhiAthenaEnabled`; in the Canary
trial, when `PhiAthenaMode` is unset, true reads as Athena and false as Cloud
chat. Choosing Athena prepares the companion.
When an Athena session starts, including after a browser OTA restart, Phi
reads the numeric Athena build from the embedded ZIP. A verified installation
in user or system Applications or the old trial directory qualifies if its
build is at least as new and its signed metadata identifies a paired Canary
without a QA override or a separate update feed. Otherwise Phi verifies the
ZIP digest, stages and verifies the signed companion, then atomically installs
it at `~/Applications/Athena Canary.app`. Upgrades only replace a verified
bundle at this user path. Both first install and upgrade work offline.

Since 2026-12-25 the staged copy does not inherit the quarantine of the ZIP
(`ditto --noqtn`). A browser that arrived through a web download hands its
quarantine to the embedded ZIP, and a companion that inherited it ran
translocated from a new path at each launch. On the Mac where this was
traced, macOS then asked for Local Network access at every launch.

The change neither shortens the first launch of a new build nor takes
Gatekeeper out of it. Measured on that Mac with the first build that has the
change, Gatekeeper assessed the unquarantined companion at its first launch
as it had assessed the quarantined one (an online ticket lookup, no prompt),
and in both cases about 2.5 s passed before any of Athena's code ran. An
installation made before this change keeps its quarantine until a newer
Athena replaces it.

Since 2026-12-15 a CEF or fixture build with an equal timestamp is eligible
for replacement. A newer incompatible destination is preserved and the UI
asks for a browser update. Check again under the installer lock in case a
second installer won the race during shutdown. A running newer incompatible
companion also prevents the switch. Without a package, the developer
workflow below keeps its previous behavior. Since 2026-12-17 candidate
discovery skips unreadable or non-numeric versions. Replacement and
termination still require verifiable version ordering.

A browser built without the ZIP and its digest, such as a developer's Debug
build with `ATHENA_CANARY_TRIAL`, has no build to require and installs
nothing. It uses a running Athena Canary that passes the signing requirement,
wherever that runs from (Athena's own `./dev run` build, for one), else the
first verified installation, and reports a failure only when there is
neither. Since 2026-12-17 a signed browser marked `AthenaLocalPairedTrial`
always uses this discovery path. It ignores any bundled ZIP or digest so
a leftover release package cannot block launch or replace a developer's
local companion. Unmarked browsers still reject incomplete packages.

Before switching builds, Phi asks any running, signed older Athena Canary
(including a translocated copy) to quit and waits for it to exit. A refused
or timed-out quit defers installation until the next preparation. A previously
running companion is reopened even when automatic background startup is off.

Browser AI surfaces (chat sidebar, site memory and tab organization) and
Sidecar, Lexington and Kensington are on for a signed-in user in Cloud chat or
Athena mode. The browser publishes that value under the existing AI preference
in its process-local defaults domain, preserving the saved ordinary Canary
setting. Signing out or choosing Off closes open browser AI panels and
disables those extensions. Mirage remains enabled as the browser's web store
customizer. Athena mode runs the companion, resolves its engine socket, and
reaches the extensions as `athenaEnabled` in the native settings; Sidecar
reads it to show Athena's chat page instead of the cloud one. Leaving Athena
mode quits the companion and sets `athenaEnabled` to false; going to Cloud
chat keeps open panels and Sidecar goes back to the cloud page. Builds without
`ATHENA_CANARY_TRIAL` leave `athenaEnabled` out. Outside Athena mode nothing
local serves phi-memory or phi-agent, so in Cloud chat the trial also hides
the memory surfaces (`AISettings.memoryAvailable`: the Memory button and the
site memory menu) and sends `enableEmailProtection` as false, which stops
Kensington's mail guard instead of having it mark every message as not
checked (decided 2026-12-08). Lexington stays enabled; its phi-memory uplink
keeps buffering and retrying until Athena is back. A separate preference
controls background startup of Athena at browser launch or sign-in. Phi uses
Athena's login-item launch behavior to start its services with the main window
closed. If Athena is already running, Phi leaves its windows as they are.
Choose Open Athena in Settings to bring up the main window. Background startup
defaults to on in Athena mode. Athena owns its Runner, service updates
and chat UI.

In the trial, native settings include `athenaSidebarSession` only when
authenticated. This non-secret random UUID identifies a login generation,
not an account or a credential. It changes on a direct account switch,
sign-out and process restart, not token renewal or a Cloud chat/Athena mode
change. On sign-in, switch and sign-out the browser broadcasts
`athenaSidebarIdentityChanged` with payload `{}` to extensions. Delivery is
best effort, especially when disabling Sidecar. Sidecar must discard its
selection inbox on this event and check the current generation on use, even
after a worker restart. It owns any persisted drafts. Each window discards
old panel pages on sign-out or switch; a direct signed-in switch alone
[restores expanded panels on new chats](architecture/ai-chat-panel-undo-close.md#panel-record).

Guest sessions only open the browser. For a signed-in user in Athena mode,
the existing authenticated Service Broker client resolves the current account's
Athena engine data socket. The storage root is
`~/Library/Application Support/com.phibrowser.canary.athena/engine/<sanitized subject>`
and the short socket directory is `/tmp/phi-athena-<storage path hash>/sockets`.
Athena owns its private Runner control connection. Sentinel supervision and
AI-data export stay disabled. Browser data can still be exported.
The trial browser uses the Phi Sparkle menu and automatic checks. Package it
with `APPCAST_PATH=phi-athena-canary-nightly/appcast`. The trial checks its
dedicated feed even when regular Canary has a saved feed override. Browser
updates replace the full trial bundle, including its extensions and embedded
companion installer. The paired companion introduced on 2026-12-15 follows
the trial update cycle. Its independent appcast is unset. Only the daily
browser registers the trial extensions. Athena's private page and temporary
guests use the already authenticated Chromium image without registration.

Use `bash build-scripts/test-athena-installer.sh "/path/to/Phi Canary.app"`
to exercise extraction, signature checking and same-build reuse on a signed
trial containing a paired Athena ZIP. The check substitutes an isolated
destination, a fixed Canary identity and no running processes. It never
installs into the user's Applications folder or starts a companion.
Pass two additional paths, an older signed CEF Canary and a newer signed
QA sibling, to cover a refused quit, migration, mixed installations and
a competing installation. Quit responses are injected. The file copies,
code signature checks, extraction and atomic swaps are real.
With or without a browser, the check also unpacks a quarantined ZIP of its
own and requires the copy to carry no quarantine.
Trials shipped without the browser updater require one manual replacement.
The trial shares regular Canary's user data and credentials. At every launch it asks
a running Sentinel of regular Canary to quit, see
[The Sentinel of the replaced browser](#the-sentinel-of-the-replaced-browser). To switch back, first copy
`Contents/Resources/Switch to Regular Canary.command` out of the browser,
quit the trial apps, install a signed regular Canary with newer extensions,
then run that command. It points the four shared registrations at the regular
CRXs and opens the browser. The regular extensions carry their regular OTA URLs.

## Phi 3.0 RC with the release Athena

The RC (2026-12-23) is the trial above built as the release browser: `Phi.app`
with the release Athena, talking to production. `ATHENA_CANARY_TRIAL` keeps its
name and means "this browser runs Athena in place of Phi Sentinel".
`NIGHTLY_BUILD` selects which Athena, in
[`AthenaPairIdentity`](../Sources/Application/AthenaPairIdentity.swift):

| | Canary trial (`NIGHTLY_BUILD`) | RC (no `NIGHTLY_BUILD`) |
| --- | --- | --- |
| Browser | `Phi Canary.app`, `com.phibrowser.canary.Mac` | `Phi.app`, `com.phibrowser.Mac` |
| Companion | `Athena Canary.app`, `com.phibrowser.canary.athena` | `Athena.app`, `com.phibrowser.athena` |
| `AthenaChannel` | `canary` | `release` |
| Embedded package | `Contents/Resources/Athena Canary.zip` | `Contents/Resources/Athena.zip` |
| Installed at | `~/Applications/Athena Canary.app` | `~/Applications/Athena.app` |
| Engine root | `~/Library/Application Support/com.phibrowser.canary.athena/engine` | `~/Library/Application Support/com.phibrowser.athena/engine` |
| Page guest | `com.phibrowser.canary.Mac.page-guest` | `com.phibrowser.Mac.page-guest` |
| Update feed (`APPCAST_PATH`) | `phi-athena-canary-nightly/appcast` | `phi-rc/appcast` |
| Extensions | staging, external CRXs in `Default Apps` | production, embedded in the framework |
| Chromium framework branch | `phi-r158-athena-remote-cocoa` | `phi-r158-athena-rc` |
| Services | staging | production |

Each browser refuses the other channel's Athena: the installer checks its
bundle identifier and `AthenaChannel`, and
[peer authentication](#identity) admits only companions of the
browser's own channel. The other checks are the same for both. The digest key
stays `PhiAthenaPackageSHA256`.

Build scheme `PhiBrowser-release`, configuration `Release`, with

```sh
'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ATHENA_CANARY_TRIAL'
APPCAST_PATH=phi-rc/appcast
```

No Objective-C code reads `ATHENA_CANARY_TRIAL`: the RC starts Chromium like any
release.

Sidecar, Lexington, Kensington and Mirage are Chromium component extensions
inside the framework, as in Phi 2.x (decided 2026-12-24), so the framework must
come from `phi-r158-athena-rc`: `phi-r158-athena-remote-cocoa` with Athena's
production extensions in place of the 2.x ones. A framework from another branch
runs, but with extensions that do not know Athena. The app carries no CRXs, and
extensions change only with the framework. To update them, build the four CRXs

```sh
python3 build-scripts/build-athena-canary-extensions.py --env production \
    "$ATHENA_CHECKOUT" "$ATHENA_REVISION" "$EXTENSION_VERSION" "$STAGING/Default Apps"
```

then, in the Chromium tree on `phi-r158-athena-rc`, run this once per extension,
with that extension's `<extension ID>-<version>-<digest>.crx` from the output
(IDs in the script):

```sh
python3 tools/phi/generate_extension_grdp.py \
    <sidecar|lexington|kensington|mirage> <path to its .crx> --version "$EXTENSION_VERSION"
```

Set the four versions in `phi_version.json` at the root of the Chromium tree to
`$EXTENSION_VERSION` as well (and `chromium_version` to `chrome/VERSION`), then
commit as `chore: update phi extensions` and push to get a framework build.
chromium-builder copies the extension versions in the framework's metadata from
that file, not from the manifests, and the RC run summary shows them: a stale
file makes a correct framework look like it embeds the old extensions.
`tools/phi/generate_phi_version.py` writes the file, but it first downloads the
Phi 2.x extensions again, so do not run it on this branch.

`--env production` uses Athena's `ai-extension/deployment/env/prod`, the
`build:prod` scripts and `pack:crx --prod`. The signing keys, and so the
extension IDs, are those of staging. `SIDECAR_ATHENA_TRIAL=1` still asks for
Sidecar's full mode, which Athena honors in a production pack only since
2026-12-23: an older revision silently packs the basic Sidecar, without Athena's
chat page.

Differences from the trial at launch:

- The RC passes neither `--phi-no-embed-extensions` nor `--phi-ai-debug`, and
  registers no external CRXs. Phi's extensions stay hidden and locked as in any
  release. It does not override the highlight-link address with staging's.
- Help → Extension Info shows the extensions' versions; production names have no
  ` Athena` suffix. Chromium does not translate an embedded extension's name, so
  Kensington is listed as `__MSG_extension_name__`, as in 2.x.
- It looks for Athena in `~/Applications`, `/Applications` and beside itself, not
  in the first trials' `Phi Athena Canary Trial` directory.

The RC replaces a Phi 2.x in Applications and uses its user data, preferences and
sign-in. `PhiAthenaMode` is unset there, and the RC reads unset as Athena
(decided 2026-12-24): once someone is signed in, it installs and starts Athena in
the background, and the sidebar shows its chat. Someone who had turned AI off in
2.x gets Off instead: a saved `phiAIEnabled` of false. 2.x also saves false at
every launch as a guest, where nobody chose it, so the first launch of the RC
stores what it means as `PhiAthenaMode`: Athena for a guest, Off for anyone else
(`AthenaSettings.adoptSavedAIChoice`). Someone who left guest mode in 2.x and never
turned AI on there looks like someone who turned it off, and gets Off. The RC does
not change `phiAIEnabled`, so 2.x finds it as it was. A mode chosen in Settings →
Athena is kept, and choosing Athena there starts it. Signed out, the mode has no
effect: Athena is neither installed nor started.

To go back to 2.x, quit Phi and Athena and replace `Phi.app` with a signed 2.x.
Its own embedded extensions replace the RC's; there are no external
registrations to delete. Do not package `Switch to Regular Canary.command` in the RC: it only knows
Canary. Going back is not a supported path: 2.x opens user data that a newer
Chromium has written.

Run `bash build-scripts/test-athena-installer.sh "/path/to/Phi.app"` on a signed
RC; the script reads the flavor from the bundle identifier.

### The Sentinel of the replaced browser

This part holds for the RC and, since 2026-12-30, for the Canary nightly too:
`dev` builds one nightly, the one with Athena, and the nightly with Sentinel
updates to it (the Sentinel is then `com.phibrowser.canary.Sentinel`).

Phi Sentinel outlives the browser and refuses an ordinary quit while a Phi
with its bundle ID runs, which the RC and the nightly with Athena are. Nothing
else is sure to stop it. The RC replaces a 2.x by hand, with no updater. The
nightly with Sentinel asks it to quit only before an update that relaunches the
browser, waits 8 seconds and installs the update anyway; an update installed at
quit does not ask. Left running, it keeps its own Runner and database, and
Athena cannot copy an account's data out of a live database: the release Athena
does that by itself, Athena Canary through "Migrate from Phi Canary" in its
Dashboard, which refuses while Sentinel runs. So
at every launch, whatever the mode, the browser sends a running Sentinel of its
channel the request that a browser with Sentinel sends before an update
replaces it, and the first start of Athena waits for the exit, up to 60 seconds
(`SentinelHelper.stopReplacedSentinel`). A Sentinel that stays is not killed: it
ignores the request while it restores a backup, resets or erases an account's
data, Phi cannot see that from outside, and a kill could damage its data. Athena
is then neither installed nor started until the next launch of Phi, which asks
again. The log says so, and a notice in the browser window, or in Settings when it
is open, advises to wait, reopen Phi, and restart the Mac if it keeps happening.

A Runner does not notice that its Sentinel is gone, as after a crash, and goes on
with its services and the database. When Sentinel is gone, Phi finds such a Runner by
its `state/ipc/runner.pid` and the lock it holds, under Sentinel's data folder,
sends it SIGTERM, which is how Sentinel stops it, and waits up to 45 seconds. It
never kills the Runner, whose database server would live on. A Runner that stays
keeps Athena out in the same way.

When the shared token of the previous account cannot be cleared
(`containCredentialBoundaryFailure`), the browser asks a running Athena to quit, and
also sends that Sentinel the same request and waits up to 8 seconds for its exit,
as a browser with Sentinel does. A Sentinel that stays is logged as possibly still holding
the token.

Neither build carries a Sentinel, so Sentinel must not be opened again by hand.
On Canary that includes a regular Canary kept beside the nightly with Athena:
its Sentinel is asked to quit whenever the nightly with Athena starts.

## Experimental Athena user-tab handoff (2026-12-14)

The private direct channel accepts one attachment per verified current
Athena main executable connection. The route runs before extension
routing. Delegated connections, helpers, legacy identifiers and anonymous
peers cannot request a view. The page must already exist and be driven.
Only the focused user tab in a normal per-tab HTTP(S) host is supported.
The guest checks both the window and tab profile, the live Chromium target,
the user-assignable profile list and the original AppKit container.
Incognito, kiosk, agent Space, split, fullscreen, inspected and shared
content-surface windows are excluded. No tab is created or navigated.

- `agentSpace.athena.list` first asks the eligible signed driver to
  identify its attached targets on its own connection. Phi intersects
  this list with the live user-space drive registry. No eligible
  driver yields an empty list. Only a profile ID, target ID, display
  host and a short-lived choice ID are sent to the native picker.
  Choices are scoped to that connection, expire after 30 seconds and
  are consumed in one attempt. Phi rechecks the original tab object,
  target, profile, host, eligibility and live driver when selected.
- `agentSpace.athena.preview` requires that choice and binds the socket, target, profile, attachment
  UUID and one eligible driver. Its Mach service name must be
  `com.phibrowser.athena.view.<lowercase attachment UUID>`. The native
  client independently verifies widget attachment. A successful socket
  response only reports the browser's side.
- `agentSpace.athena.pauseAndDrain` requires the same identifiers, driver
  and service PIDs. It reclaims the tab before requesting the drain.
- `agentSpace.athena.resize` and `agentSpace.athena.return` require an
  acknowledged drain on that connection. Sizes are integer points in
  1 through 4096. Returning restores the original container's current
  content frame and requests focus. Disconnect or revocation detaches
  the remote view without activating a different window. The browser
  must never reinsert a stale view in a host that switched tabs.
- `agentSpace.athena.revoked` is terminal. Treat a lost connection,
  changed host, missing widget or unconfirmed drain as a failed transfer.

Phi applies the existing tab reclaim and asks the sole verified first-party
agent connection to drain its target. The challenge correlates a reply
on that exact socket. It carries no privilege on a different connection.
An acknowledgement is accepted only while the same tab, profile, driver,
requester and reclaim still exist. Unsupported drivers and ambiguous
owners cannot confirm a transfer. The existing reclaim can remain in
effect after an unsuccessful transfer. Hand back using the browser UI.
As of 2026-12-17, timeout, disconnect and return retire the preview
claim. The matching driver receives one release on the end of the
takeover. Its disconnect cancels that observation. Run
`bash Tests/AthenaHandoff/check.sh` for the isolated timeout and release
checks. Ending a lease releases its hidden page and floating inspector
even when the host has switched to another page.

Direct Sentinel agents retain the existing first-party predicate. For
an Athena-owned driver, the connection also needs a live audit-token
match for the signed bundled Node executable, the expected phi-agent
component argument, the signed bundled Runner as its direct parent and
the same verified Athena main process as that Runner's parent. The app
cross-checks both PIDs with the current supervisor over its owned host
socket. The TCP or WebSocket peer cannot assert its own eligibility.
The two PIDs identify processes and authorize nothing alone. A delegated
session or arbitrary companion-launched helper remains ineligible.

A joint signed-process test is required to verify the deployment's
actual ancestry and ownership. A failing check keeps controls blocked.

### Remote view peer identity (2026-12-14)

The same-channel signed browser and Athena each set a Developer ID process
requirement on the Mojo endpoint. The per-view service name travels on the
authenticated control channel. The receiver validates the selected tab and
profile separately. Treat a disconnected page as unavailable. A connected
pipe alone cannot prove a widget arrived.

The local signed sibling test uses the additional Swift and Objective-C
ATHENA_LIVE_QA build condition and a clean temporary directory. Its browser
opens the loopback document first and returns it to the same container on
detach. The test has no agent or user profile. See Athena mac/docs/phi-ownership.md.

The ATHENA_LIVE_QA transport fixture publishes its own private socket under
the temporary guest root and skips the ordinary sweep of other browser
socket directories. The signed host must see an empty list and a rejected
unbound preview. The guest stops this listener before exit. Ordinary
document guests do not start this listener.

### Shared compositor transfer (2026-12-14)

The signed sibling at Chromium `0af084174ff0` supports individual paired
views on a shared PhiContentSurface. An older runtime without the capability
is rejected for that layout. Reserve the direct, visible tab view with
WebContentHostView.beginRemotePresentation before attaching it. Detach
inside the lease. The active lease excludes the view from local placement.
It cannot remount it after a replacement or move. The browser compositor
must give this page its own layer tree even after a renderer replacement.
Other pages keep the shared surface. Never move the window compositor.
The named QA check confirmed a non-nil shared surface, visible remote page,
one document, preserved draft and scroll, original viewport after return
and a clean guest exit. Multi-window and stale-target acceptance remain
separate release checks.

### Driven live tab ownership (2026-12-14)

A new tab from makeTab(fromBridgeInfo:windowId:) carries a window ID and
can have no stored profile. Authenticate its profile against the current
Chromium profile list, the window's profile, the tab's window identifier
and membership of that exact object in the visible window's tabs.
Any explicit conflicting tab profile still vetoes selection. Reading
the bridge synchronously avoids relying on a potentially empty cached
list in a fresh process. Never persist names or start sync to make a
target eligible.

The signed offline driver exercise passed with both compositor modes.
It requires a real supervised signed Nikai process, checks that the
browser itself observed the drive, rejects ungranted selection, transfers
one already-loaded local page, verifies refusal after takeover and returns
the same document. It uses a temporary user data directory.

### Disposable process lifetime (2026-12-14)

Two page guests outlived a failed three-view fixture. Watch the validated
parent before entering Chromium. After its exit allow two seconds for
normal teardown before leaving a still orphaned process without invoking
global destructors on the dispatch worker. This is restricted to the
disposable guest and local live check. The ordinary user browser never
uses it. Terminating the signed QA host during two-page startup left
neither guest running after five seconds. This test does not distinguish
pipe cleanup from the process observer or explain the original timeout.

## Athena sidebar pages (2026-12-15)

The direct Athena main executable role can request a new ordinary browser
tab from the native sidebar. It uses one verified socket per attachment.
The existing driven-tab protocol above still requires its driver, profile
and drain checks. Sidebar requests cannot name existing browser targets,
inspect another page, read cookies, execute scripts or send agent commands.

The Space catalog returns the Space ID and name, the bound profile ID and
display name, and the Space's mode. A profile can back multiple Spaces.
The native selector must preserve the exact Space ID. Opening requires
that ID, the expected profile and mode, an attachment UUID, its derived
service name, an HTTP(S) URL and bounded dimensions. Only the current
account's active store can admit pages. A removed Space, reassigned
profile or switched store invalidates the attachment.

An independent Space window slot takes the selected Space as its initial
session. The hidden Chromium Browser must report the requested profile and
browser type before navigation. The registered window and browser state
must agree with the original Space and slot to attach. Each tab owns an
independent native view lease. Opening expires after ten seconds. Up to
32 connections may be opening or attached.

Regular mode uses the selected Space's profile. Existing Incognito Spaces
use the named Incognito Space off-the-record context. Standalone private
windows have no equivalent Space binding. Temporary mode is unavailable.
A shadow browser's unique temporary context has no regular window or view
lease to return to the user. Do not substitute another mode.

The same socket and UUID authorize info, resize, navigate, back, forward,
reload, stop, close, takeOver, handBackToAgent and return. Each operation rechecks the
original window, tab, profile, Space, target and native presentation.
Return restores the existing view and activates its browser window.
Disconnect ends the lease. A replacement focused tab is never a command
target. Do not log URLs, page titles or profile details.

Since 2026-12-15 the sidebar retains its attachment when an agent begins
driving the tab. Invalidating it previously closed the tab on the next
observer tick. Metadata includes the integer `tabId` and boolean
`agentDriven`. Poll `info` on the owning connection, including while
parked. While driven, navigation commands on an attached page return
current metadata without changing the page. Athena must shield local
input because Phi's native mask and control pill stay in the browser
window. Returning a tab preserves its driver and leaves focus with the
mask. A sidebar target cannot also be selected for a driven-tab preview.

`agentSpace.athena.browser.takeOver` accepts only `attachmentId` and
uses the same user reclaim as Phi's control pill. A late click after the
agent stops returns current metadata without installing a new hold.
When the user has control and a driver remains attached, `agentReclaimed`
is true and `agentDriven` is false. To resume that driver, send
`agentSpace.athena.browser.handBackToAgent` with only `attachmentId`.
Phi uses its native hand-back action to unblock browser commands and
restore the drive mask. If the driver disconnects during a user takeover,
the browser continues refusing new commands for the remainder of its
existing reclaim window. Both `agentReclaimed` and
`agentAwaitingAuthorization` report true. An explicit hand-back then
clears the refusal without inventing a running driver. Repeated clicks
afterward only return metadata.

Run `build-scripts/test-athena-sidebar.sh` for isolated protocol and
ownership checks. The fixture substitutes the socket, profile list,
browser, native views and driver registry. It never opens a real profile.
Verify signing, simultaneous rendering and return with the paired
isolated QA process before enabling this path for production.

On 2026-12-15 the signed isolated Space test created a focused Chromium
tab and loaded its page, but the view had neither a window nor an AppKit
container. A never-shown window can skip the appearance callback that
installs the focused-tab observer. The sidebar now runs the existing
minimized-window content mount once for such a tab, lays out its native
session and waits for the view to belong to that exact window. This step
never orders the shell on screen. The isolated fixture starts unmounted
and requires one preparation per session.

### Switching sidebar tabs (2026-12-15)

With the signed 158.0.8127.127 runtime, opening a second remote widget
disconnected the first widget even though the original Space, tab, view,
window, target and presentation lease all still matched. Park the current
page before attaching another. Parking returns its view to the hidden
Space session without activation. Keep the original tab and verified
socket alive. While parked, allow info, takeOver, handBackToAgent,
return, close, another park and resume. Resume requires a new one-use rendezvous UUID and bounds. The
public attachment ID stays the same throughout. Both observation and
resume verify the original target, view, container, window, slot, Space,
and profile. The offline suite exercises
multiple transitions, repeated and cross-session service names, command
rejection while parked and closing a parked page.

### New Incognito Space (2026-12-15)

The sidebar catalog reports canCreateIncognito separately from whether
an Incognito Space already exists. On an explicit user request the same
authenticated connection sends createIncognito with an empty object.
The result is one complete Space row. Open that exact row on that
connection. The Space, profile and active account store are verified
again before creating the Browser. Another sidebar socket cannot claim a
pending Space. Cancel by disconnecting. The registry may discard only its
new descriptor while no slot has selected it, started a spawn or acquired
a window. After a successful spawn the regular Incognito Space lifecycle
applies, including on return to Phi. All Incognito Spaces share their
named off-the-record context. Creating a new one does not clear or fork
the private session.

### Observing a lent tab in both windows (2026-12-15)

The Phi Chromium change at `2ac6629594f5` supplies the current main
widget's compositor output to a second local display tree through
`phiObservationLayerForPage:viewport:`. The original carrier stays
hidden. Its parent checks the current lease, view, window and membership
before providing any display layer. Chromium owns the frame resources.
There is no layer ID in the external control protocol. An older framework
does not ask for this target.

The observation layer has no event handlers, focus or accessibility tree.
Athena still owns the only remote widget, with page input blocked until
takeover. The Phi window's existing agent controls remain in place. The
observer scales the one active viewport to fit the original host, preserving
the aspect ratio. It does not negotiate a second page size. Revocation,
removal or return detaches the observer before the local carrier can
resume input.

### Background browser presentation (2026-12-15)

Athena may start the matching installed daily browser as a direct child
with only `--athena-background`. The executable verifies the same-channel
signed parent before normal startup. Untrusted, duplicate or conflicting
arguments fail closed. The daily profile and its process singleton remain
in use. Chromium receives `--no-startup-window` to suppress a second
window even if a racing launch is forwarded to the singleton. The agent
socket remains the normal profile's `CDPAgentSocket` pointer.

Document and background launches use an accessory app that cannot
activate itself. Reopening a background daily browser or handing a page back
restores the regular activation policy. Since 2026-12-17, ordinary external web and file opens also promote
a hidden daily browser after handling authentication callbacks. Disposable
roles keep their own store and skip shared account restore pointers,
import markers and default Space changes. Chromium f37025ac7cc2 excludes
private hosts from default tab restoration, URL and extension routing.
Hidden daily browsers quit gracefully if the parent exits. Sparkle starts only after promotion.
Each sidebar session keeps its own shell hidden even when the daily browser
already has a foreground window. Only an explicit return releases that
session's visibility restriction.
If a person quits Phi while Athena still owns ordinary sidebar pages, Phi asks
for confirmation before Chromium begins tearing down its windows. Choosing to
keep Phi open preserves those live pages. Since 2026-12-21,
`applicationWillTerminate` sends `agentSpace.athena.browser.quitting` with
an empty object on each authenticated sidebar socket that requested Spaces.
That connection survives removal of its tab model. Waiting until termination
keeps a cancelled quit or a refused beforeunload from closing tabs in Athena.
The socket queues share a 100 ms write deadline before listener shutdown.
Athena closes the corresponding tabs. A crash, lost connection or older
peer without this event keeps the previous disconnected state instead.
The warning can block command handling longer than a poll deadline.
Since 2026-12-21 a `spaces` request with `supportsQuitPrompt: true` in
its outer envelope opts into `quitPrompt` and `quitPromptEnded` events
on that sidebar socket. They bracket the decision so Athena can suspend
the timer without losing the final quit event. Older clients skip this
exchange. The disposable signed check holds the decision for six seconds.
Idle Athena does not relaunch Phi. A new link, a new sidebar tab or an
explicit agent open can start a fresh hidden browser. Since 2026-12-20,
Phi checks whether the requested activation policy is already in effect.
AppKit can reject redundant requests at startup and on user reopen. A
reopen restores a regular window and leaves private sidebar hosts alone.
The warning excludes Page Guest
documents because they have their own process and lifecycle. A paired update
drains Athena first and skips the ordinary quit warning, so the companion and
its Framework restart together. Before closing any windows, Chromium asks
its bridge delegate, `PhiChromiumCoordinator`, to hold the quit. The coordinator
forwards the request synchronously to `AppController`, which owns the update.
Chromium can exit without calling AppKit's `applicationShouldTerminate`.
When both paths request a quit, they share one attempt to stop Athena.
Each held request receives a reply. A refusal or timeout keeps the windows
open, resumes layout persistence and lets the user try again. If the update
is cancelled after Athena accepted the quit, Phi waits for the exit before
asking Athena to resume.

For isolated signed QA builds with `ATHENA_LIVE_QA`, the verified parent
can append `--user-data-dir=/absolute/AthenaPage-…/profile` to the
background switch. The working directory must match the profile's parent
and the profile must be new. This fixture admits the signed parent and
its authorized driver on a private socket, skipping normal account and
update startup.
Use that fixture to check focus, window visibility, keyboard input and
handback without opening the user's profile.

### Sending an existing page and opening related tabs (2026-12-15)

The signed Athena app registers one `agentSpace.athena.browser.watch`
connection per browser. The browser's control pill can then offer its
own focused user tab to that process. The `offer` event carries a UUID
valid for 15 seconds. A fresh connection from the same app process can
use `accept` with that UUID, its attachment ID, service name and bounds.
Phi checks the original store, Space, profile, tab object, window and
Chromium target. Closing the sidebar releases a borrowed view and keeps
the user's original tab and driver in Phi. A borrowed tab never enters the
ordinary cleanup path for a newly created disposable sidebar tab.

Opening and accepting support `parked: true` to keep the tab in its own
browser until Athena requests the widget. The initial URL for a new tab
can also be `about:blank`. Other navigation requests still require HTTP
or HTTPS. Metadata includes the browser window ID and the Space's RGB
theme color. Identity follows the tab through navigation.

A verified Nikai service can request `openRelated` with a parent tab ID
and URL. For a sidebar parent Phi sends the request to the signed watcher
and waits up to 12 seconds for a matching `open` on a fresh connection.
The request ID is single-use, scoped to that watcher, parent, store,
profile, Space and URL. Returning the child tab ID requires attachment
and a second parent check. For a normal tab the reply describes its
existing window and Space. Unknown or reclaimed parents fail closed.
A foreground link created by Chromium in the same window can also offer
its own tab with its original opener ID. A child that never acquires a
focused native view cannot be offered this way. Correlate offer, request,
tab and window IDs in the browser logs without recording page content.

### Hiding a lent browser tab (2026-12-15)

After acceptance the sidebar binds the original page to a private,
offscreen AppKit carrier. Chromium keeps the same WebContents, tab ID,
window ID and drive session. A Chromium window transfer would notify
`tabWillDetach` and remove the drive record. Keeping the old host in
the visible content area would expose the page and let a local tab switch
invalidate its remote attachment.

The normal tab strip and sidebar omit lent tabs while preserving their
place in the canonical order. The agent inventory still includes them.
Since 2026-12-17, lending a tab keeps the source shell available to
its other Spaces. Phi selects the next local tab, then the previous
one. If all remaining tabs are lent, even after a sibling closes,
it requests one foreground New Tab in the exact original window after
Chromium finishes its current mutation. A private sidebar host never
receives that fallback. Returning the loan preserves the New Tab because
the user may already have navigated it. Group moves translate visible
insertion positions back to the full order before splicing.
Parking and resuming are independent of local selection. Explicit return
activates the original tab. Disconnect restores the row without changing
the current selection.
All paths release the original page without closing it or navigating.

The isolated sidebar suite covers single and multiple tab loans, a local
switch during a remote lease, parking, resuming, explicit return and
socket loss. Verify actual view reparenting, painting and the visible
window list separately on a signed pair.

### Inspecting an attached page (2026-12-15)

Chromium's View Source creates another foreground tab and docked
DevTools adds a second view to the page host. Either operation previously
invalidated the sidebar attachment. For an active sidebar tab, Phi now
presents these browser-created views in independent native panels.
It leaves the original page, its remote lease and input ownership intact.

A source panel requires the same window, exactly one current attachment
for the complete HTTP(S) URL and a matching opener when Chromium provides
one. It shows the WebContents Chromium created, preserving its original
navigation entry and cache isolation. Only the matching tab and window
may receive DevTools callbacks. While Phi presents the inspector separately,
its layout callbacks cannot resize or hide the remote page. Closing a
panel must never toggle DevTools on a different tab.

These panels grant no new sidebar URL schemes or commands. The offline
sidebar suite checks identity mismatches, unsafe schemes, parked pages
and the normal navigation boundary. On a signed pair, verify source and
inspection from the actual context menu, close each panel and verify the
original widget still responds without changing its target ID.

### Routing the page context menu (2026-12-15)

Chromium posts `PhiPageContextMenuRequest` synchronously on the main thread
when a page leaves its default context menu to the browser. Phi claims it
only for a uniquely matched hosted page and its live attachment. This
keeps the menu off the hidden browser window. A driven page suppresses
the menu entirely. Normal browser tabs keep Chromium's menu.

Only the attachment's own socket receives
`agentSpace.athena.browser.contextMenu`. The event carries the attachment
and menu UUIDs, top-left content coordinates, offered commands, edit and
selection flags, and optional HTTP(S) URLs and bounded link text.
Selection text and native callbacks stay in the browser process.

The same socket can send `contextMenuAction` with `attachmentId`, `menuId`
and `command` once within 30 seconds. A new menu, navigation, loading or
drive transition, parking or detachment invalidates the previous request.
Phi dispatches only offered editing, copy and save commands. Chromium
checks the command again before execution. For a local Athena action,
`consume` validates the menu and releases the native callback with
`cancel`. Athena must wait for `menuPerformed: true` before proceeding.
An explicit `cancel` returns false.

The isolated suite exercises synchronous notification delivery with
simulated views, sockets and callbacks. On a signed pair, verify the
clipboard or saved file directly. A successful dispatch alone cannot
confirm that Chromium completed the operation.

### File panels in a hosted tab

A hidden window cannot present a visible sheet. Since 2026-12-15
the Mac file dialog bridge synchronously posts `PhiPageFilePanelRequest`
before presenting the system panel. Phi opts in only for a matching
hosted sidebar window, authenticated foreground peer and user-controlled
tab. Unmatched browser windows continue down the normal presentation path.
A rejected request is cancelled. The panel runs independently and its
completion rechecks the same live host and tab before Chromium receives a
selection. Navigation, a change of driver, parking or releasing the tab
invalidates the panel. Chromium owns the delegate, file filters and
download, and no filenames or cookies cross the sidebar socket.

### Document guest lifecycle and launch roles (2026-12-16)

After native startup verifies the parent, profile and any inherited port,
`ApplicationState.launchRole` supplies a single `AthenaLaunchRole` to the
app delegate, Chromium coordinator and agent listener. Keep admission in
`main.m`. A background daily browser needs its normal account even when
hidden. A document guest must remain hidden. It must not change the daily Guest
choice.

The coordinator installs quit observation before dispatching
`AthenaPageGuest` startup. `AthenaPageCommand` checks the pipe framing,
document URLs and message limits. `AthenaPagePool` owns the inherited
connection, attached documents and outstanding replies. Closing a page
cancels its requests before releasing the view, so a late reply cannot
reach a replacement document.

Run `bash build-scripts/test-athena-page-pool.sh` to compile the production
command and pool files against the bridge header and exercise them with
a substitute browser. It also checks production and QA launch policies
and the Stable and Canary peer identifiers in local test bundles. Verify
actual signed parent admission and activation with a paired build.

### Embedded browser ownership (2026-12-16)

The direct channel authenticates the peer, checks its role and dispatches
the existing `agentSpace.athena.browser.*` operations. Its main-thread
`EmbeddedBrowserSession` owns one table of live attachments and pending
Space creation. Socket teardown removes the entry before cleanup. The
Agent drive registry remains authoritative for control and reclaim state.

* `SidebarCommand` validates the existing wire format. `EmbeddedTabTransfer`
  handles single-use offers, related tabs and return to the original Space.
* `SidebarTab` pins the source, store, Space, profile and live target. An
  opening tab can attach or start parked. A parked tab can reattach with
  a fresh service. Finishing releases the host and invalidates pending
  UI before invoking callbacks. A finished tab cannot attach again.
* `EmbeddedTabHost` owns the native lease shared by the preview and sidebar
  flows. A borrowed page returns to its original owner even on disconnect.
  The process role determines the lifetime of a returned hosted browser.
* `EmbeddedPresentation` observes Chromium menu and file-panel requests.
  Only the current hosted tab can resolve them. Changes to navigation,
  loading or drive ownership cancel pending UI. A queued file panel is
  rechecked against the live connection and host before activation.

Run `bash build-scripts/test-athena-sidebar.sh` to compile the production
session, transfer, presentation and command files directly. The fixture
supplies the browser, connection, AppKit and native lease boundary.
Use a signed pair to check actual Cocoa presentation and renderer input.

## Browser session ownership (2026-12-16)

A normal Space supplies its existing profile to a dedicated sidebar
window. Creation requires the optional `createAthenaSidebar(profileId:)`
bridge from 583eebe98266. An older framework must refuse the request
instead of silently creating a restorable window. The private window
stays in the lifecycle registry so disconnect and teardown can find it.
It contributes no window map, reopening occupancy or default routing
destination. Chromium omits it from session and recently closed records.
A successful explicit return promotes the same Browser once, starts
session tracking and rebuilds the navigation record. Incognito hosts use
their off-the-record profile throughout.

Since 2026-12-17, incognito sidebar windows require the companion
`createIncognitoAthenaSidebar()` bridge. Both creation paths mark a
private browser. Both clear that marker on return. Incognito never
enrolls in session restore. A private slot cannot activate another
Space. Deletion and profile changes retire its old window after normal
user slots settle, without persisting a fallback Space for the host.

An attachment pins the original tab across focus changes. A foreground
insertion outside the child-offer flow must leave the active surface
mounted. After Chromium finishes the insertion, the client requests a
same-profile move for the unclaimed tab. If disconnect wins the race,
preserve the remaining tabs by returning the host before closing only the
owned tab. A child that has already closed can still leave an empty host,
so even a missing tab takes part in the last-release decision.

Retire the hidden Browser on last release. Closing only the last tab can
seed a new blank tab in the same shell. If two live attachments share
a shell, close only the owned tab and refuse whole-window promotion
until its sibling is gone. A loan from an ordinary Phi window leaves the
original restorable. Keep grouped, pinned, database-bound and split tabs
in Phi so a single-page transfer cannot split a layout or orphan a binding.

For the signed regression, see Athena's `mac/docs/phi-driver-qa.md`.
The relaunch fixture accepts only its signed test parent and a disposable
directory. No persisted user record can establish ownership of a window
created by a build predating these rules. Do not purge windows based on
their URL, blank contents or visibility.
