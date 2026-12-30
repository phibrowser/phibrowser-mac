# Open-source build

Last updated: 2026-12-27

The `PhiBrowser-OpenSource` scheme builds the existing `PhiBrowser` target with
the `OpenSource` build configuration. It is not a separate application target.
This keeps target membership shared while applying the open-source capability
boundary at compile time and validating the final app bundle after linking.

## What a builder needs

The open-source build uses the Phi data core like every other build (`docs/phi-data-core.md`, "The open-source
build"). A builder needs, besides this repository:

- The core at the sibling path `../phi-data-core`: `sh scripts/download_phi_data_core.sh`
  clones the tag of the public repository `https://github.com/phibrowser/phi-data-core`
  that `PackageCollection/PhiDataCore.pin.json` names, fetches the release's prebuilt
  `PhiCore.xcframework`, verifies it against the pinned SHA-256 and runs the pin check
  (`docs/phi-data-core.md`, "Dependency"). No Rust toolchain is needed.
- The pin check, `python3 scripts/check_phi_data_core.py`, which the app target also runs
  as its first build phase. It fails when the binary is missing, was built from a tree
  with uncommitted changes, or differs from the pin.

The core is public since 2026-12-07 under the Apache License 2.0. While the pin is a source
pin (`source_only: true`) of a commit that has no release yet, the script cannot install it
(`docs/phi-data-core.md`, "Dependency").

## `PHI_OSS_BUILD`

`Configs/OpenSource.xcconfig` defines the build setting and forwards it to the
Swift compiler:

```xcconfig
PHI_OSS_BUILD = YES
SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) PHI_OSS_BUILD
GCC_PREPROCESSOR_DEFINITIONS = $(inherited) PHI_OSS_BUILD=1
```

The setting has two purposes:

- Swift and Objective-C code use `#if PHI_OSS_BUILD` and
  `#if !PHI_OSS_BUILD` to include or exclude behavior at compile time.
- Xcode exposes the build setting to build phases as the
  `PHI_OSS_BUILD` environment variable. The `Prune OpenSource Build` phase
  runs only when its value is `YES`.

`PHI_OSS_BUILD` is not a runtime preference and must not be added to
`PhiBrowser-Info.plist`. Code should not attempt to read it from the app bundle.
Official configurations do not define the condition, so their existing
behavior follows the `#else` or `#if !PHI_OSS_BUILD` branches.

The configuration also adds `Sparkle.framework` to
`EXCLUDED_SOURCE_FILE_NAMES`. This is an input-level exclusion; the compile
guards and final-product checks below remain the authoritative Sparkle
boundary.

## Capability changes

The flag currently changes these parts of the application:

| Area | Open-source behavior |
| --- | --- |
| Application identity | The product uses `com.phibrowser.opensource.Mac`, giving it separate preferences, Application Support, and Chromium user-data storage from Canary and public builds. |
| Updates | Sparkle imports, updater state, initialization, update windows, update reminders, and the **Check for Update** menu item are compiled out. |
| Authentication | `PhiBuildCapabilities.supportsAuthentication` is `false`. The application remains in Guest mode, Chromium may open without a login, Dock reopen does not show the login window, account information is unavailable, and token requests return an empty value. |
| AI | `PhiBuildCapabilities.supportsAI` is `false`. The AI preference always reads as disabled, the master switch and dependent settings are disabled, and Chromium is instructed not to enable Phi AI extensions. |
| Account settings | Only the default-browser section is added to the Account settings pane. Profile, sign-in, guest sign-in notice, sharing, and account controls are omitted. |
| Sentinel | The authenticated Sentinel lifecycle and telemetry publisher are not started, and any bundled Sentinel login item is removed from the final product. |
| Chromium telemetry | Metrics reporting is set to off by default after Chromium initializes. |
| Native crash reporting | `SentryService.setup()` is compiled out, and the Sentry framework is removed from the final app bundle. |
| Product analytics | PostHog setup and its launch-time snapshot are compiled out, and the PostHog resource bundle is removed from the final app bundle. |
| Phi data | The same data core as every build, always the guest's store, which never syncs: the build mounts no account's store (`DataCoreAdmission.admits`), its endpoint has no host and no token, and nothing starts the core's sync. The legacy store's paths that this build used before 2026-11-20 are gone. |

The flag defines startup and capability behavior; it does not promise that
every source reference to an unavailable SDK is absent. Artifact requirements
are enforced separately by the pruning phase. It is also not a general network
kill switch. Any new feature that reaches a Phinomenon-hosted service must add
an explicit open-source build boundary and corresponding verification.

## `scripts/prune_open_source_build.sh`

The `Prune OpenSource Build` Xcode phase invokes this script after the app has
been linked and its frameworks and resources have been copied. The phase exits
immediately for any build where `PHI_OSS_BUILD` is not `YES`, including Canary
and public builds.

The script accepts one argument: the path to the built `.app`. It then:

1. Validates that the app, its `Contents/MacOS` directory, and its
   `Info.plist` exist, and that the bundle identifier is
   `com.phibrowser.opensource.Mac`.
2. Removes these non-open-source runtime components:
   - `Contents/Frameworks/Sparkle.framework`
   - `Contents/Frameworks/Sentry.framework`
   - `Contents/Resources/PostHog_PostHog.bundle`
   - any bundled Phi Sentinel login item
3. Verifies that the required `Phi Framework.framework` still exists and that
   an app executable has a load command for it.
4. Fails the build if Sparkle content, Sparkle load commands, Sparkle symbols,
   a Sentry load command, or a bundled Sentinel component remains.
5. Deletes and verifies the absence of the Sparkle `Info.plist` keys
   `SUAutomaticallyUpdate`, `SUEnableAutomaticChecks`, `SUFeedURL`,
   `SUPublicEDKey`, and `SUScheduledCheckInterval`.

The script is intentionally both a pruning step and a build-time regression
check. When another component must be excluded from the open-source product,
add its exact bundle path and an appropriate artifact assertion to this script.

Because the open-source scheme shares a target and Swift package graph with
official builds, package resolution may still fetch or build packages that the
open-source product does not use. The contract is about the produced app: it
must not contain or link the excluded runtime components. For Sparkle, the
script enforces this with bundle, `otool`, and `nm` checks.

## Verification

Build the `PhiBrowser-OpenSource` scheme and inspect the product, not only the
source or package graph:

```sh
xcodebuild build \
  -project Phi.xcodeproj \
  -scheme PhiBrowser-OpenSource \
  -destination 'platform=macOS' \
  -derivedDataPath build/DerivedData-OpenSource

oss_app=build/DerivedData-OpenSource/Build/Products/OpenSource/Phi.app

find "$oss_app" \( -iname '*sparkle*' -o -iname '*sentry*' -o -iname '*posthog*' \)
otool -L "$oss_app/Contents/MacOS/Phi"
nm -g "$oss_app/Contents/MacOS/Phi" | rg 'SPU|SUAppcast|Sparkle'
plutil -p "$oss_app/Contents/Info.plist" | rg 'SU(AutomaticallyUpdate|EnableAutomaticChecks|FeedURL|PublicEDKey|ScheduledCheckInterval)'
```

The `find`, Sparkle `nm`, and Sparkle plist searches should produce no output,
and `otool -L` should not contain Sparkle or Sentry. The build phase performs
the same critical checks and fails the build if those invariants are broken.

The release acceptance check must also launch a clean open-source build and
confirm through network capture that the default application state makes no
requests to `*.phibrowser.com`. Build Canary or the relevant official scheme
separately to confirm that its updater and other official-only components are
unchanged.

## Athena remote layer experiment (2026-12-14)

Build only in an isolated checkout with the matching r158 framework.
Add `'OTHER_SWIFT_FLAGS=$(inherited) -D PHI_LAYER_PROBE'` to the OpenSource
build command above. The normal app never enables this probe. Athena's
Debug renderer lab starts the test binary with a separate user data directory,
a local fixture URL and `--athena-layer-probe`. The guest uses per-tab
drawing to avoid sharing a whole Space. The lab samples Chromium's existing
CALayerHost contextId, a private implementation detail, and forwards only
basic input for the bound test page. This is for local experiments with
synthetic data only. Do not ship the flag or aim it at a user's profile.
The observed r158 page repainted in Athena even after the source window was
ordered out with background throttling disabled. The default configuration
could lose its drawing context on hide. See Athena's mac/docs/cef-plan.md
for the receiver, checks and limitations.

### Remote Cocoa for embedded views (2026-12-15)

Use a matched framework, browser and Athena that support ABI 1 of
`PhiEmbeddedViewBridgeProtocol`. The framework publishes the
`PhiEmbeddedViewBridge` class. The browser verifies the version, capabilities
and method encodings before transferring the inherited right and using
each returned handle. The former native lab and single-document loopback
protocols were removed to prevent launchers falling back to a weaker
document admission path. The layer probe above remains development-only.

From 2026-12-17 the browser uses the ABI 1 header with the optional
`PhiEmbeddedViewDevelopmentChat` capability (bit 3). Packaged documents
work with the earlier ABI 1 framework without that capability.
Keep `Sources/ChromiumBridge/phi_embedded_view_bridge.h` byte-identical to
`chrome/app_shim/phi_embedded_view_bridge.h` when updating this pin. Its
license is in `Vendor/Chromium-LICENSE.txt`. Import it through
`PhiEmbeddedViewClient.h` so the expected protocol has a private name.
Otherwise Objective-C can merge protocols across images and hide a type
mismatch. Both the framework class and protocol are still resolved at runtime.

Run this check with the Athena checkout and the public header from the
matching Chromium revision. The second argument enables byte comparison.

```sh
build-scripts/test-embedded-view-abi.sh "$ATHENA" "$CHROMIUM/chrome/app_shim/phi_embedded_view_bridge.h"
```

The check compiles Athena's preflight and host negotiation against a test
provider with Chromium's method encodings. It removes each marker in turn
to check coverage. It never loads a framework or starts a browser. A signed
runtime check is still needed for the assembled product.

A borrowed browser tab uses a separate named service. Both apps pin the
expected peer identifier from their own signed configuration. The framework
checks that the peer matches the local signing team and certificate category.
Stable and Canary identities cannot be interchanged. An OSS build cannot
borrow a signed browser tab. The signed live handoff fixture requires
`ATHENA_LIVE_QA` at compile time.

### Signed companion guest (2026-12-14)

A dedicated document guest authenticates its parent against the matching
signed Athena channel before using a new temporary profile. The OSS test
build still uses the pinned local development path. Do not reuse an
existing directory. At launch the page process initializes the Chromium
bridge without the normal login, sync, update and Agent startup sequence.
Keep the guest decision process-local. Do not persist guest mode as the
user's browser preference. The regular browser launch is unchanged.

### Reuse the mapped guest framework (2026-12-14)

Two signed QA page guests timed out without a document or remote widget.
Post-timeout samples showed each main thread idle in AppKit. Both samples
listed two images of the same Phi Framework UUID at different base
addresses. The executable's linked copy came from a relocated
`Phi Canary.app.bundle`, while the active `ChromeMain` was in the original
`Phi Canary.app`. The native bridge delegate is installed before entering
Chromium. A second framework instance can disconnect that delegate from
startup. The samples establish duplicate loading, not the delegate's state.

For disposable document guests and the compiled-in live QA role,
`ChromiumLauncher` resolves the mapped image from the bridge and view
provider classes. It reopens only that image with `RTLD_NOLOAD`, restricts
symbol lookup to it and checks that `ChromeMain` belongs to the same image.
A mismatched or missing provider fails with exit 53. The ordinary browser
keeps its existing launch path. Run `build-scripts/test-chromium-guest-image.sh`
for the isolated mapped-image test. Repeat concurrent signed page and
handoff checks after packaging. Confirm one framework image per process,
delivery of both documents and clean child termination.

### Shared disposable page guest (2026-12-15)

The production document guest requires both `--athena-page-guest` and
`--athena-multi-page`. It verifies its parent and fresh profile, waits up
to 20 seconds for a stable launch window, hides it and consumes one
inherited Mach right for all views. Each document uses a separate
WebContents outside the launch tab strip. Chromium owns navigation,
storage partitioning and Reader isolation.

Since 2026-12-15 the document guest uses an accessory application and
suppresses activation and local shell ordering. Chromium still creates a
bootstrap window for the session, which must stay offscreen throughout
startup, tab requests and reopen events. Only Athena presents and focuses
the Remote Cocoa widgets. The regular browser and signed live fixture retain normal AppKit
activation. The document guest skips main menu observers and the normal
update and account startup.

For a signed pair, check the guest PID's activation policy and onscreen
windows during startup and while entering text. The guest should have
neither a Dock tile nor an onscreen window. Verify the daily browser still activates and Chat accepts keyboard
input with Athena in front.

Each UTF-8 JSON line on stdin carries a lowercase document UUID in `id`
and an operation in `op`. Standard open, resize and close use up to 8192 bytes
including LF. Open specifies dimensions from 1 to 4096, a Reader boolean
and an approved `chrome-untrusted` URL. Chat and settings require Reader
off. Reader and its isolated player require Reader on. Only the player may
supply a `playerURL`, restricted to canonical YouTube or Bilibili embeds.
Up to 32 documents may be pending or attached. A pending close skips
creation. Invalid commands, duplicate active IDs and capacity violations
terminate the guest.

Since 2026-12-17 a separate development Chat open carries two extra
fields, `kind: "developmentChat"` and a nonempty UTF-8 `bootstrap` string
of at most 1 MiB. The encoded line uses the existing 44 MiB frame limit.
It requires `reader: false` and no player. Only literal `localhost`,
`127.0.0.1` or `[::1]` HTTP(S) addresses with an explicit canonical,
nondefault port are accepted. Paths and queries pass through to the
development server. Credentials and fragments are refused.

The browser verifies the Canary Athena parent at launch and checks the
Boolean `AthenaDevelopmentChat` in its code-signing metadata. A command
cannot enable it. The development selector also requires the framework
capability. An invalid development open with a fresh document ID or an
unsupported framework fails just that document, preserving other views.
Athena owns the listener identity check. Chromium owns navigation and
the document-scoped broker. Never expose the bootstrap on the network
or include it in logs.

On stdout a document state is attached, failed or closed. Terminal states
follow synchronous detachment. A `send` frame may precede attachment.
It includes the document ID, a fresh `requestID`, the method and base64
`data`. The host answers with `reply`, both IDs and base64 data or null
for failure. An `event` carries the document ID and base64 JSON. Never log
the frames. Resource replies may contain 32 MiB of raw bytes. Other data
is limited to 16 MiB. Encoded lines cannot exceed 44 MiB. A serial writer
keeps blocked stdout off the UI thread. At most 256 callbacks may be pending.
Replies for a closed document or a different ID are ignored. EOF cancels
callbacks, detaches remaining views and exits on the main thread.

Since 2026-12-15 the document pool observes Chromium's synchronous quit
and cancellation notifications before dispatching startup. During quit
Chromium closes the hidden shell before AppKit's termination delegate
runs. Suspend the watchdog while Chromium retires the documents so this
interval cannot cause exit 37. A cancelled quit restores checks. Unexpected
loss of a connected shell still exits 37.

Run `build-scripts/test-athena-page-pool.sh` to check the Objective-C ABI
and Swift pipe loop with a substitute launcher and native provider. A signed
build must separately verify concurrent painting, input, Reader isolation,
navigation policy and clean guest termination.

### Embedded recording identity (2026-12-15)

Configure the document pool with the signed host identifier before
transferring its inherited port. The desktop YouTube player requires
an HTTPS referrer based on the application bundle identifier. Chromium
1c641977 applies that identity only to the exact bound YouTube frame
under the unprivileged player. The article, its URL and user identifiers
are never used for the referrer. Other documents and providers retain
their original policy. A missing identity caused provider error 153.

### Signed paired Canary delivery (2026-12-16)

A locally signed Canary trial sets the Boolean `AthenaLocalPairedTrial`
in Phi's signed Info.plist. In `ATHENA_CANARY_TRIAL` builds this suppresses
Sparkle setup even if a trial feed remains configured. Local trials keep
the developer workflow for a separately signed QA companion and refuse
an embedded installer. No update preference is written to the shared Canary defaults.
The ordinary Canary and Stable update paths are unchanged.

The release builder rejects local trial markers and checks both app identities,
the trial feed and the companion's paired runtime settings. At companion
build time the builder compiles Athena's own `PhiNativeABI.swift` and loads
the signed browser's framework in a separate process to negotiate the
provider ABI and capabilities. The seal job rechecks the staged metadata.
The embedded ZIP digest protects archive integrity. A compatible framework
can change independently of the companion.

Run `bash build-scripts/test-athena-installer.sh` for isolated policy checks,
or pass a signed trial browser with its companion ZIP for an installation
and reuse test in a temporary directory.

### Signed document helper (2026-12-19)

A paired browser archive uses `build-scripts/build-page-guest.sh` with
the staged app path and signing identity before signing its outer bundle.
The helper is separate from the standalone open-source browser entry point.
It requires the nested-host framework layout and bundle overrides from
`phi-r158-athena-guest-helper`. The enclosing bundle owns Chromium resources,
its helper binaries and their Mach rendezvous namespace. The page host's
actual NSBundle keeps its own LaunchServices identity. Never put an escaping
framework symlink in the nested bundle. Strict signature checks reject it.

The document helper uses an accessory application and no startup window.
It admits a signed same-channel Athena parent, an inherited port and a fresh
private profile, then starts the document pool after AppKit launch. The
helper has no browser controller or updater. Its direct launch without an
inherited port must fail. Interactive tabs still belong to their original
browser process. Test both entry points with `build-scripts/test-athena-page-pool.sh`.

As of 2026-12-21, the signed Page Guest creates a fresh, owner-only
`AthenaPage-Guest/Crashpad` beside its profile and sets
`BREAKPAD_DUMP_LOCATION` in the guest process before entering Chromium.
On macOS, r158 reads this override in `ChromeCrashReporterClient::Create`.
Without it the guest shares the outer browser's crash database even with
a separate `--user-data-dir`. If the directory already exists or setup
fails, the guest refuses to launch. Athena removes this database with the
temporary profile, including any pending dumps.

For signed QA, check the guest handler's `--database` after Chat and Reader
load. Use a build without crash uploads. Capture the minidump before profile
cleanup and compare its process ID with the guest PID. Check that the ordinary
browser and host databases received no guest dump.

The nested app is displayed by macOS as `Athena Helper`, with the Athena icon
and Athena camera and microphone usage descriptions. Athena owns its
macOS notifications. The document guest must never ask for separate
notification permission.

On 2026-12-22, Canary 1129 still prompted on macOS 27.3 with
`--disable-notifications`. That switch disables the Web Notifications and
Push APIs. Chromium 158 also starts its native notification service when
it creates the macOS dispatcher, even before a page sends a notification.
Disable `NativeNotifications` and `SystemNotifications` in the document
guest's existing feature list. Keep the browser and Athena's own notification
settings unchanged.

To check a signed pair, quit Athena and reset notifications for the guest
in System Settings. The name can be Phi Page Guest or Athena Helper. Merely
turning off notifications can hide the first request. Open Athena again,
verify a new `com.phibrowser.canary.Mac.page-guest` process, and check
`usernoted` for that identifier during this launch. A permission request
fails the check even when Focus hides the banner. Use an unmodified 1129
guest as a positive control, reset its permission again before the candidate,
and run the signed Chat and Reader smoke check documented in Athena's
`mac/docs/phi-pages.md`.

### Sidebar browser ownership (2026-12-20)

Athena does not ship or launch a separate temporary browser. A sidebar page
must belong to an existing Phi Space or a newly created Phi Incognito Space.
The page guest is reserved for Athena's own Chat, Reader and settings pages.
This keeps profile cookies, handback and browser lifecycle owned by the normal
Phi process and avoids a second LaunchServices application identity.

### Paired updates (2026-12-19)

In the Athena Canary trial and the 3.0 RC, Sparkle can commit a download when
the browser quits, including a Dock quit. Track installation intent separately from
the download status. AppKit's final termination callback is insufficient
because Chromium can finish the process first. The application gates
forwarding to Chromium, serializes with companion installation, requests
normal termination of the verified companion and waits for its two nested
hosts to exit. Refusal or timeout must not result in a forced termination.

Only an Athena instance stopped by this sequence leaves a one-shot resume
request. A visible browser startup consumes it after the usual launch and
account checks. The existing opt-out is respected. In basic mode a previously
running independent Athena can resume without enabling the browser integration.
Local paired trials do not start an updater.

For an isolated Sparkle exercise, use a dedicated VM and test-only feed.
Verify both install on quit and interactive relaunch with a signed prior
version. Check the new version and the order of process registrations.
A successful download does not demonstrate either behavior.
