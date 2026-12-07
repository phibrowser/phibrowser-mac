# Data core import check

Last updated: 2026-12-07

The Phi data core (a Rust library with the Swift binding `PhiDataCore`) will
replace the native legacy store. Before that switch, official builds of this
development line check in the background whether the signed-in account's legacy
store would import into the core, and report the result through PostHog. The
check never imports: the legacy store, the account directory and everything the
app shows stay as they are, and the app keeps running on the legacy store. There
is no runtime switch between the stores.

The check is temporary. It goes when this line meets the core integration
branch, which replaces the legacy store and imports it for real.

## Build boundary

| Setting | Where | Effect |
| --- | --- | --- |
| `PHI_DATA_CORE_IMPORT_CHECK = YES` | `Configs/Release.xcconfig`, `Configs/Release-Canary.xcconfig`; `xcodebuild ... PHI_DATA_CORE_IMPORT_CHECK=YES` for another configuration | Compiles the check (Swift condition `PHI_DATA_CORE_IMPORT_CHECK`), runs the "Check Phi Data Core Pin" phase, needs the core checkout and the environment variable below |
| `PHI_DATA_CORE_IMPORT_CHECK = NO` (default) | `Configs/Shared.xcconfig` | `EXCLUDED_SOURCE_FILE_NAMES` drops `DataCoreLegacyExport.swift` and `DataCoreImportCheck*.swift`; no code names the core |
| `PHI_DATA_CORE_IMPORT_CHECK_ENABLED = NO` | `Configs/OpenSource.xcconfig` | The open-source build never has the check, even when it is asked for on the command line |

Debug and Debug-Canary do not set it, so an ordinary build needs no core. A
build without a PostHog configuration (every local build) compiles the check but
never starts it.

### Where the core comes from

`PackageCollection/Package.swift` is the one place that names the core: the
Swift binding of a `phi-data-core` checkout beside this one
(`../phi-data-core/bindings/swift`, with its built `PhiCore.xcframework`). The
manifest adds the package only when the build's environment holds
`PHI_DATA_CORE_IMPORT_CHECK=YES`. A build with the check needs both the
environment variable (the package) and the build setting (the code):

```sh
PHI_DATA_CORE_IMPORT_CHECK=YES xcodebuild build -scheme PhiBrowser-canary-release ...
PHI_DATA_CORE_IMPORT_CHECK=YES xcodebuild build -scheme PhiBrowser-canary \
  -configuration Debug-Canary PHI_DATA_CORE_IMPORT_CHECK=YES ...
```

Every other build, the open-source one included, resolves and links as before
and needs no checkout, even on a machine that has one. The switch is the
environment and not the checkout's presence because SwiftPM caches a manifest's
evaluation by its contents and environment: a manifest that tested the file
system kept its stale answer after the checkout was removed. A Release or
Release-Canary build without the environment variable fails with
`no such module 'PhiDataCore'`. Keep separate DerivedData directories for builds
with and without the check: a directory that built with the check fails a later
build without it ("Missing package product 'swift_PhiDataCore.PhiDataCore'"),
also after `xcodebuild -resolvePackageDependencies`.

`PackageCollection/PhiDataCore.pin.json` pins the core revision, ABI, schema
versions, compiler and crate versions. `scripts/check_phi_data_core.py` compares
the binary's manifest with the pin, and the build phase also requires
`DataCoreImportCheck.pinnedCoreRevision` to equal the pinned revision. The phase
does nothing in a build without the check. Its inputs come from
`scripts/data-core-pin-inputs-YES.xcfilelist` or the empty `-NO` list, so a build
without the check declares no file of the core.

How official builds
will obtain the library (a checksum-verified download like
`scripts/download_phi_framework.sh` is the likely end) is not decided; until then
the release tooling needs the checkout at the sibling path to build Release or
Release-Canary.

## What one check does

`DataCoreImportCheckDriver` takes the integration branch's import up to its
verification:

1. Seals the account's listed defaults (`defaults/account_defaults.plist`) and
   the device's listed defaults into the check's directory.
2. Discovers the legacy files, digests them and byte-copies them; it copies again
   until a copy's digest equals the digest taken just before it.
3. Opens the copy with the kept schema models (an older store migrates on the
   copy) and builds the export (`DataCoreLegacyExport`, unchanged from the
   integration branch).
4. Opens a core migration session on a control directory of its own, then
   begins, submits the manifest and chunks, builds the target and verifies it.
5. Aborts the attempt, closes the session and deletes its directory.

It never activates, mounts or writes a claim.

### Files

Everything the check creates lives in
`~/Library/Caches/<bundle ID>/data-core-import-check/<UUID>/`, outside the data
root that Time Machine snapshots and the user-data export copy. The directory
is deleted when the run ends, however it ends; directories left by a crash or
quit are removed at the next launch. The check does not write into the account
directory or the data root. In particular it never writes
`core-device-defaults.plist` (the integration branch's device-level seal), a
claim, a marker or an attempt. It reads no Keychain item, and the core's
migration session makes no network request.

## When it runs

`DataCoreImportCheckScheduler` starts from `AppController` in builds with the
check whose PostHog is configured. It follows the bound account:

- A check of a signed-in account starts 5 minutes after the account is bound, on
  a private serial queue at utility priority, one at a time. The guest's store
  and other accounts' directories are never checked.
- A sign-out, another account or the app's termination cancels the run. A
  cancelled run reports nothing and is tried again at a later bind.
- A run has a hard limit of 15 minutes, and a store counts as busy after six
  copies (waits of 5, 15, 30, 60 and 120 seconds).

| Condition | Result |
| --- | --- |
| PostHog flag `data-core-import-check` not enabled, unknown or not loaded | Not run, nothing reported or stored |
| Already reported for this account, app build and core revision | Not run |
| Guest data migration journal pending or unreadable | Not run; tried at a later bind |
| Legacy files over 512 MiB | Reported as `skipped`, `store_too_large` |
| Free space below four times the legacy files plus 1 GiB, or unknown | Reported as `skipped`, `low_disk_space` |
| The previous run of this check never finished (a crash) | Reported once as `interrupted`, not run again for this build |

The app's standard defaults hold one key, `phi.dataCoreImportCheck`: a random
salt, HMAC-SHA-256 digests of the reported (account, app build, core revision)
triples, and the digest of a run in progress. The account's identifier is never
stored. The exporter's closed lists do not name this key, so an import never
carries it.

The flag is the remote off switch. It is read without an exposure event, and
anything but an enabled flag keeps the check from running. It can target
`$app_namespace` (Canary first) and `$app_version`.

## The event

`data_core_import_check_finished` carries the outcome, counts by class and closed
tags. It carries no title, address, name, identifier, path or account. The
properties are listed in [Analytics](analytics.md#data-core-import-check). Users
who turned usage statistics off are reported anonymously, as for every native
event. Local log lines carry the same tags only.

## Where the check differs from the real import

| Point | Real import (integration branch) | Check |
| --- | --- | --- |
| Device defaults | `ensure` writes `core-device-defaults.plist` at the first start, trusted without a claim | The same values and trust in memory; an existing file is read as the real import reads it |
| Time of the defaults seal | The first start of a core build | The time of the check; the legacy app may change them later |
| The live store | Not open (the core build does not open it) | Open and written by the running app; repeated copies, or `store_busy` |
| The attempt | Resumes across launches with a marker; an unchanged hopeless source is not retried | One attempt per run; the export stays in memory |
| A copy that does not match | Abort and begin again within 64 steps | Copied again before `begin`, at most six times |
| Activation, claim, mount | Done | Never |
| Code | The integration branch's core and exporter at their revisions | The pinned core and this line's schema models |

When this line changes the legacy store's schema, the exporter, its property
inventory and the core must change in the same build, or every store reports
`source_unreadable`.

## Verification

`bash build-scripts/test-data-core-import-check.sh` runs the hostless suite
`Tests/DataCoreImportCheck` with the real core and synthetic legacy stores in
temporary directories. It needs the sibling core checkout and a swift-protobuf
1.38.1 checkout (`SWIFT_PROTOBUF_PATH`). Each test checks the event's exact
properties, that the data root is byte for byte unchanged, that the work root is
empty, and that the defaults gained only the check's key.
