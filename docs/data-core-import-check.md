# Data core import check

Last updated: 2026-12-15

The Phi data core (a Rust library with the Swift binding `PhiDataCore`) will
replace the native legacy store. Before that switch, official builds of this
development line check in the background whether the signed-in account's legacy
store would import into the core, and report the result through PostHog. The
check never imports: the legacy store, the account directory and everything the
app shows stay as they are, and the app keeps running on the legacy store. There
is no runtime switch between the stores.

The check is temporary. It goes when this line meets the core integration
branch, which replaces the legacy store and imports it for real.

On the integration branch (`integration/phi-data-core`) no configuration
compiles the check: that branch imports the legacy store for real, so the check
would repeat the import and report from builds of another kind. Its files stay
in the tree as they are here; that branch's `Configs/Shared.xcconfig` pins
`PHI_DATA_CORE_IMPORT_CHECK_ENABLED` to `NO`, and its `docs/phi-data-core.md`
("The merge of the Mac dev line at `f7025995`") says what else differs.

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

What the release tooling needs today is under
[What an official build needs](#what-an-official-build-needs).

## What one check does

`DataCoreImportCheckDriver` takes the integration branch's import up to its
verification:

1. Seals the account's listed defaults (`defaults/account_defaults.plist`) and
   the device's listed defaults into the check's directory.
2. Discovers the legacy files, digests them and byte-copies them; it copies again
   until a copy's digest equals the digest taken just before it.
3. Opens the copy with the kept schema models (an older store migrates on the
   copy) and builds the export (`DataCoreLegacyExport`, the integration
   branch's exporter; see "Rows left out of the export").
4. Opens a core migration session on a control directory of its own, then
   begins, submits the manifest and chunks, builds the target and verifies it.
5. Aborts the attempt, closes the session and deletes its directory.

It never activates, mounts or writes a claim.

### Rows left out of the export

The exporter (`DataCoreLegacyExport.tabsForExport`) leaves out the empty hidden
bookmark roots that no legacy bookmark list can show. Exported, each would
refuse the whole store (`needs_repair`) with a core before ABI 1.70; a later core
leaves it out itself. A row is left out when all of these
hold:

1. It is a root folder as `LocalStore.bookmarkRoot` makes it: no parent, index
   0, the folder placeholder address, the Phi source, no override title. The
   title is not compared, because it is localized when the root is made.
2. It holds nothing and was never synced or edited: no children, no sync
   identity, no edit stamp, and a GUID that no other row has.
3. No Profile or Space names it as its bookmark root.
4. No bookmark list shows it. A Space's list selects the rows whose `profile`
   relationship is the Space's Profile and whose `spaceId` is the Space's ID,
   so the row is left out only when no Space has its `spaceId` together with
   the Profile of its relationship (or its relationship is empty).

| Leftover | How it arises | What the core answered |
| --- | --- | --- |
| The root of a Space under another Profile, beside the Space's real root | The Space moved to another Profile, or a window of another Profile (an agent's shadow window, a kiosk window) bound a bookmark list to the Space | `unplaced`, one per root |
| The hidden root of a Profile that no longer has a row | The user deleted the Profile. `deleteProfileRowCascadeThrowing` removes the Profile's row and its rows without a Space; the root is stamped with the default Space and stays, its relationship emptied | `dangling_reference`, `wrong_kind` and `unplaced`, one of each per root |
| A root of a Space that no longer exists | `bookmarkRoot(…createIfNeeded: true)` does not check that the Space exists (the import writers do); a bookmark list bound late to a Space whose deletion already ran (`createDefaultRootDir`) makes it | `unplaced` and `dangling_reference`, one of each per root |
| The root of a Profile whose row was deleted and created again | The deletion keeps the root, its relationship emptied; `profile(with:…createIfNeeded: true)` creates the Profile's row again without linking it | `unplaced` and `wrong_kind`, one of each per root |

What stays in the export and is judged by the core (which, since ABI 1.70, leaves
out what no legacy list shows): every root that
holds a bookmark or folder, was synced or edited, or is named by a Profile or
Space; an empty unlinked root that a Space's list does show (a duplicate root,
or the root of a Space that has not linked it yet, which the list shows as its
root); every Pin, Pin backup and URL rule (the core itself drops a deleted URL
rule of a Space that no longer exists when nothing is owed to the account, and
refuses it only while its deletion is still owed). Such a root cannot be filled by sync
or an import either: both write only into a Space that exists for the root's
Profile (`importTargetSpaceIsWritable`, and the sync landing's own check), and
they link the root they write into. So nothing a user can see or made is left
out. The store itself is never changed, and `rows_tab` counts the exported
rows.

The first Canary reports (builds 1075 to 1080) showed the first two patterns;
the second was found by reading the deletion's code, not a user's store. The
last two were found by reading the legacy code after later reports and are
reproduced in `Tests/DataCoreImportCheck` with synthetic stores.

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
- A sign-out, another account or the app's termination cancels the run, also
  while the check still decides whether to run (it reads the files' size and
  the free space). A cancelled run reports nothing, remembers nothing and is
  tried again at a later bind. A run looks for a cancellation between its
  steps and between the core's requests, not inside the read of the copied
  store or the export's assembly.
- A run has a hard limit of 15 minutes, and a store counts as busy after six
  copies (waits of 5, 15, 30, 60 and 120 seconds).

| Condition | Result |
| --- | --- |
| A release build, and the PostHog flag `data-core-import-check` not enabled, unknown or not loaded | Not run, nothing reported or stored |
| Already reported for this account, app build and core revision | Not run |
| Guest data migration journal (`Phi/guestDataMigration/pending.json`) present or unreadable; no journal is not pending | Not run; tried at a later bind |
| Legacy files over 512 MiB | Reported as `skipped`, `store_too_large` |
| The volume's available capacity (`volumeAvailableCapacity`, not the opportunistic figure) below four times the legacy files plus 1 GiB, or unknown | Reported as `skipped`, `low_disk_space` |
| The previous run of this check never finished (a crash) | Reported once as `interrupted`, not run again for this build |

The size limit and the free space are judged before a run and again during it:
the store belongs to the running app and may grow after the check began (the
user imports bookmarks). The driver asks at every discovery of the files and
once more just before each copy, with the files' size then and the volume's
free space then; a store that no longer passes is not copied, and the run ends
as the same `skipped` event. What stays is the moment between that last
measurement and the read of the files.

The app's standard defaults hold one key, `phi.dataCoreImportCheck`: a random
salt, HMAC-SHA-256 digests of the reported (account, app build, core revision)
triples, and the digest of a run in progress. The account's identifier is never
stored. The exporter's closed lists do not name this key, so an import never
carries it.

Release and Release-Canary both compile the check, and they differ in its
switch:

- The official Canary build (Release-Canary, the compilation condition
  `NIGHTLY_BUILD`) has no switch: the check runs for every signed-in account and
  the flag is never asked. Nothing remote turns it off there; a Canary build
  without it does.
- The release build, and any other build with the check (a Debug-Canary build
  made with `PHI_DATA_CORE_IMPORT_CHECK=YES`), runs it only while the PostHog
  flag `data-core-import-check` is enabled. The flag is read without an
  exposure event, and anything but an enabled flag keeps the check from
  running. Its targeting may bound the rollout by `$app_version`.

The rollout is Canary first and the release a week later: the first by the
Canary build itself, the second by enabling the flag.

## The event

`data_core_import_check_finished` carries the outcome, counts by class and closed
tags. It carries no title, address, name, identifier, path or account. The
properties are listed in [Analytics](analytics.md#data-core-import-check). Users
who turned usage statistics off are reported anonymously, as for every native
event. Local log lines carry the same tags only.

A run that reached the core's build step (`would_import`, `needs_repair`,
`would_not_mount`) also carries the core's refusal detail (core ABI 1.69):
`refusal_details`, one string `"<reason>:<record kind>:<count>"` per rule and
kind of record that the rule refused, sorted by reason and then record kind,
at most 64 entries, and `refusal_details_truncated`, true only when entries
were cut. A passed build reports an empty list, so a build with the detail can
be told from one without. The detail holds numbers only: the codes of
`MigrationRefusalReason` and `MigrationRecordKind` in `include/phi_host.proto`
of the pinned core (the reason table names each rule and its class) and a
count, never a record's content or identity. A code that a newer core adds is
reported by its number. For example `"9:8:1"` is one folder whose Space is
missing, and `"80:8:1"` one folder that no linked root reaches.

Since core ABI 1.70 the core imports a malformed store as this client shows it
instead of refusing it, and the run reports two more lists of numbers.
`dispositions` says what the import would change or leave out, one string
`"<reason>:<record kind>:<action>:<count>"` per entry: the action (codes of
`MigrationDispositionAction`) is 1 left out because this client did not show
it, 2 repaired, 3 sync bookkeeping dropped, 4 left out although shown, 5 a
pending deletion given up. `shown_differences` is the core's own comparison of
what this client shows, computed from the export by this client's selection
rules, with what the built target shows, one string
`"<surface>:<kind of difference>:<count>"`; it is empty when both show the
same and absent when no comparison was made. An entry of action 4 or a
difference is what to look at; neither stops an import.

The export also carries the device defaults `PhiAgentOnlyProfileIds` and
`PhiAgentFallbackProfileId` when the device holds them (as the exporter of the
integration branch does), so that the core's import keeps the agents'
Profiles on the device. Their values are Profile identifiers: they go only into
the export inside the check's work directory and count as rows in
`rows_default`. They never reach the event, the log or the local trigger's file
(`ImportCheckTests.testTheAgentProfileDefaultsAreExportedAndNeverReported`).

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

## Local testing

A DEBUG build with the check (for example Debug-Canary built with
`PHI_DATA_CORE_IMPORT_CHECK=YES`) has a local trigger
(`DataCoreImportCheckLocalTrigger`). Launched with `-PhiDataCoreImportCheckNow YES`,
the app runs the check about 15 seconds after a signed-in account is bound,
without a PostHog configuration, without the remote flag and without the
once-per-build memory, so the run can be repeated at every launch. It sends
nothing to PostHog. Every guard of the user's data stays: the work directory
under Caches, no write into the account directory or the data root, the cleanup,
the guest migration, the size and free-space limits. The trigger reads only the
launch arguments, never a persisted default.

```sh
"/Applications/Phi Canary.app/Contents/MacOS/Phi Canary" \
  -PhiDataCoreImportCheckNow YES \
  -PhiDataCoreImportCheckOutput ~/Desktop/data-core-import-check-event.json
```

Without `-PhiDataCoreImportCheckOutput` the file is
`~/Library/Caches/com.phibrowser.canary.Mac/data-core-import-check/local-event.json`
(launch cleanup removes run directories there, not this file). The file holds
`{"event": "data_core_import_check_finished", "properties": {...}}` with exactly
the properties PostHog would get. The same event is logged at info level with
the prefix `[ImportCheck]`: in the app's log files,
`~/Library/Application Support/com.phibrowser.canary.Mac/Phi/PhiLogs/`, and in
the unified log (`log show --last 30m --predicate 'eventMessage CONTAINS "[ImportCheck]"'`).
A check that is not run logs `[ImportCheck] not run: <reason>`.

Found in the first run on a device (2026-12-07), in the app's live
inputs that the hostless suites inject: "no journal" read as a pending guest
migration (a `try?` flattened the optional of the journal read), so the check
never ran; and the free space was the capacity for opportunistic usage, which
answered 50 MB on a volume with 12.3 GB free, so the check was skipped. Both
decisions are now functions of their inputs (`DataCoreImportCheckLiveInputs`)
with their own tests; after the fix the run reported `would_import` for a store
of the released client in 0.5 s and left the data root and the Caches directory
as they were.

The trigger exists only in DEBUG builds: its file is wrapped in `#if DEBUG`, and
every use of it is inside `#if DEBUG`. `scripts/check_data_core_import_check_debug_only.py`
checks the sources (it runs in the hostless suite), and with
`--binary <executable>` checks that a Release or Release-Canary executable holds
none of its names.

## What an official build needs

The release tooling has to:

1. Run `scripts/download_phi_data_core.sh` once before the build. It reads
   `PackageCollection/PhiDataCore.pin.json` and installs the core beside this
   repository (`../phi-data-core`): a shallow clone of the pinned tag of the
   public repository, whose commit must be the pinned revision, and the release
   asset `PhiCore.xcframework.zip`, whose SHA-256 must be the pinned one before
   it is unpacked into `bindings/swift/PhiCore.xcframework`. It ends with the
   pin check and never overwrites a directory that is not a clean clone of the
   pin. It records the asset's SHA-256 in the library that it unpacks
   (`release-asset.sha256`) and leaves an installation as it is only when that
   record is the pinned SHA-256: a library of the pinned revision from another
   asset (the release's asset was replaced and the pin names the new checksum)
   or without a record (a local build) is replaced by the pinned asset, which
   is downloaded and verified again. The record says where the library came
   from; it does not hash the installed files again.
   `PHI_DATA_CORE_DIR` names another destination for a trial (the pin check
   follows it; the build uses only the sibling). It needs `curl`, `git` with
   HTTPS access to GitHub (no credentials: the repository is public), `ditto`,
   `shasum` and `/usr/bin/python3`. Git warns that the annotated tag "is not a
   commit" when it clones it shallowly; the script checks the commit itself.
2. Run `xcodebuild` for Release and Release-Canary with
   `PHI_DATA_CORE_IMPORT_CHECK=YES` in the environment (the configurations set
   the build setting themselves).
3. Use a DerivedData folder of its own for those builds, apart from the builds
   without the check (the open-source build).

The pin names a revision of the public repository
`https://github.com/phibrowser/phi-data-core` and its release: core 0.7.0,
`aa256d5f` (ABI 1.70, data schema 13), tag `v0.7.0`, asset
`https://github.com/phibrowser/phi-data-core/releases/download/v0.7.0/PhiCore.xcframework.zip`
with its SHA-256. `scripts/check_phi_data_core.py` refuses a pin without a
well-formed release (`--release TAG SHA256` names it, `--pin` keeps it), and
`scripts/test_download_phi_data_core.py` runs the download offline against a
synthetic repository and asset, the replacement of an installed library for
another asset of the same revision included. An official build needs the
pinned release to be published: the script fetches the asset by its tag and
refuses any other bytes. The first real download (of `v0.2.0`, 2026-12-08)
took 28 seconds, verified the asset's SHA-256, cloned the tag at the pinned
commit, passed the pin check, and a second run changed nothing.

## Verification

`bash build-scripts/test-data-core-import-check.sh` runs the hostless suite
`Tests/DataCoreImportCheck` with the real core and synthetic legacy stores in
temporary directories. It needs the sibling core checkout and a swift-protobuf
1.38.1 checkout (`SWIFT_PROTOBUF_PATH`). Each test checks the event's exact
properties, that the data root is byte for byte unchanged, that the work root is
empty, and that the defaults gained only the check's key.
