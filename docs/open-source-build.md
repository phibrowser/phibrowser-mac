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

### Remote Cocoa variant (2026-12-14)

In the isolated checkout, use the arm64 Phi Framework from
`chromium-phibrowser` branch `phi-r158-athena-remote-cocoa` at `ca920c7248a2`.
The framework version alone cannot identify this build. The stock framework
has no `PhiNativeViewLab` entry point. Rebuild the OpenSource app with the
same Swift flag as above. Use Athena's Debug launcher with
`--check-native-click`, `--check-native-input` or `--native`.

The launcher starts a disposable process with `--athena-native-lab` and
`--athena-layer-probe`. The child takes the inherited Mach send right from
registered slot 2 before AppKit startup. The first local fixture tab creates
a synthetic session, then the guest attaches the second tab's WebContents
to Chromium's Remote Cocoa host. The chat variant skips the seed tab.
Only the initial local URL and bound tab are supported. The guest exits
on a tab or address change. No layer identifier or stdin event stream is
used on this path. The isolated process is the lifetime boundary.

The client must show its parent view after the widget arrives so Chromium
refreshes visibility. A hidden widget can accept first responder status
without receiving a click. The loopback click and cross-tab session tests
passed on r158. The experiment does not connect to a running user profile
or establish a production trust boundary.

### Returning a Remote Cocoa tab (2026-12-14)

Use the experimental arm64 framework at `00a15767b936` for the handoff
fixture. The original native input checks also run with this build.
Athena starts a disposable guest with a pipe for two fixed commands.
The take command changes the viewport to the sidebar size. Return calls
ViewsHostableDetach while retaining the application connection. The shell
must reinsert the local view into its old container and restore the current
container bounds. Reusing the attached view frame left a small page in
the corner. The automated test checks a new key in the restored browser
after confirming the existing draft and scroll offset survived. This lab
does not expose a listener or attach to a running personal browser.

### Dedicated page guest (2026-12-14)

The paired Athena build requires Chromium experiment `5fe456635f8c` or a
compatible build. This mode is separate from the interactive handoff lab.
Each trusted local document gets a fresh user-data directory and a distinct
guest launched with an inherited Mach right and a private input pipe.
No live profile selection or discovery is implemented in this mode.
The first line names the short-lived local page. Do not log it. Subsequent
lines carry bounds. The guest waits for a stable browser window and asks
for strict tab creation. It rejects a changed foreground tab or URL. These
checks do not replace a browser navigation policy or signed peer validation.

Close the pipe to end the guest. Do not call exit on the reader thread.
On December 14, fifteen OSS child crash reports had the same fault in
AcceleratedWidgetMac destruction during ViewsHostableDetach. A concurrent
worker was running exit handlers while the UI thread used the widget map.
The guest now detaches and exits on the main thread. The host keeps its
Mojo receiver alive until guest termination. Check child statuses and
DiagnosticReports as well as the host exit code.

### Trusted document admission (2026-12-14)

Use the framework at `88679aaa216c` or a compatible one. The first line of
the inherited pipe is now a per-endpoint 64-hex-digit navigation secret,
followed by the local document URL and bounded size messages. Never print
the pipe or put its contents in process arguments. The guest binds the
document before strict tab creation. The Chromium navigation throttle adds
X-Athena-Launch only for the assigned primary document. It cancels other
navigations and redirects in that guest and refuses popup creation.
A browser without the binding entry must fail preflight. The user-profile
handoff path must never be given a trusted document capability.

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

### Shared disposable page guest (2026-12-14)

Athena can append `--athena-multi-page` to `--athena-page-guest` and the
fresh profile arguments when both applications have the matching native
view pool ABI. Without this flag, the single-document and live check paths
retain their existing behavior. The guest verifies the same parent and
directory, waits up to 20 seconds for a stable launch window, hides it
and consumes one inherited Mach right for all views. Each document uses
its own Chromium view outside the launch tab strip. The framework owns
the navigation boundary, storage partition and Reader isolation.

Stdin carries one UTF-8 JSON object per line, up to 8192 bytes including
LF. Every command has an operation and a lowercase UUID. Open adds a
loopback endpoint URL, navigation secret, Reader boolean and dimensions
from 1 through 4096. Resize carries dimensions. Close needs only the
operation and ID. Never log the input. Up to 32 documents can be pending
or attached at once. Commands arriving during startup update the pending
set, so closing a pending document skips creation. An invalid command,
duplicate active ID or capacity violation ends the guest.

Stdout replies carry only the ID and state. An attached reply confirms
the native view connection. A failed or closed reply releases that ID
after any native view has been synchronously detached. A queued resize or
close after a failure is ignored. Athena closes stdin after the last
terminal reply. EOF detaches remaining views and releases the pool before
main-thread exit.

Run `build-scripts/test-athena-page-pool.sh` to type-check the Objective-C
boundary and exercise the Swift pipe loop with a substitute launcher and
native provider. A signed build must separately check concurrent painting,
input, Reader isolation, navigation policy and clean guest termination.

On 2026-12-15 the optional pool bridge began checking each Objective-C
method against the compiled provider protocol. This uses the current
architecture's BOOL encoding. Check the provider before consuming its
Mach right, the pool before opening a document and the returned page
before interacting with it. A rejected page is detached when its return
method is compatible. The isolated page-pool test now also exercises
separate provider, pool and page classes and incompatible parameter widths.
These checks concern the private v1 methods only and do not pin a Chromium
patch version or change the dedicated guest path.
