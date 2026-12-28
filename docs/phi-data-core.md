# Phi data core integration

Status: **integration branch only.** This page describes the branch
`integration/phi-data-core`. Nothing here ships: the branch stays unmerged until the
coordinated delivery of both clients (milestone M7 of `phi-data-core`). No production
account uses the new store before that. Since 2026-12-08 the branch is pushed to
`origin`, on the owner's instruction, so that colleagues can build and try it
("Trying this branch"); before that it was local only. Its last merge of `dev` is at
`ea473d12` (2026-12-25; see "The merge of the Mac dev line at `ea473d12`"), the one
before at `f7025995` (2026-12-10).

## What the core is

`phi-data-core` is the shared Rust library that replaces the Phi-owned local data
store and the native sync engine of the Mac and Windows clients. Its documents are
the authority: `README.md`, `docs/architecture.md`, `docs/migration.md` and
`docs/m5-plan.md` in that repository.

## Dependency

| Item | Value |
| --- | --- |
| Package | `PhiDataCore`, the Swift binding at `bindings/swift` of the sibling checkout `../phi-data-core`, a clone of the public repository `https://github.com/phibrowser/phi-data-core` |
| Declared in | `PackageCollection/Package.swift`, as a local path package and a product of the `Dependencies` target |
| Binary | `PhiCore.xcframework` inside the binding package, built from the pinned source or unpacked from its release asset |
| Pinned revision | `PackageCollection/PhiDataCore.pin.json` records the core commit and build metadata. A release pin includes the asset URL and SHA-256. An unreleased commit uses `source_only: true` |

Install the core before the first client build, and again after the pin moves:

```bash
# Here: clones the pinned tag beside this checkout, fetches the release's library,
# verifies it against the pinned SHA-256 and runs the pin check.
sh scripts/download_phi_data_core.sh
```

The script reads `PackageCollection/PhiDataCore.pin.json` and installs a shallow clone of the
pinned tag, whose commit must be the pinned revision, and the release asset
`PhiCore.xcframework.zip`, whose SHA-256 must be the pinned one before it is unpacked into
`bindings/swift/PhiCore.xcframework`. It records the asset's SHA-256 beside the library
(`release-asset.sha256`): a library of the pinned revision from another asset, or without that
record (a local build), is replaced by the pinned asset. It ends with the pin check, never
overwrites a directory that is not a clean clone of the pinned commit, and asks for anything
else to be moved away. It needs `curl`, `git`, `ditto`, `shasum` and `/usr/bin/python3`, no
credentials and no Rust toolchain. `PHI_DATA_CORE_DIR` names another destination for a trial;
the build uses only the sibling.

**Official builds.** The release tooling runs that script before it builds a configuration whose
xcconfig holds the exact line `PHI_DATA_CORE_IMPORT_CHECK = YES` (`Release` and
`Release-Canary`), and it needs a pin with a release. The name comes from the background import
check that the development line had before the cutover. The check is removed and nothing in the
build reads the setting or the environment variable of that name, so a build is the same with
and without them. The two lines stay until the tooling recognises the core in another way:
without them an official build would not install the core and would fail to resolve its packages.

**Architectures.** The core's library is arm64 only, as `Phi Framework` is, and the official
builds pass `ARCHS=arm64`. A Release build for both architectures does not link.

**The pin now** is a source pin (`source_only: true`) of the core's unreleased commit `82f8b89`
(ABI 1.71, data schema 13): `MakeProfileDeviceOnly` and the Profile rows' `in_account` and
`leaving_account` ("Converting a Profile between the user and the agents"), and the adoption,
without a round that the user asks for, of a Profile that another device added while this Mac was
closed. The download script cannot install a source pin; a release pin replaces it before the
merge into `dev`.

| Release before it | What it brought |
| --- | --- |
| `v0.7.0` (`aa256d5`, ABI 1.70) | An import shows what the legacy client showed and says what it dropped or changed ("Import as shown") |
| `v0.6.0` (`a64c90f`, ABI 1.69) | A third answer to the device key effects for a secret store that cannot be read now (`deviceKeyUnavailable`, ABI 1.67); a call that derives a device key's public key (1.68, not used here); the refusal detail of an import (1.69) |
| `v0.5.0` (`823f8e2`, ABI 1.66) | `SetSpaceTheme` can keep a Space's palette (`keep_palette`, which the launch's pin of the global theme sends) |
| `v0.4.0` (`b8de1a0`, ABI 1.65) | The Space palette fix |
| `v0.3.0` (`580d488`, ABI 1.64) | The first release that this code pinned |

A commit of the core that has no release yet can be pinned from a local build: in a
clean sibling checkout at that commit run `bash scripts/setup_host_tools.sh` once and
`bash scripts/test-swift-binding.sh`, then here
`python3 scripts/check_phi_data_core.py --pin-source`, which writes a pin with
`source_only: true`; the download script then only verifies the local installation.
Once that commit is released, `--release TAG SHA256` records the release asset.
The check verifies the manifest and files for both kinds of pin. Since the core's manifest of
2026-12-01 it also compares, each against the pin, the architecture, the deployment
target and the compiler of the binary, the digest of the core's source baseline and the
pins of SQLite and of the cryptographic crates, and it compares the manifest's hashes
with the files that the build uses (the library, its header and module map, and the
host schema of the core checkout). The hashes are not in the pin: two builds of one
revision need not give the same library bytes. The app target runs the check as a build
phase ("Check Phi Data Core Pin"), whose inputs name those files for the script
sandbox; its negative controls are `scripts/test_check_phi_data_core.py` (a synthetic
tree, 20 refusals), which `build-scripts/test-data-core-adapter.sh` runs.

## Trying this branch

For a colleague who builds the branch to look at it. Every build of it is a pre-release.

| Item | What to do |
| --- | --- |
| The core | `sh scripts/download_phi_data_core.sh` ("Dependency"): it installs the pinned public release beside this checkout as `../phi-data-core`. Nothing else may be at that path |
| The account | Sign in with a test account only, not with the account that holds everyday data; the setup says so itself. Canary and Nightly builds, and DEBUG builds with the staging sign-in, talk to the staging service |
| The data on the Mac | Use a Mac, a macOS user or a virtual machine without everyday Phi data. The branch imports an account's legacy data at the bind ("The import of legacy data"), no long-used legacy store has been imported so far, and browser data cannot be backed up, imported or restored from Phi's Time Machine on this branch ("The data folder guards") |
| The baseline | Changes of `dev` after `f7025995` are not on this branch. Of `dev` up to there, what the branch does not carry (the shared device item for Athena, a palette of three analogous colours, the data core import check) is listed in "The merge of the Mac dev line at `d19373f7`" and "The merge of the Mac dev line at `f7025995`" |

## Rules for code on this branch

Owner decision (2026-11-13): on this branch the core replaces the legacy store and
the native sync engine outright. There is no runtime switch and no per-family
switch. An account that has legacy data cannot run on this branch before the
legacy import of the core (its milestone M6) exists. The development machine of
this branch builds the client and does not run it.

- The app reads Phi-owned data only from snapshots of `AccountSession` and writes it
  only through commands. It never opens the core's database.
- A command has one operation ID for its whole life. After an interruption the app
  asks for the receipt of that operation; it never sends the command again under a
  new ID.
- Legacy store and sync code stays only as the import source and as a test
  reference. A direct writer that remains after a family has moved is a defect.
  The legacy sync engine and key layer are neither (the coordinator's ruling of
  2026-11-22) and are removed ("The removal of the legacy layers").

## The account's core

`AccountDataCore` (`Sources/DataCore/`) owns the mount of one account.
`Account.dataCore` returns the one object of the account's ID, so every `Account`
object of one user shares one mount.

| Concern | Rule |
| --- | --- |
| Files | `users/<id>/core/store/` is the core's control directory, with `data.sqlite` in it. `users/<id>/core/claim.json` is the app's durable record that it found no legacy data when it first gave the account to the core |
| Admission | Decided at the first `open` of a run. A claimed account is mounted. An account without a claim is claimed when its directory has no `localDB`, no `LocalStore.sqlite` and no `sync` entry; otherwise its legacy data is imported first (`legacyData`, "The import of legacy data", M6-6) and the claim then names the import. The guest's store follows the same rule (see "The guest's store") |
| Backend | The store is bound to `KeyEnvelopeAPIClient.syncBackendIdentity`: `production` or `staging`. It names the environment of the build, not the host, so a store survives a change of the host name |
| Open and close | `SpaceManager.bind(to:)` opens before it touches the legacy store and waits at most 500 ms for the first data ("The cold start: the bounded wait"). `unbind` and a bind to another user close. A new mount waits for the close before it, and a failed mount is tried again by the next `open` |
| First rows | When the bound account, the owner of the default Space and the complete native Profile list are known, `SpaceManager` sends `InitializeAccount` with the app's current value of the ten synced settings (`DataCoreSettings.capture`). It runs with the legacy default-Space bootstrap and when the Profile list changes. The core accepts the rows only for a store without rows, so a repeated call changes nothing |

Taken by the implementer and open to change: the directory layout, the three
directory entries as the whole discovery (the sync keys of the account preference
file are not read), and the two backend names.

Limits of this step: the legacy store and the native sync engine still run and
still read and write every family; nothing reads a snapshot of the core yet. A
code path that creates the legacy store before the first bind makes a new account
look like one with legacy data (since M6-6 the legacy store opens only in the core's shell, so this no longer happens; "The import of legacy data"). The mount is not closed when the app terminates
or when the user clears the app's data (see "Closes" below); the core then
verifies the store at the next mount. None of this was run.

## Effects the app answers

A mounted session hands its effects to `DataCoreEffects`
(`Sources/DataCore/DataCoreEffects.swift`). Each answer runs in a task of its own,
so the session's event thread never waits. `AccountDataCore` registers the handler
right after `open`, before any other work of the mount ("Profiles", R3). Nothing on
this branch calls `unlockSync` or a step of the setup, so the core asks none of the
effects of sync (`http`, the device key, the invalidation stream) in the app yet. It
asks the Profile effects for the mount's native Profile list (every mount, right after
`Ready`, since ABI 1.34) and for the app's two Profile works, a new Profile
(`addProfile`) and the user's rename (`renameLocalProfile`), and the two Space effects
for the user's deletion of a Space, which goes through the core on this branch
(`SpaceManager` → `DataCoreSpaceWriter.delete`, `DataCoreSpaces.swift`). The legacy key
layer keeps running; the legacy engine is not started ("The legacy sync engine is not
started").

| Effect | What the app does | Where |
| --- | --- | --- |
| `http` | Sends the core's method, path, query and body to the sync host of the build (`KeyEnvelopeAPIClient.syncBaseURL`; the key service and the sync command share it) with the bearer token, `Cache-Control: no-cache` on a `GET`, the body's content type, a timeout of 45 seconds, no cookies, no cache and no redirect. It answers the status, the body and the `Date` and `Retry-After` values, or "no response" on a transport failure | `DataCoreHTTP.swift` |
| `readDeviceKey`, `createDeviceKey` | Reads the account's device key from the Keychain (`DeviceKeyStore.loadPrivateKey`, which writes nothing, or `loadOrCreatePrivateKey`) and hands its 32 bytes to the session's secret call from a buffer that is wiped right after it; `deviceKeyMissing` only when the Keychain was read and holds no item (`errSecItemNotFound`); `deviceKeyUnavailable` (core ABI 1.67, since the pin of `v0.6.0`) for every other failure: a locked Keychain, an interaction that is not allowed, a denied access, any other status, an item that is not a key, a key that could not be handed over. Before `v0.6.0` every such failure answered `deviceKeyMissing`, which the core takes as proof that the key is gone: the key check of a removal of this Mac or a reset then made a new key active and the removal went to the service. On `deviceKeyUnavailable` the core creates, replaces and sends nothing; the unlock ends at `deviceKeyUnavailable` ("The sync status"), a setup step shows its problem page with Try again ("The first-time setup (step A3)"), and a removal or a reset answers `pending` with nothing journaled, which the app keeps nowhere ("Device management (step A7b)", "A removal or reset that the core never began"). Each unavailable answer is counted (`DataCoreEffectTally`) before it is completed | `DataCoreDeviceKey.swift` |
| `openInvalidationStream` | Opens one connection: a `GET` of the core's path and query with the bearer token, `Accept: text/event-stream`, no cookies, no cache, no redirect. It answers the head, hands the body over as it arrives in parts of at most 65536 bytes (`streamBytes`) and its end (`streamEnded`), and closes the connection when the core says so (`onStreamClosed`), when a delivery is not taken, when a new open comes and when the session closes | `DataCoreStream.swift` |
| The native Profiles: `observeProfiles`, `checkProfileNames`, `compareProfileNames`, `createProfile`, `renameProfile`, `observeProfile`, `deleteProfile` | Answered with the app's record of its native Profiles ("The native Profile record" below); every list carries each Profile's device-only mark ("Device-only Profiles" below) | `DataCoreProfiles.swift` |
| `observeSpace` | `present` with `importing` (an import into a Space of the bound account, `ImportTargetLock`); `unavailable` when the windows are not the mount's (the signed-in account is not the mount's, or the Space manager is bound to another account) or the app cannot read the import | `DataCoreSpaceEffects.swift`, glue `DataCoreAppBridges.swift` |
| `hideSpace` | Only while the windows are the mount's: takes every window off the Space as a deletion does (`closeSpaceWindows`) and drops its parked windows, within 30 seconds. `HIDDEN` only when no window of the Space is left afterwards; `UNKNOWN` when the retreat failed, a window stays, the deadline passed or the windows are another account's. `NOT_HIDDEN` ("the windows stay ... the operation is finished") is never answered: the contract names no case in which the app keeps that promise. With `lookup`: `HIDDEN` when no window shows the Space now, otherwise the windows are taken off now. It removes no row of the legacy store and deletes no Space | `DataCoreSpaceEffects.swift`, `SpaceManager.takeWindowsOff` |
| An effect of a kind that the app does not know | Declined at once (`Phi_Host_V1_Effect.declined()`) | `DataCoreEffects.swift` |

The token is the signed-in account's only while that account is the account of the
mount (`SyncKeyStack.boundToken`, the legacy key client's rule). Without a token
nothing is sent: a request answers "no response" and the stream does not open. No
token, body or key is logged.

The transport is the core's own client of the sync backend, beside the two legacy
clients (`KeyEnvelopeAPIClient`, `PhiSyncHTTPClient`), with its token from
`AuthManager` (`AGENTS.md`, "Networking Constraint"). It replaces them when the
legacy engine is removed.

Hostless tests: `build-scripts/test-data-core-adapter.sh` runs the package
`Tests/DataCoreAdapter`, which links the executor sources and drives them through
the Swift binding with a URL protocol that answers every request, a synthetic token
and a key generated in memory, and one real session on a temporary store. It needs
the sibling core checkout with its built binding and a local checkout of
swift-protobuf (`SWIFT_PROTOBUF_PATH`). It launches nothing and touches no network,
Keychain, defaults or user data.

## Hints for Chromium's own sync

`onChromiumInvalidation` is set beside `onEffect`. Its hints go, one at a time and in
their order (`DataCoreChromiumHintForwarder`), to the bridge's
`notifyPhiSyncInvalidation` as the legacy coordinator sends them
(`PhiChromiumCoordinator.swift`, the `pull` of `PhiSyncInvalidationCoordinator`): a
catch-up is one call for every Profile, in the five-argument form with "the user
asked" when it is so and the framework has it; a hint is one call per Profile of the
account (`DataCoreChromiumHints.swift`, glue `DataCoreAppBridges.swift`). Only while
the signed-in account is the mount's.

The legacy coordinator and this path must never both tell Chromium for one account:
Chromium would be told twice, and the two would disagree about catch-ups (the legacy
coordinator sends one at each poll, the core does not). It cannot happen on this
branch: the legacy coordinator is built only with the legacy engine, which is not
started ("The legacy sync engine is not started"), and the core sends hints only while
its sync is ready, which nothing here starts.

## The read model

`DataCoreReadModel` (`Sources/DataCore/DataCoreReadModel.swift`) is the façade
through which the app will read the core: app value types published from a cache on
the main actor. This step adds it beside the legacy publishers. **No reader of the app
uses it yet**; the Spaces readers move in a later step, then the Profiles.

| Rule | What it does |
| --- | --- |
| Lifetime | One model per mount, made on the main actor from the mount's first data in `AccountDataCore` (`readModel`, see "The cold start: the bounded wait") and ended when the mount closes or a newer mount replaces it; the end can come from any thread. After its end it publishes nothing and writes nothing, so an account switch never shows the values of the account before |
| Loading | At its start it takes the families of the first data, the changes kept since the subscription, and reads the other families once; a change of the session (`onChange`) reads again the families that it names, one read per family at a time, and a change that names none only moves the revision. A read that finished late and is older than the value it would replace changes nothing |
| Loaded or empty | A family is nil until its first read and a value after it, which can be empty: "no rows yet" and "not loaded yet" differ (`isLoaded`), as the cold start needs. Before an account's first rows the Spaces are loaded and empty, and the default role already names `default-space` |
| Values | Spaces: `DataCoreSpaceStrip`, the visible strip in the core's order (`sortOrder` is the index; hidden and Incognito Spaces are not in it) with the default Space, and per Space the fields of `Space.Content`, `profileAvailable` and the appearance as the snapshot has it. Profiles: `DataCoreProfileList` in the core's order, with `available`. The other four families are the binding's snapshot types until their call sites are surveyed |
| Publishing | `published` names each family whose value changed. The synchronous getters return the last published value |

The agent-Space rule, the Incognito Spaces, `activeSpaceId`, the slots and the theme
records in the account's defaults stay the app's own state and are not in the model.

### The write helper

`DataCoreReadModel.write(attempts:decide:optimistic:withdraw:)` is the one way the
later steps will send a command:

1. `decide` builds the command from the model as it is now, or gives up.
2. The attempt takes an operation of its own; its planned IDs
   (`AccountSession.plannedIDs`) go to `optimistic`, which shows the caller's value
   under them.
3. `execute` checks the command against the model's revision.
4. A rejection, and a failure to send, call `withdraw` for that operation.
5. After `STALE_REVISION` the model reads its loaded families again and the caller
   decides again under a new operation, at most three attempts; then the rejection is
   the answer. The expected revision is part of a command, so a retry is a new
   command; "one operation ID for its whole life" is about an interrupted command,
   which is asked for its receipt.
6. An accepted command keeps the optimistic value until the next snapshot of its
   family replaces it.
7. A store that could not say whether a command committed (`COMMIT_OUTCOME_UNKNOWN`) is asked
   once for the receipt of the same operation (`AccountSession.executeSettled`,
   `DataCoreUnknownOutcome.settle`, since 2026-12-01): a receipt's outcome is the command's
   answer and the optimistic value stays; without a receipt the command did not commit and the
   failure is the answer, as it is when the receipt cannot be read. A command is never sent
   again by the adapter, under its operation or another. After `interrupted` (the runtime was
   poisoned while the command ran) nothing can be asked of that mount: the write is shown as
   failed, the mount is closed and opened again once ("The sync report"), and the new mount's
   snapshots show what the store holds, which is the command's effect when it committed.

Every write through the helper follows rule 7, and so do the direct sends of the bookmark and
Pin creations, the change of the Pin scope and a Space's creation. Not covered: the two imports
(`importBookmarks`, `importPins`), whose answer carries one result per row that a receipt does
not hold, and the first rows of an account (`initializeAccount`, which the core accepts only
for a store without rows); an unknown outcome there is shown as a failure. The Space deletion,
the Profile creation and the rename are sagas that keep their operation and are resolved by
sending it again. Witnesses: `testAnUnknownCommitOutcomeIsSettledByTheReceiptOfTheSameOperation`
(the rule, with synthetic failures; no test can make the shipped library fail a commit) and
`testACommittedCommandHasAReceiptAndAnUnsentOneHasNone` (against the core).

## The URL rules

A rule for an app (a host of `app:` and a bundle ID, `SpaceRoutingRule.sourceAppHostPrefix`) goes
through the same writer and comes back with its host as it is; nothing on the way treats it as a
URL host (witness since 2026-12-01: `testAnAppRuleKeepsItsHostThroughACreationAndAnEdit`).

The URL rules family is the core's on this branch (2026-11-18): its readers read the
read model and its one writer sends `EditRules` through the write path. No legacy
URL-rule row is read or written on the branch's reachable paths; the open-source build does the same since the open-source slice ("The open-source build").

| App (`SpaceRoutingRule`, `URLRuleDraft`) | Core (`RuleRow`, `EditRules`) |
| --- | --- |
| `id` | `id` (the core mints a new rule's ID; the app's editors read the IDs back from the rules) |
| `spaceId`: a Space ID, `default-space`, `__phi_kiosk__`, `space.incognito` | `target`: `space`, `default_space`, `kiosk`, `incognito` (`DataCoreRuleTargets`) |
| `host`, `pathPrefix`, `askBeforeRouting` | `host`, `path_prefix`, `ask` (`RuleContent`) |
| `sortOrder`, the order inside the target | The place inside the target's group, which the snapshot lists in order; `index` of `RuleEdit` and `RuleCreate` |
| `createdDate`, `syncId`, `deletedDate`, `pendingLocalEdit`, `mergePartnerSyncId` | None: no reader decides by the date; the others are the legacy engine's. A rule's ID is its routing tie-break ID (`syncId ?? id`) |
| An upsert of a rule that exists / of a new ID | `RuleEdit` / `RuleCreate`; a deletion of an unknown ID is dropped; a new rule without content or target is refused before sending |

- **Readers:** the routing cache (seeded at `bind` from the bounded wait's first data,
  then every rules snapshot through `DataCoreRuleRows.updates`), `reloadURLRulesFromStore`,
  and the agent API's listing read `storeURLRules(of:)`. Settings, the router, the
  Chromium routing table and scripting read the cache as before.
- **Not loaded:** as when the legacy read fails today: the cache keeps the bound
  account's previous rules (another account's become empty), the "loaded" flag is
  raised so held external opens are released, and no rule routes until the first
  snapshot replaces the cache.
- **Writes:** `applyRuleEdits` sends one batch; a batch that is not taken throws
  (`targetNotWritable`, so the editors and the agent API report a failed write) and the
  cache is read again from the core.
- **A deleted Space:** the core deletes the Space's rules with it, so they leave the
  routing table and the editors as the legacy soft deletion made them leave;
  `deleteSpaceOwnedRowsThrowing` no longer touches legacy rule rows.
- **Difference, unreachable:** creations without a place in one batch are ordered by
  the IDs that the core mints, not by the batch's order; both editors give every new
  rule its place.
- **Remaining legacy rule rows:** the guest import (not called), the backup flows
  (open point 17) and the legacy store's schema migration of an older store.

## The synced settings

Owner's decision (2026-11-18, open point 50 of the core's M5 plan, the answer
"跟着账号走", option (a)): the ten synced settings follow the account. Each account's
store and the guest's store keep their own values, as the core already keeps them,
and signing in or out switches these settings to that store's values. What follows is
how this branch carries it out; the inventory of every reader and writer is in [the
call-site list](phi-data-core-call-sites.md#synced-settings-inventory-2026-11-18).

| Concern | Rule |
| --- | --- |
| Source | The settings rows of the mounted store (`SettingsSnapshot`, the read model's `settings`): one register per key after the first rows, none before. The Pin scope stays for the Pins slice; the default-Space role is the Spaces family's |
| Cache | The ten `UserDefaults.standard` keys stay the places that every reader reads (the `PhiPreferences` accessors, `@AppStorage`, `ThemeManager`, the values that Chromium asks for). They are written from the mounted store's deliveries, from a refused write's restore, and by the app's own writers as the shown value of their edit |
| Mapping | `DataCoreSettings.keys` (preference key to core key) and the legacy registry's read and write closures (`SyncableSettings`), so the cache is read and written exactly as the legacy engine read and wrote it; `DataCoreSettingRows` maps a row and an `EditSetting` to `DataCoreSettingValue`. The app's value space equals the core's for every key (`crates/phi-core/src/settings.rs`, `Key::accepts`) |
| Delivery | `DataCoreSettingRows.updates` (every settings snapshot of the mount's read model) to `DataCoreSettingsMirror.deliver`. At the first delivery of a mount every key whose cache differs takes the core's value; later only a key whose core value moved. A key with a write in flight waits for its answer. A register that is new within the mount (the first rows, captured from this cache moments before) keeps the cache's value, which is sent when it changed since the capture |
| How the app is told | The legacy engine's path for a pulled value: `SyncableSetting.write` per key, then `.phiSyncedSettingsDidApply` with the keys, posted on the main queue (`DataCoreSettings.cache`). The `UserDefaults.didChangeNotification` observers react as for any change (layout, bookmark bar, URL path, the selection tint broadcast); `ThemeManager` re-reads the appearance and the theme (`ThemeManager.swift:169`), which sets `NSApp.appearance` and publishes the theme. Chromium asks for the new-tab behaviour and the auto picture-in-picture mode when it needs them, so it reads the new value at its next ask; nothing is pushed |
| Mount | `SpaceManager.bind` shows the mounted store's values synchronously after the bounded wait when they are loaded (`followCoreSettings`), then follows every delivery; another mount forgets what the previous one delivered and the answers that it owes; `unbind` follows no mount. Launch, sign-in, sign-out (to the login gate, then Guest Mode) and a guest session behave the same |
| Not loaded | Until the mount's first delivery the cache keeps what it holds: the previous store's values. A change made then, or while no store is mounted (the login gate), is not sent, and the first delivery replaces it when it differs. The settings family is read inside the bounded wait (`DataCoreColdStart.families`), so a bind to another store builds its windows with that store's layout and theme in the common case. The cost is a fourth read of about ten rows inside the 500 ms wait; it was not measured |
| Writers | Every writer of the ten values writes its `UserDefaults` place (the settings views through `@AppStorage`, the View menu, the address-bar menu, onboarding, the Incognito confirmation, `ThemeManager`). The mirror watches the places instead of each writer: after every change of the defaults (`UserDefaults.didChangeNotification`, any thread, handled on the main queue) it compares the ten values with the core's and sends each one that differs, or that differs from the write in flight, as `EditSetting` through the one write path (`DataCoreSpaceWriter.editSetting`, `DataCoreReadModel.write`). No writer and no signature changed. The value shows at once because the writer already wrote it |
| Answers | `changed` and `unchanged` (the core held that value already) are taken: the mirror keeps the value as the core's. A rejection (`INVALID_SETTING` for a value outside the key's set), a write that was not sent and a failure put the core's value back into the cache through the same path. An answer of an older write of the key, or of a mount that ended, changes nothing |
| First rows | A store without rows takes the device's current values (`DataCoreSettings.capture`, as before). So the first sign-in of an account on this Mac, and the first Guest Mode session, change nothing on the screen; a later sign-in to an account whose store this Mac holds replaces what the screen showed with that store's values (the owner's decision). Without the core's sync, which nothing on the branch starts, an account's values on another device do not reach this Mac |

What the user sees differently on this branch: signing in or out switches the layout,
the theme, the appearance, the bookmark bar, the URL path, the new-tab behaviour, the
auto picture-in-picture mode, the selection tint and the Incognito warning to the
values that the mounted store keeps; a value that the core refuses springs back.

Limits: built by nobody yet and not run; the hostless tests drive the mirror against a
real session with a cache in memory, so the `UserDefaults` places, the notifications,
`ThemeManager` and the windows are witnessed by nothing. The global theme also follows
the default Space's theme (`publishResolvedDefaultSpaceThemeIfNeeded` writes
`PhiCurrentThemeId`), so that write is sent as an edit, as the legacy engine published
it. The legacy sidecars (`<key>.phiSyncTs`, `<key>.phiSyncVal`) are no longer written;
`SyncableSettings` stays as the M6 reference and as the cache's read and write.

## Refused writes

What the app shows when the core refuses a Space write, does not take it (`unchanged`,
not sent, `STALE_REVISION` decided again until the write gives up), or the mount closes
before the answer. "Republish" is `SpaceManager.republishCoreSpaces`: the strip and the
themes as the read model holds them.

| Write | Before the answer | Not taken | Mount closed |
| --- | --- | --- | --- |
| Create (and the prewarm's) | The optimistic row under the planned ID | The row goes (republish) | As not taken |
| Rename, colour, icon | The old value (no optimistic value) | Republish, so an editor that shows its draft returns to the core's value | As not taken |
| Reorder | Whatever the strip view shows of the drag | Republish: the core's order comes back | As not taken |
| Change of Profile | The windows stay; nothing closes | The Space and its windows stay on the old Profile; the pending respawn is dropped | As not taken |
| Change of Profile, taken | | The other slots' windows close and the visible one is respawned under the new Profile when the strip shows it, as with the legacy store; the core moved the Space's bookmarks with it, and the legacy Pins are retagged (since B2; before it the legacy bookmarks were retagged too) | |
| Deletion | The windows already retreated (the app's order) | The Space stays in the strip (republish) | As not taken |
| Default role | No writer in the app: the core hands the role on at a deletion | | |
| Theme, saturation, Pure slider, palette | The optimistic value, computed by the core's rules (`DataCoreSpaceTheme.pinning`, `presenting`) | Republish: the windows take the core's theme again | As not taken |

The pure decision (`DataCoreSpaceWrites.taken`: only `changed` is taken) is hostless;
the window handling is witnessed by nothing.

Bookmark writes (since step B2, "The Bookmarks family"): a structural write that the core
does not take delivers the core's trees again, so a surface that showed its change before
the answer returns to the core's value (after a mount's close nothing is loaded, so there is
nothing to deliver until the next mount's first tree); a mark of
the last seen and an image are not re-delivered; a copy of more than 1,000 rows is refused
with an alert; the conversions with Pins undo the core's write when the legacy Pin write is
not taken.

## The Space themes

Coordinator's decision of 2026-11-17 on open point 48 (a slice of its own; not the
owner's). A Space's theme lives in the core's Space row (`SpaceAppearance`) on this
branch, read through the read model and written with `SetSpaceTheme` and
`SetSpacePresentation` through the one write path. The open-source build does the
same since the open-source slice ("The open-source build").

| App field (account's defaults, legacy) | Core member | Written by |
| --- | --- | --- |
| `spaceThemeIds[space]` (pinned theme; absent follows the global theme) | `appearance.theme` | `SetSpaceTheme.pinned.theme`, with `resolved_color_hex` = the colour that `syncColorHexWithTheme` wrote; absent `pinned` follows the global theme. It also drops the palette, as `setTheme` does |
| `spaceThemeSaturations[space]["overlayLight"]` | `overlay_light_saturation` | `SetSpacePresentation.overlay_light_saturation` (clamped 0.1...0.9) |
| `spaceThemeSaturations[space]["overlayDark"]`, `["windowBackgroundDark"]` | `overlay_dark_saturation`, `window_background_dark_saturation` | `SetSpacePresentation.overlay_dark_saturation` writes both, as the app wrote both |
| `spacePureThemeSliderValues[space]` | `pure_theme_slider` | `SetSpacePresentation.pure_theme_slider` (clamped 0...100) |
| `spaceThemePalettes[space]` (hue, saturation, brightness, harmony) | `palette` | `SetSpacePresentation.theme_palette`; with a palette the slider and the saturations edit it, as the app's `setPureThemeSliderValue` and `setOverlaySaturation` do |
| `spaceOverlayOpacities[space]` (legacy, cleanup only) | `opacity_light`, `opacity_dark` | Not read and not written by the app (`EditSpaceOpacity` unused) |

- **Readers:** `themeId`, `themePalette`, `overlaySaturation`, `pureThemeSliderValue`,
  `hasThemeCustomization`, `applyingSaturation` read `coreSpaceThemes`, the themes of
  the last delivery (`DataCoreSpaceUpdate.themes`) with a write's optimistic value
  until its answer. A delivery reapplies the theme of every Space whose theme changed.
- **Incognito Spaces:** they have no row in the core and live only in the app, so their
  theme (which stays user-changeable) is kept in the app with the Space and is not sent;
  a delivery keeps it (`keepingRuntimeThemes`). With the legacy store it was written to
  the defaults under a runtime ID that never comes back.
- **Not loaded:** no theme is known, so the windows show the global theme until the
  first snapshot, then switch; no last-known theme is kept.
- **Defaults of a new Space:** as today. The create panel and the browser migration
  set the theme right after the creation; the write waits for the creation in flight
  (`DataCoreSpaceCreations`). The default Space of the first rows has no pinned theme,
  and `migrateLegacyFollowGlobalPinsIfNeeded` pins every Space without one (agent
  Spaces skipped) to the global theme at the first delivery of a launch, now with
  `SetSpaceTheme`. A Space that has a palette and no pinned theme (its colours were
  tuned before it ever got a pin; an imported Space can be one) keeps the palette
  through that pin, as with the legacy store, which wrote only the pin there: the
  pin is not a theme that the user chose, so the app sends `SetSpaceTheme` with
  `keep_palette` (core ABI 1.66), and the core changes the theme and the colour (the
  one that the Space renders with) and leaves the palette, its text included, in the
  same transaction. A theme that the user chooses is sent without the flag and drops
  the palette, as before. The launch's pins go in one task, one Space after another
  (`DataCoreSpaceWriter.pinThemes`): writes of several Spaces sent at once make each
  other stale (`STALE_REVISION`). A write that another writer still made stale is
  sent again, up to eight times the write helper's attempts; a pin that is still not
  taken costs nothing, since the next launch pins the Space again.
- **The defaults records:** `clearThemeRecords` writes nothing on this branch (the core
  drops a Space's appearance with the Space), and nothing reads or writes the records;
  they stay as the M6 reference. A relaunch finds whatever an earlier build left there
  and does not read it.
- **Difference kept:** the core keeps a palette's harmony where the app's palette edit
  of a saturation or the slider rebuilds it through `colorCount` (`analogous` becomes
  `complementary`; documented difference 4 of the core). The app's own palette path
  still sends the rebuilt palette, so what it shows is today's.

## The legacy sync engine is not started

The engine is removed since "The removal of the legacy layers"; this section records the state
between step 2a and that removal.

Coordinator's decision of 2026-11-17 on open point 45 of the core's M5 plan (an
integration-branch choice, not the owner's): from the Spaces switch on, the legacy sync
engine is not started on this branch, and nothing syncs Phi data here until the core's
sync starts. It is done first, as step 2a of the Spaces move, so that no step has a
Space read from one store and written to the other.

The change: `PhiChromiumCoordinator.buildSyncKeyControllerIfNeeded` no longer calls
`buildPhiSyncEngine` (the only call; `PhiChromiumCoordinator.swift:529-536`). The engine
and everything that only it reaches stay in the tree as the M6 reference. Every use of
`phiSyncEngine` in the coordinator handles nil (optional chains and `guard let`). The
key layer (`SyncKeyController`, `SyncKeyStack`, `ProfilePairingGate`) was still built at
sign-in until step A2, which stops it ("The legacy key layer is not built"); the core's
device-key effect reads the Keychain through its own source and does not need it.

| What depended on the engine | What it does now |
| --- | --- |
| Pull and publish of every Phi family (Spaces, Profiles' entities, Pins, bookmarks, URL rules, settings), the retention sweeps, the account resets | Nothing runs: no Phi data syncs on the branch |
| The local-change subscriptions (`handleLocalSpacesChange`, `handleLocalProfilesChange`, `handleLocalDefaultsChange`, `handleLocalOwnedChange`) and the foreground and wake catch-ups | Not installed: they live in `startPhiSyncIfReady`, which returns at once without an engine |
| The legacy invalidation coordinator (`PhiSyncInvalidationCoordinator`), with its hints and catch-ups for Chromium's own sync (`notifyPhiSyncInvalidation`) | Not built: Chromium's own sync gets no Phi hints or catch-ups from the app (it keeps its own schedule); the core's hints come when its sync starts |
| The Space gate and the default-role mirror (`refreshSpaceSyncGate`, `activatePairedSync`; `SpaceManager.currentDefaultSpaceId` and its mirror, `SpaceManager.swift:1151-1200`) | The gate and activation return at once; the mirror gets no account order, so `currentDefaultSpaceId` falls back to the local order as for an unpaired account. Removed together with the legacy Space reads in step 2b |
| `PhiSpaceSyncState.intentSink` (local Space deletions recorded for publication, retention) | Not installed; the facade's no-engine fallback applies |
| The Pin scope follower with retries | Not built: a scope change in Settings follows once through the temporary follower (`followPinnedTabScopeNow`), without retries; `pinScopeFollowerHasWork` is false |
| Devices pane: status report and "Sync now" (`syncHelper`) | `syncHelper` is nil: the status report and "Sync now" answer nil (the view model's no-report state); the reconfiguration flag comes from the key layer only |
| Pairing wizard: the account's Spaces (`previewAccountSpaces`) | Answers `engineUnavailable`, the wizard's ordinary error page: the legacy pairing cannot complete on the branch (the core's pairing replaces it, not started yet) |
| The legacy enrollment check (`legacyEnrollmentAttempt`, `verifyPendingLegacyEnrollment`) | Never set: answers not legacy / false |
| The Profile mapping pause and the Profile loader (`profileMappingPauseInputs`, `syncProfileLoader`) | Prerequisites are never met: no pause; the loader is not built |
| Feedback diagnostics (`FeedbackOutbox`, the helper's state) | Skipped: no helper |
| Sign-out and account switch (`invalidateSyncKeyController`, `stopPhiSync`) | Run as before; the engine's part is a no-op |
| Account deletion and data export (`AccountDeletionController`, `AccountDataExportController`) | Unchanged: they do not use the engine |
| Telemetry (`SyncLaunchAnalytics`) | The key layer's records (paired, account Profiles, default flag) still fire; nothing records engine rounds |
| The key layer (silent unlock, Profile keys, the Chromium sync passphrase of each Profile) | Until step A2 unchanged and talking to the key service; since A2 not built ("The legacy key layer is not built") |

Not run. What the screens show was read from the code, not seen.

## The sync status (step A1)

Step A1 of the start of sync (2026-11-22; the slices A1 to A9 of the survey, the
coordinator's order). The pane Settings → Sync shows the core's sync state of the signed-in
account's mount instead of the legacy status.

| Concern | Rule |
| --- | --- |
| Source | `AccountSession.onSyncStatus` and `syncStatus` of each mount, set right after the effect handler (`AccountDataCore`); `AccountDataCore.syncStatus` (`DataCoreSyncStatusFeed`) keeps the latest state of the current mount, starts every mount at `notStarted`, and forgets it when the mount closes; a status of an earlier mount is not taken |
| States | The nine of the core (`DataCoreSyncState`: unlocking, resolving, ready, waiting, needsJoin, notSignedIn, deviceKeyMissing, stopped, and deviceKeyUnavailable since core ABI 1.67) and `notStarted` before the first, each with its own line in the pane ("Sync is off on this Mac", "Connecting to your account…", "Preparing your profiles…", "Sync is on", "Sync will try again", "This Mac isn’t set up for sync", "Your sign-in wasn’t accepted", "This Mac’s sync key is missing", "Sync stopped", "Phi can’t read this Mac’s sync key right now") |
| The Keychain cannot be read now | `deviceKeyUnavailable` (the app answered `deviceKeyUnavailable`, "Effects the app answers"): the unlock ended and nothing of the key was created, changed or sent, and the core retries nothing. The status row says "Phi can’t read this Mac’s sync key right now" — "Unlock your keychain and try again." with **Try Again**, which sends a new unlock (`AccountDataCore.startSync`, the only state with that button, `DataCoreSyncState.offersUnlockRetry`); the report's problem line (`SYNC_PROBLEM_DEVICE_KEY_UNAVAILABLE`) has the status line's words. It is never shown as a missing key: no Remove This Mac…, Reset…, Set Up Again… or setup row is offered (`DataCoreCleanupOffer`), and the store counts as paired (the launch snapshot, the synced-deletion notice) |
| Not shown | What the core does not report yet: the time of the last success, a round in progress, problems, counts per kind, "Sync now" and its progress, the devices of the account. "Sync is on" claims no "up to date". The owner's decision of 2026-11-22 puts a reduced status (the last success, a round in progress, the category of a problem, a reset required) into the core; the pane takes it when it exists |
| On this branch now | Since step A4 every mount of an account asks to unlock; a store that is not paired stays at "Sync is off on this Mac — Nothing is synced from or to this Mac", a paired one shows the core's states |
| Signed out, open-source build | "Sign in to sync across devices" with Sign in; the open-source build (no sign-in) says "Sync isn’t available in this build." |

Witnesses: `SyncStatusTests` (the mapping of every status, the feed's mounts, a mount that was
not unlocked has no status, the unreadable Keychain's lines and offers),
`LegacySyncImportTests.testAnUnreadableKeychainReplacesNoKeyAndANewUnlockReachesReady` (a real
session: the unlock ends at `deviceKeyUnavailable`, a removal and a reset answer `pending` and
reach no service, the key stays, a new unlock reaches ready),
`testAResetConfirmedWhileTheKeychainCannotBeReadIsNeverSentAgain` and
`testARemovalConfirmedWhileTheKeychainCannotBeReadIsNeverSentAgain` (through `DataCoreCleanupWork`
and three mounts: nothing is kept, no mount sends the work, the unlock's Try Again reaches ready,
nothing is revoked or deleted), `testAResetCutOffByACloseBeforeTheKeyCheckIsNeverSentAgain`,
`testARemovalCutOffByACloseBeforeTheKeyCheckIsNeverSentAgain` and
`testADeviceListThatGetsNoAnswerKeepsNothing` (a work the core never began keeps nothing, and two
later mounts send nothing), `testARemovalPendingForAnotherReasonIsStillContinued`,
`testAResetWhosePutGotNoAnswerIsKeptAndContinued` and `testAMountClosedWhileTheRemovalsPutWaitsKeepsIt`
(a journaled removal or reset is kept and finished by a later mount). The pane itself is witnessed by nothing; the app
did not run.

## The legacy key layer is not built (step A2)

The key layer is removed since "The removal of the legacy layers"; this section records the state
between step A2 and that removal.

Step A2 (2026-11-22): the core owns the account's keys from the setup on (steps A3 to A5),
and two key layers must not act for one account, so the legacy key layer is not built on
this branch at all (the coordinator's decision: no read-only bridge). The legacy code stays in
the tree and compiles; step A9 removes it.

| Piece | Since A2 |
| --- | --- |
| `SyncKeyController` and what it owns (`SyncKeyStack`, `AccountKeyManager`, `ProfileKeyManager`, `DeviceApprovalService`, the Space mapping manager, `ProfilePairingGate`'s enrollment) | Not built: `PhiChromiumCoordinator.buildSyncKeyControllerIfNeeded()` answers nil; the legacy build is `buildLegacySyncKeyController()`, which nothing calls. `ensureSyncKeyControllerAndUnlock` (sign-in, launch) and the Devices pane therefore unlock nothing |
| Silent unlock, `resolveMappings`, Profile registration (`PUT /keys/v1/profiles/…`), the default-flag backfill (`PATCH`), auto-create | Not reached |
| Approve, deny, remove this Mac, reset, reconfigure, the device list | Not offered: the pane is `DataCoreSyncPaneView` ("The sync status"); the legacy pane (`DevicesSettingView`, `DevicesSettingViewModel`, `DevicesRemoveDeviceModel`) is not shown |
| The setup and pairing wizard | Not opened; until step A3 the pane's "Set up sync on this device" was disabled, since A3 it opens the core's setup ("The first-time setup") |
| The debug menu's "Force Reset Account Sync Data…" (legacy key client, revokes devices) | Not offered on this branch (`AppController+Debug.swift`); the function stays |
| `getPhiProfileSyncInfo` (Chromium's pull of a Profile's sync UUID and passphrase) | Answers nil for every Profile until step A6 |
| The Keychain device key (`com.phibrowser.sync.device-key`) | Read and created only by the core's source (`DataCoreKeychainDeviceKeys`, when the core asks; nothing asks before step A3), and deleted by the account deletion (`AccountDeletionLocalDataRemoval.removeSyncDeviceKey`); no legacy code rotates or deletes it |
| The legacy enrollment record (`sync.pairingEnrollment`) and the mappings (`sync.profileGlobalUuids`, `sync.spaceGlobalUuids`) | Neither read nor written: only the legacy build touches them. `ProfilePairingGate.shared.isPaired` is false (never configured), so deletion confirmations do not say that a deletion reaches other devices |

What the user sees differently: Settings → Sync shows the core's state and a disabled setup
button instead of the legacy pane (no device list, no pending approvals, no removal or reset).
Chromium's own sync of passwords, history and the other Chromium data types gets no passphrase
for any Profile, so it stays locked on this branch (Chromium shows its own sync as paused or
waiting for the passphrase) until step A6. Nothing of the key layer reaches the key service.

Request builders of the legacy sync code and who can still reach them:

| Builder | Reached by |
| --- | --- |
| `KeyEnvelopeAPIClient.request` (`Sources/Sync/Keys/KeyEnvelopeAPIClient.swift:279`), made by `SyncKeyStack.make` | Nobody: `buildLegacySyncKeyController()` has no caller; the pane no longer makes a fallback stack; `debugForceResetAccountSync` (makes its own client) has no menu item; `KeyLayerViewModel.preview()` uses an in-memory fake |
| `PhiSyncHTTPClient` (`Sources/Sync/Phi/PhiSyncProtocolClient.swift:186`, request at `:357-363`) | Nobody: made only in `buildPhiSyncEngine`, which has no caller (step 2a) |
| `PhiSyncInvalidation.run` (`Sources/Sync/Phi/PhiSyncInvalidation.swift:363-384`) through `PhiSyncInvalidationCoordinator` | Nobody: made only in `buildPhiSyncEngine` |
| `PhiFaviconFetcher` (`Sources/Sync/Phi/PhiFaviconBackfillQueue.swift:437-546`, web pages' favicons, not a Phi service) | Nobody: made only in `buildPhiSyncEngine` |
| `PhiDomainKeyManager` (domain key through the key client) | Nobody: made only in `buildPhiSyncEngine` |

The legacy controller, engine, helper and invalidation coordinator are assigned only inside the
two unreachable builds (`PhiChromiumCoordinator.swift:393`, `:858-916`); every other use is an
optional chain on nil. What remains of legacy sync code on reachable paths: the pure
`SyncKeyController.uniqueDisplayName` (`DataCoreProfiles`), `SyncedDeletionNotice` reading the
unconfigured gate, and the launch snapshot of the legacy telemetry (`SyncLaunchAnalytics.snapshotProperties`,
values that the key layer cached in the defaults before A2).

## The launch snapshot (C1)

The launch-time `user_defaults_snapshot` (telemetry; compiled out of the open-source build
as before) is taken before any account is mounted. Before C1 it read the legacy key layer's
mirror (`SyncLaunchAnalytics`), whose writers stopped with step A2, so it reported what the
legacy client had cached as this launch's state. Since C1 it reads
`DataCoreLaunchAnalytics`, a mirror of what the core said about the last mount.

| Property | Before (legacy mirror) | Now |
| --- | --- | --- |
| `sync_enabled` | The legacy pairing gate's `isPaired` | Whether the last mount's store was paired: true when its unlock started or its status was `unlocking`, `resolving`, `ready`, `waiting`, `notSignedIn`, `deviceKeyMissing` or `deviceKeyUnavailable`; false when the unlock answered `notEnrolled`, the status was `needsJoin` or `stopped`, or the store never syncs (the guest's, the open-source build's); false when no mount said so (also after a sign-out or an account switch) |
| `sync_paired_device_count` | The legacy device listing's active devices | Not sent: the core's status gives no device count (device management, A7) |
| `sync_account_profile_count` | The legacy Profile listing's size | Not sent: the core's status gives no Profile count |
| `sync_default_flagged_profile_count` | The legacy envelopes' default flags | Not sent |

The mirror is one boolean in the standard defaults (`metrics.sync.core.paired`); the first
mirror removes the four legacy keys, which nothing reads any more, and the sign-out reset
(`PhiChromiumCoordinator.invalidateSyncKeyController`) clears both. Nothing of the account, its
keys or its devices is sent. Hostless witness: `LaunchAnalyticsTests`.

## The eleventh setting (N1)

Core ABI 1.41 (the owner's decision of 2026-11-22): `newTabsAtTop` ("Open new tabs at top") is
the eleventh ordinary synced setting. It is in `DataCoreSettings.keys` and
`DataCoreSettingRows.ordinary`, so the capture of a fresh store's first rows carries it (the
core refuses a ten-key `InitializeAccount`), the read model's settings list it, the mirror sends
the app's writes of it and writes the store's value into its `UserDefaults` place, as for the
other ten. Its `UserDefaults` place is therefore no longer one value for the whole device: it is
the cache of the mounted store's value and switches with the account. A value that the user set
device-wide before: at the first mount of a store that has no rows yet, it is the capture, as for
the other ten; for a store that already exists, the store's value stands and replaces the place's
value at the mount (a store written before ABI 1.41 shows the core's default, false). Readers
(`BrowserState.opensNewTabsAtTop`, the tab section) read the place as before.

## The Chromium passphrase (step A6)

Core ABI 1.39 (the owner's decision of 2026-11-22). `getPhiProfileSyncInfo` answers from the
core: `{uuid, passphrase}` of the Profile, the keys the legacy layer gave Chromium.

| Concern | Rule |
| --- | --- |
| Where it lives | `AccountDataCore.chromiumKeys` (`DataCoreChromiumKeys`): in memory only, one entry per Profile that the core answered `ready` for, with the account Profile's UUID from the same answer. Chromium asks synchronously on its UI thread, so the app must hold it, as the legacy layer held its resolved keys |
| Filled | `chromiumPassphrase(profile:use:)` for every Profile of the read model and every Profile held, when the unlock reaches `ready` and after every `onChromiumKeysChanged`; refreshes run one after another. The secret is copied out of the binding's buffer inside `use` (which the binding wipes) |
| Gone | On any refusal (`locked`, `withdrawn`, `unmapped`, `notEligible`) and on a failed ask, for that Profile; at the mount's close, which every sign-out and account change does (`AccountDataCore.close` → `dropAll`); a refresh still running when the drop comes changes nothing. The Swift `String` that held it is released, not zeroed |
| Never | In a log line (the notes name the Profile and the answer only), the defaults, a file, telemetry or a crash breadcrumb |
| Chromium told | When what is held changes (an entry appears, changes or goes), `notifyPhiSyncKeysChanged` on the bridge, as the legacy key layer's `notifyChromium` did; Chromium then asks again |
| Who | Only an account's mount that may sync (`syncAllowed`); `getPhiProfileSyncInfo` answers nil for the guest and the open-source build, which never ask |

Witnesses (hostless): `ChromiumKeysTests` — the cache follows every answer and tells of each
change; nothing survives a drop, and a late answer counts for nothing; on a real session against
the synthetic service, a new account unlocked to `ready` hands out the default Profile's 64-hex
passphrase with an account Profile that the service holds, an unmapped Profile gets nothing, and
no note or request body contains it. Needs a real run: that Chromium's own sync of each Profile
unlocks with it.

## The sync report (step A7a)

Since 2026-12-01 the pane also shows why the account's store is not in use, when it is not
(`AccountDataCore.storeProblem`, `DataCoreStoreProblemFeed`): an admission that refused the
account's directory, or a mount that failed after the core's own retries (its mount policy ends
in an unavailable store that waits for someone to ask again). The line stands above the status
with "Try Again", which calls `open()` again; the next mount that delivers its first data clears
it, and only the latest attempt's outcome counts. Before this such a store was only logged and
tried again when something happened to ask for the session. The third case of
`DataCoreStoreProblem` is a mounted runtime that ended without the app's close (a panic poisons
an account's runtime; `AccountSession.onEnded` tells it with `.withoutClose`, since the core's
binding of the same day): `AccountDataCore.runtimeEnded` closes that mount, which releases its
handle and ends its read model, sets the line, and mounts the account again at once the first time
in a run; a mount that ends that way again stays closed until "Try Again" or another caller of
`open`, so that a store that poisons every runtime does not mount in a loop. This reaction is
compiled and has no test: no test can poison a runtime of the shipped library.

Seen on a device (the virtual machine, 2026-12-01): with the store's lock held by another process
the launch ends with `MOUNT_FAILURE_LOCK_BUSY`, the pane shows "This account's data on this Mac
couldn't be opened." with "Try Again", sync as off and the setup's button disabled; "Try Again"
while the lock is held leaves the line, and after the lock's release it mounts the store, the line
goes and the account's data is back in the window. The window itself shows no Space, Pin or
bookmark while the store is not in use. By the owner's decision of 2026-12-01 it says so: about a
second after a store problem stands, `AccountDataCore.presentStoreProblem` shows an alert on the
browser's window with the problem's line, "Your Spaces, pinned tabs and bookmarks aren't shown
until it can be opened. Nothing was deleted.", "Try Again" (which opens the store again) and "Not
Now"; once in a run, and again after a "Try Again" that failed. The alert closes by itself
when its problem no longer holds (2026-12-25, after a device run in which the note of a running
import, "Importing this account's data from an earlier version of Phi…", stayed on screen for
minutes after the import had activated and the store had mounted): a store that opens, or
another problem, ends the sheet (`AccountDataCore.storeProblemChanged`, the rule
`DataCoreStoreAlertChange`). After the note of an import the import's outcome is told anew, so a
refused or failed import is still shown; after a failure the alert stays once a run. "Try Again"
on the note of a running import, or after the store opened, starts nothing: `start` refuses while
an import runs, or returns the running mount. After a refused or failed import it runs the import
again. Hostless witnesses of the rule:
`SyncReportTests.testTheStoreAlertClosesWhenItsProblemNoLongerHolds` and
`testAnImportThatActivatesEndsItsNoteInTheFeed`; the sheet's code itself has no hostless test. The run also showed that the device list, asked for while the store was
not in use, stayed at "Couldn't load sync information": since then the pane reads the list again
when the line clears, and when the mount's sync becomes ready while the list holds no answer
(compiled; the app code of the pane has no hostless test). Witness of the feed:
`testTheStoreProblemIsTheLatestAttemptsAndAMountClearsIt`; the pane's row is compiled and has not
been seen on a device.

Core ABI 1.40. `AccountDataCore.syncReport` (`DataCoreSyncReportFeed`) follows
`onSyncReport` per mount; the Sync pane shows it below the status (`DataCoreSyncReportLines`):
"Up to date" or "Syncing…", the last success of this launch ("Last successful sync on this Mac:
…"), or, before the first one, "No sync has finished since Phi started. The time of the last
sync isn’t kept between launches."; a message per problem (the legacy pane's wording for offline,
a service error, an expired sign-in and a reset; new for a removed Mac and an unnamed failure
with its count; since core ABI 1.67 a Keychain that cannot be read now has the status line's
words, "Phi can’t read this Mac’s sync key right now", never the missing key's);
`setupRequired` offers the setup row again. No device list and no removal (the
core's part is being built). The launch snapshot (C1) is unchanged: the report makes none of its
values wrong. Hostless witness: `SyncReportTests`.

## The data folder guards (G)

The coordinator's decisions of 2026-11-22 from the survey of open point 17, for this branch;
each only refuses or closes, deletes or rewrites nothing, and is to be lifted when the core's
export and staged restore exist (`DataCoreDataGuards`).

| Guard | Where | What happens |
| --- | --- | --- |
| E3 | "Back Up Phi User Data" (`performPhiUserDataBackupExport`) | The browser-data checkbox is off and disabled, with "Browser data can’t be backed up in this version. AI data can."; the archive holds only the AI data that the Sentinel companion exports (its own archive, not the Phi data folder, neither the core's nor the legacy store). The backup offered before "Clear data" is the same |
| I1 | "Import Phi User Data" | Refused at once with "Importing Phi user data isn’t available in this version … Nothing was changed." |
| Guest recovery | `LoginController.retryPendingGuestDirectoryCleanupIfNeeded` | An older guest import journal is not finished into an account whose directory the core claimed (`core/claim.json`); the journal and the guest's data stay, and a log line says so |
| T1 | Phi's Time Machine, Restore | Every restore is refused with an honest message; the backup stays and can still be deleted. Whether a backup's package predates the core cannot be told reliably: the record carries the package's version and build, and this branch's builds use the same version and build scheme as the builds before it |
| C1 | "Clear data" (`beginClearUserDataFlow`) | The core's mounts close first (`AccountDataCore.closeAll`, at most 5 s, as account deletion waits), then the folder is moved aside and the app quits |

Witnessed hostless: the decisions (`DataGuardsTests`). Read from the code, not run: the alerts,
the disabled checkbox, the close before clearing.

## The app-hosted tests and the core (step T)

In a process that hosts XCTest (`DataCoreTestIsolation.isHostingTests`: Xcode's test
environment or the XCTest framework), every account's core directory and the device's native
Profile record are under one temporary directory of the process instead of Application Support,
without any opt-in: `AccountDataCore.shared(for:)` and `DataCoreChromiumProfiles.record` take
their directories through it. A test that binds a `SpaceManager` therefore cannot mount a store
under the real data folder. A compile condition cannot do this: the app-hosted tests run the app
binary of the scheme's test configuration, and `DEBUG` is also set in the configuration that
Nightly builds ship with. A shipping app never loads XCTest and Xcode does not start it with
the test environment, so the redirection does not apply in normal use; it is not unreachable,
though: a shipping app started with one of the three environment variables
(`XCTestConfigurationFilePath`, `XCTestBundlePath`, `XCTestSessionIdentifier`) gets the
temporary root, so the real data folder is then neither read nor written and the app shows an
empty store. That is accepted as the price of a seam without opt-in. Hostless witness:
`DataGuardsTests.testATestProcessKeepsTheCoreOutOfTheRealDataFolder`.

The fixture `CoreBackedStore` (`Tests/PhiBrowserTests/CoreBackedStoreFixture.swift`) mounts a new
account's store (it asserts that the core's directory is under `DataCoreTestIsolation.root`),
writes its first rows as the app does (the native Profile list it is given; the first Profile owns
the default Space `default-space`), makes the account's `localStorage` a `LocalStore` in a
temporary directory, and seeds only through the core's commands and the app's facades: Spaces
(`addSpace`, `editSpace`, `rebindSpace`, `seedSpaces` by key, the first key becoming the default
Space), URL rules (`addRule`), bookmarks and folders (`addBookmark`, `addFolder`, or
`submitBookmark`/`submitFolder`, which answer the ID that the core planned at submission, as the
legacy writes answered at once), Pins (`addPin`, the Pin scope with `changePinScope`). The core
mints every ID, so a test takes the IDs that the seeding answers (a test that named rows by key
maps the key to the minted ID). Reads for assertions go through the facades
(`storedBookmarks(parentId:profileId:spaceId:)` and `storedBookmark(with:)` on `LocalStore`, test
code only, give the facade's rows the member names of the legacy row). A synchronous test seeds
through `blocking`/`makeBlocking`, which spin the main run loop; an asynchronous test uses the
`async` calls, because a run loop nested in a main-actor job does not drain the main queue.

The conversion (2026-11-22, the implementer's choices; the standard is the coordinator's: each file
compiles in `build-for-testing` in both configurations, mounts only through the fixture, seeds only
through the core and asserts what the app does on this branch). Nothing here ran: the app-hosted
tests are never run on this machine. 41 files: 33 converted, 7 deleted, 1 kept; 737 test functions
before, 491 after. The four files that the removal of the legacy layers had taken out of the target
are deleted or converted, and the target's exception set (`DC0A…6C`) is gone.

| File (tests before → after) | Decision | What changed, and the rule where the core's differs |
| --- | --- | --- |
| The 12 that bind a `SpaceManager` (`ContentFullscreenFloatingSidebar` 10, `FloatingSidebarResize` 12, `FloatingSidebarSpring` 5, `FloatingTrafficLightsOptionZoom` 4, `PeekPanelSize` 17, `ShellFullscreenOwner` 7, `ShellWindowTitle` 5, `TabSwitchAllSpaces` 4, `SpaceSwipeTransition` 12, `SpaceDeletion` 5, `HostedSidebarState` 50, `LaunchDataDirectory` 9; unchanged counts) | Converted | Spaces seeded through the core by key (the first key is the default Space renamed), a wait until the manager shows them; `SpaceDeletion` reads the strip instead of `getAllSpaces`; `LaunchDataDirectory`'s reopen test reopens the core's store of the account |
| `SpaceStoreLifetime` (7 → 4) | Converted, 3 deleted | Each account a core store with its Profile, Space and rule; the store identity is the `LocalStore` instance. Deleted: the retained presentation after a terminal close (the core hands value rows, no managed object outlives a close), the empty target (a bound store always gets its first rows), the legacy publishers' completion (removed; witness `ReadModelTests.testTheEndOfTheMountPublishesNothing`). The queued-save test became a late change of the source store after the rebind |
| The 10 that seed bookmarks (`BookmarkFaviconOriginNavigation` 7, `BookmarkManagerScope` 15, `BrowserStateAutoPeekLink` 13, `BrowserStateBookmarkLayout` 21, `BrowserStateGroupTabsOpenedFromLinks` 24, `BrowserStateSplitBookmarkPaneMark` 20, `BrowserStateSplitBookmarkRestore` 14, `BrowserStateTabGroupBlock` 17, `SidebarDiffableSnapshot` 36, `BookmarkStoreFirstDelivery` 3; unchanged counts) | Converted | Bookmarks, folders and Spaces through the core; a caller-chosen guid became the minted or planned ID; stored rows read through the facade (`record`, `tree`). `BookmarkManagerScope`'s scope test asserts the fixture account's ID instead of a fixed one |
| `BrowserStateMultiSelection` (83 → 78) | Converted, 5 deleted | 57 legacy writes became facade submissions; the Pin check reads the Pin facade. Deleted: the five tests that called the legacy store's `moveBookmarks`/`cloneBookmarks` directly (legacy behaviour; witnesses `BookmarkAdapterTests.testSelectionsSpaceMovesDeletionsAndCopies`, `BookmarkFacadeTests.testAFolderSelectedAloneIsCopiedWhole`, `testACopyListsTheTreeOrderAndLeavesUnknownRowsOut`) |
| `BrowserStateTabBinding` (18) | Converted | Pins and bookmarks through the core; the Space-scope seed makes a Pin under the Profile scope and changes the scope to Space through the core (the core copies it under new IDs, as the legacy migration did) |
| `BrowserStatePinnedTabEditCrossSpace` (25 → 17) | Converted, 8 deleted | The Pin seeded and edited through the Pin facade, read with `record(id:)`. Deleted: the five favicon persistence tests and the non-canonical favicon write (they drove the legacy row's favicon writers), and the two scope-migration rebind tests (legacy lineage); witnesses `PinAdapterTests.testAScopeConversionDeliversItsNewIdsThroughTheFollowerAndThroughTheCommand`, `testWithoutTheNewIdsAPlaceRebindsByUrlOrDrops`. The window's favicon persistence through the facade is witnessed by nothing that runs |
| `BrowserStatePinnedTabScopeVariantSync` (5 → 2) | Converted, 3 deleted | The unpin and the detach of removed Pins seeded through the core. Deleted: the variant merge of a widening and its lineage rebind (the core's rule: copies that differ only in device data merge, others stay; witnesses `PinAdapterTests.testAWideningMergesCopiesThatDifferInPlaceAndIconAndRemapsBothToOnePin`, `testAWideningLeavesAMemberWhoseCopiesDifferWithoutItsSplit`) |
| `FaviconBackfill` (19) | Converted | The migrated Space, bookmarks, splits and Pins through the core; images written and read through the facades (`setImage`, `record(id:).favicon`) |
| `LibrarySpaceContents` (11 → 7) | Converted, 4 deleted | Profiles `p`, `q` and Spaces through the core; the move through the facade's `moveToSpace`; the rename and the change of Profile through the core's Space commands. Deleted: the legacy store's cross-Space folder move, its cycle and stale-scope refusals, and its two bookmark/Pin conversions (witnesses `BookmarkAdapterTests.testAMoveTranslatesTheAppIndexAndAMissingFolderIsRefused`, `PinAdapterTests.testTheRemapOfAConversionAndOfATransfer`) |
| `LocalStoreProfile` (41 → 25) | Converted, 16 deleted | The migration and the backup import's `upsertProfileDisplayNames` stay on a legacy store alone (kept code); the BrowserState tests on the core; the import persistence reads the facade. Deleted: the legacy readers' tests (`getAllPinnedTabs`, `fetchBookmarks`, `fetchBookmarkTabs`, `updateLastSeen`), the legacy Arc and Chromium import writers and their reorder (the import goes through `importBookmarks`; witness `BookmarkImportTests`), and the persisted pinned URL refresh (covered by the converted `testPinnedTabURLEditRefreshesClosedCopyInOtherSpace`) |
| `SpaceManagerDefaultSpaceProfileBinding` (7 → 6) | Converted | The two legacy `ensureDefaultSpace` tests became one: the first rows give the default Space to the owner Profile (read from the core) |
| `SyncableSettingsTests` (45 → 4; moved out of `Sync/Phi`) | Converted | The registry that stays: the eleven keys (the two legacy mirror members are gone), the layout's read fallback, a value that does not fit is dropped. The engine half's 41 tests went with it (witness `SyncedSettingsTests`) |
| `LocalStoreWriteRollback` (1) | Kept, reads changed | The legacy store's writer queue (kept); reads the rows through `getMainContext` instead of the removed `getTab`/`getAllTabs` |
| `LocalStoreBookmarkThrowing` (41), `LocalStorePinnedTabTransfer` (24), `LocalStoreURLRuleThrowing` (51) | Deleted | The legacy writers they tested are removed; the core owns the rules (witnesses `BookmarkAdapterTests`, `BookmarkFacadeTests`, `PinAdapterTests`, `PinFacadeTests`, `RuleTests`, and the core's own suites) |
| `PinnedTabScopeTests` (28), `SpaceCreationOrderTests` (4), `LocalStoreProfileDeletionTests` (2) | Deleted | Legacy Pin scope migration, Space order and Profile cascade, removed with their writers (witnesses `PinAdapterTests`, `SpacesTests.testACreationNamesItsSpaceBeforeItIsSentAndLandsAfterItsAnchor`, `ProfileDeletionTests`) |
| `GuestDataMigrationTests` (15) | Deleted | The legacy guest import, which sign-in no longer runs (owner's decision of 2026-11-17: a guest's data is not moved into the account in M5); witness `GuestTests` for the guest's store |

The per-file record with every removed test name is the implementer's scratchpad `a7/counts.tsv`.
Two harnesses that extracted removed legacy code are deleted with their fixtures:
`test-bookmark-query.sh` (`Tests/BookmarkQuery`, the legacy bookmark publisher's query) and
`test-bookmark-notifications.sh` (`Tests/BookmarkNotifications`, its save evidence).
`test-omnibox-local-store.sh` extracts the Pin scope reader up to `browserDataSettings`'s end now.

What nothing covers after the conversion: the deleted app-level behaviours that the core does not
witness hostless (a window's favicon persistence through the Pin facade, the live tab's rebind
after the core's scope conversion in a window), and every converted test's run. Assertions that
compare stored URLs keep the legacy spelling; whether the core's normalization keeps it is
unverified until a run.

## The join by approval, the asking Mac (core ABI 1.59, 2026-12-04)

Pinned to core `4349788` (core `m6` with the join by approval, ABI 1.60; the coordinator's re-pin
of 2026-12-04, in the same commit as these pages, because the setup switches over the core's setup
stages and join cancellation outcomes, which gained cases). Hostless witnesses: the flow over
scripted works (`JoinByApprovalSetupTests`) and both sides on real sessions against the synthetic
service with the join routes of sync-service `8c5b3d8` (`JoinByApprovalSessionTests`: a Mac on the
core asks and a legacy device approves with the legacy envelope; a cancel while waiting, a deny and
an expiry; a legacy device asks and a ready Mac on the core lists it with the legacy code, refuses
another code and approves the compared one, and denies a second request).

The owner decided on 2026-12-03 that the join by approval is built before the coordinated
delivery; the core's design and the coordinator's rulings of 2026-12-04 are in the core's
`docs/sync-design.md` and `docs/m6-plan.md`. When the account has keys the setup shows the
legacy client's choice (`joinMethod`: "Request approval from another device" or "Enter a
recovery code"). A request (`joinByApproval`) shows the legacy waiting page
(`waitingForApproval`: "Waiting for approval", the instruction to open Settings → Sync on an
authorized device and compare the code, the code in a monospaced box that cannot be selected,
"Expires: …" when the core knows the expiry, and "Use a recovery code"; its one Cancel is the
sheet's, since the device run of 2026-12-07 found a second one inside the page). The flow reads the
request every 3 seconds (`checkJoinApproval`) while the page shows; an approval goes on to the
registration and the pairing as a join with the code does; a denial or an expiry shows the legacy
pages with "Try again" and "Enter a recovery code"; too many waiting requests shows the legacy
message. A request that the core holds (`SETUP_STAGE_AWAITING_APPROVAL`) shows the waiting page
again at the next start. The sheet's Cancel withdraws the request (`cancel()`: `cancelJoin`) and
ends at "Setup was cancelled", as every cancelled join does; "Use a recovery code" withdraws it and
shows the code page. A withdrawal that went unanswered shows "Couldn't connect", and the core never
opens that request. The setup's introduction, shown before the core says whether the account
already has keys, says that a recovery code is saved first only when the account doesn't sync yet.
Closing the sheet keeps the request: the next setup shows its page again.

## Starting sync over (PHI-2002, core ABI 1.61 to 1.64, 2026-12-08)

A Mac that is not set up, on an account with keys, whose user has neither the recovery code nor
another device that can approve, asks the service to delete the account's synced data and sets
sync up anew; a Mac that is set up sees such a request of another device and lets that device join
instead or declines it. The core does the work (core `docs/host-integration.md`, "Asking to start
sync over (ABI 1.64)", and `docs/sync-design.md`, "Answering a request to start sync over"); the
app sends the works, shows the pages and reacts. Pages, wording, catalog keys and order of steps
are the development line's at `3d5863f2` (`ResetRequestStrings`, `ResetApprovalStrings`,
`ResetRequestViews`, `SyncResetApprovalAlert`); its journal, API client and state machine are not
ported: the core owns them.

| Part | Rule |
| --- | --- |
| Which builds | `DataCoreSyncBackend.offersStartOver`: every build since the merge of the dev line at `ea473d12`, as the development line's `KeyEnvelopeAPIClient.resetRequestsAvailable` since `7065e3b4`: production has had the routes since 2026-12-09. Until that merge it was the builds that talk to the staging service (DEBUG with staging Auth0, Nightly/Canary), as the owner's decision of 2026-12-08 kept asking to test builds while production had no routes. No user-facing switch |
| The flag | `DataCoreAdmission.request(…, startOverRequests:)` sets `OpenRequest.start_over_requests` for an account's mount of such a build; never for the guest's store. Without it nothing changes: the core lists, approves and denies such a request's join request as an ordinary one, and the setup offers no "Start over" |
| Answering (Settings → Sync) | The pane's 3-second request poll (`DataCoreDevicePaneWork.refreshRequests`, only while this Mac's sync is ready), and a read at once on the core's notice (below), keeps `JoinRequests.start_over` apart from the requests to join. The Devices card shows the banner "A Mac asked to start sync over" with the asking device's name and platform, when it asked, from when it can delete, and Approve and Decline; once the core says it can no longer be approved (`approvable` false) only Decline, with the after-date text. Approve shows the code step ("Check the code", the request's code, "Same code, let it join" / Cancel); only "Same code" sends `ApproveJoinRequest(join_request_id, code)`. The alert hands the request that it presents to its buttons (`presenting:`): an alert clears its state at a button press before the button's task runs, and the first build, which read the request back from that state, closed the alert and sent nothing (seen on a device on 2026-12-08, fixed the same day; the pane's model is not in the hostless suite, so only a device shows this step). Decline sends `DenyJoinRequest(join_request_id)`, which the core answers `DECLINED_START_OVER`. After an answer an alert says what it means (`DataCoreStartOverAnswer`): approved ("That Mac can now set up sync. Nothing was deleted."), declined (the warning that someone may have access, with "Open Account Page"), or why it failed (`DataCoreJoinRequestText`; a request that no longer waits reads "That request already expired."). The app never answers for the user |
| Asking (the setup sheet) | The join-method page offers a third choice, "Start over without the old data", only when the flow has a start-over context (`AccountDataCore.startOverContext`). Explanation (five statements) → Continue → the fresh sign-in ("Sign in to continue", Cancel) → `StartOver(name, "macos")`. `PENDING`: the waiting page "Start over requested" with the date (`execute_after_ms`, medium date and short time) and this Mac's code, "Cancel request", and the sheet's button reads Close (closing keeps the request; the next setup shows its page again, as `START_OVER_PENDING` at a start reads it with `ReadStartOver`). While it shows, `ReadStartOver` every 3 seconds, and at once on the core's notice (below). `READY`: "Ready to start over" with Cancel request and Continue (not the default button). `APPROVED`: `CheckJoinApproval`, then the registration and the pairing, as a join by approval. `DENIED`, `EXPIRED`, `BLOCKED`, `DEVICES_ACTIVE`, `REQUEST_EXISTS`: the development line's refusal pages, Back to the join choice ("Start over again" after `EXPIRED`). `EXECUTED` or `ACCOUNT_EMPTY`: `CreateAccountKeys`, the first-device setup with its recovery code. `CONFLICT`, `DEVICE_KNOWN`, `NOT_OFFERED`: "Couldn’t send the request to start over." with Try again |
| The deletion | `FinishStartOver` only from the ready page's Continue (`DataCoreSetupFlow.finishStartOver`), once for each press: the page changes before the work is sent, so a second press sends nothing; no answer sends it again. An unanswered one shows "Couldn’t start sync over. Try again.", whose Try again reads where the request stands (`ReadStartOver`, which never deletes) and shows the ready page again for a new press. `TOO_EARLY` goes back to the waiting page |
| The fresh sign-in | `AuthManager.reauthenticateInteractively()`, the development line's at `3d5863f2` (Auth0 web auth with `prompt=login` and `max_age=0`; another account's sign-in is refused and stores nothing; the current session stays on any failure). `StartOver` is sent only after it answers `signedIn`. `STALE_AUTHENTICATION` asks for one more sign-in and one more `StartOver`; a second `STALE_AUTHENTICATION` shows "Couldn’t confirm a recent sign-in. Try again in a few minutes." and sends nothing more. Cancel while the browser waits ends the sign-in and takes no late answer |
| Logs | Page names and the core's outcome names only; no code, date, name, token or identifier |

**Wired (2026-12-08, core `a5b7301`).** The binding gained the four works and
`onStartOverNotice` (no Rust or ABI change). `AccountSession` conforms to
`DataCoreStartOverWorks`, so `AccountDataCore.startOverContext` is set wherever
`DataCoreSyncBackend.offersStartOver` is true, and nil elsewhere, where nothing is offered.

| Part | Rule |
| --- | --- |
| The core's notice | `Event.start_over_notice` (ABI 1.62, only where the mount sets the flag): `AccountDataCore` hops it to the main thread (`startOverNotices`). While Settings → Sync is open, the pane reads again at once: with the setup sheet open, the sheet's waiting or ready page reads its request (`DataCoreSetupFlow.startOverNoticed`; nothing on any other page, and nothing while a work of the page runs); otherwise the pane reads the requests of other devices. The 3-second reads stay as the fallback |
| After a restart | The core keeps the request in the store. The app does not open the setup sheet by itself at launch (as for a join by approval that waits): "Set up sync on this device" in Settings → Sync starts the flow, whose `InspectSetup` (or, for a stage that reads the account first, `CreateAccountKeys`) answers `START_OVER_PENDING`, and the flow shows the waiting or ready page from one `ReadStartOver`, sending nothing else |

**Not built.** The development line's app-wide "Was that you?" alert (shown at unlock, on the
account event, at stream `ready` and on a fallback tick): a set-up Mac sees another device's
request only in Settings → Sync (the coordinator's ruling of 2026-12-08). The setup sheet is not
opened by itself at launch for a request that waits. The "Start over pending" and
"Ready to start over" rows of Settings → Sync: the setup sheet shows the request instead. The
"Learn more" link of the explanation (the Help Center link helper is not on this branch). The code
step is a SwiftUI alert, so its confirming button may take Return, where the development line's
`NSAlert` gave it none.

Hostless witnesses: `StartOverAnsweringTests` (the flag only for an account's mount that offers
it; the pane keeps the request apart and drops it when it cannot answer; each answer's message)
and `StartOverSetupTests` (no offer without the context; sign-in, request, waiting page with date
and code, reads, ready page and the deletion only on Continue; a second press and an unanswered
Continue send no second deletion; one more sign-in after a stale one and no loop; a sign-in that
did not go through sends nothing; an approval joins and deletes nothing; each end's page; Close
keeps the request and Cancel request withdraws it; after a restart the stage or the keys' answer `START_OVER_PENDING` shows the page from one read; the notice reads at once only on the request's pages).

## Device management (step A7b)

Core ABI 1.42 and 1.43. The Sync pane lists the account's devices and offers three actions on
this Mac (`DataCoreDevicesCard`, `DataCoreSyncPaneView.swift`).

| Part | Rule |
| --- | --- |
| The list | `AccountDataCore.listDevices` (`listDevices()`): name, platform, status, the time it was added and, for a removed one, removed; "(This Mac)" from `thisDevice`. Read when the pane binds, after every cleanup, when a setup paired this Mac and when the setup sheet closes (`setupPaired`, `closeSetup`; before 2026-11-25 the list did not show this Mac after a setup until the pane was opened again); `listed`, `notSignedIn` and `unavailable` each show as a state. The core runs one key-service work of a mount at a time and answers another that arrives meanwhile `busy`, doing nothing, so the pane's works (the list, the request poll, Approve, Deny and the cleanups) run one after the other (`DataCoreDevicePaneWork.run`); a list read that still meets other work is never shown: the last list stays (or the card keeps loading) and the next poll reads again. Before (device run of 2026-12-07) the read at the pane's opening met the first poll and the card showed only "Setup is still busy…" while the pane stayed open. Witnesses: `DevicePaneWorkTests`. No removing of another device (the coordinator's ruling R7 of 2026-12-04) |
| Requests to join (core ABI 1.60, 2026-12-04) | While the pane is open the model reads `AccountDataCore.listJoinRequests` every 3 seconds, as the legacy pane polls, and only while this Mac's sync is ready (none otherwise); no poll runs while the setup sheet shows, whose steps it would meet. Each row shows, as the legacy pane does, the name and platform, "Expires: …" and "Verify this code matches the other device: XXXX-XXXX", with Approve and Deny; the text is not selectable, because the poll can remove a row mid-drag. Approve sends the row's code, which the core compares with the request it reads again before it seals the account key inside the core; a legacy asking device and one on the core alike. `DataCoreJoinRequestText` says what an outcome needs (expired, changed, not ready, not an approver, signed out, unavailable); approved, denied and resolved elsewhere need no words |
| The cleanup's note | The message of the last cleanup stays under the list until a setup pairs this Mac again; `setupPaired` clears it (before 2026-11-25 "This Mac was removed…" stayed beside the three actions of a Mac that syncs again) |
| The actions | "Remove This Mac…", "Reset…" and "Set Up Again…", shown while sync is ready (since 2026-12-03 Remove and Reset also at "This Mac’s sync key is missing" and at "Sync is off" on a Mac that the account's list shows active, never at "needs join": "The sync state of a synced account (M6-4, Mac half)"), each after the app's own alert. The removal's alert says that this Mac can sync again after a setup with approval from another device or the saved recovery code. The reset's alert says that it deletes everything the account holds for sync at the service, for every device, works only when this Mac is the last device that syncs, and cannot be undone. `AccountDataCore.runCleanup` sends the work; every `SyncCleanup` outcome has a message (`DataCoreCleanupText`) |
| Pending | A cleanup is kept as pending in the app's record (`core/sync-cleanup.json`, `DataCoreCleanupRecord.pending`) only when the core began it (`DataCoreCleanupWork`, `DataCoreSyncCleanup.swift`): an `otherPending` answer (the core read a journaled cleanup of the named kind), a `pending` reconfiguration (journaled before its first effect), a `pending` resend of the work that the record keeps, and a `pending` removal or reset during which the app was handed one of its journaled steps. Those steps (`DataCoreEffectTally.isCleanupStep`, counted when the effect is handed to the app, before anything answers it) are the operation-bound `PUT /keys/v1/revoke-operations/{operation_uuid}` or `PUT /keys/v1/reset-operations/{operation_uuid}` that the protocol documents for `RemoveThisDevice` and `ResetAccountSyncData` (`DataCoreEffectTally.cleanupStepPaths`), and the `quiesceSync`, `syncArtifacts` and `deviceKeyRotation` effects; the core issues them only after it journaled the cleanup, and the setup's works run one at a time. The kept work is sent again at every mount (`AccountDataCore.install` → `resumePendingCleanup`) and by the pane's continue button; while it is pending the pane offers nothing else (no actions, no setup). Its message is "This didn’t finish yet. Phi continues it the next time it starts, or now with the button below. Sync stays off until it finishes.", and its button says what it continues ("Continue Removing This Mac", "Continue Reset", "Continue Setting Up Again", `DataCoreCleanupText.continueTitle`), so that it is never taken for the unlock's Try Again. `AccountDataCore.runCleanupResult` and `resumePendingCleanup` go through `DataCoreCleanupWork` |
| A removal or reset that the core never began | The core answers `pending` also for a removal or reset cut off before its journal, with nothing staged, replaced or sent and the old key kept: its key check waits for the Keychain or finds it unreadable (core ABI 1.67, the app answered `deviceKeyUnavailable`), the device list of an imported enrollment whose key the store does not know gets no answer, or the mount closes (a sign-out, a quit) while either waits. The answer is the same `pending` as for a journaled work, so `DataCoreCleanupWork.unbegun` decides by the evidence above: a removal or a reset that the user started (not a resend) and that answered `pending` without a journaled step is kept nowhere and never sent again by the app. The pane says "Phi can’t read this Mac’s sync key right now, so nothing was changed. Unlock your keychain and try again." when the app answered a device-key effect unavailable meanwhile (counted before the answer is completed), otherwise "Couldn’t connect to sync. Check your connection and try again."; it offers the actions as before, each with its confirmation. Sync was not stopped and nothing says that it was; Sync Now runs. Before this, such a work was kept as pending, and a later mount with a readable Keychain sent it again: a reset deleted the account's synced data without a new confirmation (an unreadable Keychain, a close while the Keychain's answer was outstanding, an unanswered device list). The rule fails towards sending nothing without the user: were the evidence ever missed for a journaled cleanup, the journal stays in the core and holds sync, and the user's next removal or reset of that kind continues it after its confirmation. Only a distinct outcome of the core would make the rule exact |
| The barrier (`quiesceSync`) | `DataCoreCleanupEffects` records `{reference, epoch}` in the record first, then drops the Chromium passphrases (`chromiumKeys.dropAll()`, which tells Chromium) and closes the invalidation stream of the mount. While the record holds a barrier — also after a relaunch, and also when the record cannot be read — `refreshChromiumKeys` and `requestSync` do nothing, so no passphrase is held and the app asks for no round. The barrier ends when a new enrollment's unlock reaches `ready`. The core asks the barrier again after a restart; a repeat only rewrites it. A record that cannot be written answers "not quiesced", which ends the work as `pending` |
| Artifacts (`syncArtifacts`) | Lookup answers which listed artifacts are absent, whether the barrier of the same reference and epoch holds, and whether the app's receipt exists. Removal needs that barrier, removes this branch's instances, then writes the receipt in the record |
| The account deletion | Also deletes every candidate and replaced key of the account that an interrupted rotation left (`AccountDeletionLocalDataRemoval.removeRotationKeys`, `DataCoreDeviceKeyStore.removeRotationItems`); clear data removes no device key, so it removes none of these either |
| Key rotation (`deviceKeyRotation`) | `DataCoreKeychainDeviceKeys` keeps the candidate and the replaced key as items of the same service, class and access as the active key (`device-x25519-v1:<account>:candidate:<reference>`, `…:old:<reference>`). Stage takes the key once with `takeDeviceKey(for:_:)`, keeps the first candidate, and wipes its own copy; activate makes it the active key and keeps the old one; retire deletes the old one. Activate is accepted only when the active key is the effect's `expected_old` or there is no active key at all (the contract of `DeviceKeyRotation` since core M6-4 fix B, the coordinator's ruling B1 of 2026-12-03; before, an absent key was refused); any other active key is refused (`unavailable`) and stays. Over an absent key nothing is kept, so the answer says the old key is retired at once (the candidate is active and no old key is kept under the reference), which the contract allows; RETIRE then deletes nothing. The key never reaches a log, a note, the defaults, a file or telemetry |

The artifacts of the version-1 allowlist on this branch:

| Artifact | On this branch |
| --- | --- |
| Resolved key caches | The Chromium passphrases held in memory (`DataCoreChromiumKeys`); removed by `dropAll` |
| Enrollment, registration envelopes, mappings, owned cursors, engine state, setting sidecars, default-Space mirror, Space sync state, Profile deletion intents, legacy marker | No instance: the core keeps the store's sync state in its store, and the legacy key layer and engine that wrote these are not built on this branch. What an earlier legacy client left in the account's defaults or legacy directory is the M6 import source and is not removed |

Hostless witnesses (`DeviceManagementTests`, against the synthetic key service, with an in-memory
key store; nothing touches the Keychain): the list with this Mac marked; a removal to its end;
a removal interrupted after the stage and resumed by the same work; an unwritable barrier ending
`pending` and resuming; the last active device not removed and the reset refused while another
is active; the reset of the last device; a reconfiguration; the record and the artifact mapping.
Needs a real run: the service's revoke-operations endpoint (not deployed), the Keychain rotation
items, the pane on screen.

## The cleanup step (C2 to C4, 2026-11-22)

**C2, the app-hosted tests (`Tests/PhiBrowserTests`).** Reviewed file by file without a run
(they are hosted in the app); the per-file table is in the implementer's scratchpad
(`c2_review.md`). Of 358 files: 257 are valid as written (they need no stored row that a
core-routed reader should see and bind no account); 69 test legacy code in isolation (the
legacy sync layer under `Sources/Sync`, deleted in A9, and the legacy `LocalStore` code, the M6
reference), kept; 32 are broken by the branch: they seed legacy rows and then read or write
through code that now goes to the core (`BrowserState`'s bookmark and Pin managers,
`BookmarkManager`, `FaviconBackfill`, the Library contents), or they bind a `SpaceManager` to a
test account. Those need a core-backed fixture, which C2 did not build: binding a
`SpaceManager` opens the account's core store through `AccountDataCore.shared`, under the
account's real data directory (`Account.userDataStorage`), so a run of these tests on a
developer Mac would leave `core/` stores of random account IDs in the test host's Application
Support; a fixture needs a test seam for the core's directory and seeding through the core's
commands. Two files did not compile and were changed (unverified by a run):
`LibrarySpaceContentsTests` (`BookmarkManager.addFolder` answers the folder's ID through its
write ticket and no longer takes a `guid`) and `HostedSidebarStateTests` (the Sparkle notices
are guarded by `PHI_OSS_BUILD`, as the app guards them). The test bundle now compiles in the
open-source and the canary configurations (`build-for-testing`). No test was deleted.

**C3, the harness scripts (`build-scripts/test-*.sh`).** Run on the tree; three were not
run (`test-sidebar-media-ui` uses the network, `test-sidebar-footer` and
`test-page-screenshots` launch a fixture app).

| Harness | Cause | Verdict |
| --- | --- | --- |
| `test-shortcuts` | `ShortcutsKey.keycapTokens` moved to `Shortcuts+Custom.swift`, which the harness did not compile | Code that stays: repaired in the harness (it extracts the self-contained `ShortcutsKey` extension); passes, 34 tests |
| `test-bookmark-notifications` | The extracted legacy writer now names `OmniboxNativeQueryError` and `postOmniboxNativeDataWillChange` (omnibox commit `92ba12c5`) | Replaced: the legacy store's bookmark notifications; the bookmark facade over the core is covered by the hostless `DataCoreBookmarkStore` witnesses. With the two names stubbed the harness ran until its injected save failure, which aborts inside SwiftData on this macOS; left as is. Deleted on 2026-11-22 with the code it extracted ("The legacy store's writers") |
| `test-sync-convergence` | The slicer looks for `enum PinnedTabScope` in `LocalStore+PinnedTabScope.swift` (moved to `PinStore.swift` in P1); past that, `PhiPreferences`' new `SidebarPosition` and `PeekPanelSize` | Legacy engine: A9 |
| `test-sync-helper` | `SyncHelper.swift` needs `SyncAttentionReporter`, which the harness does not compile | Legacy sync helper: A9 |
| `test-sync-pairing` | The mapping-pass fixture names `SyncLaunchAnalytics`, which the harness does not compile | Legacy key layer: A9 |
| `test-sync-pin-scope-follower`, `-publication`, `-store` | Their extraction looks for `enum PinnedTabScope:` in `LocalStore+PinnedTabScope.swift` (moved in P1) | Legacy engine's Pin scope: A9 |
| `test-sync-space-replay` | `PhiSpaceSyncTable` and `inboundAcceptanceVersion` are not where the fixture expects them | Legacy engine: A9 |
| `test-sync-status` | The fixture uses `ownedHeldByReason`, which the extracted status code no longer has | Legacy status: A9 |
| `test-sync-unlock-retry` | Its last extraction, `viewModel.resolveMappingsAfterUnlock =` in `DevicesSettingHostingViewController`, is gone since A1 (the pane hosts the core's Sync pane) | Legacy key layer and pane: A9 |

The other 16 harnesses that ran pass; the six omnibox harnesses and the adapter suite pass in the final verification.

**C4, the Profile name rule.** `DataCoreProfiles` never called the legacy
`SyncKeyController.uniqueDisplayName`; it has its own copy, `DataCoreProfileNames.unique` (the
same suffix rule, without the legacy blank-name substitution, which the rename path never
reaches because it refuses a blank name). The legacy function now calls that copy after its
blank-name substitution, so one rule remains and A9 can delete `SyncKeyController` without
touching it. Hostless witness: `ProfileNameRuleTests`.

## The first-time setup (step A3)

Step A3 (2026-11-22): this Mac sets up sync for an account that holds no keys, over the
core's works (ABI 1.38; `AccountSession.inspectSetup`, `createAccountKeys(show:)`,
`confirmRecovery`, `registerDevice(name:platform:)`, `reviewPairing`, `confirmPairing`).
The flow is `DataCoreSetupFlow` (`Sources/DataCore/DataCoreSyncSetup.swift`), its pages are
`DataCoreSetupView` in a sheet of Settings → Sync, opened by "Set up sync on this device"
while the core's state is "Sync is off" or "This Mac isn’t set up for sync". The page plan is
the app's (core open point 24): the legacy wizard's wording (its catalog keys) where a page
means the same; no legacy view, view model or key code is used.

| Page | When | Then |
| --- | --- | --- |
| Checking | The flow asks where the setup stands (`inspectSetup`) | By the stage, below |
| Set up sync (introduction; "Set up sync", Continue) | Stage `notBegun` | Continue: `createAccountKeys` makes the keys in memory and hands out their recovery code; nothing is written or sent |
| Save your recovery code (the legacy page's wording, Copy, "I've saved it") | Keys `recoveryCode`, also stage `recoveryCode` of this mount | "I've saved it" closes the page and drops the code |
| Confirm your recovery code (field, Submit; Back with its hint while this mount's core still holds the code) | After the code page; stage `confirmRecovery` of an earlier mount (typed once, the code is not shown again) | Submit: `confirmRecovery`; a wrong code stays on the page with "Check your recovery code and try again." and sends nothing; Back asks the core for the same code again |
| Working | Confirmed, then `registerDevice` (name `Host.current().localizedName`, platform `macos`), `reviewPairing`, `confirmPairing()` | `nothingToChoose` is confirmed without choices; `paired` |
| Sync is set up ("This Mac now syncs with your account.", Done) | `paired`, also stage `paired`, `keysConfirmed` and `pairingStaged` that finish | The app asks the mount to unlock (step A4) |
| (removed 2026-12-03) This Mac can’t be set up in this version yet | Was: a removed Mac (`revoked`), from step A3 until core M6-4 fix A | A removed Mac now goes to the join (the join choice and the code page), whose core work runs the removal of this device first; a registration that answers `revoked` after an attempt shows "Something went wrong" with the `notJoinable` text (the coordinator's ruling of 2026-12-03). Keys made by another device, an earlier join and an account that holds data of another device go on to the join and the pairing ("Joining an account (step A5)") |
| Something went wrong (Try again) | `notSignedIn` ("Sign in again to continue setting up sync."), `unavailable` ("Couldn’t connect to sync…"), a missing or changed device key, a Keychain that cannot be read now (`DEVICE_KEY_UNAVAILABLE` of the keys, the recovery code, the join, the join by approval, the registration, the review, the pairing and starting over, core ABI 1.67: "Phi can’t read this Mac’s sync key right now. Unlock your keychain and try again."; nothing was created or sent, a request that waits stops being read until Try again, and Continue of starting over deleted nothing), `busy`, Profiles not readable, an answer this flow does not expect | Try again asks where the setup stands; a setup that an earlier mount left goes on where it stands |

Cancel closes the sheet at any page; the flow and every page value are dropped. A setup
that was interrupted is resumed from where the core says it stands at the next open of the
sheet (its stages `recoveryCode`, `confirmRecovery`, `keysConfirmed`, `pairingStaged`).

**Where the recovery code lives.** The core generates it with the keys and keeps it in memory
with them while the mount lasts (nothing is written before the confirmation). It leaves the
core once per `createAccountKeys` call through the secret buffer
(`phi_core_take_secret_v1`), and the binding calls `show` with those bytes and wipes and frees
the buffer when `show` returns. `show` makes a Swift `String`, which lives only in the page
value `DataCoreSetupPage.recoveryCode` of the flow and in the sheet's `Text` while that page
shows. "I've saved it", Cancel, closing Settings and an account change (`bind` drops the
flow) replace that value, and the string is released; a Swift string is released, not
zeroed. Back asks the core again. The typed code is the view's `@State` field, cleared at
Submit, Back and Cancel; `confirmRecovery(String)` copies it to bytes that the binding wipes,
and the core wipes its own copy. The code is never written to defaults, a file or the
pasteboard by the app; Copy puts it on the pasteboard only when the user presses it, as the
legacy page does. The flow logs page names only (`DataCoreSetupPage.logName`) and the type of
a failed work's error; the new files have no `print`, `os_log`, Sentry breadcrumb or analytics
call. A crash report of the process could contain its memory; that is not excluded.

The open-source build and the guest never set up sync: `AccountDataCore.setupWorks` is nil
unless `DataCoreSyncStart.allowed` (an account's store in a build with sign-in), and the pane
offers no setup without it.

## Unlock and rounds (step A4)

Step A4 (2026-11-22): a paired store syncs.

| Concern | Rule |
| --- | --- |
| Unlock | `AccountDataCore.startSync` calls `unlockSync` after every mount (`install`) and after the setup paired this Mac. A store that is not paired answers `notEnrolled` and asks nothing; a paired one reports through `syncStatus` (step A1) and syncs in rounds once ready. The app answers what the unlock and the rounds ask with the effect executors that every mount already has (the sync service, the device key, the native Profiles, the Space windows, the invalidation stream) and passes the Chromium hints on |
| Who | Only when `DataCoreSyncStart.allowed`: an account's store in a build with sign-in. The guest's store and the open-source build never call `unlockSync`, `requestSync` or a setup work |
| Sync Now | Shown in Settings → Sync while the state is "Sync is on": `requestSync(.user)`. The core reports no round, so the button shows no progress or result |
| What starts a round | The core's own schedule (at once after the startup, a quarter of a second after a command that changed something, once a minute, a hint of the invalidation stream, its Profile maintenance); Sync Now; the app's activation and the Mac's wake (`requestSync(.foreground)`, which also lets an unlock that waits try again), as the legacy engine's foreground and wake catch-ups did |
| What does not | The legacy engine's local-change subscriptions (a command starts a round), its network-path and connectivity observers (the core retries on its own schedule, and activation retries), its Profile mapping pause and loader (the core's Profile maintenance), its Pin scope follower and its invalidation coordinator (the core's own), the settings debounce (settings are commands). A change of Chromium's Profile list asks the store to follow (R3), not for a round |
| Sign-out, account switch, account deletion | The mount closes as before; the rounds end with it |

**Not ready for users.** A4 makes the branch sync, but these are still missing, and what a
round meanwhile does with data of that kind that another client wrote:

| Missing | Meanwhile |
| --- | --- |
| The user's deletion of a Profile (R5: core K4, K5, Mac M2) | Built since R5 at core ABI 1.45 ("The user's deletion of a Profile (R5)"): the app deletes the Profile's Spaces through the core after one confirmation, and the core's deletion publishes the tombstones at the next round. Another device's deletion arrives in a round and is carried out through the Profile effects (ABI 1.22). None of it ran |
| The eleventh setting `newTabsAtTop` | Done since N1 (core ABI 1.41): it follows the account like the other ten ("The eleventh setting (N1)") |
| The wire fields of the wider splits | Synced by the core since its slice 6: bookmark panes 3 and 4 with their layout since ABI 1.41, Pin units of three and four with their layout since core `cb6f993` (pinned here from `e8e0a8e` on). What is still not shown: two devices converging on a wider split from the Mac side, because the hostless suite's synthetic service answers commits empty; it needs a real run with two devices |
| The inbound acceptance version | In the core since ABI 1.46 (data schema 12; no change of the app's API; pinned since the A9 step). The core keeps refused live input in its raw ledger and replans it (`docs/sync-design.md:1154-1175`); what an earlier legacy client refused is not delivered again. An account set up on this branch has no such history |
| The legacy engine and key layer | Removed, with their tests and harnesses ("The removal of the legacy layers") |
| The Chromium passphrase (A6) | Built ("The Chromium passphrase (step A6)"); that Chromium's own sync unlocks with it needs a real run |
| The sync report (A7a) | Built ("The sync report (step A7a)") |
| Device management (A7b) | Built ("Device management (step A7b)"). The removal of this Mac and the reset cannot work against the real service until it deploys `PUT /keys/v1/revoke-operations/{operation}` (the owner's decision of 2026-11-22); the reconfiguration needs no service call. Approving, denying and removing another device wait for the join by approval |
| Backup, import, Phi's Time Machine (open point 17) | Guarded on this branch ("The data folder guards (G)"): browser data is not backed up, imports and restores are refused; the owner's questions are open |
| Device management of another device | A Mac that a cancelled join left registered stays in the account's devices until it is removed from itself or from another client; a removed Mac (`revoked`) joins again by recovery code, the core running the removal of this device first (since 2026-12-03; before, a stop page) |
| The app-hosted tests | Converted to the core's fixture or deleted (step T, "The app-hosted tests and the core (step T)"); every file compiles in both configurations, none ran. A run of `PhiBrowserTests` on a machine that may run the app is needed, and it is where assertions that differ under the core's rules show |
| The legacy store's writers | Removed where nothing called them ("The legacy store's writers"); what still reads or writes legacy rows is the gate's allowlist, each with its guard |
| The join (A5) | Built since step A5 ("Joining an account"); "use your account's data" (replacing this Mac's data at the pairing) is built since X-Mac ("Use your account's data (X-Mac)"); the windows of the default Space keep their tabs (a decision is open there), and none of it ran. A device of the account that runs a legacy client would still join through the legacy key layer and sync with the legacy engine, two clients of different kinds on one account, which works (a Mac on the core beside a legacy Mac was run on a device on 2026-12-02) |

What only a run with a real test account can show (this machine never runs the app, and the
tests use no network, credential or real account): that the service takes the core's account,
device, domain-key and Profile-key requests; that the real sync service takes the first rounds'
pulls and commits; the invalidation stream; the Chromium hints; the sheet's pages on screen; the
pane's status while it changes.

## Joining an account (step A5)

Step A5 (2026-11-22): this Mac joins an account whose keys another device made, with that
account's recovery code, and pairs with what the account holds (ABI 1.38;
`joinWithRecovery`, `registerDevice`, `reviewPairing`, `evaluatePairing`, `confirmPairing`,
`cancelPairing`, `cancelJoin`). The join is offered for every account, with no allow-list and no
build setting. Until the cutover (2026-12-27) a page before it said that this was a pre-release
version for test accounts only (`joinNotice`); the page, its strings and its tests are removed, and
an account with keys goes straight to the choice of how this Mac joins. The flow is the same
`DataCoreSetupFlow`; the pages are in `DataCoreSetupView` (the legacy wizard's wording and page
order where a page means the same: "Enter your recovery code", "Match your profiles", "Match
your Spaces", Back, Continue, Finish; no legacy view, view model or key code).

| Page | When | Then |
| --- | --- | --- |
| Add this device to your account (`joinMethod`: "Request approval from another device", "Enter a recovery code", and starting over where it is offered) | The account's keys were made by another device: the keys' answer `joinRequired`, a confirmation or registration that answers it (another device made keys meanwhile), stage `joinRequired` (also after a cancelled join) | Once for each join attempt, before anything of the join is sent. A join that an earlier mount left (stages `joined`, `pairingStaged`) goes on without it |
| Enter your recovery code (field, Submit) | After "Enter a recovery code" | `joinWithRecovery`: `joined` registers this Mac and reviews; a wrong code stays on the page with "Check your recovery code and try again." and changes nothing at the service (the core only reads the account's keys); `noAccountKeys` (the account's keys went meanwhile) starts over from where the setup stands; `notJoinable` shows "This Mac couldn’t join your account’s sync. Try again later." with Try again (since 2026-12-03; before, it started over, which over an enrollment that ended came back to the start of the join without a message). Over a paired store whose enrollment ended (a key of another ID, a device the service does not list, imported or native) the core runs the cleanup of the sync setup first and then joins (core M6-4 fix A) |
| Working | Joined, then `registerDevice`, `reviewPairing` | `nothingToChoose` is confirmed without choices; `choicesRequired` opens the pairing pages |
| Match your profiles | The review's view | Each Profile of this Mac with the review's proposal, a menu of "Register as new" and the account's Profiles that the evaluation offers it (a fixed row, the default Profile, cannot change); each Profile of the account that no Profile of this Mac stands for with "Not on this Mac", "Add to this Mac" where the core says it can be made here, or a Profile of this Mac that adopts it. Each change asks the core to evaluate (`evaluatePairing`, which writes nothing) |
| Match your Spaces | When this Mac has Spaces that need a choice | Each with "Add as new" or a Space of the account that the evaluation offers, the evaluation's suggestion taken where the user chose nothing. A value that the flow takes this way is evaluated again as a choice (`DataCoreSetupFlow.evaluate`), so the rows that the page shows as chosen are complete; before 2026-11-25 "Finish" stayed off until the user picked the shown value again (witness `testASuggestedSpaceIsEvaluatedAsAChoiceSoThatTheRowsAreComplete`) |
| Review and finish (Finish) | Last | What the chosen Spaces of the account overwrite, field by field (name, icon, color, theme, opacity), or that nothing is overwritten, and how many Spaces of the account come with the first sync. Finish is enabled when the evaluation says the choices are a plan, and sends `confirmPairing` with exactly the rows |
| A page note | The core's answer to Finish | "Choose a match for every row to finish." (`choicesIncomplete`), "That choice isn’t possible…" (`choicesRefused`, also of an evaluation), "Your account changed while you chose…" after `nothingReviewed` or `choicesDiffer` (a staged pairing goes on only with its own choices: the flow cancels it, then reviews again; it never confirms a stale review), "A profile for your account couldn’t be made on this Mac…" after `profileNotCreated` (cancelled and reviewed again) |
| Sync is set up | `paired` | The mount unlocks (step A4) |
| Setup was cancelled (Done) | Cancel while a join is staged | See below |
| The same choice, for a removed Mac | Stage `revoked` (since 2026-12-03, the coordinator's ruling; before, the stop page "This Mac can’t be set up in this version yet"); since core open point 63 only when the account has keys | As for `joinRequired`: the start asks `createAccountKeys` first; an account with keys answers `joinRequired` and the choice shows, then the code page; an account without keys goes to the recovery code of new keys (see "A first setup after an enrollment ended" below); the core's join runs the removal of this device first (core M6-4 fix A). A registration that answers `revoked` after the join shows "Something went wrong" with "This Mac couldn’t join your account’s sync. Try again later." and never the choice again, which would loop without a word |
| Something went wrong (Try again) | `notSignedIn`, `unavailable`, a missing or changed device key, `busy`, a join that the core did not admit (`notJoinable`), Profiles not readable, a Profile creation whose outcome the core cannot tell yet (`profileUnresolved`; Try again reviews again), an unexpected answer | Try again asks where the setup stands |

**Cancel.** The sheet's Cancel asks the core where the setup stands. Without a join it only
closes. With a join (stages `joined`, `pairingStaged`) it cancels the pairing first and then the
join, the order that the core requires (`cancelJoin` refuses while a pairing is staged), and shows
"Setup was cancelled". A cancelled join leaves this Mac registered at the service when the service
held it (`JoinCancellation.device_registered`, core open point 28 (b)): the page then says "It
still appears in your account’s list of devices; this version can’t remove it from there yet."
That stays until the core's device management (step A7) can remove it. A sheet that closes
otherwise (Settings closes, the app quits) leaves the join staged, and the next open goes on from
the stage that the core reports, without the join choice.

**Where the typed code lives.** The account's recovery code is typed into the view's `@State`
field, cleared at Submit and Cancel; `joinWithRecovery(String)` copies it into bytes that enter
the core through the secret call and that the binding wipes; the core wipes its copy. The flow
keeps no copy (witnessed: no stored value of the flow holds it after the page), logs page names
only, and nothing the service holds contains it. The code never reaches a request body: the core
uses it only to open the account's keys.

**"Use your account's data"** was not offered by step A5 (the pairing merged); it is built
since X-Mac at core ABI 1.44, see "Use your account's data (X-Mac)" below. What follows is the
record of the survey that came before it.

The survey of 2026-11-22 (read-only; the implementer's scratchpad `replace_survey.md`, kept for
the core's agent) found three points that are not a plain mapping onto the core, and the
coordinator decided them (2026-11-22, the coordinator's decisions, not the owner's); the core's
side is a core slice still to come, and the Mac build of the replace waits for it:

| Point | Found | Coordinator's decision |
| --- | --- | --- |
| 1. No Space after a replace | The core's replace deletes every Space, the default Space and the agent Spaces included ("until the first sync after the pairing the device has no Space"); the legacy client empties `default-space` and keeps it with its open tabs on the Default Profile, and keeps the agent Spaces of the Profiles that stay. The app needs a Space for every browser window, and the Q6 fallback decides nothing for an empty strip | The core's replace keeps one emptied default Space and the agent Spaces of the Profiles that stay, as the legacy client does, unless the M4 record shows a ruling for the present behaviour (the core's agent checks first). Made precise by the owner's decision of 2026-11-22 (core `AGENTS.md`): the replace ends with one freshly seeded, empty default Space with default metadata, not the old Space's name, colour or theme, which the account's default Space overwrites when it arrives; the agent Spaces of the Profiles that stay are kept |
| 2. The doomed Profiles come back | After `replaced` the native Profiles exist until the app deletes them; the store takes in any listed native Profile without a row (`reconcile_native_profiles`), at a mount and at every list it sees, so a quit, a crash, an early list or a failed deletion brings an emptied Profile back, which the pairing would register (the legacy client's SYNC-P22 defect) | The replace's receipt keeps its removed Profiles from being taken in or registered until a Profile list without them has been seen |
| 3. Who asks for the native deletions | The answer `LocalReplacement.profiles` names them; no `DeleteProfile` effect asks, so the existing executor's incarnation check and durable record would not apply | The native deletions come as `DeleteProfile` effects with incarnations, served by the existing executor (`DataCoreProfiles`) |

The stages and answers that step A3 sent to a stop page, now: `joinRequired` (keys, confirmation,
registration, stage) → the join choice and the join; stage `joined` and `pairingStaged` → resumed
(register, review, the pairing pages); `choicesRequired` → the pairing pages; `revoked` → a
stop page (A7) until 2026-12-03, now the join choice and the join (stage) or the problem page
(registration answer). Since core open point 63 (2026-12-03) the stages `joinRequired` and
`revoked` ask `createAccountKeys` first: the join choice for an account with keys, the code of new keys
for an account without.

## Use your account's data (X-Mac)

Core ABI 1.44 (`previewReplace`, `replaceLocalData`; core `docs/reset-flows.md`, "The replace at
the pairing in M5", open point 27). When a Mac with data of its own joins an account that holds
data, the user can replace this Mac's data with the account's instead of merging. The flow is
`DataCoreSetupFlow` (`Sources/DataCore/DataCoreSyncSetup.swift`), the rules outside the flow are
in `Sources/DataCore/DataCoreReplace.swift`, the app's side of the duties is
`DataCoreAppReplaceHost` (`DataCoreAppBridges.swift`), the pages are in `DataCoreSetupView`. The
page plan and the choices below are the implementer's unless a line names the owner's or the
coordinator's decision.

| Page | When | Then |
| --- | --- | --- |
| How should this Mac sync? (the legacy method step's wording and keys) | A review with choices, when `previewReplace` answers `previewed` with admission `replaceable` or `defaultUnavailable` and `device.holds_data` (the core's offer rule, unchanged: never for an account that holds nothing; and, as the legacy step, only for a Mac with data). Not again after the user chose Merge (a review with a page note) | The comparison of what each side holds (`ReplacePlan.device`, `.account`; an account kind that cannot be counted is named); Merge (recommended) → the pairing pages; "Use your account's data" → the confirmation. The two cards act at once (no radio and Continue, a simplification of the legacy step) |
| Replace what's on this Mac? (the legacy confirmation's wording and keys) | After "Use your account's data" | "Removed from this Mac": the Spaces other than the default one ("Open tabs in them will close"), bookmarks, pinned tabs, URL rules, synced settings and the Profiles of `plan.removedProfiles` by their names with "Their history, extensions and site data on this Mac are deleted too."; "Downloaded from your account". `defaultUnavailable`: the legacy note, and Replace is disabled. "Replace this Mac's data" (no key equivalent) left of Back (Return), as on the legacy page. The legacy hint to export first is left out: browser data cannot be backed up on this branch ("The data folder guards (G)"). After `PLAN_CHANGED` the page shows the new preview with a note |
| Replacing this Mac's data… | The duties and the work run | Cancel is hidden, as the legacy wizard refuses closing then |
| Something went wrong / "Couldn't finish replacing this Mac's data. Retry picks up where it stopped…" (legacy key) | `PROFILES_REMAIN` | Try again sends the same work (the record's operation and Profiles) |
| This Mac's data wasn't replaced | A duty that is not met, or `HISTORY`, `PENDING_WORK`, `IMPORTED_DATA`, `PROFILE_NOT_DELETABLE` | A message per cause, each ending "Nothing was changed."; Back → the method page. `HISTORY` says to remove this Mac from the account and set it up again (the core's way on) |
| Problem pages | `BUSY` (busy), `OPERATION_REUSED` and an answer the app does not know (failed), a work that threw | Try again asks where the setup stands; a record that is not replaced is sent again first |
| Sync is set up | `REPLACED`, then the pairing with the replace's choices; also `PAIRED` | The mount unlocks (A4) |

Other answers: `NOTHING_REVIEWED`, `ACCOUNT_EMPTY`, `DEFAULT_UNAVAILABLE` changed nothing; the flow
registers and reviews again, which shows the method page as the core sees it now.

**The host duties** (the core's contract, core `docs/reset-flows.md` "Host side" and the
binding's `replaceLocalData`: "stops imports and closes the windows of the device's Spaces and
Profiles"; the legacy client refused rather than stopped, and so does this branch). Checked in
this order right before the work; any that is not met sends nothing (`DataCoreReplaceDuties`):

| Duty | How it is met |
| --- | --- |
| The windows are this mount's | `isCurrent` (the signed-in account is the mount's and `SpaceManager` is bound to it) |
| No import | `ImportTargetLock` over every Space of the bound account; refused while one runs (the core refuses its own imports as `PENDING_WORK`) |
| No agent task in what goes | `AgentSpaceManager.tasksBySpaceId`: a task in a Space that goes or in a Space of a Profile that goes (the legacy check); refused while one runs |
| The Spaces that go | Every Space of the store (without the runtime-only Incognito Spaces, which the core does not hold) except the agent Spaces of the Profiles that stay, which the core keeps |
| The Space that stays for the windows | `default-space` must exist on a Profile that stays; otherwise refused (`defaultSpace`). The legacy client rebinds it to the Default Profile and settles its windows; this branch has no rebinding for this and stops there |
| The windows of the Spaces that go | `SpaceManager.takeWindowsOff(spaceId:retreatingTo:)`: every slot retreats to `default-space` without the slide (`closeSpaceWindows(..., animated: false, retreatTargetSpaceId:)`, the legacy reset's call) and fails rather than falling back elsewhere; the Space's windows close and its parked windows are dropped; within 30 s each, and `hasWindows` must then be false; otherwise refused (`windowsStayed`) |
| The windows of the default Space | **Stay**, with their tabs: every window retreats to it, and the slot model needs a Space to show. The core seeds `default-space` anew under the same ID (the owner's decision of 2026-11-22, "替换后放一个全新的空默认空间"), so those windows show the fresh, empty Space with the core's default name, colour and icon; their Chromium tabs are not Phi data and stay, as in the legacy client. The core records that Mac keeps those tabs and Rust's store does not; closing them would need a decision (options: keep them, the present behaviour; close the tabs and leave a new-tab page; close the windows and leave the app windowless until the user opens one) |
| The native Profiles that go | Not the app's: the core asks `ObserveProfile` and `DeleteProfile` with the observed incarnation during the work, answered by the existing executor (`DataCoreProfiles`, bridge `ProfileManager.deleteProfile(_, sync: .remoteTombstone)`, the legacy deletion of a Profile that another device deleted, Chromium directory included). The app has no deletion of its own for the replace; `REPLACED`'s `profiles` are already gone, natively too |

A window can open between the check and the work (the user's, or an agent's); the core's work is
one transaction and refuses its own pending imports, but the app does not lock the windows in
between. Not run on this machine.

**The record** (`core/pairing-replace.json` in the account's core directory,
`DataCoreReplaceRecord`): `{operation, profiles, replaced}`, written after the duties and before
the work, so a quit or a crash during the work leaves the same operation and Profiles (the core's
rule (e)). `DataCoreReplaceWork.send` keeps it truthful to every answer: `REPLACED` marks it
replaced; `PROFILES_REMAIN`, `BUSY`, an unknown answer and a work that threw keep it; `PAIRED`
and every answer that says nothing changed remove it. The pairing's `paired` removes it. It holds
no secret; it goes with the core directory (clear data, account deletion).

**The resume.** At each mount `AccountDataCore.install` calls `resumePendingReplace`: a record
that is not replaced is sent again with its operation and Profiles (`DataCoreReplaceWork.resume`),
so the core goes on deleting the native Profiles without the sheet (it holds them out of the store
meanwhile, core kind 40). The setup flow's `start` does the same before anything else and, with a
replaced record, pairs with the replace's choices. Only for an account's store that may sync.

**After the replace** the store holds one fresh default Space (the core's seed: `Default`,
`#3A6FF8`, the grid icon, on the Default Profile) and the agent Spaces of the Profiles that stay
(the owner's decision of 2026-11-22). The flow registers and reviews again and confirms with the
replace's choices (open point 27 (d), the legacy rule): every Profile of this Mac takes the
review's proposal (the Default Profile and namesakes map to their account Profiles) and every
account Profile that no Profile of this Mac stands for and that can be made here is made; no
pairing page shows when the core evaluates this as a plan, otherwise the pairing pages show these
choices with "Choose a match for every row to finish." What the app does with that store, read
from the code (not run): Q6 (`DataCoreSpaceFallback`) finds `default-space` and creates nothing;
the windows of the default Space stay on it; the parked windows of the Spaces that went were
dropped by the duties and those of the default Space stay; the window restore classifies its
record against the live Spaces as after the user's deletion of those Spaces (their windows were
closed before the work); the cold start's first snapshot at the next launch is the replaced
store's (the fresh default Space and the kept agent Spaces) until the first sync lands the
account's `default-space` over it.

**Hostless witnesses** (`ReplaceTests.swift`; scripted works, an in-memory host and, for the
sessions, real stores against the synthetic service with the app's own executors):
`ReplaceFlowTests` — the offer only where the core admits it and the Mac holds data (and never
without the duties' context), `defaultUnavailable` not startable; each unmet duty refuses with
nothing sent and no record, the windows of exactly the Spaces that go taken off, the record
written before the work; the replace's choices after `REPLACED`; `PROFILES_REMAIN` and the same
work on Try again; a relaunch resumes the same operation at the mount and in the flow; each answer's
page and record. `ReplaceSessionTests` — a replace to its end: the core deletes "Profile 5"
through the executor (the fake's native list loses it by the effect), the store holds the fresh
default Space and the kept agent Space and nothing of the old Spaces, the account's "Work" is
made here and nothing is registered anew; a declined deletion gives `PROFILES_REMAIN`, the
Profile is not taken in (also after a remount), and the mount's resume of the same work ends
`REPLACED` and pairs; a Profile made anew under the ID between the observation and the deletion is
not deleted.

**A defect of step A5 found and fixed here.** The core refuses a confirmation that makes a
Profile (`create`) without `new_profile_name` (`setup_pairing.rs`, `choicesRefused`), whatever the
account Profile's name; A5 sent the name only for a blank one, so "Add to this Mac" on the
pairing pages could never be confirmed (no A5 witness made a Profile). `DataCorePairingDraft.choices`
now always sends the name with `create`; the core uses it only for a blank name. Witnessed by the
replace's session test, whose pairing makes the account's "Work".

**Needs a real run:** the pages on screen, the windows' retreat and close, the agent and import
checks against real tasks, Chromium's deletion of a Profile directory, the first sync landing the
account's default Space over the fresh one, and a relaunch in the middle with a real Chromium.

## The legacy key layer: A9 surveyed, nothing removed (2026-11-22)

Superseded the same day by "The removal of the legacy layers".

A9 was to delete the legacy key, pairing and device approval code. The survey (implementer's
scratchpad `a2/a9_list.md`) found no file of `Sources/Sync/Keys` and the legacy Devices pane that
built code does not reference: the legacy builder in `PhiChromiumCoordinator` (dead since A2, but
compiled), the legacy engine under `Sources/Sync/Phi`, and three live pieces that the core's code
uses (`KeyEnvelopeAPIClient.syncBaseURL` and `.syncBackendIdentity`, `SyncKeyStack.boundToken`,
`DeviceKeyStore`), plus about 40 app-hosted test files. Following the brief's rule for an A9
larger than one step after X-Mac, nothing was deleted. Kept for M6 by the list: the two mapping
stores (`sync.profileGlobalUuids`, `sync.spaceGlobalUuids`), `SyncPairingState`
(`sync.pairingEnrollment`), `PhiKeyCrypto`, `DeviceKeyStore` (to move beside the core's key
source); kept for other features: `SyncProfileMappingPause` (migration wizard, deletion
confirmation) and the Settings controllers that host the core's pane. The order proposed for the
deletion is in the list.

## The user's deletion of a Profile (R5)

Core ABI 1.45 (`previewProfileDeletion`, `deleteLocalProfile`, `listProfileDeletions`,
`ProfilePresent.agent`; core `docs/local-transactions.md`, "The user's deletion of a Profile").
The owner's decision of 2026-11-19 (core `AGENTS.md`): the app deletes the Profile's Spaces through
the core on the user's behalf, after one confirmation, and then the core's accepted deletion flow
runs; a deletion is refused with its reason while an import or an agent runs. The rules outside
the UI are in `Sources/DataCore/DataCoreProfileDeletion.swift`; the alert flow is
`ProfileDeletionFlow` (`Sources/UserInterface/Common/SyncedDeletionConfirmation.swift`). The
wording and the page plan are the implementer's.

**Entry points.** Both of the app's ways to delete a Profile call `ProfileDeletionFlow.confirmAndDelete`:
Settings → Profiles (the − button, `ProfilesSettingsView.deleteSelected`) and the Spaces menu's
"Delete Profile" submenu (`AppController.deleteSelectedProfile`). Both are enabled for every
Profile but the default one: a Profile that Spaces use is deletable now (its Spaces go with it),
the core names every other refusal. The legacy `ProfileManager.deleteProfile(_, sync: .userAction)`
has no caller left. What still calls `ProfileManager.deleteProfile`: the executor of the core's
`DeleteProfile` (`DataCoreChromiumProfiles.delete`, `.remoteTombstone`), the legacy pairing reset
(`.pairingReset`, in the legacy key layer's builder that nothing calls since A2), and the rollback of
"Import Phi User Data" (`AppController+UserDataBackup.rollbackCreatedChromiumProfiles`), which the
data folder guard I1 makes unreachable. The Chromium bridge's `deleteProfile:` is called only by
`ProfileManager`. No Chromium UI for deleting a Profile was found to reach Swift; whether Chromium's
own WebUI can delete a Profile on this build was not checked (no Chromium change, no run); if it can,
the store follows: the Profile becomes unavailable at the next native list (R3), and nothing is
published for it.

**The confirmation.** `previewProfileDeletion` first. A refusal that the core knows then is shown
with its reason instead of the confirmation. Otherwise one alert: "Delete profile “Work”?", the
Profile's Spaces with what each holds ("“Desk”: 2 bookmarks, 1 folder, 3 pinned tabs, 1 URL rule",
"(empty)" for an empty one), the Profile's own pinned tabs, a note when a deletion of the Profile is
open and Delete continues it, then the existing paragraph on browser data and conversations. The
Spaces confirmed are exactly the preview's (`spaces` of the work).

**The answers** (`DataCoreProfileDeletionText`): a message for each of the core's fifteen refusals
(the Store's thirteen and the lane's `IMPORTING`, `AGENT_RUNNING`), `NOT_DELETED` with its Space
("The windows of “Desk” couldn't be closed…") and without one ("The profile's Spaces were deleted,
but the profile itself couldn't be removed…"), `UNRESOLVED` ("still open", with Try again, which
sends the same work), `UNAVAILABLE` (also with Try again), `OPERATION_REUSED`, and a failure to
write the record or to send.

**The record and the resume** (`DataCoreProfileDeletionRecord`, `core/profile-deletions.json` in
the account's or the guest's core directory): per Profile the operation and the confirmed Spaces,
written before the work. Removed when the answer ends the work (`DELETED`, `REFUSED`,
`NOT_DELETED`, `OPERATION_REUSED`); kept on `UNRESOLVED`, `UNAVAILABLE`, an unknown answer and a work
that threw. The operation of a request is the record's while it keeps one, else the core's listed
operation of a prepared or dispatched deletion, else a new one; so a second request while one is
open joins it, and a new attempt after `NOT_DELETED` (whose operation the core keeps answering the
same) takes a new operation. At every mount (`AccountDataCore.install`, also the guest's and the
open-source build's: the deletion is local work) `DataCoreProfileDeletions.resume` lists the open
deletions and sends again every work of the record (with the listed operation where the core lists
one) and every listed prepared or dispatched deletion under its operation. A deletion in its Space
phase that the record does not keep is not sent without the user (its Spaces need a confirmation):
it stays listed, and the next Delete of the Profile continues it. A Profile with an open deletion is
shown "Being deleted" in Settings and "— being deleted" in the menu (`profileDeletions.open`, read
when those views draw; the Settings row draws again with the next change of the Profile or Space
lists).

**The effects during the work**, on the existing executors: `ObserveProfile` answers `present` with
its incarnation, `importing` (an import into a Space of the Profile, `ImportTargetLock`) and, new,
`agent`: true while an agent task of `AgentSpaceManager`, running or persistent, has a Space of the
Profile (the replace's check, `DataCoreAppReplaceHost.agentTaskRuns`); the app cannot say →
`notObserved` (`UNAVAILABLE`). `ObserveSpace` and `HideSpace` as for the user's deletion of a Space
(`DataCoreSpaceEffects`): the hide takes every window off the Space (`takeWindowsOff`: each slot
showing it retreats to another user Space, the Space's windows close and its parked windows are
dropped), and a lookup of a hide that never ran takes them off now. The core's Q9 (`NO_OTHER_SPACE`)
leaves a user Space of another available Profile, so the last window of a slot retreats there
rather than closing. A failed retreat answers `UNKNOWN` (this app never answers `NOT_HIDDEN`), which
the core answers `UNRESOLVED`: the deletion stays open and Try again resumes it; the
`NOT_DELETED`-with-a-Space answer is therefore not produced by this app. `DeleteProfile` is bound to
the observed incarnation (`DataCoreProfiles`; the legacy deletion of a Profile that another device
deleted, Chromium directory included). The next round publishes the deletion (core).

**Hostless witnesses** (`ProfileDeletionTests.swift`): `ProfileDeletionFlowTests` — each answer's
message and record, the fifteen refusals' messages all different, the operation kept until the
answer and a new one after `NOT_DELETED`, the resume of the record's work and the listed
operations (and not of a Space phase without a record), the confirmation's lines.
`ProfileDeletionSessionTests` on real stores with the app's executors: the preview's Spaces and
bookmark counts, then a deletion to its end (both Spaces hidden through the Space effects, the fake
native list loses the Profile by the effect, the read model loses both Spaces and the Profile,
nothing listed); the default Profile and an unknown Profile refused at the preview, an import, an
agent and an unconfirmed Space refused at the start with nothing changed; a failed hide
(`UNRESOLVED`, record kept) and a declined native deletion (`NOT_DELETED`, the Profile listed in its
Space phase, a new operation deletes it); a relaunch in the Space phase resumed from the record; a
second request joining the open deletion, another operation refused `DELETION_OPEN`, and a relaunch
before `DeleteProfile` answered, resumed from the listing as a lookup with one native deletion in
all. `LAST_PROFILE`, `NO_OTHER_SPACE` and the sync refusals are witnessed by their messages only
(the core's own tests produce them).

**Needs a real run:** the alerts on screen, the windows' retreat and close with real slots, the
agent and import checks against real tasks, Chromium's deletion of the Profile directory, a
relaunch in the middle with Chromium, and the next round's tombstones at the real service.

## Closing at termination

`AppController.applicationWillTerminate` closes every core mount (of every account and of the
guest) before it hands the termination to Chromium: `AccountDataCore.closeAllAtTermination(within:)`
starts each close on the main thread and waits at most `DataCoreDataGuards.closeBeforeClearing`
(5 s, the clear-data bound) through `DataCoreBlockingWait`; a close is detached and needs no main
actor (`AccountDataCore.close`), so the wait cannot deadlock. Before, nothing closed the mounts at
exit and the core verified the store at the next mount. Terminate paths: every `NSApp.terminate`
(Quit, Chromium's own quit, clear data, the uninstaller, the debug menu) passes through
`applicationWillTerminate` and is covered; the account deletion's `exit(0)` comes after its own
`closeAll` (5 s) and is covered there; a crash or a kill is not coverable. Hostless witnesses
(`TerminationAndNoticeTests`): the wait ends when its body ends and no later than its bound, and a
real session is closed within it. The call at termination is read from the code, not run.

**A defect found on the way and fixed.** The final hostless run of this step crashed once in
`DataCoreURLSessionStreams.open` ("Task created in a session that has been invalidated",
an Objective-C exception): the core asked for the invalidation stream while the mount closed, after
`closeStreams` had invalidated the transport's `URLSession`. The same race can end the app at any
mount's close. An open after `invalidate` now answers `noResponse` and creates no task (the flag and
the session's invalidation under one lock). Witness:
`testAStreamOpenedAfterTheTransportClosedAnswersNoResponse`.

## The synced-deletion notice

The delete confirmations of a Space and of a Profile add "This … will also be deleted from your
other synced devices." when `SyncedDeletionNotice` says so. Before: it read the legacy pairing gate
(`ProfilePairingGate.isPaired`), which is never configured on this branch, so the sentence never
showed. Now: it reads the mounted store (`DataCoreDeletionNotice.reachesOtherDevices`): the store
syncs (an account's store in a build with sign-in) and its sync status says it is enrolled
(unlocking, resolving, ready, waiting, not signed in or device key missing, the launch snapshot's
rule), and the object syncs: a Profile that the store maps to a Profile of the account
(`inAccount`, and neither device-only nor leaving the account), or a Space that is neither an agent
nor an Incognito Space. Since 2026-12-25 the Profile's rule is the dev line's, which asked for the
Profile's account identity: before, every Profile that the store held got the sentence, so the
deletion of an agent Profile, which never syncs, said that it would be deleted from the other
devices (seen in a device run), and so did a Profile not registered yet. Never for the guest or
the open-source build. Hostless witnesses: `testTheNoticeFollowsTheEnrollmentOfAStoreThatSyncs` and
`testTheProfileNoticeNeedsAProfileOfTheAccount`.

## The pin check at build time

The app target runs `python3 scripts/check_phi_data_core.py` (the plain check, never `--pin`) as
its first build phase, "Check Phi Data Core Pin" (project entry `DC0A…64`, every configuration, run
at every build, with its three inputs declared for the script sandbox). A build against a core
binary that does not match `PackageCollection/PhiDataCore.pin.json` fails there. Negative control
(scratchpad `a4/pinneg.sh`): with a wrong `core_revision` in the pin the open-source build failed by
the phase (`** BUILD FAILED **`, "core_revision is 4006afb… in the binary and 0000… in the pin");
with the pin restored byte for byte it succeeded.

## The import of legacy data (M6-6, 2026-12-02)

The import of an account directory's legacy data into the core, built on core `08ca406` (ABI
1.56). The design is the implementer's; the coordinator's rulings of 2026-12-02 (not the owner's)
are marked as such.

**When.** `AccountDataCore.start` finds legacy data (`localDB`, `LocalStore.sqlite` or `sync`)
and no claim (`DataCoreAdmission.Refusal.legacyData`). Instead of the refusal that stood until
now, it sets the account's problem to `importing` and runs `DataCoreMigrationDriver` in a
detached task off the main thread. An activation opens the mount as any other; every other
outcome leaves the account unavailable with its problem. A superseded bind (`close`: sign-out,
another account) cancels the task; it stops at its next step, closes its session, and the journal
resumes at the next bind.

One import of an account runs at a time (`DataCoreImportTurn`, `ImportTurnTests`): while it runs,
every open is refused and starts nothing. Once it ended without an activation, the next open
("Try Again" in the alert or the Sync pane, the next bind) runs it again. An import that a close
stopped changes nothing of the account any more, and the next import or mount waits for its end,
because it holds the account's lock until then. Until 2026-12-27 the first refusal stood until the
app was launched again: after a failed import "Try Again" did nothing, and an account that was
signed out during its import and signed in again in the same run stayed on "Importing…".

**The driver.** It opens the core's migration session on `core/store` (`OpenRequest.migration`)
and acts on the journal's status, one step at a time: no attempt (or an abandoned one) → begin
with a fresh migration UUID and the source digest; `Quiescing` → seal, export to files, submit
the manifest; `Sealed` → submit the chunks that the status does not list as staged, then build;
`Building` → build (resume) and verify; `Verified` → activate; `CoreActive` → activate again to
finish the retention; `Retained` → move this attempt's sealed copy to
`core/legacy-archive-source/` for the carry-over of the tab archives ("The tab archives after an
import", 2026-12-15), write the claim `{"imported_migration":"<UUID>"}` and remove everything of
the host's under `core/migration/` but the marker (this attempt's export, an earlier attempt's
files, the seal of the defaults; 2026-12-02). An abort that the core took
removes that attempt's sealed copy and export files at once (finding of the device run of
2026-12-02: an aborted attempt's copy was left beside the next one). A kill at any point resumes
from the status. The
export is written to files (`core/migration/<UUID>/export/`, the manifest last) before the
manifest is submitted, so a resumed run resubmits the same bytes and never regenerates them.

**The source and the seal.** The source digest is SHA-256 over each covered file's role, length
and bytes: the store file (`localDB/LocalStore.sqlite`, or the older `LocalStore.sqlite` beside
`localDB`; both present is refused), its `-wal` and `-shm`, and the listed `sync/` files. The
files are byte-copied to `core/migration/<UUID>/sealed/` and the copy's digest must be the begun
one; a source that changed since the begin, or while it was copied, aborts the attempt and
begins again. The legacy store's pre-upgrade backups inside `localDB` (copies of the store) stay
where they are: not copied, not digested, not exported. The compatibility record is copied only
to read the store format that the copy had before its migration (logged and kept in the marker).

**The export.** `DataCoreLegacyExport` opens the sealed copy, never the original, with the kept
models of store format 15 and the store's own migration plan (an older copy is migrated on the
copy; 15 is declared; a copy that the container cannot open, newer than 15 or damaged, is the
outcome `unreadableSource`). Every property of the five models is a typed member: nil,
empty and absent apart, dates by their bits, URLs as `absoluteString` (witnessed equal to the
stored column), nothing normalized. The listed `sync/` files travel in 1 MiB parts; other entries
of `sync/` are counted and not exported. Defaults leave only by the core's closed lists: the
account's from the seal of `defaults/account_defaults.plist` (below), the device's listed keys and the synced
settings with their sidecars from the seal of the device's defaults (since M6-4, below: the core applies
them for a proven account and keeps them as evidence otherwise); the parked device registration is never
read. Handles are the entity's
letter and an ordinal in a fixed order. Chunks fill up to 4,096 records and 8 MiB.

**Rows left out of the export.** The exporter (`DataCoreLegacyExport.tabsForExport`) leaves out the empty hidden
bookmark roots that no legacy bookmark list can show. Exported, each would
have refused the whole store with a core before ABI 1.70; a later core leaves it
out itself. A row is left out when all of these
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

The rule and the core's answers are witnessed with synthetic stores
(`LegacyLeftoverTests`, `LegacyImportTests`).

**Import as shown (2026-12-16, core ABI 1.70).** The core no longer refuses a store whose
content it can read: it imports a malformed store as the legacy client showed it, leaves out
what the legacy client did not show, and drops damaged sync bookkeeping without dropping the
rows (the core's `docs/import-as-shown.md`). The driver logs what was changed or left out
(`dispositions`) and, after the verification, how the import's display differs from the legacy
one (`shown differences`), as names of rules and counts, never content; neither stops an
import. `needsRepair` and `waitsForSyncImport` stay for a store that the core still cannot take.
A row's leftover that the paragraphs above call refused is now left out by the core when it
reaches the export. The omnibox searches and shows an imported Pin's override title
(`PinRecord.searchTitle`), as the legacy reader did; the Pin grid shows the title. The pin named
an unreleased commit of the core (`source_only`) until the release `v0.7.0`.

**Store format 15 (2026-12-02).** The released legacy Canary (build 1038) writes store format 15
(development line, Mac `52a6f6e2`, "native History page with Auto Archive and Archived Tabs"),
which the build of `f86f58a6` could not open (`unreadableSource`, a safe failure: the legacy
files kept their hashes). This branch takes the development line's schema only:
`TabDataModelSchemaV15.swift` unchanged, the type aliases, the lightweight stage V14→V15, the
legacy-format shell's container and the format number 15; not the History or archive feature
(the coordinator's ruling). The five models of V15 are those of V14 (the core's review,
`compatibility/README.md` of `phi-data-core`, with `mac-v15.json`). The three new models
(`TabArchiveModel`, `TabArchivePreferenceModel`, `TabArchiveActivityModel`: archived tabs with
their payload, the per-Profile auto-archive setting, tabs' last-use times; device-local, never
synced) are out of the import's scope (`DataCoreLegacyExport.outOfScopeEntities`, the core's
`MAC_OUT_OF_SCOPE`): the export counts their rows for the log and the marker and never reads their
content. Since 2026-12-15 the host carries them into the account's legacy-format shell after the
activation ("The tab archives after an import"); before that an import left them only in the
retained legacy store.

**Migration plan stages on a copy older than V14** (the Mac's own upgrade, run on the copy only):
V1→V2 converts flags to the row type; V2→V3 backfills a default Profile and `profileId`; V6→V7
backfills bookmarks' `spaceId` to `default-space`; V8→V9 sets `pinLineageId` to the GUID and
inserts a missing settings row; V11→V12 mints a `syncId` for every rule without one (the
coordinator's ruling: the Mac's own upgrade, no special case); the others are lightweight. A V13,
V14 or V15 store runs no custom stage.

**The seal of the account's defaults.** The app keeps writing `defaults/account_defaults.plist`
while an account is unavailable, so the driver seals the listed account keys (the core's
`MAC_ACCOUNT_DEFAULTS`) into `core/migration/account-defaults-<source digest>.plist` before
anything else (before the session opens) at the first discovery of a source, and the export reads
only that seal (the coordinator's ruling). The live file is only read. A missing file seals no
keys; an unreadable one seals nothing and the run fails (tried again at the next bind). A seal is
kept across runs and attempts of one source; a changed source (a legacy client wrote the store
since) is a new source and is sealed anew (the implementer's choice); an unreadable seal is removed
and the run fails, so that the next bind seals again. The seal goes with the host's other files
after the activation. What the branch does to the listed keys while an account is unavailable
(checked 2026-12-02): no code calls the five appearance setters of `AccountUserDefaults` or writes
`defaultSpaceId` or the `sync.*` keys (the legacy engine left the branch), so no key is rewritten
or pruned by name; but every write of any other key (for example the sidebar width) rewrites the
whole file from the copy loaded at the account's bind (as XML), which drops every listed key when
that load failed (the coordinator's ruling: covered by the seal; a load failure before the
driver's first run is the remaining window); and the deferred legacy guest import, which added
the guest's theme keys to the live file, is now guarded off (below).

**Hopeless attempts.** `core/migration/marker.json` keeps the attempt, its last outcome, the
build identity, the source digest, the found store format, the count of other `sync/` entries and
the rows of the entities out of scope by entity (no user content). The build identity is the
linker's UUID of the Mach-O image that holds the driver (the app's executable, or its debug dylib
in a Debug build) and the linked core's ABI (`DataCoreMigrationDriver.buildIdentity`): the core
links statically into the same image, and the linker derives the UUID from the image's content,
so any two builds of different app or core code differ, where the bundle version does not (every
test build carries 999999). The core's revision is not available at run time (`CoreInfo` carries
the crate version and the ABI), so it is not part of the identity. Only an outcome that the source
determines is hopeless: refused (`needsRepair`), waiting (`waitsForSyncImport`) and unreadable
(`unreadableSource`) are not repeated by the next run while the build and the source digest are
the same: the run answers the same outcome from the marker. A failure (a session that did not open,
an I/O error, a failed step) is tried again by the next run (the coordinator's rulings). When the build or the source changed, the driver aborts
the attempt and begins again, so a later build never activates a target that an older core built.

**Outcomes** (the Sync pane's line and the window's notice, `DataCoreStoreProblem`):

| Outcome | Problem | Wording |
| --- | --- | --- |
| Running | `importing` | "Importing this account’s data from an earlier version of Phi…" |
| Refused build (classes and counts in the log) | `importNeedsRepair` | "…needs a repair that this version can’t make yet. Your data is unchanged." |
| `TARGET_NOT_MOUNTABLE` (since M6-4 no longer every synced account; below) | `importWaitsForSync` | "…can be imported by a later version. Your data is unchanged." |
| Verification failed, invalid export, unreadable copy, any failed step (tried again by "Try Again" and at the next bind, except the unreadable copy) | `importFailed` | "…couldn’t be imported. Your data is unchanged." |

**The report.** Each end of an import is one PostHog event, `data_core_import_finished`
([Analytics](analytics.md#data-core-import) lists the properties): the driver fills a
`DataCoreImportReport` as it goes and hands it to `AccountDataCore`, which sends it. It holds
numbers and closed names only: no title, address, name, identifier or path of the user's data, and
nothing that says which Space or Profile. What the core says in one answer only (the refusal
details and dispositions of the build, the shown differences of the verification) is taken from
that answer. `core/migration/report.json` (`DataCoreImportReportMemory`) keeps, for this build and
this source, the ends that were already reported and the step that a run has reached:

- An end that repeats (a failure tried again at every launch, a refusal answered from the marker)
  is reported once for a build and source; another build or a changed source reports it again.
- A run that never ended by itself (a quit that did not leave it time to stop, a crash, a kill) is
  found by the next run, which reports `interrupted` once with the step it had reached, goes on and
  reports its own end. A run that a close stopped in time reports nothing; the next run's report
  says `resumed`.
- An activation is always reported, and removes the file with the driver's other files. A crash
  between the claim and the event loses that event. A file that cannot be written loses no event
  but may repeat one.

After the import, a round that cannot send an item of this Mac for want of its local state
(core ABI 1.57, `SYNC_PROBLEM_LOCAL_STATE_MISSING`) shows in the Sync pane's problem line as
"Some items on this Mac can’t be sent yet", and the round log names it (`localStateMissing`); such a
round is counted as failed, never as a success.

Until core M6-4, `TARGET_NOT_MOUNTABLE` was every account that had synced; since M6-4 (below) such
an account is imported with its sync state, and the outcome stays only for a target that the core
still answers that way.
A never-synced account migrates with every item, URL rules included: the core gives each
never-published item the state of its own create (core M6-4a, 2026-12-02; the rule's minted
`syncId` is kept), so that it is published once after the join. No abort is offered to the user: an abort only starts the same attempt again, and
the driver aborts by itself when the build or the source changed; after the activation the core
refuses an abort.

**The door (a fixed hazard).** `Account.localStorage` opens an empty legacy-format shell at
`core/legacy-shell/` for every account and never the account's `localDB` or older
`LocalStore.sqlite` (the coordinator's ruling). Before it, a bind of an account with legacy data
moved the older root file into `localDB`, wrote the compatibility record and ran the schema
migration in place, before the admission refused the account. The shell keeps the write guard:
a writer job that changes rows is refused once the core owns the directory, as the account's own
store was, unless every row it changes is one of the tab archive's (2026-12-15, "The tab archives
after an import"). The omnibox's learning files live beside `localDB` and are unaffected; nothing else of
`localDB` is user data. The removed limit "a code path that creates the legacy store before the
first bind makes a new account look like one with legacy data" is gone with it.

**The claim.** An imported directory's claim names the import, and its mount request sends
`noLegacySource = false`: it never claims that it had no legacy source (the core's control records
the source and its authority is the core's). An unreadable claim is refused.

**Not there:** repairs (question 3), Windows, backup and restore, and an old binary that writes
after the import. The device-wide settings that `phi.sync.cursorAccount` does not prove (question
2) and the guest's legacy store (question 7) are under "Settings that cannot be attributed, and
the guest's legacy store" (2026-12-03). Not carried: the
pre-upgrade backups in `localDB`, entries of `sync/` outside the list, defaults outside the
closed lists. The tab archives of format 15 are not part of the core's import; the host carries
them after the activation ("The tab archives after an import"). The deferred legacy guest import
(`LoginController.retryPendingGuestDirectoryCleanupIfNeeded`) does nothing on this branch
(`DataCoreDataGuards.legacyGuestImportMayRun` is false while `Account.localStorage` is the shell,
which it always is; the coordinator's ruling of 2026-12-02): a pending legacy guest-migration
journal and the guest's legacy data stay as they are. The guest's legacy store itself is imported
into the guest's store (owner question 7, 2026-12-03), never into an account.

Witnesses (hostless, `LegacyImportTests`, with the real core through the binding): a never-synced
store (the shape the released legacy client leaves: `localDB` with its sidecars and
compatibility record, `defaults/account_defaults.plist`, no `sync/`) with Profiles, Spaces,
bookmarks in folders, Pins with a split pair and a dormant one, the Pin scope and appearance
defaults migrates and mounts with every row and the digest of every legacy file unchanged; the
same store with one URL rule ends waiting, untouched; a store with a bookmark's sync identity
ends waiting, is not repeated with the same build and begins again with another; a dangling
split partner is refused; a stop after each of 1 to 10 steps ends, at the next run, in the same
activated store; every stored property of the five models is exported (reflection over the
schema); the stored URL column equals `absoluteString` for unusual URLs; records with NUL,
non-ASCII and empty text are taken by a real migration session (the core's canonical-encoding
check). A title with NUL is kept by SwiftData's save only up to the NUL (the recorded legacy loss),
so the export carries what the store holds. Not run: the client, the device part (the
coordinator's, in the virtual machine).

Witnesses of format 15 and the three corrections (2026-12-02, `LegacyImportTests`): every store
above is now written at format 15; a format-15 store with tab archives (two archived tabs, one
preference, three activity rows) migrates and mounts with every row of the five models and its
sealed theme, the marker counts the archive rows and the log names them as not carried, their
content is in no file under `core/` and no log line, and the legacy files are unchanged; a store
written by the V14 models at format 14 migrates through the V14→V15 stage on the copy; a failed
export (an unreadable seal) is recorded as `failed` and the next run with the same build goes on
with the same attempt to the activation; the build identity is the image's UUID as `dwarfdump`
reads it and the core's ABI; the export reads the sealed defaults after the live file was
rewritten (every theme pruned), and the import never writes the live file; the reflection witness
covers the V15 schema: the five models exported and the three out-of-scope entities with the
properties that the core lists; the deferred legacy guest import's guard is false for the shell
(`DataGuardsTests`). The canonical-encoding test now begins its session with the declared schema
(15). Ran (core `4162fdf`): the call-site gate (650 files, 0 violations), the pin check, the
hostless suite once (279 tests; 2 assertions failed in that canonical-encoding test, which still
began with schema 14 against an export that declares 15; after the fix `LegacyImportTests` ran
again, 13 tests, 0 failures) and the unsigned Canary Debug build, `** BUILD SUCCEEDED **`, 20
`_phi_core_` symbols in `Phi Canary.debug.dylib`; never launched. Not run: the app-hosted tests,
the client, the device part.

Witnesses of core M6-4a (2026-12-02, Mac on core `d9e4e7e`, ABI 1.57, `LegacyImportTests`): a
never-synced store with a URL rule migrates and mounts with the rule; the same store with
`sync/urlrules-cursors.json` waits with its files untouched; a first attempt stopped after its
export and taken over by another build is aborted, its sealed copy and export files are removed,
and the next attempt's activation leaves only the marker under `core/migration/`; a waiting
attempt aborted by a newer build leaves no files of its own. Found on the way, not fixed here: a
legacy source that changes after the first begin cannot be activated (the control keeps the
source digest of its creation, `control.rs` `activate_import`, and refuses an attempt of another
digest), so such an account stays `importFailed`; reported to the core. Ran: the call-site gate
(650 files, 0 violations), the pin check (core `d9e4e7e8fe17`, ABI 1.57), the hostless suite whole
(281 tests, 0 failures; an earlier whole run failed 2 assertions of the new cleanup test, which
first changed the source and so met that limit), the unsigned Canary Debug build, `** BUILD
SUCCEEDED **`, 20 `_phi_core_` symbols; never launched.

### The sync state of a synced account (M6-4, Mac half, 2026-12-03)

Core M6-4 (`m6` at `1250ca5`, ABI 1.58; the core's `docs/migration-design.md`, "The sync state of a
synced store") imports a synced legacy account with its sync state, so that it goes on syncing after
the import without a new setup. The Mac half below follows the coordinator's rulings of 2026-12-02
(R8 and the rulings on the forms; not the owner's); the choices inside are the implementer's.

**The device's defaults (ruling R8).** (a) At the first discovery of a source the driver seals the
device's listed defaults (the core's `MAC_DEVICE_DEFAULTS` and the thirteen settings keys with their
`.phiSyncTs` / `.phiSyncVal` sidecars) into `core/migration/device-defaults-<files digest>.plist`,
beside the seal of the account's defaults, and the export reads only that seal. The seal is part of
the source: the source digest is SHA-256 over the store's files, the listed `sync/` files and the seal
(role `device-defaults.plist`), and the sealed copy carries it too. Both seals are named by the digest
of the files alone, so a later change of the device's defaults (the app keeps writing the settings'
cache) does not change the source; a changed legacy file is a new source with new seals. An attempt
begun by an earlier build has another digest and is aborted and begun again, as any attempt of
another build is; an activated account is never attempted again, because the claim
(`imported_migration`) admits it before the driver could run. (b) The values come from the
persistent domain only (`UserDefaults.standard.persistentDomain(forName:)` of the bundle identifier,
`DataCoreDeviceDefaultsSeal.appPersistentDomain`), never from `object(forKey:)`, which also answers the
registered defaults, the arguments and the global domain: a setting that the user never set is absent
from the export. (c) The core's lists hold no key of the parked device registration
(`phi.sync.pendingDeviceRegistration.<device>`, secret material, the core's `SECRET_KEY_PREFIXES`) and
no presence flag for it, so nothing of it is read, sealed or exported.

**The device-level seal (the coordinator's ruling of 2026-12-03).** The settings mirror of this branch
writes the bound store's values (the guest's, another account's) into the same `UserDefaults` keys
that the legacy client kept for the account named by `phi.sync.cursorAccount`, and this branch never
writes that key or the sidecars. A per-source seal taken from the live domain could therefore hold
another store's values beside the account's legacy sidecars, and the core would import them as the
account's unpublished edits and publish them to every device of the account. So a device's settings
count as proven for an account only from a seal taken before any store of this branch could write
them. At the first `AccountDataCore.shared(for:)` of the process (under its registry lock, before
any mount, and so before the mirror exists), `DataCoreDeviceDefaultsSeal.ensure` writes
`<data root>/core-device-defaults.plist` (beside `users/`, outside every account directory) with the
listed keys of the persistent domain and the flag `trusted`. It writes atomically, only when the file
is absent, and never rewrites it. `trusted` is true only when no store of this branch was ever
mounted in the data root: no `users/*/core/claim.json`, because a claim is written before every
mount. The coordinator's wording named any `users/*/core` directory; the claim is used instead
because the legacy-format shell creates `core/legacy-shell` without any mount. The driver's
per-source device seal is copied from that file, never from the live domain. It carries a mark
(`phi.datacore.deviceSeal`, which the export never reads). An unmarked one, taken from the live
domain by an earlier build of the branch, is replaced. When the file is untrusted, unreadable or
absent, the per-source seal leaves `phi.sync.cursorAccount` out, so the core reads the settings as
not proven. Since the owner's decision of 2026-12-03 on question 2 this no longer means ruling R9's
evidence only: see "Settings that cannot be attributed, and the guest's legacy store" below. A
device that ran an earlier build of this branch, the test virtual machine included, is untrusted
for good: its synced accounts import their device settings as first values, which the account's
values replace at the replay.

Accepted limit, in plain words: if the earlier version of Phi runs again on this Mac after the
device-level seal was taken and changes a setting there, the import still uses the settings as they
were when this version first started. The earlier version sent its own changes to the account when it
synced, so only a change it had not sent yet is not carried.

**The closed lists.** The exporter carries listed keys only. A real device's account defaults also
hold `activeSpaceId`, `cachedProfile`, `cachedUserName`, `loginPhase`, `profileCardStyle`,
`slotsRestoreSnapshot` and `sync.lastCoordinatedSuccess`; the seal leaves them out by its rule (they
are not in `MAC_ACCOUNT_DEFAULTS`), so they never reach the core's decoder, which refuses an unlisted
key. The listed ones (`defaultSpaceId`, `spaceOverlayOpacities`, `spaceThemeIds`,
`sync.pairingEnrollment`, `sync.phiSpaces`, `sync.profileGlobalUuids`, `sync.spaceGlobalUuids` among
them) travel as a binary property list of the one value, the codable ones as their data object.

**The driver.** A synced account goes through to the activation. `waitsForSyncImport` stays only for
`TARGET_NOT_MOUNTABLE`, which the core can still answer; the refusal classes of the sync state, 10
`PinIdentityDivergent` and 11 `SyncStateUnsupported` (classes 8 and 9 exist in ABI 1.58 and are not
raised by the core's build), are `needsRepair` with the source untouched and are not repeated by the
same build, as every refusal. A refusal is permanent for that account on this build until a repair
exists (the core's accepted limit).

**The first unlock of an imported account.** No new wire, ABI or presentation. The app answers
`ReadDeviceKey` from the same Keychain item as the legacy client (`DeviceKeyStore(accountId:
account.userID)`, `device-x25519-v1:<account>`, read with `loadPrivateKey`, which reads the pre-M3-2
item without copying it); the core never asks `CreateDeviceKey` for the imported enrollment. What the
user sees today in Settings → Sync and in the window:

| State after the import | Core | Sync pane (status — detail) | Offered |
| --- | --- | --- | --- |
| Active, the Keychain key is the record's | Unlock → ready | "Sync is on" — "Changes are sent and received automatically." | Sync Now; Remove This Mac…, Reset…, Set Up Again… |
| Active, no key in the Keychain | `DEVICE_KEY_MISSING`; the data is shown; the item was read once and nothing was created | "This Mac’s sync key is missing" — "Nothing is synced. Remove this Mac or reset sync, then set it up again." (the report's problem line: "This Mac’s sync key is missing") | "Remove This Mac…" and "Reset…" (no setup row, no Set Up Again…). The removal completes when another device of the account is active (the service revokes this Mac; on the account's only device it answers "This Mac is the last device that syncs with your account, so it can’t be removed. You can reset your account’s sync data instead."); the reset completes when this Mac is the last active device. Either mints one new key, which the app activates over the absence; then "Sync is off" with the setup row: the join by recovery code after a removal, the first setup of a new account after a reset |
| Active, the Keychain cannot be read now (core ABI 1.67) | `DEVICE_KEY_UNAVAILABLE`; the data is shown; the item was asked once, nothing was created, changed or sent | "Phi can’t read this Mac’s sync key right now" — "Unlock your keychain and try again." (the report's problem line: the same words) | Try Again (a new unlock) only; no Remove, Reset, Set Up Again… or setup row. A removal or reset started before the Keychain became unreadable says that nothing was changed and is not kept ("Device management (step A7b)") |
| Active, a key of another ID | `NEEDS_JOIN`, nothing minted, the item untouched; the report asks for a setup | "This Mac isn’t set up for sync" — "Nothing is synced until this Mac is set up again." | "Set up sync on this Mac": the join choice and the code page; the core runs the reconfiguration first and joins with the Keychain's key, then the pairing pages. No Remove or Reset (the core would refuse both with `RECOVERY_REQUIRED` before asking the service), no Set Up Again… |
| Active, the service revoked this Mac (imported or native) | `NEEDS_JOIN`; the setup stage is `revoked` | "This Mac isn’t set up for sync" — "Nothing is synced until this Mac is set up again." | "Set up sync on this Mac": the join choice and the code page, as for a key of another ID (before 2026-12-03 a stop page, "This Mac can’t be set up in this version yet"); the core runs the removal of this device first, whose rotation mints the key that the join registers. If the service answers the removal otherwise, or the registration answers `revoked` after the join, the setup shows "This Mac couldn’t join your account’s sync. Try again later." (the coordinator's ruling of 2026-12-03). No Remove or Reset, no Set Up Again… |
| Form A (no enrollment, a cleanup journal, a local reset) | Unlock `NOT_ENROLLED`, no key asked | "Sync is off on this Mac" — "Nothing is synced from or to this Mac." | "Set up sync on this Mac": the introduction, then (the account has keys) the join choice and the join by recovery code, admitted; Remove and Reset only when the account's list shows this Mac active |
| State 5 (the inactive record) | Unlock `NOT_ENROLLED`, no key asked; Reset and Remove admitted by the core | As form A | As form A, and the join is admitted; the account's list shows this Mac active, so "Remove This Mac…" and "Reset…" are offered (the reset, which finishes with a new key, is the way out without the recovery code) |

A refused or failed import keeps the account's problem line and the window's alert of "The import
of legacy data" above.

**The cleanup actions (the coordinator's rulings of 2026-12-03).** Before this, the pane offered
Remove This Mac… and Reset… only at "Sync is on", so a state-5 account whose user lost the recovery
code had no entry point. `DataCoreCleanupOffer.removeAndReset` (`DataCoreSyncStatus.swift`, the one
place of the rule) offers both at "Sync is on", at "This Mac’s sync key is missing", and at "Sync is
off" when the account's device list that the pane already reads (`listDevices`, the row with
`thisDevice` and status active) shows this Mac as a registered device; without a listed answer that
last case offers nothing. Not at "needs join": there the setup row's join by recovery code is the
way, and the core admits it directly. Set Up Again… stays at "Sync is on" only. The confirmations,
warnings and the messages of the core's answers are unchanged. The pane's rule is witnessed
hostless (`SyncStatusTests.testTheCleanupActionsAreOfferedWhereTheCoreFinishesThem`); the pane
itself is not, and is looked at on the device.

**The ways out of a missing key or a key of another ID (core M6-4 fix, 2026-12-03).** Until core
`77d6e86` an imported record whose sync was active had no working way out with a missing Keychain
key or a key of another ID: the reset deleted the account's sync data at the service and then did
not finish on this Mac, and the join was not admitted, so the pane offered neither (the finding of
the Mac half at core `1250ca5`). The core's fix, the coordinator's rulings (A), (B1) and (C) of
2026-12-03: (A) a join by recovery code over a paired store whose enrollment ended (a key of
another ID, a device the service does not list, a revoked device; imported or native) runs the
needed cleanup under the join's ticket and then joins; (C) every new removal or reset first reads
the host's key once and refuses a key of another ID with `RECOVERY_REQUIRED` before anything is
sent to the service; (B1) the contract of the rotation's ACTIVATE (no wire or ABI change, 1.58):
with no active key the candidate becomes active and there is no old key to keep, so a removal or a
reset over a missing key completes. The Mac follows it in three places: the app's ACTIVATE accepts
an absent key (Device management, "Key rotation"), the pane offers Remove and Reset at a missing
key with a detail that says what to do, and the setup flow's `notJoinable` has its own message
instead of going back to the join choice. Nothing local is lost in any of these flows.

What is still not offered, in plain words: a join directly from the missing-key state. The setup
row does not show there, and the core would not admit the join while the imported record is
active; the user removes this Mac or resets sync first, then sets it up again.

Witnesses (hostless, `LegacySyncImportTests`, the real core through the binding, the synthetic key
service of `SyncSetupTests`, keys in memory; the legacy account and its device registration are
made at that service by a first device). A synced legacy store (Profile, default Space with its
cursor, a published bookmark with its cursor, an unpublished bookmark; `sync/` files and the
account's defaults with exactly the fourteen key names of a real device; the device's defaults with
`phi.sync.cursorAccount` naming the account, a setting with its sidecars and one without, the parked
registration) is exported, imported active, verified and activated with the legacy files unchanged
by digest. It mounts with every row, the proven settings and the sealed theme, and unlocks to
ready, reading the device key without creating one and without a new registration or new keys at
the service. A second launch mounts by the claim, also after the device's defaults changed. The
device seal holds the listed persistent keys only (a registered default that `object(forKey:)`
answers is absent; the parked registration is absent), comes before the session, is part of the
digest, and is not taken again after a change. Form A (no enrollment) and state 5 unlock to
"not enrolled" with no key asked, and both join by recovery code; state 5 also resets to its end
with a new key, and its device list shows this Mac active. A key of another ID ends at "needs
join" with the item untouched (its join was not admitted then; changed by the core's fix, below). A
missing key ends at "the sync key is missing", read once and never created, with the data shown
(its reset did not finish then; changed by the core's fix, below). A bookmark's sync identity without
its cursor (class 11) and a Pin cursor of an unknown owner (class 10) need a repair, are not
repeated by the same build and leave the source untouched. Two earlier witnesses changed with the
core: a store with `sync/urlrules-cursors.json` and no enrollment is now imported in form A and
mounts with its rule (it waited before); and the "changed source" case of the cleanup test now
writes a marker in the legacy client's shape, because the core reads `marker.json` since M6-4 (the
earlier `{}` is refused as class 11). A never-synced store with a bookmark's sync identity and no
sync state still ends `waitsForSyncImport` (`TARGET_NOT_MOUNTABLE`), unchanged. Ran (core
`1250ca5`, ABI 1.58): the call-site gate (650 files, 0 violations), the pin check's negative
controls (20 refused) and the pin check, and the hostless suite whole (290 tests, 0 failures).
The unsigned Canary Debug build: `** BUILD SUCCEEDED **`, 20 `_phi_core_` symbols, never launched. Not run: the app-hosted tests, the pane on screen, the client, the device part (the
coordinator's, in the virtual machine).

Witnesses of the device-level seal (2026-12-03, `LegacySyncImportTests`). A change of the device's
defaults after the seal (as when the mirror follows the guest's store) does not reach the import:
the proven setting is the legacy one. The seal is never rewritten. With a claim of another store in
the data root, the seal is untrusted: the per-source seal has no `phi.sync.cursorAccount`, keeps the
values as evidence, and the imported store registers none of them. An unreadable device seal is
untrusted. An earlier build's unmarked per-source seal, taken from the live domain with
`phi.sync.cursorAccount`, is replaced from an untrusted device seal without the proof. Mutation
control: with the proof kept for an untrusted seal, both untrusted witnesses fail (4 assertions); the
file was restored and checked with `cmp`. Ran: the call-site gate (650 files, 0 violations), the pin
check and its 20 negative controls, the hostless suite whole (293 tests, 0 failures), the unsigned
Canary Debug build (`** BUILD SUCCEEDED **`, 20 `_phi_core_` symbols, never launched).

Witnesses of the ways out (2026-12-03, core `m6` at `77d6e86`, ABI 1.58, re-pinned; hostless, the
real core through the binding, the app's cleanup effects, keys in memory, the synthetic key
service).
- **A key of another ID.** The unlock ends at "needs join", with the item untouched and the report
  asking for a setup. Remove and Reset are not offered. A reset and a removal are each refused with
  `RECOVERY_REQUIRED`, and the fake service receives no request. Nothing is staged and the state
  stays "needs join". The setup flow's join by recovery code then reaches "Sync is set up" with the
  Keychain's key, which nothing replaced, and the service lists that key as this device. The next
  unlock reaches ready, and the bookmark rows are the same as before.
- **A missing key on the account's only device.** The key is read once and nothing is created; the
  detail names the way out; Remove and Reset are offered. The removal answers "last active device"
  and changes no key. The reset ends `ACCOUNT_SYNC_DATA_DELETED`, and exactly one staged key is now
  active, with no create asked. The first setup of the new account then reaches "Sync is set up"
  with that key. The next unlock reaches ready, and the rows are the same.
- **A missing key beside another active device.** The removal ends `DEVICE_REMOVED`, and the service
  revoked exactly this device. One new key is active. The join by recovery code pairs with it, the
  next unlock reaches ready, and nothing is doubled.
- **The app's ACTIVATE, directly.** It replaces the expected old key and keeps it until RETIRE. Over
  a missing key it makes the candidate active, keeps nothing, and answers the old key retired at
  once. It refuses another key, which stays active with the candidate staged.
- **Scripted setup flow.** `NOT_JOINABLE` and a registration that answers `revoked` show the
  not-joinable problem page. Stage `revoked` shows the join choice.

Mutation control: with the old ACTIVATE guard (an absent key refused), three tests fail with 11
failed assertions: the two missing-key witnesses (the work stays `PENDING`) and the direct test. The
guard was restored and checked with `git diff`.

Ran: the call-site gate (650 files, 0 violations), the pin check's 20 negative controls and the pin
check (core `77d6e868fa8d`, ABI 1.58), and the hostless suite whole (295 tests, 0 failures). Then
the unsigned Canary Debug build: `** BUILD SUCCEEDED **`, 20 `_phi_core_` symbols, never launched. Not run: the app-hosted tests, the
pane and the sheet on screen, and the device part (the coordinator's, in the virtual machine). The
revoked device's join is witnessed only with scripted answers of the core, not on the real path.

### The tab archives after an import (2026-12-15)

The tab archive of store format 15 (archived tabs, each Profile's Auto Archive setting with the
time it was turned on, the tabs' last-use times; [Tab archive](architecture/tab-archive.md)) is
device-local, never synced, and has no place in the core. By the owner's decision of 2026-12-03
(the core's M6 question 8, option (b)) it lives in a device-local store that the Mac host owns:
the account's legacy-format shell (`core/legacy-shell/`), which the History page and the
idle-archive scheduler already read. Before this change the import only counted these rows, and the
shell refused their writes once the core owned the account, so after the switch History > Archived
was empty, Auto Archive was Off for every Profile and could not be turned on, and a Restore could
not remove its entry.

**The shell keeps the archive's writes.** `LocalStoreActor` still refuses a writer job of the shell
that changes rows once the claim exists, except a job whose every inserted, changed and deleted row
is a `TabArchiveModel`, `TabArchivePreferenceModel` or `TabArchiveActivityModel`
(`DataCoreDataGuards.shellKeepsWrites`). The account's own legacy store (a `LocalStore` without a
directory) keeps the full refusal. This narrows a documented guard: every other row of the shell
still fails loudly.

**The carry-over** (`DataCoreArchiveCarryOver`, the implementer's design), in this order:

| Step | What happens | A crash or quit here |
| --- | --- | --- |
| 1. Activation | The driver's `Retained` step moves the sealed copy (the bytes that the export read, migrated to format 15 on the copy) to `core/legacy-archive-source/`, then writes the claim | Before the move: the next run of the driver finishes again. After the move, before the claim: the same, and the move is skipped. A failed move leaves the fallback of step 3 |
| 2. Trigger | Once the claim names an import, `AccountDataCore.resumeArchiveCarryOver` runs off the main thread when `Account.localStorage` attaches the shell and at each mount (`install`), one run at a time per account, until the shell holds the completion mark. The mount and the import never wait for it | Nothing written; the next attach or mount runs again |
| 3. Source | The kept copy, or, when it is gone (an import that an earlier build activated), a byte copy of the retained legacy store's file, sidecars and compatibility record, made in `legacy-archive-source.partial/` and renamed when complete. The legacy store is never opened, moved or migrated in place. A store older than format 15 is migrated on the copy and has no rows to carry; the format that the compatibility record names decides nothing, since it can lag behind the store | A partial copy is removed and made again; a copy that cannot be read is removed, so the next run copies the retained store afresh |
| 4. Read | The copy is opened with the kept models and the migration plan; the three entities are read into values | Nothing written |
| 5. Merge | One job of the shell's writer, one transaction: rows whose identity the shell lacks are inserted (an archive by ID, a setting by Profile, a last-use time by key), a last-use time the shell holds becomes the later of the two, and the completion mark is inserted with them. Then the History page and the scheduler are notified (`tabArchiveChanged`, `tabArchivePreferenceChanged`) and see the rows without a relaunch | The transaction is all or nothing: either nothing is there and the next run merges again, or everything is there with the mark |
| 6. Cleanup | The copy is removed; the log line holds row counts only | The next run finds the mark and removes the copy |

**The user wins.** A row that the shell already holds is the user's: an archive with the same ID
and a Profile's setting are kept as they are, and a last-use time only moves later, never earlier.
After the mark nothing is carried again, so an archive that the user restored or deleted after the
switch never comes back, and a setting changed after the switch stays. The completion mark is an
activity row of the shell (key `phi.legacy-tab-archive-carry-over.v1`, empty Profile ID, last use in
the distant future): no tab's key equals it (a tab's key holds two unit separators), no Profile's
deletion matches it, and the pruning of old activity never reaches it; it is written in the same
transaction as the rows, which a file beside the store could not be.

**No early archive.** The settings and the last-use times arrive in one transaction, so the
scheduler never sees a carried setting without its clocks. A last-use time that the scheduler
observed before the rows arrived stays in its memory and wins over the stored one, and the merge
never moves a stored time earlier; a tab without a stored time starts its grace period, as before.
The setting keeps its `enabledAt`, so a tab is due exactly when the legacy client would have
archived it.

**The guest.** The guest's legacy store is imported into the guest's store ("The guest's legacy
store" below), and its archives go into the guest's shell by the same path.

**Failures** are logged by step and error type, never with content, and tried again at the next
attach or mount; nothing stops the mount. A store whose copy can never be read is copied and tried
again at each bind.

**Other entities.** `DataCoreLegacyExport.outOfScopeEntities` names only these three entities, so
nothing else that the legacy client showed lives only there.

Witnesses (hostless, `ArchiveCarryOverTests`, after a real import with the core): every field of
two archives (one pending, one with a NUL and non-ASCII payload), two settings and three last-use
times arrives; the sealed copy waits for the carry-over and is gone after it; the legacy files keep
their digests; the log holds counts and no content; a stop after each step and a crash inside the
merge's transaction end at the next run with every row once; a setting the user chose first is
kept, a last-use time only moves later, and archives restored or deleted afterwards and a changed
setting are not carried again, also after a crash between the merge and the cleanup; without the
sealed copy the retained store is read by a byte copy and a torn partial copy is replaced; a
format-14 store writes only the mark; the guest's archives reach the guest's shell; without an
imported claim nothing is written; the shell keeps only the archive's rows
(`shellKeepsWrites`). Mutation controls: with the mark never found, 4 of the 8 tests fail with 8 failed assertions (among
them, archives that the user restored come back); with a carried setting replacing the user's and a
last-use time moved earlier, the user-wins witness fails with 2 assertions. Both were restored.
Ran: the call-site gate (708 files, 98 allowlisted hits, 0 violations), the hostless suite whole
(368 tests, 0 failures), the import check's hostless suite (53 tests, 0 failures). Not run: the
app-hosted tests, the client, a device.

### Settings that cannot be attributed, and the guest's legacy store (M6, 2026-12-03)

The owner's decisions of 2026-12-03 (the core's `AGENTS.md`): on question 2, no prompt; values that
can be attributed belong to that account, values that cannot are set on every account of the
device, and the old values are not lost; on question 7, the guest's legacy store is imported as the
core's guest store. The reading of question 2 and the rulings on the design are the coordinator's;
the choices inside them are the implementer's.

**What the core does** (core `f501097`, the core's `docs/migration-design.md`, "Settings that cannot
be attributed"). When the export does not prove the account (no `phi.sync.cursorAccount`, another
account's, or this branch's untrusted seal, which leaves the key out), every ordinary setting of the
imported store gets the device's value as a derived seed: stamp 0, no intent, the form of the first
rows that a new store takes from `DataCoreSettings.capture`. A key that the device does not hold, or
holds with a value that the key does not accept, gets its default. A seed never beats an account's
value and is never sent: at the join or the replay each key that the account holds replaces it,
and a key that the account lacks keeps the device's value. Every device entry also stays evidence in
the core. In the proven path a key without a persistent value now gets its default as a seed too.
So every imported store has all eleven registers; before, a never-synced import had none, and the
core refused every later settings edit.

**The Mac's part.** The settings mirror needs no change: at the first delivery of the imported
store's mount the screen takes the store's values (the device's old ones) and the mirror sends
nothing, because every register already holds what the screen shows. The device-level seal: when
`core-device-defaults.plist` is absent (its write failed) or unreadable, the driver's per-source seal
now takes the listed keys of the live persistent domain (`DataCoreDeviceDefaultsSeal.sourceSeal`,
`DataCoreMigrationDriver.devicePersistentDomain`), always without `phi.sync.cursorAccount`, instead
of no values, so that the old values are not replaced by defaults. Those live values may be what
the mirror wrote for another store; they are never attributed to an account and never sent. An
untrusted seal is used as before, without the proof.

**The guest's legacy store.** The legacy client in Guest Mode keeps its store in
`users/default-account-id` (`localDB/LocalStore.sqlite`, `defaults/account_defaults.plist`), the
directory of the guest's store on this branch. The admission refuses that directory as `legacyData`
until it is claimed, as an account's, and the bind starts the same driver with the guest's identity
(`default-account-id`, backend `local`), so the guest's legacy store is imported as a store that
never synced, under the same seals, the same claim (`imported_migration`) and the same digests; the
claim admits it at every later bind, so it is never imported twice. This path needed no code change
on this branch (since M6-6 the bind imported any owner's legacy data); what is new is its witness
and this record. Nothing moves a guest's data into an account: the legacy guest import stays
guarded off (`DataCoreDataGuards.legacyGuestImportMayRun`), and an account imports only its own
directory.

Witnesses (hostless, the real core through the binding, temporary directories, the device's defaults
a suite of the test): `LegacyImportTests` — a never-synced store whose device names no account
imports with the device's three values and the defaults for the other eight keys, every register
stamp 0 and adoption 0 (read from the closed data file); the settings mirror, from a screen that
shows another store's values, takes exactly those values and sends nothing; an edit afterwards is
accepted and kept after a remount. The same with `phi.sync.cursorAccount` naming another account,
whose sidecar stamp is not carried. The guest's legacy store imports under the guest's identity with
its own bookmark and the device's values, its legacy files unchanged by digest; another run adds
nothing; a later account's import in the same data root holds none of the guest's rows, the
guest's store keeps them, and the legacy guest import is refused. `LegacySyncImportTests` — the two
untrusted-seal witnesses now find the device's value as a seed (they asserted ruling R9's "no
register" before); without a device-level seal the live values are exported without the proof and
become first values; the proven account has all eleven registers.

Mutation control: with the fallback of an absent or unreadable device seal giving no values, two
tests fail with three failed assertions (the untrusted-seal witness's live values and the no-seal
witness); the line was restored and checked with `git diff`. Ran (core `9af2560`, ABI 1.58,
re-pinned): the call-site gate (650 files, 0 violations), the pin check's 20 negative controls and
the pin check, the hostless suite whole (299 tests, 0 failures), and the unsigned Canary Debug build
(`** BUILD SUCCEEDED **`, never launched). Not run: the app-hosted tests, the client, the device
part (the coordinator's, in the virtual machine), and a sign-in on screen after a guest's import.

### A first setup after an enrollment ended (core open point 63, 2026-12-03)

The core's open point 63 (the owner's decision of 2026-12-03 that it is a bug; the coordinator's
rulings R1 to R5 of the same day on the core implementer's design): a Mac that removed itself,
or that the account revoked or lost, and whose account another device then reset, could not make
the account's keys again; the setup showed a code and then "Couldn't save sync setup on this
device." The core now admits the new keys after any completed cleanup of the sync setup, checks
that before it shows a code, and over an enrollment that ended reads the account first (core
`5e8e92b`, ABI 1.58 unchanged, re-pinned from `9af2560`).

The Mac's part is ruling R5, in `DataCoreSetupFlow.start()`: the stages `joinRequired` and
`revoked` ask `createAccountKeys` first instead of showing the join pages at once. The core
answers `joinRequired` when the account has keys (only `GET /keys/v1/account`, nothing changed),
and the join choice shows; when the account has none, the core reconfigures the sync setup
(no request to the service, the device key kept) and hands out the code of new keys. The pages
between are "checking" and "working" only: no code page and no problem page flash before
the choice. The removed Mac of the device run (stage `notBegun`) needed no Mac change.

Witnesses (hostless, the real core through the binding, the synthetic key service):
`DeviceManagementTests` — a Mac that removed itself, the account then reset elsewhere: the
introduction, the code only after the core's admission with `GET /keys/v1/account` as the only
request before it and no keys at the service, then the confirmation, the setup done and the unlock
ready; a revoked Mac over an account without keys: from the start straight to the code (pages
checking, working, recoveryCode; the same request alone; the same device key), set up and ready;
a revoked Mac over an account with keys: the join choice (pages checking, working, joinMethod), the
same request alone, the account's keys kept and the stage still `revoked`. `SyncSetupFlowTests`
(scripted): each stage's page with the core's answer to the keys; the ended stages over an account
without keys go to the code and never to the choice; the scripted join and cancellation tests now
answer the keys as the core does for an account that has them.

Mutation control: with the join page shown at once for `joinRequired` and `revoked`, three tests
fail (the two revoked-Mac witnesses and the stage table, 9 failed assertions); the line was
restored and compared byte for byte.

Ran (core `5e8e92b`, ABI 1.58, re-pinned): the call-site gate (650 files, 0 violations), the pin
check's 20 negative controls and the pin check, the hostless suite whole (302 tests, 0 failures),
and the unsigned Canary Debug build (`** BUILD SUCCEEDED **`, 20 `_phi_core_` symbols, never
launched). Not run: the app-hosted tests, the sheet on screen, and the device part (the
coordinator's, in the virtual machine).

## The removal of the legacy layers (2026-11-22)

The coordinator's ruling (2026-11-22, not the owner's; it applies the owner's decision of
2026-11-13 that the core replaces the legacy store and sync engine outright): the legacy key,
pairing and approval layer (`Sources/Sync/Keys`, the legacy Devices pane) and the legacy sync
engine (`Sources/Sync/Phi`, `Sources/Sync/*.swift`) are neither an M6 import source (the
legacy engine is not an import source; corrected in M6-6 to the ruling of the core's
`docs/m6-plan.md` section 8: the Mac reads its SwiftData store through the kept schema models and
hands the rows to the core in the export format, and the `sync/` files and the account's defaults
travel as they are; see "The import of legacy data") nor test references (the core's
reference recordings run against the reviewed Mac checkout). They are deleted. The legacy store,
its schema and migrations, the legacy defaults and files as data stay. Built at core `edc5359`
(ABI 1.49; the new reads of 1.47 to 1.49 are not adopted yet). Earlier in the day the live pieces
moved into `Sources/DataCore` (`DataCoreSyncBackend`, `DeviceKeyStore`).

**Moved** (step 1, no behaviour change; `git mv`, byte for byte unless noted):

| What | From | To |
| --- | --- | --- |
| `SyncableSettings` (the registry that `DataCoreSettings` and `ThemeManager` use) | `Sources/Sync/Phi` | `Sources/LocalStorage/LegacyModel/` (step 4 then removed its engine half, below) |
| `phi_entity.pb.swift` (holds `Phi_PhiSettingValue`) and its `phi_entity.proto` | `Sources/Sync/Phi/Proto` | `Sources/LocalStorage/LegacyModel/`; no longer regenerated (`generate.sh` went with the engine) |
| `AccountProfileSyncMappingStore`, `AccountSpaceSyncMappingStore`, `SyncPairingState`, `SyncProfileMappingPause` (legacy defaults as data) | `Sources/Sync/Keys` | `Sources/LocalStorage/LegacyModel/` |
| `PhiKeyCrypto` (used by `DeviceKeyStore`) | `Sources/Sync/Keys` | `Sources/DataCore/` |
| `wireSplitLayout`, `localSplitLayout` (split from `BookmarkKind.swift`; the legacy store compares split layouts with them) | `Sources/Sync/Phi/BookmarkKind.swift` | `Sources/LocalStorage/LegacyModel/LegacySplitLayout.swift` |

Not moved, because kept code used them only on the engine's landing paths that step 4 deletes:
`BookmarkKind`, `PinKind`, `URLRuleKind` (the engine's wire mapping and merge rules), the
`PhiLocal*` values, the field patches and the apply batches. `PinOwner` already lives in
`PinStore.swift`.

**Cut loose** (step 2). Each use of engine state by live code, what it read on this branch and
what it does now:

| Site | Before | Now |
| --- | --- | --- |
| `SpaceManager` hidden-Space filter, `isProfileInUse`, the `.phiSpaceHiddenSetDidChange` observer | `PhiSpaceSyncState.shared` (never filled on this branch: its store and lookups were set only by the unreachable legacy builder) | Removed; no change: the set was always empty |
| `SpaceManager.applyAccountDefaultSpaceIfPublished()` at each Space delivery | Read `PhiDefaultSpaceMirror` and a lookup that was never installed, so it wrote nothing | Removed (the two functions went with the builder in step 3) |
| `ProfileManager.deleteProfile` | `PhiSpaceSyncState` key withdrawal and journal hooks (all nil here); `.userAction` (no caller), `.pairingReset` (only the dead builder; always refused) | Only `.none` and `.remoteTombstone` (the core's Profile effect) remain; `removeLocalRows` no longer looks for hidden Spaces (there were none) |
| `FeedbackOutbox.currentSyncStatusMetadata` | The legacy helper's reporter; with no helper always `sync_phase=notStarted` | **Behaviour change**: `sync_phase` is the core's state of the mounted store (`DataCoreSyncState` case name), `notStarted` without a mount (`FeedbackOutbox.swift:1239`) |
| `SpacesSettingsView` scope-change failure message | `SyncPinScopeMigrationFailure.Kind.writeFailed` | The same string, without the engine type |
| Log lines of `AgentSpaceRouter+Management`, `SpaceURLRulesEditor` | `PhiSyncLog.describe` | `ErrorLogDescription.describe` (`Sources/Utilities`), the same output for these errors |
| `ChromiumSyncStatus` | Constructed only by the dead engine build | Deleted (step 4) |
| Sentry | `captureSyncAttention`, called only by the reporter | Removed with the reporter; `beforeSend` returns the event (no event carried the marker on this branch) |

**Removed** (steps 3 and 4 as one build checkpoint: the engine names key-layer types, so the key
layer cannot build without the engine): 83 files, 36,365 lines (73 project entries and 7 groups):
all of `Sources/Sync` (key layer, pairing UI, engine, generated sync protocol, the helper,
reporter, loader and launch analytics), the legacy Devices pane (`DevicesSettingView`,
`DevicesSettingViewModel`, `DevicesRemoveDeviceModel`) and `ChromiumSyncStatus`. In kept files:

| File | Removed |
| --- | --- |
| `PhiChromiumCoordinator.swift` (4,008 → 2,252 lines) | The legacy builder, the engine build, its triggers, timers, publishers and observers, the Profile mapping pause, the cursor reset. Kept: `accountDidChange()` at `.mainAccountChanged` (resets the launch mirror after a sign-out and tells Chromium to pull the sync info again, as before); the two login observers that only started the dead builder are gone |
| `LocalStore.swift` | The account-wide change signals (`bookmark/pinnedTab/urlRuleChangesPublisher`, their snapshots and `SyncSaveEvidence`) |
| `LocalStore+Bookmark.swift` | The bulk insert and the landing round (`applyBookmarkSyncBatch*`, `clearAllBookmarkSyncIds*`), its test hook, the pairing-reset counts and wipe |
| `LocalStore+PinnedTabScope.swift` | `PinSyncFetch`, `relineagePinnedTab*`, the sync-only throwing entries, the landing batch and split landing, the pairing-reset counts and wipe |
| `LocalStore+SpaceURLRule.swift` | The sync read API and table index, the six landing primitives, transfer, the two flag-clearing paths, the landing batch, the pairing-reset counts and wipe |
| `LocalStore+Space.swift` | `PhiDataCounts` and the pairing-reset writers |
| `SpaceManager.swift` | The pairing-reset entry points and `PairingResetResumeOnce`, `applyRemoteRebind`, `applyRemoteThemeState`, `applyRemoteHidden`, `applyAccountDefaultSpace*` |
| `ProfileManager.swift` | The `LocalProfileCreating` conformance, `.pairingReset` |
| `AppController+Debug.swift` | `debugForceResetAccountSync` (legacy key client; no menu item since A2) |
| `SyncableSettings.swift` (moved) | Its engine half (sidecar stamps, snapshot, merge, apply) and the two mirror members; the sidecar entries stay in `UserDefaults` as legacy data |

Strings: the 167 keys of `Resources/Localizable.xcstrings` that only deleted files named are
removed with their translations (`sync.status.*` 55, `sync.pairing.*` 54, `sync.setup.*` 23,
`sync.removal.*` 16, `sync.devices.*` 11, `sync.reconfigure.*` 6, two others); the 85 keys that
the deleted files shared with kept code (among them every key `DataCoreSetupView` reuses) stay.

Behaviour changes of the removal besides the feedback key: at sign-out the legacy
`SyncLaunchAnalytics.reset()` and `SyncAttentionReporter.reset()` no longer run. The first ended
in the same state as `DataCoreLaunchAnalytics.reset()`, which removes the four legacy keys; the
second's two keys (`sync.attention.active`, `sync.attention.notStartedSince`) now stay in the
defaults as legacy data. The three `sync_attention_*` events are no longer sent (nothing sent them
on this branch).

**Kept**: the legacy store, `TabDataModel*` and every schema version; `LocalStore*` apart from the
engine paths above; `LegacyModel/` (the two mapping stores, `SyncPairingState` and
`SyncProfileMappingPause` have no caller left and stay by the ruling as legacy data;
`SyncableSettings` and the proto are used by the settings cache); `DeviceKeyStore`,
`PhiKeyCrypto`, `DataCoreSyncBackend`; the Settings hosting controllers of the Sync pane;
`SpaceManager.ruleTieBreakKeyResolver` (its only setter is gone; it answers nil as it did here).
The legacy store functions that were still compiled and no longer called (a name scan then,
`a5/dead2.txt`, 101 functions) are removed since ("The legacy store's writers"), as are the
remaining direct writers' alternatives; what still writes the legacy store is listed there.

**Tests.** Deleted: 57 app-hosted files with 1,408 test functions (everything under
`Tests/PhiBrowserTests/Sync` except the six below, `LocalStorePairingResetTests`,
`PairingResetResumeOnceTests`, `SpacePairingResetWindowTests`), and three tests of
`PinnedTabScopeTests` (the sync-only create and two landing batches). Kept and adjusted:
`SyncedDeletionConfirmationTests`, `URLRouterTests` (a literal for the removed constant),
`PinnedTabScopeMirrorTestSupport` (the three legacy keys spelled out),
`SyncUITextSelectionTests` (the deleted folder left its scan list); `DeviceKeyStoreTests`,
`PhiKeyCryptoTests`, `SyncPairingStateTests`, `SourceStringLanguageTests` unchanged. Harnesses:
18 `build-scripts/test-sync-*.sh` and 14 fixture folders under `Tests/` deleted;
`test-sync-profile-pause.sh` (the kept `SyncProfileMappingPause`) stays and passes. The hostless
suite lost no test.

App-hosted files taken out of the test target then (a membership exception of the synchronized
`PhiBrowserTests` folder, project entry `DC0A…6C`): `LocalStoreBookmarkThrowingTests` (41 tests),
`LocalStorePinnedTabTransferTests` (24), `LocalStoreURLRuleThrowingTests` (51) and
`Sync/Phi/SyncableSettingsTests` (45). Since the conversion of step T the first three are deleted,
the fourth is converted (`SyncableSettingsTests`), and the exception set is gone ("The app-hosted
tests and the core (step T)").

Docs: `docs/sync.md` and `docs/sync-e2e-test-cases.md` carry a note that the code they describe is
removed on this branch; `docs/analytics.md` and `AGENTS.md` no longer point at deleted files.

Project file (edited as text): the group `LocalStorage/LegacyModel` is `DC0A…67`,
`LegacySplitLayout.swift` `DC0A…68`/`69`, `ErrorLogDescription.swift` `DC0A…6A`/`6B`, the test
exception set `DC0A…6C`; the moved files keep their file references; the deleted files' four entries
each and the seven emptied `Sync` groups are gone. Nothing of this ran: the builds and
`build-for-testing` compile it, the hostless suite and the harnesses run what they cover.

## The legacy store's writers (2026-11-22)

The coordinator's ruling (2026-11-22, not the owner's): the legacy store stays as the M6 import
source, as data and as the reader of that data: its type, schema versions and migrations
(`LocalStore`, `TabDataModel*`, the `TabDataModelSchema*` versions), the model types in
`Sources/LocalStorage/LegacyModel`, and whatever the guarded backup import, the guest data migration
and the backup export still call. Everything else of the legacy store that writes or reads the moved
families and has no caller in either configuration is removed. Which functions those are, the
compiler said: every member function of the six store files got a deprecation attribute for one
build of each configuration (`build-for-testing` for the canary one, so the tests' calls showed
too), and the warnings named every caller outside a deprecated body (the open-source and canary
app builds named the same 13 functions, all of them kept below); the rest was closed over the
kept functions' bodies by name and removed in four groups, each followed by a build of both
configurations. The implementer's scratchpad has the lists (`a7/uses_canary.txt`, `a7/dead.txt`,
`a7/removed.tsv`).

| Group | Removed |
| --- | --- |
| Bookmarks (`LocalStore+Bookmark.swift`, 2,772 → 284 lines) | 69 functions: every legacy bookmark writer and reader (`createBookmark*`, `createDirectory*`, `moveBookmark*`, `cloneBookmarks*`, `updateBookmark*`, `deleteBookmark*`, the conversions with Pins, `saveArc/ChromiumBookmarksToLocalStore`, `reorderImportedBrowserFolders*`, `importBookmarkChunkBody`, `fetchBookmark(s)`, `fetchBookmarkTabs`, `bookmarksPublisher`, the root and tag helpers, the test hooks); `BookmarkPinConversionError`, `BookmarkSaveEvidence`, `defaultRootDirIdentifier` |
| Pins and tab rows (`LocalStore+PinnedTabScope.swift` 1,210 → 56, `LocalStore+PinnedTabTransfer.swift` deleted, `LocalStore.swift` in part) | 76 functions: the scope change and its migration, merge and heal, every Pin writer and reader (`createPinnedTab*`, `moveOrCreatePinnedTab*`, `updateActivePinnedTab*`, `removeActivePinnedTab*`, `transferPinnedTab*`, the split writers, `getAllPinnedTabs`, `pinnedTabsPublisher`, `isPinnedTabInActiveScope`), the tab row writers (`updateTabURL/Title/Icon/Favicon*`, `updateLastSeen`, `deleteTab`, `getTab(s)`, `getAllTabs`, `getOpenTabs`), `saveMainContext`, `backupDatabase`, `notificationContainsChanges`, `tabType`; the scope's MainActor reads `pinnedTabScope()`/`pinnedTabScopeIfReadable` and the generation counter; the merge's private types, `PinnedTabSnapshot`, `PinWriteRefusal.legacyError`, the transfer's five types; nine unused cases of `LocalStoreWriteError` |
| Spaces and Profiles (`LocalStore+Space.swift` 530 → 20, `LocalStore.swift` in part) | 27 functions: `createSpace*`, `updateSpace*`, `deleteSpace*`, `deleteSpaceCascade*`, `deleteSpaceOwnedRows*`, `changeSpaceProfile*`, `reorderSpaces*`, `ensureDefaultSpace`, `getAllSpaces`, `spaceCount`, `spacesPublisher`, `deleteProfileRowCascade*`, the MainActor `profile(with:createIfNeeded:)`; `SpaceCascadeOrigin` |
| URL rules (`LocalStore+SpaceURLRule.swift` 459 → 137) | 6 functions: `applyURLRuleEdits*`, `getAllURLRules`, `getURLRules`, `readableURLRules`, `urlRulesPublisher` |
| Outside the store | `Tab.init(with: TabDataModel)`, the legacy row reader of the Pin list, which nothing called |

In all 178 functions of the store and one initializer, about 5,600 lines of `Sources`. No
behaviour of the app changed: nothing in either configuration called them (the builds after each
group are the proof).

What stays, and why:

| Kept | Caller | Why |
| --- | --- | --- |
| `LocalStore` and its container, `init`, `migrateOldDatabaseIfNeeded`, `runRequiresNewerAppAlert`, the compatibility controller, `TabDataModel*`, every schema version, `LegacyModel/` | The store's open | The M6 import source and its migrations, as data |
| `bookmarkRoot(profileId:spaceId:in:createIfNeeded:)`, `profile(with:in:createIfNeeded:)` | `GuestDataMigration` | The legacy guest data migration, kept by the ruling; sign-in no longer runs it ("The guest's store") |
| `upsertProfileDisplayNames` | `AppController+UserDataBackup` (the backup import) | Refused on this branch by guard I1 ("The data folder guards (G)"); it and the import's direct `ModelContext` writes are the backup import's |
| The writer queue (`performBackgroundWrite`, `enqueueBackgroundWrite`, `performBackgroundWriteAndWait`, `performBackgroundWriteAndWaitThrowing`, `performFinalBackgroundOperationAndClose`) | `GuestDataMigration`, the omnibox's admitted jobs, the harness `test-omnibox-local-store.sh` | Generic, not a family writer; the omnibox's read admission and selection run on it |
| `readForOmnibox`, `performOmniboxSelection`, `makeOmniboxQueryCoordinator`, `pinnedTabScope(in:)` with `browserDataSettings` | `LocalStore+Omnibox` | The omnibox reads the core's bookmark and Pin sources; its legacy fallback (the Pin scope row and `OmniboxNativeSnapshotReader`'s row reader) runs only for a store without the core's sources, and `Account.localStorage` gives every store both |
| `closeForAccountDirectoryRemoval`, `getMainContext` | Tests (the fixture, the kept legacy store tests) | Lifecycle and the generic accessor of the legacy container; no app code calls them, and the gate refuses a new call ("The call-site gate" in the call-site list) |
| `chromiumImportRows`, `arcImportRows`, `normalizedURL`, `normalizedRule`/`normalizedHost`/`normalizedPathPrefix`, `URLRuleDraft`, `LocalStoreWriteError` (three cases) | The importers, the rule editors, `SpaceManager`, the guest migration | Pure functions and value types that build the core's commands; they touch no row |

The remaining direct readers and writers of legacy rows in built code, each with its guard, are
the allowlist of the call-site gate (`build-scripts/check-data-core-call-sites.py`): the guest data
migration (not run), the backup import (refused by guard I1) and export (reads the legacy files as
data), the omnibox's legacy fallback (unreachable while `Account.localStorage` sets the sources),
and an open-store check of the omnibox's admission. The tests that called the removed functions
were converted or deleted with them ("The app-hosted tests and the core (step T)").

**The refusal at run time (2026-12-01).** Beside the gate, which reads the sources, the store
itself refuses: the account's own legacy store (`LocalStore.init` without a `storeDirectoryURL`)
tells its writer (`LocalStoreActor.refuseWrites`, the first job of the queue) to ask
`DataCoreDataGuards.coreOwns(accountDirectory:)` at every save, and a writer job that changed
rows while the core's claim (`core/claim.json`) exists is rolled back and ends with
`LocalStoreWriteError.legacyStoreRetired` (a job without an answer logs it). A job that changed
nothing passes, so the jobs that only order work and the omnibox's reads are not touched; a store
at another place (a test's, a migration's working copy) and the store of an account that the core
did not claim write as before. Not covered: a write on the main context (the backup import's,
refused by guard I1) and the container's own schema migration at the open. Witness:
`retiredStore` of the harness `test-omnibox-local-store.sh`, which runs the shipped actor and
writer queue on an in-memory store; the wiring in `LocalStore.init` is compiled only. Since M6-6 the account's store is the legacy-format shell in `core/legacy-shell/` ("The import of legacy data"), and the shell installs the same guard, so a legacy write path fails loudly instead of writing where nobody reads.

## The account deletion through the core (step D, 2026-11-22)

Core ABI 1.50 drives the deletion of an account's data on this device: `deleteAccountData`
seals the account's store for good, has the app remove the account's device-key items and prove
their absence, and then asks the app once to remove the account's data root. The app's account
deletion already purged the account at the service and binds the deletion to the signed-in
subject; the core asks the service nothing. The design of this step is the implementer's.

| Piece | What it does |
| --- | --- |
| Where it runs | `AccountDeletionLocalDataRemoval.removeAll`, first, before the mounts close: `AccountDataCore.deleteAccountData(accountID:)` for the deleted subject, waited for at most 10 seconds (`dataCoreDeletionTimeout`). It is never a condition of what follows: with any answer, or none, the finalize goes on as before and moves the whole data root aside, the account's directory and the record below with it |
| `deviceKeyRemoval` | `DataCoreAccountDeletionEffects` answers from the key storage (`DataCoreDeviceKeyStore.accountItems` and `removeAccountItems`; in the app `DataCoreKeychainDeviceKeys`): a lookup says whether the account's item `device-x25519-v1:<account>` is absent and under which of the effect's rotation references no candidate is staged; a removal deletes those items and answers the same lookup. The lookup asks the Keychain whether an item exists and reads no key. The legacy shared item `device-x25519-v1` is never touched. A storage that cannot be read answers unavailable, and the work ends `pending` |
| `removeAccountData` | Only the version-1 allowlist's data root is taken, and it means the account's directory `users/<ID>`. The app writes `users/<ID>.core-removal.json` (`DataCoreAccountRemovalMarker`; the effect's reference, no key) before it answers accepted; a record that cannot be written answers not accepted, and the work ends `pending` |
| The removal itself | In the finalize, the existing removal of the data root after `closeAll`. After an interruption between the record and that removal, `AccountDataCore` finishes the recorded removal before it mounts the account again (`start`: the directory first, then the marker; refused while an earlier mount of the process still closes), so the sealed store of a deleted account does not come back at a later sign-in of the same subject |
| What stays as before | `removeSyncDeviceKey` and `removeRotationKeys` still run after the data removal; they find nothing when the core's flow ended |

Not driven: a deletion that ended `pending` in a finalize that then removed the data root needs
no resume, because the store and its journal are gone with the root. Witnessed hostless with an
in-memory key storage and temporary directories (`AccountDeletionTests`): the flow to its end, a
key storage that cannot be read, a removal that cannot be recorded, and the recorded removal that
takes only the account's directory. Read in the code only: the Keychain existence query and the
deletions, the call in the finalize and the finish at a mount. Needs a real run: an account
deletion with a signed host.

## The settings of the followed mount only (2026-11-22)

The core plan's obligation on settings writes asks that only the active mount applies account
settings to app-global UI. `DataCoreSettingsMirror` meets it by the identity of the mount that it
follows, not by a token on each write: a delivery and the answer of a write are taken only from the
followed mount's read model while that model has not ended. Witnessed hostless
(`SyncedSettingsTests.testOnlyTheFollowedMountAppliesItsSettings`): two writes of an earlier mount,
one that the core refuses and one that it takes, are answered after another mount is followed and
has delivered, and neither the app's values nor what the mirror knows of the followed store change;
a mount that ended delivers nothing. Two mutation controls (the answer's guard and the delivery's
guard removed) fail that test. No code changed in this step.

## Held input (step M8, 2026-11-22)

Core ABI 1.47 answers how much input a store holds and why (`readHeldInput`): what it received
and has not landed, and what this Mac changed and the account has not accepted, as counts per
family and reason. The app uses the counts and the reasons' names only. The design of this step
is the implementer's.

| Piece | What it does |
| --- | --- |
| The read | `AccountDataCore.refreshHeldInput` reads from the session of the mount that stands (it never opens a mount, so a report that comes while a mount closes cannot mount the store again) and keeps the summary in `heldInput` (`DataCoreHeldInputCache`), which the mount's close clears. It runs after every sync report of the mount and when the Sync pane takes a report; never for the guest or the open-source build |
| The summary | `DataCoreHeldInputSummary`: each reason's count summed over the families, under a stable name per reason (a reason of a later core keeps its number, so no count is dropped), the two totals, and the core's flag that held Pin input is not classified yet |
| The Sync pane | One more card while anything is held: "Waiting to sync: N from your account, M from this Mac" (`sync.core.held.line`). Nothing when the store holds nothing |
| A feedback report | `FeedbackOutbox.currentSyncStatusMetadata` adds `sync_held_inbound` and `sync_held_outbound` (`reason=count` pairs in name order, or `none`) and `sync_held_pin_unclassified`, from the kept summary; absent before the mount's first report. Before this step the report had `sync_phase` only |

Not used on this branch, with the reason:

| Core addition | Why the app does not use it |
| --- | --- |
| The bookmark deletion preview and the deletion warnings (ABI 1.48) | The app's two confirmation rules (more than one root, or a folder with content) follow from the tree that the bookmark facade already holds, as in the legacy client, which shows no note about other devices for bookmarks. Sending the deletion at the preview's revision would add a refusal that the legacy flow does not have; that is a product choice nobody made |
| The presentation map (ABI 1.49) | The bookmark and Pin facades map the codes that the app has words for (`DataCoreBookmarks.refusal`, `DataCorePinAnswers.refusal`) and keep every other code's name in a `failed` refusal, which reaches a log and no user. Tests and the resend rule compare those names, so they stay as they are. A generic alert per category does not exist in the app |
| The Pin repair cases and commands (ABI 1.51) | No repair UI is planned on this branch (decision H of the Pins move). A command on a Pin under a case is refused with the core's rejection as before |

Witnessed hostless (`HeldInputTests`): the summary of a constructed answer (sums, names, the
line, the report's members), a store that holds nothing, one name per reason, and the read on a
real session of a store that never synced. Read in the code only: the pane's card and the
feedback report's members. Needs a real run: a held item shown in the pane (a store that holds
something needs a second device or a rejected change).

## The interim Space lookup

**Removed in step P2** ("The Pins family"). What follows is its state until then.

INTERIM (coordinator's decision of 2026-11-18 on open point 49 of the core's M5 plan,
option (b); not the owner's): until Bookmarks and Pins move to the core, their legacy
code reads the few Space facts it needs from the core, and no legacy Space row is
written (no shadow row, no dual write). It goes when Bookmarks and Pins move. **Since step
B2 only the Pin scope's Space owners read it**; the bookmark rows below are read only by the
legacy bookmark code, which nothing reaches, and the browser migration no longer waits for
it ("The Bookmarks family", "The interim Space lookup after B2"). Step P2 removes it.

| Part | Rule |
| --- | --- |
| Protocol | `LegacySpaceFacts` (`Sources/DataCore/LegacySpaceFacts.swift`, compiled in every build): every Space of the account with its Profile, or nil while not loaded. Read-only, any thread |
| Source | `LegacySpaceFactsSnapshot`, one per account (`AccountDataCore.spaceFacts`): a lock-protected copy that follows the read model (`follow`, every loaded strip on the main thread; nil without a model or before its first snapshot). The legacy store's executor reads it without the main actor, so the bounded wait's path gains no hop |
| Wiring | `Account.localStorage` gives its store the account's snapshot (`LocalStore.spaceFacts`); the open-source build gives none, and the store then reads its Space rows as before |
| `importTargetSpaceIsWritable` | The default Space always; another Space only while it is known with that Profile. Not loaded: refused, as a deleted Space is today |
| `profileId(ofSpaceId:)` | The Profile of a known Space; nil otherwise and while not loaded |
| `isBookmarkRoot` | The Profile roots as before; a Space's root is its top-level, non-Chromium folder tagged with a known Space and its Profile. Not loaded: every tagged top-level folder is a root, so none can be moved or deleted |
| `canonicalRootGuids`, `existingBookmarkRoot` | The known Spaces' roots, found read-only: the Profile's root for the default Space, otherwise the oldest tagged top-level folder. Not loaded: every tagged top-level folder counts as a root, and `existingBookmarkRoot` finds none for a non-default Space |
| Pin scope owners | The known Spaces; not loaded: the change to the Space scope is refused (`storeUnavailable`) before anything is written |
| Roots of a Space only the core holds | Made by the existing `bookmarkRoot(createIfNeeded: true)` path for a Space without a row: a top-level folder tagged with the Space and its Profile (and the legacy Profile row when it is missing). The legacy store gets nothing but bookmark and Pin rows, and that Profile row of the family that stays legacy |
| A Space just created | Until B2 the browser migration waited until the new Space reached the lookup (`waitUntilKnown`, at most five seconds). Since B2 it waits for the core's answer to the creation instead, and the wait on the lookup is gone |

## The Spaces family

The Spaces family moves to the core whole: its readers and writers together, with no
dual write, and afterwards nothing in the app reads or writes a Space in the legacy
store. The inventory is in [the call-site list](phi-data-core-call-sites.md#spaces-inventory-2026-11-17).
The move was cut in parts because of its size; **since step 2b the app reads and writes
its Spaces only through the core** (the open-source build too since the open-source
slice, "The open-source build"):

| Part | What | State |
| --- | --- | --- |
| 1 | `DataCoreSpaces.swift`: the app's `Space` values from the read model (`DataCoreSpaceRows`), the core's Space commands (`DataCoreSpaceCommands`) and the writer (`DataCoreSpaceWriter`) | Done, hostless witnesses (`SpacesTests.swift`); not wired |
| 2a | The legacy sync engine is not started (open point 45), see the section above; it makes the engine's Space paths unreachable | Done |
| 2b | The switch: `SpaceManager` takes its Spaces from the read model and its writers send the commands; the legacy seed and `spacesPublisher` at bind go; `isProfileInUse`, the cold-start repair, `boundProfileId`, `spaceId(boundTo:)`, `restoredSpaceTarget`, `handleLoginCompleted`, the migration wizard's count and the orphan sweep of agent Spaces read the model; the user's deletion goes through `DeleteSpace` with its effects, and the legacy rows of the other families that a deletion or a rebind touched are removed or retagged in the legacy store without the Space row; the agent prewarm plans its ID under a reserved operation (open point 46, ABI 1.33); a Profile's deletion first deletes its Spaces (open point 47, interim); the themes stay in the account's defaults (open point 48); the legacy bookmark and Pin code reads its Space facts through the interim lookup (open point 49) | Done (2026-11-18), built by nobody yet and not run; the state of every call site is in the call-site list ("State after step 2b") |

| Concern | Rule (part 1) |
| --- | --- |
| Values | One `Space` per row of the strip, in the core's order; `sortOrder` is the place in the strip; `storeIdentifier` is the mount's; the core keeps no dates for the app, so both dates are a fixed value, which changes nothing because the app's dates only break ties of equal sort orders. The default Space is the snapshot's role, which can name a Space that the strip does not hold yet |
| Not loaded | Nil, not an empty list: before the first snapshot (a missed cold-start deadline) the reader knows that nothing was read. Part 2 shows no Spaces until the snapshot, today's behaviour on a timeout; no last-known strip is added |
| Create | Planned before it is sent: the caller gets the new Space's ID at once and shows its value under it; one operation without an expected revision (a creation does not depend on the model, and a retry under a new operation would name another Space than the caller holds); a rejection or a failure to send reports the ID as withdrawn. The anchor (`after`) places it, an anchor that cannot take part appends |
| Edit, rebind, default role, reorder | Through the read model's write path (`STALE_REVISION` decided again). A write that changes nothing, or names a Space that the model does not hold, is not sent. A reorder names the complete strip and gives up when the strip no longer holds exactly those Spaces |
| Prepared for 2b (hostless, not wired) | `DataCoreSpaceRows.updates` (every loaded strip of the mount's current read model, from `AccountDataCore.readModels`), `completeOrder` and `DataCoreSpaceWriter.reorder(requesting:)` (the user's order completed with the strip), `DataCoreSpaceReservation` and `reserveCreation` (the prewarm's operation, ABI 1.33, checked through `CoreClient.info`), `create(reservation:)`, `delete(space:deletions:)` with `DataCoreSpaceDeletions` (an `unknown` answer is sent again once; a deletion left open keeps its operation, which the next deletion of the Space sends) |
| Not in part 1 | Deletion (`AccountSession.deleteSpace` with the Space effects of S3a), the theme and appearance commands (`SetSpaceTheme`, `EditSpaceOpacity`, `SetSpacePresentation`; the themes stay app state in the account's defaults, open point 48) |

What the user sees differently on this branch: the strip is the core's, and before
its first snapshot (a missed cold-start deadline) there are no Spaces and the "+"
creates none; a new Space shows at once under its real ID; a rejected creation
disappears; a deletion that the core keeps (its windows did not leave, an import runs,
the last Space) leaves the Space in the strip; Spaces do not sync (the engine is not
started); the browser migration waits for the core's answer to each new Space before
filling it (until step B2 it waited up to five seconds for the interim lookup). Limits: not built here and never run.

## The native Profile record

Since 2026-12-01 the executors make, rename and delete a native Profile only while the mount's
account is the one that the app is bound to (`DataCoreProfileBridge.isCurrent`, the app's being
`SpaceManager.isBound(toAccountID:)`): the native Profiles belong to the device, so an effect that
a mount queued could otherwise still act on them after the app went on to another account. A
mount that is no longer bound gets the effect's "cannot tell" answer, nothing is done and no
intent is written, so that the lookup of the same operation says that it never ran. Answers from
the record, the native list and the name checks are not held back. This is the core's obligation
that a host validates the current account before it executes queued work; the Space effects have
had the same test (`DataCoreSpaceWindows.isCurrent`). Witness:
`testAnEffectOfAMountThatIsNoLongerCurrentActsOnNoNativeProfile`.

The core's contract obliges the app to keep, for every native Profile, 32 bytes of
incarnation that name the physical Profile, and for each creation, rename and
deletion that it runs for the core a record written before the native action, so
that a lookup after a lost answer is truthful and "not created", "not renamed" and
"not deleted" are promises (`include/phi_host.proto` of the core: `CreateProfile`,
`RenameProfile`, `ObserveProfile`, `DeleteProfile`). `DataCoreProfiles`
(`Sources/DataCore/DataCoreProfiles.swift`) answers the seven Profile effects with
that record (`DataCoreProfileRecord.swift`); `DataCoreChromiumProfiles.swift` is the
thin glue to `ProfileManager` and the Chromium bridge.

| Item | Rule |
| --- | --- |
| File | `Phi Native Profiles.json` in Chromium's user data directory (`FileSystemUtils.applicationSupportDirctory()`), beside `Local State` and the Profiles' own directories. One file per device, not per account: the native Profiles belong to the device and every account's core shares them. Clear-data, the account deletion and a restore treat that directory as one unit with the native Profiles; the backup of the app's data covers `Phi/` only, and its import makes new native Profiles, which the record learns at their first observation |
| Writing | One owner (an actor) reads the file once and keeps it in memory. Every change is written to a temporary file, `fsync`ed and renamed over the file, and the directory is `fsync`ed; only then is it taken. A file that cannot be read or parsed, or that has another format version, is left as it is: every Profile effect answers its "cannot tell" form (`unavailable`, `unresolved`, `UNKNOWN`), and the fault is logged once without contents |
| Format | Version 1, JSON: `profiles` (basename, the directory's identity, the incarnation, whether it is gone) and `works` (store, operation, kind, basename, incarnation, the name of a rename, the ID of the process run that wrote the intent, the outcome) |
| Physical Profile | The identity of `<user data>/<basename>`: its file number and its birth time in nanoseconds. A basename whose directory has another identity is another physical Profile: the old one is marked gone and a new incarnation (32 random bytes) is minted. Existence is the native list's (`ProfileManager.readProfiles()`, Chromium's Local State), because Chromium removes a deleted directory later |
| Work | Keyed by the session's store and the operation. The intent is written before the bridge call, with a random ID of the process run; the outcome after it |
| Lookups | An outcome is the answer. An intent of this process run without an outcome is "cannot tell". An intent of an earlier run can no longer run and is settled by observation, written before it is answered: a rename is "renamed" when the Profile of its incarnation exists and has exactly the name that the bridge was asked for, else "not renamed"; a deletion is "deleted" when no Profile of its incarnation is listed, else "not deleted"; a creation is settled only when its basename was written after the bridge returned, and stays "unresolved" otherwise, because Chromium chose the basename and nothing recorded it. A lookup of a work without a record keeps "not created", "not renamed" or "not deleted" before it answers so |

| Effect | What the app does |
| --- | --- |
| `observeProfiles` | The native list (`ProfileManager.readProfiles()`, as the first rows use it) without a Profile that the record proves this host deleted (below), or `unavailable` while Chromium's list is not complete |
| `checkProfileNames` | Refuses an empty name, a name that another Profile has (trimmed, case-insensitive, as `ProfileManager.displayNameExists`; over the complete native list, as the native creation checks it) and a reserved name; with `excluding` the Profile's own name is free. The list that it answers leaves out what `observeProfiles` leaves out |
| `compareProfileNames` | The names that are the same as the request's name by the same rule; its list as `observeProfiles` |
| `createProfile` | Refuses a name that the creation refuses (`not_created`, kept); otherwise intent, `ProfileManager.createProfile`, the basename, the incarnation, `created`. With `lookup`: `created`, or `gone` when the record proves that its Profile is gone |
| `renameProfile` | With `incarnation`, only while the Profile is that physical Profile; a name that another Profile has gets the legacy suffix " (n)" (`SyncKeyController.uniqueDisplayName`); intent, `ProfileManager.renameProfile`, outcome. An incarnation of another length than 0 or 32 renames nothing |
| `observeProfile` | `present` with the incarnation and `importing` (an import into a Space of the Profile, as the legacy engine reads it for a Profile that another device deleted); `absent` only when the record kept the Profile's incarnation and the list no longer holds it; otherwise `unavailable` |
| `deleteProfile` | Only while the Profile is the physical Profile of the incarnation, at most once; never the default Profile. The native deletion is the legacy engine's for a Profile that another device deleted (`ProfileManager.deleteProfile(_:sync: .remoteTombstone)`), so what the app removes with the Profile is unchanged (open point 37 of the core's M5 plan stays the owner's) |

A deletion that this host ran for a core and whose mark Chromium lost (open point 44
of the core's M5 plan, window (b)): since slice M1 every list that the executors answer,
and every presence that they check (`observeProfile`, the lookups, a rename, a
deletion), leaves out a native Profile when the record holds a deletion work settled
`deleted` under its basename with an incarnation, and keeps that incarnation's physical
Profile with the same directory identity (file number and birth time) as the directory
that the basename names now (`DataCoreProfileContents.deletedHere`,
`DataCoreProfiles.listed`). The core then sees that Profile absent, in every store. It
cannot hide a Profile that exists as another physical Profile: a Profile made again
under the basename has a directory of its own, so another identity; a Profile that a
deletion outside the record removed (the user's deletion, legacy until R5) has no such
work; a directory whose identity cannot be read stays listed; and a record that cannot
be read proves nothing, so nothing is left out. The name checks keep such a Profile's
name taken, as the native creation and rename still refuse it.

Hostless tests (`Tests/DataCoreAdapter/Tests/DataCoreAdapterTests/ProfileTests.swift`,
`AvailabilityTests.swift`) drive the executors against a fake whose Profiles are real
temporary directories and whose calls can stop for good before or after they act, and
real sessions on temporary stores make and rename Profiles through them.

Limits:

- The ten-second window of Chromium's Local State. The bridge's rename and the mark of
  a deletion are written to `Local State` up to ten seconds later. A process that
  ends in that window loses them while the record keeps "renamed" or "deleted". The
  core then sees the old name in the next native list (a round renames the Profile
  again after the account, or publishes the old name). A lost deletion is left out of
  the lists since slice M1 (above), so the core sees the Profile absent; Chromium
  still lists it, and the app does not show it ("Profiles", R4).
- A creation whose process ends between Chromium's creation and the record of its
  basename stays "unresolved" for good; the Profile that it made is learned as a
  Profile made outside the core.
- Since slice M1 every creation of the app and the user's rename go through the core
  ("Profiles"). The user's deletion (legacy until R5), the legacy key layer's creation
  and the legacy engine's rename still act natively; the record learns such Profiles
  at their first observation, and the store follows them at its next follow.
- Question for the owner (also open point 44 of the core's M5 plan): whether
  Chromium's creation of a Profile takes a token of the creation, or returns the
  basename before it acts, and whether the bridge's rename and deletion commit
  `Local State` at once. That would close the two windows above. It is a change of
  another repository under its own rules.

## Profiles

Slice M1 (steps R1 to R4) of the Profiles cut under W9 of the core's M5 plan, after the
owner's decisions of 2026-11-19 on open points 21 (a store follows the device's
Profiles by itself; a Profile that it takes in enters the account by the existing
rules) and 43 (the user's deletion: the app deletes the Profile's Spaces through the
core, then the core's flow runs). The design, its cut and the choices Q2 to Q9 are the
coordinator's. On this branch a new Profile and the user's rename are the core's, and
every store, an account's and the guest's alike, follows the device's native Profiles.
The user's deletion of a Profile stays legacy until slice R5 (M2).

| Concern | Rule |
| --- | --- |
| The native Profiles | Chromium's (`ProfileManager.profiles`, `ProfileManager.readProfiles()`). The record of the native Profiles (above) answers the core's Profile effects. The name checks of the prompts and of the native primitives keep the complete native list |
| A new Profile | `ProfileManager.addProfile(displayName:completion:)`, every creator of the app: the core's `AddProfile` work in the bound account's or the guest's store (`DataCoreProfileWriter.add`, one operation per creation). The core follows the native list and checks the name (`checkProfileNames`), has the app make the native Profile (`createProfile`, which calls the native `ProfileManager.createProfile` through `DataCoreChromiumProfiles.create`), reads the list again (`observeProfiles`) and writes the row. The completion comes after the row, so a Space that the caller creates for the new Profile next is accepted. Since the open-source slice the open-source build does the same |
| A creation left open | The core's `unresolved`: the completion is nil and the core lists the creation (`pendingProfileAdditions`). `AccountDataCore` takes it forward after the next mount's first data, under its own operation (`DataCoreProfileWriter.resumeOpenAdditions`: at most 8 pages, and no further page after one that finished nothing), so the native Profile is made once and gets its row then. Nobody waits for it |
| The user's rename | `ProfileManager.renameLocalProfile(_:to:completion:)`, both rename sites: the core's `RenameLocalProfile` for every native Profile. For a Profile that the store holds, the core follows the list, observes the Profile, checks the name and has it renamed with `renameProfile` bound to its incarnation; a Profile made outside the core beside it does not refuse it. A native Profile that the store does not hold yet (made outside the core and not followed since) is taken in first: since ABI 1.36 the core follows the native list before it would refuse the rename, and renames it (`testTheUsersRenameBesideAndOfAProfileMadeOutsideTheCore`). Since the open-source slice the open-source build does the same |
| Following the device | The core's (ABI 1.34): every mount asks for the native list right after `Ready`, and `AddProfile` and `RenameLocalProfile` (of a Profile that the store holds) follow it before their check. A native Profile that the store does not know is taken in as an ordinary Profile that is not mapped yet; a Profile that the device no longer lists becomes unavailable, its Spaces kept (`profileAvailable` false), nothing deleted or published; listed again, it returns with its data (the same basename is the same Profile, Q4 (a)). An empty list is never followed |
| Not the core's | The user's deletion of a Profile (`ProfileDeletionFlow`, `ProfileManager.deleteProfile`) until R5: it deletes the Profile's Spaces through the core first (open point 47) and then the native Profile; the bound store follows the device right after it (the deletion's own `ProfileManager.refresh()` sees the set of IDs change and asks `followNativeProfiles()`), and every other store of this Mac (the guest's, another account's) at its next mount. The legacy `ProfileModel` rows: since step R6 nothing writes them on a Profile list read; what still writes or reads them is under "R6: the legacy Profile rows" below. The legacy key layer's creation (`SyncKeyController.createLocalProfileAndAdopt`) and the legacy engine's rename (`PhiSpaceLocalAccess`): not reached, since neither the legacy engine nor (since step A2) the legacy key layer is built |
| Before the first rows | `AddProfile` and `RenameLocalProfile` fail without touching a native Profile (hostless witness). An account's first rows need the bound account and Chromium's complete list, a guest's the first normal window, so every creator, which needs a window or a menu, comes after them in practice; the Spaces that most creators make next need them anyway |

What a creator gets (`DataCoreProfileAddition`):

| The core's answer | `addProfile` completes with | Native Profile |
| --- | --- | --- |
| `added` | The new Profile's ID, after `ProfileManager.refresh()` | Made, with its row |
| `name_taken` | nil | None made |
| `not_created` (Chromium's creation failed) | nil | None made |
| `gone` (the Profile that the creation made exists no more) | nil | None |
| `unresolved` (open) | nil | May exist; it shows in the native list at once and gets its row at the next mount |
| `unavailable`, `not_now`, `operation_reused`, no answer, no mount, an empty name, before the first rows | nil | None made |

| Creator | Site | While the core works | Added | Not added |
| --- | --- | --- | --- | --- |
| Settings, "+" | `ProfilesSettingsView.swift:222` | The list as it was | The new Profile is selected | Nothing changes, as for a refused name before |
| The Profiles menu, "New Profile…" | `AppController+Menu.swift:1146` | Nothing | It shows in the menus and pickers | Nothing |
| The create-Space panel, "New Profile…" | `CreateSpacePanel.swift:421` | The picker as it was | The picker selects it | The picker keeps its choice |
| The agent's fallback Profile | `AgentSpaceManager.swift:602` | The agent Space waits | Its ID is kept as the fallback Profile | The existing failure path (no fallback Profile) |
| The agent API, `agentSpace.profiles.create` | `AgentSpaceRouter+Management.swift:499` | The response waits | `ok` with the ID | `invalid_or_duplicate_name` |
| The browser migration | `BrowserMigrationRunner.swift:217` | The run waits | The source Profile's data goes into it | Logged; that source Profile is skipped |
| The backup import's repair (`createMissingChromiumProfiles`) | `AppController+UserDataBackup.swift:1040` | The import waits | The next missing Profile | The import fails and the Profiles that it made are deleted natively (its rollback) |

Each wait is the core's check, Chromium's creation and one more list, a few effect
round trips on top of the native creation, which was asynchronous before. The backup
import makes its Profiles in the store that is mounted and then replaces the data
directory, and that store with it. The store that the import puts in place follows the
device at its next mount: it takes in the Profiles that the import made, and a Profile
that it knows and that this device does not list is unavailable, with its Spaces hidden
(R4); the same basename on this device is the same Profile (Q4 (a)). The import still
rewrites Profile IDs only in the legacy store (open point 17).

What the user's rename shows (`DataCoreProfileRenaming`; Settings shows a failure in
its alert, the agent API answers it as the failure):

| The core's answer | Completion |
| --- | --- |
| `renamed`, `unchanged` | Success, after `ProfileManager.refresh()` |
| `name_taken` | Failure without a reason, as before ("Unknown error" in Settings, `invalid_or_duplicate_name` to the agent) |
| `not_renamed`, `gone`, `unavailable`, `not_now`, `operation_reused`, no answer, no mount, before the first rows | "The profile can't be renamed right now. Please try again." |
| `unresolved` | "The new name couldn't be confirmed. Phi finishes the rename the next time it opens your data." (the core takes an open rename forward after the next mount) |

### R3: the app's side of following the device

| Concern | Rule |
| --- | --- |
| The handler | Since P2 part 2 `AccountDataCore` opens with `AccountSession.open(_:onEffect:)` (ABI 1.36), so a handler is in place before the session takes its first event. The executors need the session, so the handler given to `open` is a `DataCoreEffectRelay` (`DataCoreEffects.swift`): an effect that comes before the executors are attached waits in the relay, in order, and goes to them at `attach`, right after they are built. Between `open` and `attach` only the executors are built, synchronously, with no wait and no hop to the main actor; the relay takes a lock and never waits; so the bounded wait's invariant holds (`DataCoreColdStart`). The mount's log line comes after `attach` |
| The mount's first ask | Answered at once: in the hostless witness, which opens through the same relay, the next mount follows the device's list within about 0.05 s (asserted under 3 s; before ABI 1.36 about ten seconds, the core's next ask) (`testAtTheNextMountTheStoreFollowsTheDevice`) |
| Chromium's list not loaded | `observeProfiles` answers the list once Chromium's list is complete (`ProfileManager.readProfiles()`: a bridge, a non-empty list, every entry decoded) and `unavailable` before that. The core asks again about ten seconds later, at most thirty times a mount |
| The app asks the store to follow | `ProfileManager.refresh()` and `refreshIfChanged()` (every read of Chromium's list) ask the bound store's `followNativeProfiles()` (ABI 1.36, through `AccountDataCore.followNativeProfiles(reason:)`) when the list is complete for the first time ("list ready") and whenever its set of IDs changes ("list changed"; also the case that posts `ProfileManager.listDidChange`). The user's legacy deletion (until R5) is covered by the `refresh()` that its completion runs. Nothing is asked without an installed read model (the mount asks for the list itself right after `Ready`), and the ask never starts a mount. `changed` and `unchanged` need nothing more (a change is announced with the Profiles and the Spaces before the answer, and the read model shows it). `held` (empty list, no first rows, cleanup, pairing, an open creation, a round) and `unavailable` (Chromium's list could not be read) are logged and nothing else: the core asks for the list again by itself, so the app does not retry. The open-source build does the same since the open-source slice (its legacy upsert is deleted) |
| A deletion this host ran | Left out of every list that the executors answer, while it is the physical Profile that the record deleted ("The native Profile record") |

### R4: the app shows what the core says

| Concern | Rule |
| --- | --- |
| Pickers | `ProfileManager.userAssignableProfiles` (every user-facing Profile picker) and `ProfileManager.shownProfiles` (the Profiles settings list, the Delete Profile menu) leave out the Profiles that the bound store holds as unavailable (`coreUnavailableProfileIds`, from every Profiles snapshot of the mount's read model, `DataCoreAvailability.profileUpdates`). A native Profile that the store does not know yet stays shown. Without a mount nothing is left out |
| Spaces | `handleSpacesUpdate` leaves the Spaces whose `profileAvailable` is false out of `spaces` (the strip, the switchers, `userSpaces`, the Spaces settings list, the URL-rule targets and the ^1…^9 shortcuts), in the place where it leaves out hidden Spaces; `bind` filters its seed the same way (`DataCoreAvailability.unavailableSpaces`, `DataCoreSpaceUpdate.unavailable`) |
| A window on a Space that becomes unavailable | The existing reconcile of a Space that left the strip, as for a deleted Space: the slot activates the persisted active Space when it is a regular Space that is shown, otherwise the first regular Space; no window is closed, and the Space's own window stays parked in the slot until the Profile returns |
| The default Space (Q6, the coordinator's) | `DataCoreSpaceFallback.decide` over the read model's rows: an available holder keeps the role; while the holder's Profile is unavailable the first available user Space in the strip's order is the app's default Space (`coreDefaultSpaceRole`), and the core keeps the role (no `SetDefaultSpace` is sent), so the holder is the default again when its Profile returns; when no user Space is available, the app creates a Space ("Default", the first rows' colour and icon) for `Default` through `CreateSpace`, or for the first available Profile in the core's order when the device has no available `Default` (the implementer's choice for a case that Q6 does not name), never for the agent's fallback Profile nor for a Profile that the store keeps device-only (`DataCoreProfileValue.deviceOnly`). One creation per pair of revisions (Spaces, Profiles) and none while the Space that it made is shown; it becomes the persisted active Space, so the reconciled slots land on it. Nothing is decided before the first rows (an empty strip) |

The guest and an account behave the same: both go through `bind`, the mount and the
same executors.

Hostless witnesses: `ProfileWriterTests.swift` (the writer on real sessions: a new
Profile beside a Profile made outside the core, the rename beside and of such a
Profile (refused until the store follows), both after a native deletion, before the first rows, the outcomes, a creation
left open and taken forward at the next mount, the store following the device at its
next mount) and `AvailabilityTests.swift` (the R4 rules and Q6, on synthetic rows and
on a real session's read model, and the record's exclusion through the executors).
The app's call sites (`ProfileManager`, `SpaceManager`, the views and the menus) are
witnessed by nothing; the client builds and was never run.

Known gaps of slice M1, state after P2 part 2 (2026-11-20). The three gaps that M1 found
are closed: the core's ABI 1.36 follows the native list before a rename of a Profile that
it does not hold (closed by the pin at Mac `1f78a5f9`); the app opens with
`open(_:onEffect:)`, so the mount's first ask is answered; and `ProfileManager` asks the
store to follow when Chromium's list is first complete and whenever its set of IDs
changes. What is still true:

| Still true | What the user sees | Why |
| --- | --- | --- |
| Chromium's list is not complete when the mount asks | Until the list is complete (the executor answers `unavailable`), the store shows its last-known availability; the first complete read then asks the store to follow at once, unless the mount's read model is not installed yet (the first data are still being read), in which case the core's next ask (about ten seconds) follows | The mount's ask comes at bind, which can be before Chromium has loaded its Profiles |
| The store holds a follow back (`held`: a pairing, a round, an open creation, a pending cleanup) | The last-known availability until the core asks again by itself | The core's rules; nothing on this branch starts a round or a pairing, so in practice an open creation or a cleanup |
| A store that is not mounted (another account's, the guest's while an account is bound) | It follows at its next mount | Only the bound store is asked |
| The legacy deletion's own refresh fails (Chromium's list incomplete) | The deleted Profile stays shown until the next complete read or the core's next ask | A failed read never looks like a deletion (`readProfiles()`) |

Limits: a store shows its last-known availability until it follows the device; in that
time a Profile that came back stays hidden and one that left stays shown. The Q6
creation can make a Space in that time when every user Space belongs to a Profile that
is only missing for the moment; that Space stays when the Profile returns. A Profile
that Chromium lists after a lost deletion mark keeps its name taken in the prompts.

### Device-only Profiles (core ABI 1.63, slice A4)

The core keeps a Profile that the host marks device-only on this device with everything
it owns: it is never registered, mapped, published, paired or adopted onto, and never
pauses sync (core `docs/host-integration.md`, section 9, item 7; `docs/sync-design.md`,
"Device-only Profiles"). The store follows the latest list, so a list without the mark
makes the Profile ordinary again, and it then enters the account. The app keeps its
agent's Profile this way, as the legacy client keeps its agents' Profiles out of sync.

| Concern | Rule |
| --- | --- |
| The rule | `DataCoreChromiumProfiles.deviceOnly(id:name:)`, the one function that decides the mark. Since the merge of `d19373f7`: every agent Profile, by the rule that hides it from every user-facing list (`PhiPreferences.AgentSpaces.isAgentProfile`, the filter of `ProfileManager.userAssignableProfiles`: the reserved name or an ID of `PhiAgentOnlyProfileIds`, which holds `PhiAgentFallbackProfileId`), so that what the user does not see is what stays on the device. Before that merge the rule was the fallback Profile alone (`isAgentFallbackProfile`, which dev removed). `Default` is never marked (`DataCoreNativeProfile.isDeviceOnly(id:name:agent:)`, which the core would refuse anyway) |
| Where the mark is set | On every list the app gives the core: the answers of `observeProfiles`, `checkProfileNames` and `compareProfileNames` (`DataCoreProfiles`, from the bridge's list, `DataCoreChromiumProfiles.native`), and the first rows' `InitializeAccount` (`SpaceManager.ensureDataCoreFirstRowsIfReady`, the same function). Each entry is built by `DataCoreNativeProfile.message`. Since core ABI 1.71 each of the three answers holds the mount's list lock (`DataCoreProfileListGate`) from the read of the list until the core has the answer (`DataCoreEffects`), so that a conversion's mark cannot be overtaken by an older list (below). A Profile that the record proves deleted is still left out; the name checks still count a device-only Profile's name as taken |
| What the app shows | Unchanged: the app hides the agent's Profile by its own rule on Chromium's surfaces and pickers. The read model's Profile values carry `deviceOnly` (`ProfileRow.device_only`); the only reader is the default-Space fallback, which never creates a Space in such a Profile. Since core ABI 1.71 they also carry `inAccount` and `leavingAccount` (`ProfileRow.in_account`, `leaving_account`), which the conversion reads (below) |
| A Profile that is already in the account | The follow refuses the mark and the Profile stays an account Profile (for example the agent's fallback Profile that an earlier build of this branch registered on a test account). Only the conversion takes such a Profile out of the account (below); nothing cleans up a Profile that was marked outside it |
| Converting a Profile (dev `3f2d4e71`, `368a3027`; since the merge of `ea473d12`) | Both ways, through `ProfileManager.setProfileAgentOnly`. A user's Profile becomes an agent Profile through the core's `MakeProfileDeviceOnly` (core ABI 1.71), then the app's mark; an agent Profile becomes a user Profile by clearing the mark, and the store makes it ordinary, so it enters the account as a new account Profile. See "Converting a Profile between the user and the agents" below. New agent Profiles from Settings are created on the device and marked before they are published |
| The legacy export | The device domain carries `PhiAgentOnlyProfileIds` (an array of strings) and `PhiAgentFallbackProfileId` (a string) as the device holds them, each only when the device's persistent domain has it (`DataCoreLegacyExport.deviceDefaultsKeys`). Since the merge of `d19373f7` this branch writes both, as dev does (an agent-only Profile is created on the device with `ProfileManager.createProfile(agentOnly:)` and marked before it is published). The core's import keeps a legacy Profile device-only when its ID is in the set or is the fallback ID, or its name is the reserved name. The keys come from the device-level seal of the defaults (the M6-4 section above), as every listed device key |

Hostless witnesses: `ProfileTests.testEveryListCarriesTheDeviceOnlyMarkAndDefaultIsNeverMarked`
(the rule's `Default` guard and the marks in the three answers),
`ProfileSessionTests.testARealStoreKeepsTheProfilesThatTheAppMarksOnTheDevice` (a real store
takes the marked first rows, follows a newly marked Profile and a cleared mark),
`ReadModelTests.testTheProfileValuesCarryTheDeviceOnlyMark`,
`AvailabilityRuleTests.testANewSpaceNeverTakesADeviceOnlyProfile`, and in `LegacyImportTests`
the export of the two keys and the import of a legacy store whose agents' Profiles arrive
device-only. The app's own rule (`DataCoreChromiumProfiles.deviceOnly`, over `PhiPreferences`)
is witnessed by nothing hostless; the client is not run.

Limit: the device-level seal of the defaults is taken once per data root and never rewritten,
so a device whose seal an earlier build of this branch took, before the two keys were listed,
exports neither; its legacy agents' Profiles are then imported as ordinary unmapped Profiles,
and the store marks the fallback Profile at the next native list by this branch's rule.

#### Converting a Profile between the user and the agents (core ABI 1.71)

The dev line's conversion (`3f2d4e71`, `368a3027`, PHI-2627), with the core as the only
owner of the sync state (core `docs/host-integration.md`, section 9, item 8;
`docs/sync-design.md`, "Taking a Profile out of the account"). The cards, the confirmation
alert and the answers to Settings and the agents are the dev line's.

To an agent Profile (`ProfileManager.setProfileAgentOnly(_:agentOnly: true,
removingFromAccount:)`, async):

1. The app's own checks, as on the dev line: an unknown Profile (`unknown_profile`), one that
   is an agent Profile already (nil), `Default` (`default_profile`), a Space of the Profile,
   the user's deletion of it under way or an agent window of it (`profile_in_use`).
2. Without a mounted store of the bound account, or with the core unavailable,
   `profile_syncing`, and nothing is marked: a mark that the store does not follow would hide
   a Profile that may stay in the account. This also holds while a store mounts.
3. `MakeProfileDeviceOnly { store, profile, remove_from_account }`
   (`AccountDataCore.makeProfileDeviceOnly`, `DataCoreProfileConversion.makeDeviceOnly`).
4. On `MARKED`, `REMOVED` or `ALREADY` the app writes its mark
   (`PhiPreferences.AgentSpaces.markAgentOnlyProfile`), republishes the Profiles, and asks
   the store to follow the native list.

Steps 3 and the mark of step 4 run under the mount's list lock (`DataCoreProfileListGate`,
held by `DataCoreProfileConversion.makeDeviceOnly`). Each answer that carries the native list
holds the same lock from the read of the list until `completeEffect` returns
(`DataCoreEffects.handle`). So a list either reached the core before the command was sent,
or it is read after the mark and carries it; no list without the mark reaches the core
between the command's answer and the mark. The first rows (`InitializeAccount`) do not take
the lock: the core accepts them only for a store without rows, and the command needs the
Profile's row. The lock cannot hold a conversion against a list for ever. The core answers
the command in one store transaction that asks nothing of the app, and its worker runs that
work while other work waits for an effect. A list effect that a round raises while the
command is in flight therefore waits for the mark, and the command's answer does not
depend on it.

| Core answer | App answer |
| --- | --- |
| `MARKED` (not in the account), `REMOVED` (left the account), `ALREADY` | nil: marked, republished, followed |
| Refused `IN_ACCOUNT` | `profile_synced`: Settings shows the dev line's confirmation and calls again with `removingFromAccount: true`; agents never pass it |
| Refused `IN_USE`, `DELETION_OPEN` | `profile_in_use` |
| Refused `SYNC_PENDING`, `SETUP_OPEN`, `CLEANUP_PENDING`, `RENAME_OPEN`, `NOT_ENROLLED` | `profile_syncing` ("try again in a moment") |
| Refused `NOT_FOUND`, `ABSENT` | `unknown_profile` |
| Refused `DEFAULT_PROFILE` | `default_profile` |
| The call failed (the session closed, an unexpected answer), or an unknown outcome or refusal | `sync_record_failed` |

After `REMOVED` the core answers `UNMAPPED` for the Profile's Chromium passphrase and sends
its passphrase notice. The notice asks for every Profile of the read model and every
Profile whose passphrase is held (`AccountDataCore.refreshChromiumKeys`,
`DataCoreChromiumKeys.ask`). Any answer other than `READY` drops the passphrase and tells
Chromium, so the Profile's Chromium sync stops. This is read from the code and was not run.

Settings: the card says that the Profile leaves sync when the mounted store's row is
`inAccount` (`ProfilesSettingsView.isSyncedProfile`). The pane observes the rows
(`DataCoreProfileRowsWatch` over `DataCoreProfileRows.updates`, 2026-12-25), so the card
changes when a registration maps a new Profile or a conversion takes one out, without a new
selection (a device run saw the unsynced text on a synced Profile until it was selected
again); hostless witness of the rows' delivery:
`ReadModelTests.testTheProfileRowsFollowTheCurrentModelAndAChangeOfARow`. The guest's store never syncs, so a
guest converts locally (`MARKED`). The button shows for every Profile except `Default`, as
on the dev line.

To a user Profile (`agentOnly: false`): the app's checks as above, a unique, non-reserved
name (`invalid_or_duplicate_name`), and `profile_syncing` while the store's row is
`leavingAccount`. Then the mark is cleared, the Profiles are republished and the store
follows: the row becomes ordinary and enters the account as a new account Profile (the old
one is not taken up again). Without a mounted store the mark is cleared as before. The store
keeps the row device-only while it leaves, whatever the list says.

Known results, not handled:

- If the app stops between the command's answer and the mark, the next lists do not mark
  the Profile. Once its leaving ends the store makes it ordinary, and a syncing store
  registers it as a new account Profile. Nothing is lost; the Profile shows as a user
  Profile.
- With several accounts on this Mac the mark is per device while the mapping is per
  account. A store of another account that still maps the Profile refuses the mark at its
  follow without an answer, and the app hides a Profile that stays in that account. The
  legacy client behaves the same.
- The dev line's differences that remain from the core's design (the mapping is removed at
  once, only claimed Pins get a tombstone, inbound Pins of the removed Profile are held)
  are listed in core `docs/sync-design.md`, "Taking a Profile out of the account".

Hostless witnesses: `ProfileConversionTests` (the answer mapping, the order command → mark
under the lock with a list effect that waits for it, no mark on a refusal or a failed call,
the refusal without a store, the refusal of the way back while leaving) and
`ProfileSessionTests.testARealStoreMakesAnUnmappedProfileDeviceOnlyOnTheConversion` (a real
store answers `MARKED`, `ALREADY` and the refusals for `Default` and a Profile with a
Space). `REMOVED` needs a paired store and is witnessed by the core only.

### R6: the legacy Profile rows

Step R6 (P2 part 2, 2026-11-20): the legacy store's `ProfileModel` rows were written on every
read of Chromium's list (`ProfileManager.persistDisplayNamesToLocalStore`, a name upsert that
also made the row) and by the Space family's retag of the legacy bookmark and Pin rows. Since
B2 and P2 no legacy bookmark or Pin code is reachable on this branch, so neither is needed.

| What | On this branch now |
| --- | --- |
| The name upsert in `ProfileManager.refresh()` | Removed with the open-source slice (it was open-source only after R6); every build asks the store to follow instead (R3) |
| `LocalStore.retagSpaceRowsThrowing` (made a `ProfileModel` row and retagged legacy bookmark and Pin rows after the core's Space rebind) | Removed: no caller since P2 part 1 in any build; `retagSpaceRowsBody` stays for the legacy Space rebind body (M6 reference) |

What still writes or reads legacy Profile rows, and why it stays:

| Site | Reachable on this branch | Why it stays |
| --- | --- | --- |
| The backup export: `syncCurrentChromiumProfileDisplayNamesToLocalStore` (`AppController+UserDataBackup.swift:581-589`, the upsert at `:588`) right before the data folder is zipped | Yes (the user's export) | The backup's own write (open point 17): the archive carries each Profile's name in its legacy store, and the import reads it (`profileDisplayNames(inStoreDirectory:)`, `:957`) to name the Chromium Profiles that it creates (`createMissingChromiumProfiles`). Without it an export made on this branch would carry no names for Profiles made since R6, and the import would create them with Chromium's default names. The brief named this line for removal; it was kept because it is the backup flow's (decision for the coordinator) |
| The backup import: `profileDisplayNames(inStoreDirectory:)` and the Profile ID rewrite (`:1215`) in the imported legacy store | Yes (the user's import) | The backup flows (open point 17) |
| The guest import (`GuestDataMigration`, reads and writes `ProfileModel`) | Only when an older guest's legacy data is imported at sign-in | The guest import (open point 17; moving a guest's data is not M5 work) |
| The legacy deletion's row cleanup (`ProfileManager.removeLocalRows` through `pinStore.performThrowing(.profileDeleted…)`) | The call is reachable until R5; on this branch the core's adapter answers it as taken and touches nothing, so the deleted Profile's legacy row stays | The user's legacy deletion (until R5); the row it leaves is read only by a backup export made later, whose import creates no Profile for it unless a legacy Space names it |
| The pairing reset (`profileRowIds`, `deleteProfileRowsForPairingResetThrowing`) and `PhiSpaceLocalAccess.profileCreatedAtMs` | No: only through the legacy sync engine, which is not started | The M6 reference |
| The legacy bookmark and Pin bodies (`LocalStore+Bookmark`, `LocalStore+Space` rebind, `LocalStore+PinnedTabScope`; `LegacyPinStore` and `LegacyBookmarkStore` are deleted) | No: nothing reaches them since the open-source slice | The M6 reference |
| The store's schema (`ProfileModel` in the container) | Yes (the legacy store still opens) | The legacy store's format (M6 import source) |

## The guest's store

Owner decision (2026-11-17): a guest (Guest Mode, not signed in) uses an ordinary
core store that never syncs; at sign-in that store is left behind; moving a guest's
data into the account is not M5 work. What follows is how this branch carries it out.

| Concern | Rule |
| --- | --- |
| Identity | Storage ID `default-account-id`, the account ID that the app already gives the guest's data (`Account.defaultUid`, `DataCoreMountOwner.guestStorageID`), with the backend identity `local`. The ID is a constant, so the store is the same at every launch, and it is no ID that the sign-in service issues. The backend names no sync backend and does not change with the build's backend. `AccountDataCore` asserts that the two names of the guest agree |
| Files | `users/default-account-id/core/`, beside the accounts' stores, with the same claim and admission as an account (`DataCoreAdmission`). A guest directory that the legacy store wrote before it was ever claimed (every existing install that used Guest Mode) is refused as `legacyData`, as an account is, and its legacy store is imported into the guest's store (owner question 7, 2026-12-03; "Settings that cannot be attributed, and the guest's legacy store") |
| First rows | As for an account; the owner of the default Space is the Profile of the guest's first normal window, as for the legacy default-Space bootstrap of a guest |
| No sync | `DataCoreMountOwner.guest` gives the mount an endpoint without a token that never asks the app for one, and a device key source that has no key; the account's token closure (`AccountDataCore.endpoint`) and the Keychain are never reached. Nothing on this branch starts the core's sync for anyone; for the guest nothing ever may. Hostless witness: `GuestTests.swift` |
| Sign-in | `LoginController.activatePreparedAccount` publishes the account behind the promotion fence; the bind to the account closes the guest's mount (another user) and mounts the account's. The guest's store and the guest's legacy store stay on disk untouched. The windows are rebuilt for the account with their tabs, Profiles and Space IDs as they are (`rebindWindowControllers(to:)`); a window on a Space that the account does not have goes through the existing reconcile of a deleted Space |
| Sign-out | Sign-out returns to the login gate and unbinds, which closes the account's mount. The guest's store is mounted again when the user next chooses Guest Mode (the bind to the default account) |
| Closes | As an account's: the bind to another user, `unbind` and the account deletion's `closeAll` close it; clear data and termination do not, as for an account (see "Closes") |

What the user sees at sign-in on this branch, by the owner's decision: the guest's
bookmarks, Pins, Spaces, URL rules and settings are not in the account. The open
windows and their tabs go on in the account. The guest's data is still there at the
next Guest Mode session on this Mac.

The legacy guest import (`GuestDataMigrationCoordinator.migrate` and
`finalizeSourceDirectoryCleanup`, `Sources/LocalStorage/GuestDataMigration.swift`)
is no longer called at sign-in; it stays in the tree unchanged as the reference of
the M6 import, and the recovery paths that read its journal
(`prepareGuestMigrationRecoveryBeforeChromiumLaunch`, `continueAsGuest`,
`retryPendingGuestDirectoryCleanupIfNeeded`) stay, so a journal that an earlier
build left is still finished. This branch writes no new journal. Before this step
the import wrote the account's legacy store before the bind, so the admission
refused that account as `legacyData`.

Limits: not run. The window rebind without a receipt and the reconcile of a Space
that the account lacks were not exercised; a code path that creates the guest's
legacy store before the first bind makes a new guest look like one with legacy
data, as for an account.

## The cold start: the bounded wait

`SpaceManager.bind(to:)` seeds `spaces` synchronously from the legacy store on the main
thread because the restore plan, the window arrival and the first paint read it before
a queued task would run. The core's mount and its first snapshot are asynchronous.

Owner decision (2026-11-17, open point 18 of the core's M5 plan): a bounded wait of
about half a second at launch, with today's behaviour on a timeout. Built here; it moves
no reader yet. The Spaces readers move in the next slice (S3c), which relies on the read
model being loaded when `bind` returns in the common case.

| Concern | Rule |
| --- | --- |
| Where | `bind(to:)` calls `AccountDataCore.openWithinDeadline()` where it called `open()`, and everything after it is unchanged. `open()` stays for the other callers (`session()`, so `ensureFirstRows`) and joins the same mount |
| Deadline | `DataCoreColdStart.deadline`, 500 ms, the owner's "about half a second". It covers the account's previous close (a rebind; at most 150 ms measured on this machine), the mount and the first reads. A mount that fails returns `.failed` at once; one that is slow or retries its scan (the core's 1 s and 5 s) misses the deadline. No retry is added |
| Families | `DataCoreColdStart.families`: Profiles, Spaces (the strip and the default Space), URL rules and the synced settings, what the readers at bind need synchronously (the settings since 2026-11-18, "The synced settings"). Pins and bookmarks load after the bind as before; the bookmarks can be large and nothing at bind needs them. The cost is four reads inside the wait; the Spaces read measured under 1 ms on a synthetic 12.9 MB store, the other three were not measured |
| Outcome | `.loaded` (the read model holds the four families when `bind` goes on), `.refused` (an admission refused the store, `legacyData` or a directory error: no wait at all), `.failed`, `.timedOut`. The guest and an account behave the same. `openWithinDeadline` logs the outcome and the time it took, the measurement that a real launch needs. Since 2026-12-01 each mount also logs its phases once its first data is handed over (`mount phases of account …`: the admission, the start of the detached task, the previous close, `AccountSession.open`, the wiring and the first reads, in whole milliseconds), because the run in the virtual machine showed waits of 0.3 to 0.4 s that the outcome line alone could not split between the app and the core. From the same change the log has one line per answered effect (`effect … answered after N ms` for the native Profile list, the other Profile effects, the device key and the windows of a Space; `http METHOD /path: status …, token N ms, request N ms` for a request, with the path cut before its query) and one line when a round starts and when it ends (`DataCoreRoundLog`, from the sync report's `roundRunning`, the end with the problem category and the count of failed rounds), so that a round that shows "Syncing…" for long can be split into the app's answers, the network and the core. These lines carry no token, query, header, body or key (`testTheTimingLineOfARequestCarriesNoTokenQueryOrBody`) |
| Invariant | Nothing that the main thread waits for waits for the main actor or the main queue. The mount runs in a detached task: the previous close, `AccountSession.open`, the wiring of the effects, the subscription to the changes and the first reads; it hands the result over with `DataCoreMountHandoff.deliver`, and the main thread builds the read model from it after the wait (`AccountDataCore.install`). The read model's `end()` no longer needs the main actor, so a close does not hop either. A hop put back on that path makes every bind wait the full deadline |
| One mount, one model | A mount has one hand-over. The first of the waiter and the late install that every successful result schedules on the main actor installs it; the other finds it installed. A mount that closed meanwhile gets no model (`liveMount`) |
| Ordering | `DataCoreChangeFeed` becomes the session's only change observer before the first reads and keeps every change until the read model takes them. The model applies the first snapshots without a new read, then the kept changes (each reads its families again), then hands every later change on; a read older than the value held changes nothing. A change between the first reads and the model is therefore read, and the model never goes back to an older snapshot |
| Timeout | `bind` goes on as before; the read model takes the data on the main actor when it comes, through the same hand-over |

What only a real launch can show: the time of the mount and the first reads on a real
store and disk at launch (the log line above); whether the wait ends before the first
window paints; how often a launch misses the deadline; the added time of every bind on
the main thread (sign-in and sign-out included); and that nothing else on the main
thread is held by the wait. None of it was run.

## The bookmark facade

Step F1 of the cut F1, F2, B1, B2, P1, P2 (core `docs/m5-plan.md`, W9), in two parts:
part 1 the sidebar, the bookmark bar, the bookmark manager page, the Library, the
window's bookmark gestures and the editors; part 2 the agent API, the scripting listing,
the favicon backfill, the browser importer and the migration runner. Every bookmark row
that the app reads or writes goes through one protocol,
`BookmarkStore` (`Sources/LocalStorage/BookmarkStore.swift`), with plain values: no
`TabDataModel`, no model container and no `@Query` crosses it. Its one implementation is
the legacy store (`LegacyBookmarkStore`, `Sources/LocalStorage/LegacyBookmarkStore.swift`),
reached through `LocalStore.bookmarkStore`. It is a seam, not a switch: there is no
runtime choice, and step B2 points `bookmarkStore` at the core's adapter without a
caller changing. `BookmarkStore.swift` names neither SwiftData nor the core, so the
hostless package and the harnesses compile it unchanged.

| Reads | Legacy today | Core in B2 |
| --- | --- | --- |
| `tree(of:)`, `treeUpdates(of:)`: the tree of one owner (Profile and Space), rows in pre-order without the root, and the root's ID | `bookmarksPublisher` and its main-context fetch; the tree is built as `BookmarkManager.mappedModels` built it (`BookmarkTree.build`); the light path for a visit delivers only the times | `BookmarksSnapshot` filtered by `BookmarkRow.owner`; no light path |
| `record(id:)`: one row of any owner, the root included | `getTab(by:)` | A lookup in the snapshot |
| `images(of:)`, and `BookmarkRecord.favicon` in every tree | The row's `favicon` | `ReadRowImages`; the adapter reads the images of changed revisions before it delivers a tree, so the cells keep reading `cachedFaviconData` synchronously |

| Write (`BookmarkWrite`) | Legacy body it runs today | Core in B2 |
| --- | --- | --- |
| `createFolder` | `createDirectoryBody` | `CreateFolder` |
| `createBookmark` | `createBookmarkBody` (URL as the user typed it) | `CreateBookmark` (`UrlInput.user_text`) |
| `createFolderWithBookmarks` | the insert of `createDirectoryWithBookmarks` | `CreateFolderWithBookmarks` |
| `edit` | `updateBookmarkBody`; a layout alone as `updateBookmarkSplitLayout` did | `EditBookmark`, `RenameBookmark` for a title alone |
| `move` (one row, index after the row left) | `moveBookmarkBody` | `MoveBookmarks`, index translated (`BookmarkMoveIndex.beforeRemoval`) |
| `moveSelection` | `moveSelectedBookmarksBody` | `MoveBookmarkSelection(SELECTION)` |
| `moveToSpace` | `moveBookmarksBody` | `MoveBookmarkSelection(SPACE_BATCH)` |
| `delete` (a list) | `deleteBookmarkBody` for each row, one transaction | `DeleteBookmarks` |
| `clone` | `cloneBookmarksBody` | `CloneBookmarks` with `BookmarkTree.cloneRows` |
| `importBookmarks` (one chunk) | `importBookmarkChunkBody`: the rows inserted as `saveChromiumBookmarksToLocalStore` and `saveArcBookmarksToLocalStore` inserted them | `ImportBookmarks` |
| `reorderImportedFolders` | `reorderImportedBrowserFoldersBody` | None: `MoveBookmarks` computed from the tree, or dropped (open question) |
| `markSeen` | what `updateLastSeen` did, bookmarks only | work `MarkRowSeen` |
| `setImage` | what `updateTabFavicon` did, bookmarks only | work `SetRowImages` |

Every write is submitted synchronously and queued on the legacy FIFO writer at once
(`LocalStore.enqueueBackgroundWrite`), so writes run in the order of submission, as
before. Its ticket answers the created IDs at once and, later, whether the write was
taken. A legacy body that dropped a write without an error is answered as refused; a
throw rolls the transaction back.

What F1 makes explicit, so that B2 changes no caller:

1. **IDs.** A creation's IDs come from the store's answer, not from the caller: the
   legacy implementation mints them when the write is submitted, before it is durable,
   as the core plans them (decision C, open point 19 of the core). Every site that
   minted a bookmark GUID (the group, tab, Pin and split conversions, the inline
   rename of a new folder, the editors' "New Folder") binds the answered ID in the same
   main-thread turn as the submission, before any delivery of the new rows. Timing:
   `moveNormalTab` binds the tab after the submission instead of before it, in the same
   turn; nothing can observe the difference.
2. **Sequences.** A write into a folder that the same flow just created waits for the
   folder's answer (`BookmarkManager.whenFolderExists`: the three editors, the Library
   editor); "bookmark the selection into a new folder" moves the selected bookmarks
   after the folder's answer; the menu's "New Folder…" for a split is one
   `createFolderWithBookmarks`. Timing: the dependent write is queued one writer round
   later (milliseconds) instead of right behind the creation.
3. **The root.** `BookmarkManager.rootFolder` has an ID of its own that stays for the
   manager's life and that every write resolves to the root (`BookmarkParent.resolve`;
   it was a random ID per rebuild before, which only the legacy fallback from a missing
   folder to the root made work). The editors' picker offers the store's root, which
   resolves to the root as well. The legacy implementation still falls back to the
   root for a folder that is missing and logs it; the core refuses that write.

Other changes of legacy behaviour, none visible: the deletion of a multi-selection is one
transaction instead of one per row; `moveSelectedBookmarks` of a window now skips rows of
another Space, as the manager's path already did; the legacy root of a tree is made when
the tree is first subscribed (inside `treeUpdates`) instead of right before; a write that
fails part-way is rolled back instead of keeping what landed.

Decisions that concern Bookmarks (the coordinator's, 2026-11-18, unless marked):

| | Decision | State |
| --- | --- | --- |
| A | (Owner) the core supports splits of two to four panes before Pins and Bookmarks move | The facade's values carry every pane (`extraPanes`); since B2 (ABI 1.35) the core's rows and commands carry panes 3 and 4 and the adapter reads and writes them (`DataCoreBookmarkExtraPanes`) |
| C | A creation is sent under one fixed operation without an expected revision, so its planned ID never changes and is bound at once; a revision-checked write binds to the accepted answer | The ticket's IDs; the core plans them since B2 |
| D | Imports and conversions are chunked by the app; a copy of more than 1,000 rows is refused with an alert | Done in B2: the adapter refuses (`tooManyRows`) and the window shows an alert (`BrowserState.reportBookmarkCopyTooLarge`). **Owner question:** the refusal is a difference (the legacy copy had no bound) |
| E | Open | Answered by the core (wider splits, slice 7, ABI 1.35): the rows carry the created and updated dates, and since B2 the facade's values take them, so the HTML export writes them as before |
| F | Between B2 and P2 a Library conversion writes the core first, then the legacy Pin, and undoes the core write when the Pin write fails | Done in B2 for the Library's two conversions and the sidebar's two ("The Bookmarks family") |
| G | Pins join the bounded wait; Bookmarks do not | Done in B2: no tree before the first snapshot; the manager keeps `didApplyFirstStoreDelivery` false until the first tree |
| H | No Pin repair on this branch | Pins |
| I | Recorded only | |

Part 2: the agent API reads the tree and answers the agent the IDs that the store answers
for its creations; the scripting listing reads the trees of the Spaces and sorts the
bookmarks by last seen as the legacy fetch did; the favicon backfill reads and writes a
bookmark through the facade (`setImage` with the page and `onlyIfMissing`) and a Pin
through the Pin facade since F2, by the row's kind, and walks a Space's tree for the rows to ask.

Browser imports go in chunks (decision D). The app turns the source tree into import rows
in pre-order (`LocalStore.chromiumImportRows`, `arcImportRows`: titles, `source` values and
Arc's two landing folders as the legacy writers made them; the landing folders are rows of
the import). `BookmarkImportChunking` cuts them into chunks of at most 1,000 rows; a row
whose parent an earlier chunk wrote starts a chunk that lands in that folder, named by the
ID the earlier chunk answered. `BookmarkStore.importBookmarks` sends each chunk after the
one before was taken and stops at a chunk that was not. The legacy implementation writes a
chunk row by row as the legacy writers did: a bookmark whose URL cannot be read is skipped
and reported, a second page whose URL cannot be read is dropped, and a failure part-way
keeps what landed. Then `reorderImportedFolders` sorts the import folders at the root.
Differences, none visible for an import of at most 1,000 rows: a failure stops at the
failing chunk; the Chromium rows at the root inherit no `source` from the root (the legacy
store's roots have none); children of an Arc bookmark that is not a folder are not
imported (the core requires a folder as the parent).

Since step B2 the facade is the core's on this branch and nothing reachable reads or writes
a legacy bookmark row ("The Bookmarks family"). What follows is the state after F1. What
still read or wrote bookmark rows outside the facade: the unified omnibox's reader
since the merge of `461fd42d` (see "The merge of the Mac dev line at `461fd42d`"); the Library's two
conversions between bookmarks and Pins, one legacy transaction that holds both families,
which go through the Pin facade since step F2 (`PinWrite.convertBookmarksToPins`,
`convertPinToBookmark`), as do the sidebar's conversions, whose bookmark half is the
bookmark facade's write. The legacy engine's change signal (`bookmarkChangesPublisher`,
subscribed only at the engine's start) and the pairing-reset counts are unreachable on the
branch. The Space family's interim writes (`deleteSpaceOwnedRowsThrowing`,
`retagSpaceRowsThrowing`) and the guest and backup flows (open point 17) touch bookmark
rows inside the store type. The legacy `LocalStore` entries stay for the sync layer's
throwing siblings, the app-hosted tests and as the M6 reference.

Tests: `BookmarkFacadeTests` and `BookmarkImportTests` (hostless) drive the pure rules:
root resolution, the tree, the rows of a copy, the index translation, the ticket, the
pre-order rule, the chunks and the import driver against a recording store; twelve
mutations, each caught. The legacy implementation, the manager's mapping, the import rows
of a source tree and every routed call site are app-only and witnessed by nothing. The
client builds (`** BUILD SUCCEEDED **`, 2026-11-18) and was never run.

## The core's bookmark adapter (step B1, not wired)

Step B1 of the cut: the facade's second implementation, over the core.
`DataCoreBookmarkStore` (`Sources/DataCore/DataCoreBookmarkStore.swift`) follows the
mount's read model; its pure half (owners, rows to trees, the command of each write, the
answers, the imported-folder rule, the extra-pane seam) is `Sources/DataCore/DataCoreBookmarks.swift`.
This section is the state of step B1; **since step B2 the app uses it** (`LocalStore.bookmarkStore`
answers `AccountDataCore.bookmarkStore`) against ABI 1.35, and what B2 changed in it (panes 3
and 4, the rows' source and dates, answers after the trees show the write, the re-delivery of
a refused write) is in "The Bookmarks family" below; where this section says otherwise, that
one holds.

| Read | Over the core |
| --- | --- |
| `tree(of:)`, `treeUpdates(of:)` | The read model's `BookmarksSnapshot`, grouped by `BookmarkRow.owner` (`SpaceRef.default_space` is the facade's `default-space`), each row's place among its siblings taken from the snapshot's order, built with `BookmarkTree.build` as the legacy rows are. A tree is delivered on subscription once the family is loaded, then after each change of that owner's tree; an equal tree is not delivered again. No light path: a mark of the last seen delivers the tree |
| `record(id:)` | The rows of every owner by ID; the root with `isRoot` |
| Members of `BookmarkRecord` | Title, override title, URL, icon, the second page with its title, the layout, the last seen (`last_seen_ms`), the image (below). Empty optional strings are none, as the legacy rows store them. Panes 3 and 4: none (decision A, below). `createdDate` and `updatedDate`: nil, because the core's rows carry no date (open question E); the row's `revision` is an image tag, not a date |
| The root placeholder | `.folder` of a placeholder ID (`BookmarkParent.makeSyntheticRootId`) is `use_root`; the owner's root ID is the root too |
| `images(of:)` | `ReadRowImages` in batches of 100, asking again for the rest of a prefix; bookmarks only |

**Images.** The cells read `BookmarkRecord.favicon` synchronously, so a tree is delivered
when its images are there. The adapter keeps one cache per mount: the primary pane's bytes
of each bookmark under the row's `revision`, its image tag. On every snapshot it reads the
images of the rows whose revision is not cached (`image_primary` false needs no read),
drops the rows that left, builds the trees and delivers them; a snapshot that comes during
the read is taken after it. Cost: the first delivery reads every image of the family once
(1,000 bookmarks with 4 KiB images took about 50 ms in a debug test build; at most 100 rows
and 8 MiB per read); afterwards a change reads only the rows whose revision moved: any edit
of a row moves it, so a rename or a mark of the last seen reads that one image again before
the tree is delivered (one `ReadRowImages` of one row on top of the family read). All
images of the trees stay in memory, as the legacy rows held them. What differs from today:
an image over 1 MiB, and a BGRA image, are delivered as none; a failed read delivers the
row's older image, or none, and is read again with the next snapshot.

**Writes.** Every write is queued at submission and the queue runs one write at a time in
the order of submission: each after the answer of the one before. A write decided from the
tree first waits until the model's Bookmarks family shows the change that the last write
made (at most two seconds), then goes through the read model's write path, checked against
the Bookmarks family's revision (`checkedAgainst: .bookmarks`; the model's own revision is
the highest of every family and could pass a decision taken from an older tree), decided
again after `STALE_REVISION`, at most three attempts. A creation is planned at submission
under one operation and sent without an expected revision (decision C), so its ticket
names the IDs at once; it is sent only to the store that planned it, so a mount that changes
before it runs answers `storeUnavailable`.

| Write | Core command or work | Answer |
| --- | --- | --- |
| `createFolder` | `CreateFolder` | The planned ID at submission; taken, or refused |
| `createBookmark` | `CreateBookmark`: `UrlInput.user_text`, `USE_URL` for an empty title, the second page with its title and layout (a layout without a second URL is dropped, as before), the favicon as the primary asset | As above; an invalid URL is `invalidURL` after the queue instead of at once |
| `createFolderWithBookmarks` | `CreateFolderWithBookmarks` | The folder's and each bookmark's planned ID |
| `edit` | `RenameBookmark` when only a non-empty title is left; otherwise `EditBookmark` (URL, second URL set or cleared, its title, the layout only for a row with a second URL after the edit, the icon); nothing left: nothing sent, taken | Taken; a row of another owner or gone is `notFound`, an unreadable URL `invalidURL` |
| `move` | `MoveBookmarks` of one row, its index translated (`BookmarkMoveIndex.beforeRemoval`: the app counts after the row left, the core before) | `notFound` for a missing folder (the legacy store fell back to the root), `root` for the root |
| `moveSelection` | `MoveBookmarkSelection(SELECTION)`, a negative index as 0 | `notFound` for a missing folder (the core would fall back to the root; the adapter refuses as for every write) |
| `moveToSpace` | `MoveBookmarkSelection(SPACE_BATCH)` with the source Space | `notFound` for a missing folder or a destination without a root |
| `delete` | `DeleteBookmarks` of the rows that are of the owner, there, not a root, once each | Nothing left: `notFound` without sending, as before |
| `clone` | `CloneBookmarks` of `BookmarkTree.cloneRows` to the end of the target's root | More than 1,000 rows: `tooManyRows(limit: 1000)` before sending (decision D); no IDs on the ticket, as before |
| `copy` (since the merge of `f7025995`; Duplicate of a folder) | `CloneBookmarks` of the rows that the caller listed (`BookmarkTree.cloneRows`) to a folder at an index, planned at submission like a creation | One planned ID per listed row, in order; an empty list `notFound` and more than 1,000 rows `tooManyRows(limit: 1000)` at submission |
| `importBookmarks` (one chunk) | `ImportBookmarks` | One planned ID per row, skipped or not; `skipped` from the rows that the answer marks skipped; a second page dropped by the core is not reported (the facade has no member for it) |
| `reorderImportedFolders` | One `MoveBookmarks` of the root's folders, in the legacy order, to index 0 (`DataCoreImportedFolders`, below); nothing when the order holds | Taken |
| `markSeen` | Work `MarkRowSeen` | `marked` and `unchanged` taken; a folder or a row that is not a bookmark `notFound` without sending |
| `setImage` | Work `SetRowImages`, pane 0. With `expectedURL` the app's canonical match (`canonicalFaviconURLString`) is decided first, as the legacy guard did, and the row's exact URL as the adapter read it goes as `expected_url` | `changed` taken; `unchanged` and `url_mismatch` `notFound`, as the legacy writer answered an image it held or another page; over 256 KiB `failed("invalidAsset")` (the legacy live path had no cap) |

Rejections: `NOT_FOUND`, `WRONG_OWNER` and `INVALID_PARENT` are `notFound`;
`PROTECTED_ROOT` is `root`; `INVALID_URL` is `invalidURL`; `UNAVAILABLE_OWNER` (an
unavailable Profile, a hidden or deleted Space) is `targetNotWritable`; `STALE_REVISION`
after the last attempt, `INVALID_STATE`, `WOULD_CYCLE`, `INVALID_ASSET` and the Pin repair
gates are `failed` with the code's name; an ended mount is `storeUnavailable`.

**Panes 3 and 4 (decision A).** At B1 the pinned core (ABI 1.33) had no member for them, so
the adapter delivered none and dropped them with a note. Since B2 (ABI 1.35) they are
carried (`DataCoreBookmarkExtraPanes.carried`, `testExtraPanesRoundTrip` runs): see "The
Bookmarks family".

**Imported folders.** The core has no command for the legacy import's last step; the
adapter computes it: at the root, the folders that are not an import's, then the imported
browsers' folders by browser (Chrome, Arc, Dia, Safari by title, Arc also by source 3;
equal ranks keep their order), then the bookmarks, sent as one `MoveBookmarks` of the
folders to index 0 (the core keeps the request's order). Since B2 the source is the row's
(`BookmarkRow.source`, ABI 1.35), so an Arc folder that an earlier session or the browser
migration imported is ranked as the legacy store ranked it; the B1 difference is closed.

**Not loaded.** Bookmarks are not in the bounded wait (decision G). Until the family and
its images are read, `tree(of:)` answers an empty tree without a root, `record(id:)` nil and
`treeUpdates` delivers nothing, so the sidebar's manager keeps `didApplyFirstStoreDelivery`
false and its restore gate waits for the first tree; a write decided from the tree is
refused with `storeUnavailable`, a creation is planned and runs. The readers then show: the
sidebar, the bar and the manager page nothing until the first tree; the editors' folder
picker only the root placeholder; the agent API, scripting, the favicon backfill and the
importer's backfill walk an empty tree. No model (before the mount, after its close): the
same, and every write answers `storeUnavailable`.

**The interim Space lookup after B2.** Done as planned: see "The Bookmarks family", "The
interim Space lookup after B2".

**Other differences when B2 wires it.** A creation into a missing folder is refused
instead of landing at the root (decision C, F1 point 3); a last seen never goes back to an
earlier time; an owner without a root in the core has an empty tree and refuses writes
(the legacy store made the root at the first subscription); a selection that moves nothing
is taken instead of `notFound`.

`DataCoreReadModel` gained `loadedRevision(_:)` and the `checkedAgainst` parameter of
`write`, whose default keeps every existing caller as it was.

Tests: `BookmarkAdapterTests` on real sessions in temporary directories (every write's
round trip against the read model, the order of writes in flight, planned IDs before the
answer, an import in two chunks with a folder of the first as the second's parent and a
skipped row, a chunk that names an earlier chunk's folder before its answer, the image
cache across a delivery, an edit and a new image, the first delivery's reads, refusals
including `STALE_REVISION` exhausted, a mount that changes under a planned creation) and
`BookmarkAdapterRuleTests` for the pure rules; thirteen mutations, each caught. Built with
the client, never run.

## The Bookmarks family

Step B2 (2026-11-19): the Bookmarks family moves to the core, its readers and writers
together. Since this step nothing reachable on the branch reads or writes a bookmark row of
the legacy store; the open-source build does the same since the open-source slice ("The open-source build"). The
inventory, call site by call site, is in [the call-site list](phi-data-core-call-sites.md#bookmarks-after-step-b2-2026-11-19).
None of it was run; what the user sees was read from the code.

| Concern | Rule |
| --- | --- |
| The seam | `LocalStore.bookmarkStore` answers `account.dataCore.bookmarkStore`, one `DataCoreBookmarkStore` per account made with its `AccountDataCore` and following `readModels`; since the open-source slice in every build (`LegacyBookmarkStore` is deleted). No caller changed. The guest and an account behave the same: both are an `AccountDataCore` |
| Configuration | `LocalStore.defaultSpaceId` as the default Space's owner, the legacy import's localized landing titles (`LocalStore.importedFromArcFolderTitle`, `importedFromDiaFolderTitle`, now internal), `canonicalFaviconURLString` for the image guard, `AppLogWarn` for the notes (`AccountDataCore.bookmarkConfiguration`) |
| Following the mount | A model comes on the main thread; a close sends nil from any thread, which stops the writes at once (`storeUnavailable`) and reaches the reads on the main actor; a late delivery never replaces a newer one (`DataCoreBookmarkStore.init`, delivery counter) |
| ABI 1.35 | Panes 3 and 4 are carried (`DataCoreBookmarkExtraPanes.carried`): read from `BookmarkRow.extra_panes`, sent with `CreateBookmark` and `FolderBookmark` (only with a second page) and as the `extra_panes` patch of `EditBookmark` (none clears them); `CloneBookmarks` copies them; a pane after the fourth is dropped with a note. The rows' `source` ranks imported folders (`DataCoreBookmarkForest.sources`); the adapter keeps no bookkeeping of its own imports. `created_ms` and `updated_ms` are the facade's `createdDate` (nil for 0) and `updatedDate`, which the HTML export writes as before: the creation on every entry, the update on folders only |
| Answers | A write that changed the store is answered once the trees show it, at most two seconds (`DataCoreBookmarkMirror.delivered`), so a caller that reads the tree after the answer sees its write, as with the legacy store (the importer's and the migration's favicon backfills read it so); the next write does not wait for that |
| Refused writes | A structural write that the core does not take (everything but a mark of the last seen and an image) delivers the core's trees again (`DataCoreBookmarkMirror.republish`), so a surface that showed its change before the answer goes back: the sidebar's manager rebuilds a tree whose rows differ and now also takes a split's layout back (`BookmarkManager.applyNonLayoutUpdates`). A copy of more than 1,000 rows is refused before it is sent (decision D) and the window shows an alert ("Couldn’t Copy Bookmarks", `BrowserState.reportBookmarkCopyTooLarge`). An import goes in chunks of at most 1,000 rows (`BookmarkImportChunking`, as since F1) |
| Not loaded | Bookmarks are not in the bounded cold-start wait (decision G). Until the family and its images are read the adapter delivers no tree: the table below |

What each reader shows before the first tree (and while no store is mounted):

| Reader | Shows | With the legacy store while it loaded |
| --- | --- | --- |
| Sidebar, bookmark bar, bookmark manager page (`BookmarkManager`) | No bookmarks; `didApplyFirstStoreDelivery` stays false, so the sidebar's restore gate holds the restored tab list until the first tree or its timeout, and a restored split stays bound to its bookmark until the tree says whether the bookmark exists (`restoredSplitBookmarkGuidsAwaitingStore`) | The same gate; the legacy subscription delivered at once from the main context, so the gate opened in the first turns |
| Editors' folder picker (`BookmarkFolderSource`) | The root placeholder only | The same while empty |
| Library | No bookmarks; a drag check finds no row | The same while empty |
| Agent API, scripting listing, favicon backfill, importer's backfill | An empty tree: no bookmarks listed, nothing asked | The same while empty |
| Omnibox | The bookmark kind `unavailable` (not empty), Pins as before | Read from the store at once |
| Writes decided from the tree (edit, move, delete, copy, reorder) | Refused `storeUnavailable` | Ran on the legacy rows |
| Creations | Planned and sent; they land when the core takes them | Ran |

### The legacy bookmark code now

`LegacyBookmarkStore`, the legacy bookmark bodies (`LocalStore+Bookmark.swift`), the legacy
Profile row's `bookmarkRoot` anchor and the legacy roots made for a Space only the core holds
stay in the tree, unreachable, as the M6 import's reference: nothing creates a legacy bookmark root any more (only the legacy
`treeUpdates` did), and nothing reads `ProfileModel.bookmarkRoot` on a reachable path. What
still touches legacy bookmark rows inside the store type, none of it reachable or with rows
to touch on a store that the core admitted: the legacy engine's paths (not started), the
guest import and its receipt (not called), the backup flows (open point 17), the legacy
store's schema migration of an older store, and the Profile deletion's cascade
(`profileDeleted`, which deletes a Profile's rows without a Space and its hidden Spaces'
rows; on this branch only Pin rows can be there).

### The interim Space lookup after B2

Its bookmark readers (`importTargetSpaceIsWritable`, `profileId(ofSpaceId:)`,
`isBookmarkRoot`, `canonicalRootGuids`, `existingBookmarkRoot`, the roots made for a Space
only the core holds) are read only by the legacy bookmark code, which nothing reaches; they
stay compiled because that code stays. What still reads the lookup: the Pin scope's Space
owners (`LegacySpaceDecisions.spaceScopeOwners`, both sites in
`LocalStore+PinnedTabScope.swift`: the change from the Profile to the Space scope, and the
owners at the Space scope). Step P2 removes the lookup.

The browser migration no longer waits for the lookup: `createSpaceReadyForContent` waits for
the Space creation's answer (`DataCoreSpaceCreations.settled`) and gives up when the core
did not create it (`withdrawnCoreSpaceCreations`), because the core refuses an import into a
Space that it does not hold. The legacy Pins need no Space fact for the migration's
`importPins`, so no lookup wait is kept (`LegacySpaceFactsSnapshot.waitUntilKnown` is gone).

### A Space's deletion and a change of its Profile

The core owns a Space's bookmark tree: `DeleteSpace` removes the tree with the Space (its
rows, roots and images; the Space stays a hidden shell until the retention, core
`docs/sync-design.md`, "Local Space deletion owner"), and `RebindSpace` moves it to the new
Profile with the Space (its owner is the Space and its Profile). The Pin facade's
`spaceDeleted` and `spaceRebound`, which the Space family sends after the core's answer, now
touch only the legacy Pin rows (`LegacyPinStore.deleteSpacePinsBody`, `retagSpacePinsBody`).
What the user sees: as before, a deleted Space's bookmarks are gone and a rebound Space keeps
its bookmarks under the new Profile; they go or move in the core's one transaction with the
Space instead of a second legacy write after it.

### The conversions between bookmarks and Pins until P2

Decision F (the coordinator's), while the bookmarks are the core's and the Pins the legacy
store's. The four conversions keep their facade writes and their callers; the legacy
implementation runs them as two writes (`LegacyPinStore`, `#if !PHI_OSS_BUILD`; the pure
rules are `DataCoreBookmarkPinConversions`, hostless):

1. The core's bookmark write is submitted first.
2. The legacy Pin write is queued on the legacy writer at once, in a job that waits for the
   core's answer (`LocalStore.enqueueBackgroundWrite(after:proceeds:)`), so every Pin write
   submitted after it stays behind it, as before.
3. It runs only when the core took its write; otherwise the conversion is refused and
   nothing was written anywhere.
4. When the Pin write is not taken (a refusal, a throw, nothing found), the core's write is
   undone and the conversion answers the Pin write's refusal.

| Conversion | Core write | Legacy write | Undo of the core write |
| --- | --- | --- | --- |
| Sidebar, bookmark to Pin (`pinBookmark`) | `DeleteBookmarks` of the bookmark | The unit at the anchor (`createUnitBody`), IDs answered at submission | The bookmark is created again at its parent and place (`recreations`) |
| Library, bookmarks to Pins (`convertBookmarksToPins`) | `DeleteBookmarks` of the bookmarks (each a bookmark of the owner, or the whole conversion is refused before anything) | The Pins at the index in one transaction, as the legacy body made them: panes, titles, layout, the image on the first Pin (`insertConvertedPinsBody`) | Each bookmark created again at its parent and place, by parent then place |
| Sidebar, Pin to bookmark (`saveAsBookmark`) | `CreateBookmark` with the app's content, ID answered at submission | The named Pins' removal (`deletePanesBody`) | The new bookmark is deleted |
| Library, Pin to bookmark (`convertPinToBookmark`) | `CreateBookmark` of the unit as the place showed it at submission (the legacy body's content), ID answered at submission | Every row of that unit, or nothing (`deleteUnitBody`) | The new bookmark is deleted |

A bookmark created again by an undo is a new row: it gets a new ID and loses its override
title, its last seen, its creation date and its import source; its URL, title, second page,
panes 3 and 4, layout and image are kept. A live tab that the sidebar bound to the new IDs
stays bound to IDs that no row has, as after any refused sidebar write. What a failure between
the two writes leaves (the app ends after the core's write and before the Pin write, or before
the undo ran): bookmark to Pin, the bookmark is gone and no Pin was made; Pin to bookmark,
both the new bookmark and the Pin remain. A refusal of the core answers the conversion at
once and leaves both families as they were (before B2 the sidebar's bookmark to Pin kept the
new Pin when the bookmark's removal failed, and the sidebar's Pin to bookmark removed the Pins
when the bookmark was not created).

### The omnibox

The unified omnibox's bookmark half reads the core's bookmarks; its Pins stay legacy until
P2. The contract holds: reads run as admitted jobs on the writer queue and never on the main
actor, a selection revalidates in the same job before it dispatches to the main actor, and
the snapshot's epoch advances with every change of what it read.

| Part | Rule |
| --- | --- |
| Source | `OmniboxBookmarkSource` (`OmniboxNativeSearchSnapshot.swift`): a lock-protected copy of the bookmarks (not the folders) of every owner, each sorted by ID, nil while not loaded, with an epoch that advances at each replacement. `AccountDataCore` replaces it on the main thread at each delivery of the adapter's trees (`DataCoreBookmarkStore.trees`); `Account.localStorage` gives it to the store (`LocalStore.omniboxBookmarks`); since the open-source slice every build gives it |
| Read | `readOmniboxSnapshot` reads the owner's bookmarks from the source in the same admitted job as the Pins (`OmniboxNativeSnapshotReader.readBookmarks`, the legacy entity rules and budgets); the snapshot's epoch is the writer's epoch plus the source's |
| Selection | A bookmark is validated against the source in the admitted job, and again in the main-actor step of the same job right before the dispatch: the source is replaced on the main actor, outside the writer's queue, so only that check holds the bookmark that the dispatch acts on. A Pin is validated against the store as before |
| Refresh | Each replacement posts `OmniboxBookmarkSource.didReplaceNotification`; the window's adapter reads again 300 ms later, as after a write of the store |
| Not loaded | The bookmark kind is `unavailable`; a bookmark selection is refused |

What the user sees differently on this branch since B2, read from the code and not seen on a
screen: the bookmarks are the store's of the signed-in account or of the guest, so signing in
or out shows that store's bookmarks; they sync with nothing (the core's sync is not started);
after a launch the sidebar, the bar and the manager page show the bookmarks when the core has
read them and their images (not inside the bounded wait), and the restore gate holds the
restored tab list until then or until its timeout; a write that the core refuses springs
back; a copy to another Space of more than 1,000 bookmarks and folders is refused with an
alert; a write into a folder that is gone is refused instead of landing at the root; a bookmark
to Pin conversion whose Pin write fails brings the bookmark back as a new row (above);
splits of three and four panes keep panes 3 and 4 through every write; an image over 256 KiB
is not stored and an image over 1 MiB or in BGRA is shown as none; a last seen never goes
back to an earlier time.

Witnesses: the hostless package (`BookmarkAdapterTests`, `BookmarkAdapterRuleTests`,
`BookmarkPinConversionTests`), the omnibox store harness
(`build-scripts/test-omnibox-local-store.sh`: the gated write, the core's bookmark half, its
selection and its epoch, and since P1 the revalidation in the dispatch step: the writer is
held by a gated job while the selection is queued, the main thread is held while the job
validates, and the source is replaced before the dispatch step runs) and the omnibox adapter
harness (the refresh after a replacement);
the results and the mutations are in core `docs/testing.md` ("M5: Mac, the Bookmarks family
switched, step B2"). Witnessed by nothing: the app's call sites, the wiring in
`AccountDataCore` and `Account`, the legacy Pin halves of the conversions and their undo, the
sidebar manager's re-delivery, the alert, and the browser migration's wait.

## The Pin facade

Step F2 of the cut F1, F2, B1, B2, P1, P2 (core `docs/m5-plan.md`, W9). Every Pin row that
the app reads or writes goes through one protocol, `PinStore`
(`Sources/LocalStorage/PinStore.swift`), with plain values: no `TabDataModel` and no model
context crosses it. Its one implementation is the legacy store (`LegacyPinStore`,
`Sources/LocalStorage/LegacyPinStore.swift`), reached through `LocalStore.pinStore`. It is a
seam, not a switch: step P2 points `pinStore` at the core's adapter without a caller
changing. `PinStore.swift` names neither SwiftData nor the core (`PinnedTabScope` moved into
it), so the hostless package and the harnesses compile it unchanged.

| Read | Legacy today | Core in P2 |
| --- | --- | --- |
| `pins(at:)`, `pinUpdates(at:)`: the Pins that a place (a window's Profile and Space) shows, `PinList` with the scope and `PinRecord` rows in order; a delivery carries the IDs that a scope application replaced in the place's owner | `pinnedTabs(profileId:spaceId:scope:)` on the main context; `pinnedTabsPublisher` and a re-read when a scope application settles | `PinsSnapshot` filtered by the place's owner at its scope; the remap of `ApplyPinScope` (decision B) |
| `record(id:)`: one row of the active scope | `getTab(by:)`, a Pin in the active scope | A lookup in the snapshot |
| `scopeState()`: the scope and a pending choice; `displayedScope` (`.profile` while unreadable), `owner(of:)` | The row's scope; the synced setting (`PinnedTabScopeMirror.key`) when it differs | `scope`, `pending.target` |
| `images(of:)`, and `PinRecord.favicon` in every list | The row's `favicon` | `ReadRowImages`, cached by the row's revision before a list is delivered |

`PinRecord` keeps the pane list of a split of three or four (`splitPaneIds`, decision A), the
layout, the last-seen time, the image, the icon the user picked on this device (`icon`, nil
for the page's favicon; since the merge of `461fd42d`), and two legacy-only members: the lineage (read only by
the legacy guest receipt's rebind) and the created date (the HTML export; open question E).
`PinList.units(of:)` groups the rows into units as the Library showed them.

| Write (`PinWrite`) | Legacy body today | Core in P2 |
| --- | --- | --- |
| `create` (one to four panes, layout, `after(anchor)` or `index`) | `moveOrCreatePinnedTabBody` per pane after the anchor, or `createPinnedTabBody` at the index; then the split link and layout, one transaction | `CreatePins` |
| `edit` (with a place, or exact for the agent API) | `updatePinnedTab(resolving:)`'s body; `updateActivePinnedTabBody` | `EditPin` |
| `delete` (each named row's whole unit) | `activePinnedTab(resolving:)` and `pinnedTransferUnit`, one transaction | `DeletePin` |
| `deletePanes` (the named rows; the rest of the unit stays split when two or more remain) | `removePinnedTab`'s or `removeActivePinnedTabBody`'s row, then the rest relinked or unlinked | `DeletePin` naming the pane |
| `move` (one unit inside an owner) | `moveOrCreatePinnedTabBody` per pane, chained, one transaction | `TransferPin`, same owner |
| `transfer` (between places) | `transferPinnedTabBody`; the new IDs in the answer's remap | `TransferPin` (`Created` answer) |
| `setSplit`, `clearSplit`, `setSplitLayout` | `updatePinnedSplitBody`, `clearPinnedSplitBody`, `updatePinnedSplitLayoutBody` | `SetPinSplit` |
| `markSeen`, `setImage` | what `updateLastSeen` and `updatePinnedTabFavicon` / `updateTabFavicon` did, Pins only | works `MarkRowSeen`, `SetRowImages` |
| `setIcon` (since the merge of `461fd42d`) | what `updatePinnedTabIcon(resolving:)` does: the row of the place's owner, the `icon` column, not published | None yet: a device-local member of the core's Pin row and its write, shaped like `MarkRowSeen` (core open point 52) |
| `changeScope`, `cancelScope` | the synced setting written, and written back unless it moved on | `ChangePinScope`, `CancelPinScope` |
| `applyScope` | `changePinnedTabScope`, which now answers the replaced IDs by owner | `ApplyPinScope` (the core's follower) |
| `importPins` (entries for a list of owners) | `createPinnedTabBody` per page with the planner's lineage, the pair linked, one transaction | `ImportPins` |
| `pinBookmark` (sidebar) | `create`, then the bookmark facade's `delete`: two writes, as before | `ConvertBookmarksToPins` |
| `convertBookmarksToPins` (Library) | `convertBookmarksToPinnedTabsBody`, one transaction, as before | `ConvertBookmarksToPins` |
| `saveAsBookmark` (sidebar) | the bookmark facade's `createBookmark` (the live favicon), then `deletePanes`: two writes, as before | `ConvertPinToBookmark` |
| `convertPinToBookmark` (Library) | `convertPinnedTabToBookmarkBody` with the minted bookmark ID, one transaction, as before | `ConvertPinToBookmark` |
| `spaceDeleted`, `spaceRebound` | `deleteSpaceOwnedRowsBody`, `retagSpaceRowsBody` (bookmark and Pin rows) | None: `DeleteSpace` and `RebindSpace` move the core's own rows |
| `profileDeleted`, `profileRemovedForPairingReset` | `deleteProfileRowCascadeBody`, `deleteProfileRowsForPairingResetBody` | None while Profiles stay legacy (core open point 43); `replaceLocalData` |

Every write is submitted synchronously and queued on the legacy FIFO writer at once
(`LocalStore.enqueueBackgroundWrite`), except `applyScope`, which keeps the legacy
migration's main-actor check for a running browser migration and is queued after one
main-actor hop; it is sent by the follower alone, which waits for its answer. A ticket
answers the created IDs at once and later the outcome, the replaced IDs (`remap`) and the
removed or moved IDs (`affected`). A body that dropped a write without an error is answered
as refused; a throw rolls the transaction back.

What F2 makes explicit, so that P2 changes no caller:

1. **IDs.** A creation's IDs come from the ticket, minted when the write is submitted
   (decision C); the sidebar pins, the split pin, the placeholders, the bookmark
   conversions and the agent API bind them in the same turn. The cross-window drop of a
   normal tab binds them after the answer, as it did. IDs that a write replaces arrive only
   in an answer: a transfer between owners and a scope application. Both reach the window
   in one place, `BrowserState.rebindPinIdentifiers` (the pinned records with their image
   writer, the live tabs, their Chromium custom values, the AI chat): the cross-window pin
   drop calls it with the transfer's answer; a scope application's remap comes with the
   delivery of its new rows, which waits while the application runs. A narrowing
   application copies one row to several owners, so the remap is kept by owner and each
   place gets its own owner's IDs. The lineage matching that guessed the new rows
   (`pinnedTabScopeSyncMatches` by variant and lineage, `rebindPinnedTabAfterScopeMigrationIfNeeded`)
   is gone; records are matched by ID after the rebind. The custom values that are cleared
   ("") are unchanged; every custom value that is set takes a ticket's or an answer's ID.
2. **Order.** Writes run in the order of submission. A creation and its split link are one
   `create` (the split pin, the bookmark split, the placeholders); a transfer's relink waits
   for its answer; the Library's deletions and moves wait for theirs before they detach live
   tabs; the migration runner waits for its import before the Space's lock goes.
3. **Pending scope.** The core refuses a Pin write while a scope choice is pending
   (`STALE_SCOPE`). The legacy store never refuses one: a write in that window lands in the
   row's scope, and a write that the application queues behind resolves its row by lineage
   (`activePinnedTab(resolving:)`). Every caller keeps today's handling of a refusal: the
   fire-and-forget sidebar, Split and agent writes drop it (the next delivery shows the
   store), the Library logs it, the cross-window drops throw it to their callers, the
   follower turns it back into the legacy error that it classifies, and the Space and
   Profile flows log it or fail as before. `PinWriteRefusal.staleScope` exists for P2.
4. **Unit or row.** `delete` takes each named row's whole unit; `deletePanes` takes the
   named rows. Each caller names what it did; the verdicts are in
   [the call-site list](phi-data-core-call-sites.md#pins-inventory-after-step-f2-2026-11-18).

Timing changes, none visible: a scope application's list delivery waits for its end and
comes with its remap (one transaction later); a split's move, its unpin and its pin are one
transaction instead of one per pane; the bookmark-to-Pin conversion submits the bookmark's
removal together with the Pin, before the live tab is rebound in the same turn; the
pin-to-bookmark conversion submits the Pins' removal right after the bookmark; a write that
fails part-way is rolled back instead of keeping what landed; the deleted rows of a unit are
not reindexed (the Library's deletion reindexed them; the order is the same); the
migration's Pins of one Space are one transaction instead of one per row. A pinned split
whose pane has no URL is refused whole instead of landing without that pane. The favicon
backfill no longer asks for a Pin's second page (a Pin has one page in the core; no Pin
created in the app has one).

Pin repair (decision H) stays behind the legacy implementation and is not in the facade:
`healDuplicatePinnedTabRows` at the store's open, `relineagePinnedTabThrowing` (only the
legacy engine calls it).

What still reads or writes Pin rows outside the facade: the unified omnibox's reader since the
merge of `461fd42d` (see "The merge of the Mac dev line at `461fd42d`"), the legacy engine's paths under
`Sources/Sync` and its change signal (`pinnedTabChangesPublisher`, subscribed only at the
engine's start), the follower's desired scope and the settings view's reads of the synced
setting (the legacy choice, which goes with the follower in P2), the repair above, the
backup's Profile ID remap (`AppController+UserDataBackup`, an offline rewrite of a restored
store before it opens; open point 17), the guest import and its receipt rebind (M6
reference, not called at sign-in) and the pairing-reset counts (the open-source build's
`#else` Space deletion is gone since the open-source slice). The legacy `LocalStore` entries stay for those, for the app-hosted
tests and as the M6 reference.

Tests: `PinFacadeTests` (hostless) drive the pure rules: the owner of a place at a scope,
the legacy owner columns, the units of a list, the index of a position, the remap by owner,
the ticket and the protocol's defaults; eight mutations, each caught. The legacy
implementation, the window's binding and rebind, the deliveries with a remap and every
routed call site are app-only and witnessed by nothing. The client builds and was never run.

## The core's Pin adapter (step P1, not wired)

Step P1 of the cut: the Pin facade's second implementation, over the core at ABI 1.35, in
the bookmark adapter's shape. `DataCorePinStore` (`Sources/DataCore/DataCorePinStore.swift`)
follows the mount's read model; its pure half (owners and scopes, rows to lists, the command
of each write, the answers, the remap rules, the icon seam, the omnibox's Pin candidates) is
`Sources/DataCore/DataCorePins.swift`. Since step P2 the app uses it ("The Pins family"); at P1 **nothing in the app used it**: `LocalStore.pinStore`
still answers `LegacyPinStore`, and nothing the user sees changes. Step P2 makes it the
account's (`AccountDataCore`, as `bookmarkStore`) with `LocalStore.defaultSpaceId`,
`canonicalFaviconURLString` and `AppLogWarn`.

| Read | Over the core |
| --- | --- |
| `pins(at:)`, `pinUpdates(at:)` | The Pins family (`PinsSnapshot`) as one list per owner in the core's order (index, then ID; `PinRecord.index` is the place in it), the place's owner at the family's scope (`PinOwner.of`). `default_space` is the facade's `default-space`. A list is delivered on subscription once the family and its images are loaded, then after each change of it |
| `PinRecord` | Title, URL, the partner of a pair, the panes of a split of three or four (`PinRow.panes`, pane order), the layout, the last seen, the creation date, the image. The lineage: none (the core's own; only the legacy guest receipt read it). The icon: none (below) |
| `scopeState()` | The family's scope and the target of a pending choice; nil while not loaded (`displayedScope` then shows `.profile`, as the legacy reader did while unreadable) |
| `record(id:)` | Any owner's Pin of the actual scope |
| `images(of:)`, `PinRecord.favicon` | `ReadRowImages`, the primary pane (a Pin has one image); the cache by row and revision of the bookmark adapter: a list is delivered when the images of its changed revisions are read |

| Write (`PinWrite`) | Core command | Answer |
| --- | --- | --- |
| `create` (one, a pair, a unit of three or four) | `CreatePins`: a pair as two entries that name each other `partner`, a unit as `panes` (`AccountSession.splitPins`), the layout on every entry; the position translated with `PinList.index(for:)` | The IDs planned at submission under one operation (decision C); an anchor that the list does not hold is `notFound` at once |
| `edit` | `EditPin` (title, URL as typed text) | |
| `delete` | `DeletePin` of each named row's unit, one command per unit | `affected`: the units' IDs |
| `deletePanes` | `DeletePin(only_this_pane)` for each named row | `affected`: the named rows |
| `move` | `TransferPin` inside the owner, index without the moving rows | |
| `transfer` | `TransferPin`; `partner_hint` for a pair only | Across owners: `remap` keyed by the target owner, the source unit in grid order zipped with the created IDs; `affected`: the source unit |
| `setSplit`, `setSplitLayout`, `clearSplit` | `SetPinSplit`: `partner` for a pair, `panes` for three or four, `unsplit` once for each unit; the layout `set` | |
| `markSeen`, `setImage` | Works `MarkRowSeen`, `SetRowImages` (pane 0, the app's canonical page match, then the row's exact URL) | As the bookmark adapter |
| `changeScope`, `cancelScope` | `ChangePinScope` from the family's scope; `CancelPinScope` of the pending choice (none pending: `notFound`) | The core's follower applies a choice by itself |
| `applyScope` | `ApplyPinScope` of the pending choice of that scope, made first with `ChangePinScope` (with the preferred Profile and Space) when none is pending; then `ReadPinIdChanges` of its operation | `remap` by owner; when the follower applied the choice first (the command answers `STALE_SCOPE` and the family shows the scope), taken, and the new IDs come with the lists from the follower's event |
| `importPins` | `ImportPins` once for every owner, so the copies of an entry share a lineage | The core's planned IDs reordered to the facade's order (owner by owner, each entry's first page then its second); `skipped` from the answer |
| `pinBookmark`, `convertBookmarksToPins` | `ConvertBookmarksToPins` with each bookmark's statement from its row (`conversionStatement`: second pane and panes 3 and 4); more than 2,000 new Pins refused before sending | The Pins' planned IDs |
| `saveAsBookmark`, `convertPinToBookmark` | `ConvertPinToBookmark`; the sidebar's live image is written on the new bookmark after it (`SetRowImages`) | The bookmark's planned ID; `affected`: the unit read at submission |
| `spaceDeleted`, `spaceRebound`, `profileDeleted`, `profileRemovedForPairingReset` | None: `DeleteSpace` deletes a Space's Pins, `RebindSpace` moves its Space-scope Pins, an absent Profile keeps its Pins (unavailable; its deletion is R5), the pairing reset is `ReplaceLocalData` | Taken, nothing sent |
| `setIcon` | Since P2 part 2 the work `setPinIcon` (ABI 1.37) of a Pin that the place shows; `"default"` resets (none) | A Pin that the place does not show: `notFound` before sending; the core's refusal by its code; an invalid value `failed` |

The rules of the bookmark adapter hold: writes run in the order of submission, each after the
answer of the one before; a write decided from the lists waits until the model shows the
write before it and goes through the read model's write path, checked against the Pins
family's revision; a write that changed the store is answered once the lists show it; a
refused structural write delivers the lists again (not a mark of the last seen or an image).
A creation is planned from the delivered lists (it needs the scope generation), on the main
queue; it is sent after a pending choice settled, built again from the model when that plans
the same IDs, else as it was planned (a creation whose owner a scope application changed in
between is then refused).

**A pending scope choice** (the coordinator's decision): the core answers `STALE_SCOPE` to
every Pin write until the choice is applied or cancelled. The adapter waits for the choice to
settle, at most two seconds (`scopeWait`), and sends the write once more; still refused, the
write answers `staleScope` and the caller's existing refusal path runs (the sidebar, Split and
agent writes drop it and the next delivery shows the store, the Library logs it, the
cross-window drops throw it, the follower's caller classifies it). A creation waits before it
is sent, since its one operation cannot be sent again. The core's follower normally applies a
choice at once, so the wait is short; a widening whose copies differ in device-local data can
stay pending today, and then every Pin write of the app is refused after two seconds until the
user cancels the choice. The owner's decision of 2026-11-19 (a widening merges such copies by
itself, as the legacy client) is a later core slice and removes the common causes.

**New IDs of a scope conversion** (decision B): the first lists of a new scope generation
wait, at most two seconds (`remapWait`), for the conversion's IDs, from the answer of the
adapter's own `ApplyPinScope` (`ReadPinIdChanges` of its operation) or from the core's
`PinScopeApplied` event (`AccountSession.onPinScopeApplied`, then `ReadPinIdChanges` of the
event's operation), and come with them as `PinDelivery.remap` of the place's owner. When
neither came (an application that an earlier mount announced, or an event that came late),
each subscriber rebinds by URL as the ABI 1.35 host note says (`DataCorePinRebind.byURL`): an
ID of its earlier list that the new list lacks takes the first Pin of the new list with the
same URL that no other ID took, and is dropped otherwise. A marked place in
`DataCorePinMirror.deliver` takes the store's last conversion operation, which the core plans
to read at ABI 1.36, at a mount's first lists.

What has no counterpart in the core, or differs:

| Item | State |
| --- | --- |
| The Pin icon (`PinRecord.icon`, `PinWrite.setIcon`, since the merge of `461fd42d`) | Carried since P2 part 2 (ABI 1.37, "The Pins family"); at P1 it had no member (core open point 52 (b)) |
| Pin repair (`healDuplicatePinnedTabRows` at the store's open, `relineagePinnedTabThrowing`) | Dropped at P2 (decision H); the core's own repair gates answer `failed` with their code |
| The lineage (`PinRecord.lineageId`) | None delivered; only the legacy guest receipt's rebind reads it (not called) |
| The desired scope in the synced setting (`PinnedTabScopeMirror`) and the temporary follower | The core holds the choice and follows it; P2 removes the setting's reads and the app's follower |
| `importPins` | The core skips an entry whose first page it refuses for every owner (the legacy store wrote its second page alone) and mints its own lineages; a skipped entry's planned IDs name no Pin |
| `pinBookmark`, `saveAsBookmark` | The core builds the Pins from the bookmark row, and the bookmark from the Pin rows, as the Library's legacy conversions did; the sidebar's own content (the live tab's title) is not used, its live image is written after |
| Several rows in one `delete`, `deletePanes` or `clearSplit` | One command for each unit or row, not one transaction |
| URLs | Taken as typed text (`UrlInput.user_text`), which the core normalizes; the legacy store took the text as it was |
| More than 2,000 Pins in one conversion | Refused before sending (`notFound`); the legacy conversion had no bound |
| Cold start (decision G) | P2 adds the Pins family to `DataCoreColdStart.families`: a fifth read inside the 500 ms (about one row per Pin; not measured), so the list is known at bind; the adapter still delivers a list only after its images are read, so P2 decides whether the first list of a launch is delivered before its images. Until the family is loaded: `scopeState()` nil, empty lists, no delivery, every write `storeUnavailable` |

**The omnibox's Pin half** (built here, wired in P2): `DataCorePinSearchSource`, a
lock-protected copy of every owner's Pins with the scope, replaced at each delivery of the
adapter's lists (`DataCorePinStore.forests`), with an epoch that advances at each replacement,
as `OmniboxBookmarkSource` is for the bookmarks. `read(place)` answers the epoch, the scope and
the place's candidates: each unit once, by its first member in sidebar order, with its panes in
that order and the latest last seen, as the legacy reader offered them; nil while not loaded.

Tests: `PinAdapterTests` on real sessions in temporary directories and `PinAdapterRuleTests`
for the pure rules; the mutations and results are in core `docs/testing.md` ("M5: Mac, the
core's Pin adapter, step P1"). Witnessed by nothing: the adapter's own `ApplyPinScope` that
converts (the core's follower applies a requested choice at once, so a test reaches only the
branch where the follower came first), the URL rule inside a delivery (the event always came
in time; the rule itself is witnessed), and a creation whose owner a scope application
changed between its submission and its sending.

## The Pins family

Step P2, part 1 (2026-11-19): the Pins family moves to the core, its readers and writers
together. Since this part nothing reachable on the branch reads or writes a Pin row of the
legacy store; the open-source build does the same since the open-source slice ("The open-source build"). Every call site
is in [the call-site list](phi-data-core-call-sites.md#pins-after-step-p2-2026-11-19). Built,
never run; what the user sees was read from the code. Part 2 of P2 (2026-11-20) carries
the Pin icon (ABI 1.37) and adopts ABI 1.36 in the Profiles ("R3: the app's side of following
the device", "R6: the legacy Profile rows").

| Concern | Rule |
| --- | --- |
| The seam | `LocalStore.pinStore` answers `account.dataCore.pinStore`, one `DataCorePinStore` per account made with its `AccountDataCore` and following `readModels`, the guest's as an account's, in every build since the open-source slice (`LegacyPinStore` is deleted). No caller changed. The adapter is the one of step P1 ("The core's Pin adapter") with the additions below |
| Cold start (decision G) | The Pins family is read inside the bounded wait (`DataCoreColdStart.families`). Before its first delivery the adapter answers `pins(at:)`, `scopeState()` and `record(id:)` from the model's family as it stands, without images, so a window that a restore builds at bind matches its Pins and its tabs bound to Pins at once; the first delivery goes out before the images are read and the images follow with the next one (the coordinator asked for the restored tabs to reattach at bind; a list without images shows the Pins with their placeholder icon for the time of one image read). Without the family (a missed deadline, no mount): empty lists, `displayedScope` `.profile`, no delivery, every write `storeUnavailable` |
| The remap (decision B) | The deliveries carry the new IDs of a scope conversion by owner, from the adapter's `ApplyPinScope`, from the core's `PinScopeApplied` event, or else by the URL rule; `BrowserState.rebindPinIdentifiers` stays the one place that rebinds the live tabs, their Chromium custom values and the AI chat. At a mount's first list the adapter reads the store's last completed conversion (`lastPinScopeConversion()`, ABI 1.36) and delivers its new IDs for the old IDs that the list no longer holds, for a host that missed the event of an earlier mount; an ID still in the list is not touched |
| Conversions with bookmarks | The core's single commands (`ConvertBookmarksToPins`, `ConvertPinToBookmark`) through the Pin adapter; the interim two writes of B2 (decision F) and `LocalStore.enqueueBackgroundWrite(after:proceeds:)` are gone |
| Scope choice | Settings sends `ChangePinScope` and `CancelPinScope` through the facade; the core's follower applies a choice by itself. The picker shows the core's scope, or a pending choice with the note "This change hasn’t been applied. Pinned tabs can’t be changed until it is applied or canceled." and a "Cancel Change" button (`SpacesSettingsView`, two new catalog entries). The app's temporary follower (`followPinnedTabScopeNow`, step 2a) and every read of `PinnedTabScopeMirror` are reached only by the legacy engine, which is not built (the follower helpers and the Settings reads are deleted with the open-source slice) |
| A pending choice | Every Pin write waits for the choice at most two seconds, is sent once more, and is then refused `staleScope` (the coordinator's decision): the sidebar, Split and agent writes drop it and the next delivery shows the core, the Library logs it, the cross-window drops throw it. A widening whose copies differ stays pending today; the owner decided on 2026-11-19 that copies that differ only in device data (place, override title, last seen and the like) are merged by the core and copies that differ in split layout or members stay separate, as in the legacy client; that core slice is not built, so today any difference between copies at different places keeps the widening pending until the user cancels it in Settings |
| Space deletion and rebind | The core's `DeleteSpace` and `RebindSpace` own the Space's Pins; `SpaceManager` no longer sends `spaceDeleted` or `spaceRebound` |
| Browser migration | One `importPins` for each Profile with every Space of the run that holds the Profile's entries, after all Spaces exist, under every Space's import lock, so that the copies of an entry share a lineage and a later widening merges them, as the legacy lineage did; Spaces whose entries differ get one import each |
| Omnibox | The Pin half reads `OmniboxPinSource` (all builds; on this branch a view of `DataCorePinSearchSource`, replaced at each delivery), with the core's scope; with both copies `readOmniboxSnapshot` reads no legacy row, and a Pin selection is validated against the copy in the job and again right before the dispatch, as a bookmark. What is left of the store in it: the admitted job on the writer's queue and the writer's epoch, which still advances with every legacy write job and is summed with the two copies' epochs |
| The interim Space lookup | Removed (`LegacySpaceFacts`, `LocalStore.spaceFacts`, `AccountDataCore.spaceFacts`, `DataCoreSpaceRows.facts`): the legacy bookmark and Pin code reads its Space rows again, and nothing reaches it |
| Pin repair (decision H) | No build runs it since the open-source slice (`healDuplicatePinnedTabRows` is deleted; its body stays for the app-hosted tests); `relineagePinnedTabThrowing` only from the legacy engine |
| The Pin icon (part 2) | The row's `customIcon` (ABI 1.37; none is the page's image) is `PinRecord.icon` (`DataCorePinIcons.icon(of:)`). `setIcon` is the core's `setPinIcon`: device-local, no operation, no stamp, nothing published; the facade's `"default"` resets it (`DataCorePinIcons.stored`). The adapter's write rules hold: a Pin that the place's delivered model does not show is refused `notFound` before sending; a set is answered once the lists show it; `unchanged` at once; a refusal (the core's: no such Pin, a pending scope choice, a Pin not shown in the actual scope, an unavailable owner, a pending repair; an invalid value, which the core throws as an invalid argument) delivers the lists again, so the sidebar's optimistic icon goes back to the store's. Each member of a split has its own icon; a transfer and a scope copy keep it, the conversions with bookmarks and the import write none (the core's rules). The seam's `carried` flag and its refusal with a note are gone |
| A stale ID after a remap | The core resolves none (it refuses a Pin that is not shown). The legacy store's `setIcon` resolved a stale ID by lineage (`activePinnedTab(resolving:)`) because its window could keep an old ID after a conversion. Here the sidebar names the Pin by `guidInLocalDB` of its record, which `BrowserState.rebindPinIdentifiers` rebinds with the delivery that carries the remap; the adapter delivers the first lists of a new scope generation only with their remap (or after the URL rule), so a window never shows the new scope's Pins under old IDs. The legacy resolution is not needed for that. What remains: a pick made in the short time between the core's conversion and the delivery of its remap names the old ID; the adapter refuses it (`notFound`, the place no longer shows it), the lists are delivered again and the icon that the user picked springs back to the stored one, with no message; the user picks it again. Not witnessed (the timing cannot be held in a hostless test without the window) |

What the user sees differently on this branch since P2 (read from the code, not seen on a
screen): the Pins are the store's of the signed-in account or of the guest; nothing syncs;
custom Pin icons are kept on this device only (since part 2; they never synced on this branch); a scope change applies at once, and a widening whose copies
differ stays pending with a note and a cancel in Settings while every Pin write is refused
after two seconds; Pin URLs are normalized as typed text; several rows in one deletion are
one command each; a conversion of more than 2,000 Pins is refused; an imported entry whose
first page is refused is skipped for every owner.

Witnesses: `PinAdapterTests` (P1's, and `testALaterMountReadsAtOnceAndRebindsTheLastConversion`),
the omnibox store harness (`corePins`) and the omnibox adapter harness (the refresh after a
Pin replacement); results in core `docs/testing.md` ("M5: Mac, the Pins family switched,
step P2, part 1"). Witnessed by nothing: the app's call sites, the wiring in `AccountDataCore`
and `Account`, Settings, the migration runner's one import, the first delivery before the
images, and the Space flows without their Pin halves.

### Part 2 (2026-11-20)

The Pin icon is carried (ABI 1.37, the rows above), the app opens each mount with
`open(_:onEffect:)` and asks the bound store to follow Chromium's list (ABI 1.36, "R3: the
app's side of following the device"), and step R6 ends the legacy `ProfileModel` writes that
only the legacy bookmark and Pin code needed ("R6: the legacy Profile rows"). What the user
sees differently since part 1: a custom Pin icon is kept again, on this device (each member of
a split has its own; a transfer and a scope copy keep it; a conversion with a bookmark drops
it); a picked icon that the store refuses springs back without a message; a Profile that
Chromium adds or removes is shown or hidden at once instead of at the store's next Profile
work or mount, and right after a mount instead of about ten seconds later.

Witnesses: `testPinIconRoundTrip` (no longer skipped: set, unchanged, a member of a split,
the reset, another place and an invalid value refused), the rule that an icon refusal
delivers the lists again, and `testAtTheNextMountTheStoreFollowsTheDevice` opening through
the app's relay (asserts the follow under three seconds); mutations and results in core
`docs/testing.md` ("M5: Mac, the Pin icon, ABI 1.36 adopted and step R6, P2 part 2").
Witnessed by nothing: `AccountDataCore`'s use of the relay (the test builds the same relay
the same way), `ProfileManager`'s asks and their logging, the sidebar's springing back, and
the backup export's names.

### ABI 1.38: merging copies during a widening

Since the pin at core `944950b` (ABI 1.38) a widening of the Pin scope merges copies of one
Pin that differ only in data of this device (place, icon, last seen), and copies whose content,
split layout or split members differ stay separate Pins. The changed promise of the ID changes
(`pinIDChanges(operation:)`, the `PinScopeApplied` event and `lastPinScopeConversion`) was
checked against the adapter and the window:

| Promise | Adapter and window |
| --- | --- |
| Several old IDs of one owner name one new ID, although the copies differed in device data | `DataCorePinAnswers.remap` keys the map by old ID, so many-to-one is kept; each window rebinds only the records and live tabs that it holds (`BrowserState.rebindPinIdentifiers`), and a window held one copy (copies of one lineage come from different owners). Witness: `testAWideningMergesCopiesThatDifferInPlaceAndIconAndRemapsBothToOnePin` (the default Space's and Work's deliveries each carry their own old ID to the merged Pin; the merged Pin keeps one copy's place and icon together) |
| The new ID can be an ID the store held before (a widening that returns to a scope takes the earlier Pin's row back) | Nothing assumes a new ID is fresh: the map is applied by old ID, the first list of a mount filters only old IDs that the list still holds, and the URL rule rebinds an absent ID to a present row. The window held no record with that ID (the earlier narrowing rebound it away). Not witnessed: it needs synced copies (a cursor that claims the backup), which a hostless store does not have |
| A member of a split can be left without its split | The forest builds units from the rows' panes, so a member without a split is delivered as a single Pin; the window takes the list as it takes any change of a split. Witness: `testAWideningLeavesAMemberWhoseCopiesDifferWithoutItsSplit` (a unit of three whose third member differs in Work: the other members merge and keep their unit with one copy of the third member; the other copy is a Pin without a split; pairs whose second pane differs stay two pairs, since the partner is part of the merge key) |

No code of the adapter changed for the promise. A write during a pending choice: since 1.38 no
state that host commands reach in one store leaves a choice pending (a widening of copies that
differ in device data merges; the core's `OccupiedIdentity` needs a second replica; `Alias`
needs imported legacy rows, and a test cannot write them, because the mount refuses an edited
store with `RECOVERY_REQUIRED`). The adapter's rule (wait for the choice, send once more, the
second answer stands) moved into `DataCorePinStore.sentOnceMoreAfterAScopeChoice` unchanged
and is witnessed there with scripted answers; the core's real `STALE_SCOPE` during a pending
choice is witnessed by nothing at this pin.

## The merge of the Mac dev line at `461fd42d`

On 2026-11-19 this branch merged the Mac dev line at `461fd42d` (49 commits after the
merge base `574c20c4`; "sync split views of three or four panes and split orientation",
#362). The rules of this page hold after it: the families in the core (Spaces, Space
themes, URL rules, the ten synced settings, Profiles: creation, rename, availability) read
and write only the core; bookmark code goes through the bookmark facade and Pin code
through the Pin facade; the legacy sync engine is not started; the open-source build kept
its legacy paths under `#else` (until the open-source slice); nothing is written to both stores. What dev brought and
what this branch does with it (choices of the implementer, not the owner's):

| Dev change | On this branch |
| --- | --- |
| Wire sync of wider splits and split orientation (`461fd42d`): `PhiBookmarkEntity.split_extra_panes` 16 and `split_layout` 17, `PhiPinTabEntity.split_pane_uuids` 14 and `split_layout` 15, with the legacy engine's encoding, merge, landing (`applyPinSplitPanesBody`, `applyPinSplitLayoutBody`, `updateBookmarkBody(layout:)`) and publication | Merged as legacy engine code that does not run: its only callers are the engine's landing and projection (`applyPinSyncBatchThrowing` and the bookmark batch through `PhiPinnedTabLocalAccess` and `PhiBookmarkLocalAccess`, reached only from `PhiSyncEngine`), and nothing builds the engine (`buildPhiSyncEngine` has no caller). It stays as the M6 reference and as the reference for the core's slice of these fields (core open point 52) |
| A window's own pinned-split writes held as in flight (`pinnedSplitWritesInFlight`, `461fd42d`): the open split wins only while its own write is in flight; otherwise it follows the store and adopts a landed orientation | Kept. The marks follow every membership write of the window, which on this branch is a Pin facade write: `persistPinnedSplit` (`setSplit`), `updatePinnedSplitLayout` (`setSplitLayout`, layout only), and every facade write that links a unit (`create` of a unit, `pinBookmark`, the `deletePanes` that relinks the rest), through `patchPinnedSplitInMemory`. Dev marked the same writes through its legacy `persistPinnedSplit` |
| One entry for a tab's binding (`setBinding`, `5e90e343`) | The branch's binding sites use it: `rebindPinIdentifiers` (live tabs), `bindNewPinIdentifier`, the unpin of an open Pin, the bookmark-to-Pin conversion |
| A tab with a stale binding is pinned as a new record (`de19a7e4`) | Already so: the facade's `create` makes a row from the tab's content, never from its binding |
| Custom icons for pinned tabs (`91740002`): the local `icon` column, not synced | Through the Pin facade: `PinRecord.icon`, `PinWrite.setIcon` (the legacy body of `updatePinnedTabIcon(resolving:)`), `Tab(pin:)` takes the icon. The legacy implementation keeps dev's behaviour, the scope copies included. Gap: the core's Pin rows have no icon (core open point 52) |
| A new synced setting, `newTabsAtTop` (`5590a1d1`), in `SyncableSettings` | Since N1 (core ABI 1.41) the eleventh of `DataCoreSettings.keys`: it follows the account like the other ten ("The eleventh setting (N1)") |
| The unified omnibox (`92ba12c5`, `df77cf4a`, `13f47f02`): Chromium ranks Pins and bookmarks that `OmniboxNativeSnapshotReader` reads from the legacy store | Left reading the legacy store, where Pins and bookmarks still live (below). Its last-seen writes go through the facades (`markSeen` of the Pin or the bookmark facade by the entity's kind). Every facade write (`LocalStore.enqueueBackgroundWrite`) tells the omnibox that the store will change and advances its epoch, as dev's writer jobs do, so a facade write invalidates its snapshot |
| Windows on a Profile that no Space uses are closed (`b0b3cd4c`), with the Spaces known for a window's attribution (`spacesKnownForWindowAttribution`) | The known Spaces come from the bound store's read model (`storeSpaces(of:)`), not from the legacy `getAllSpaces()` that dev reads |
| In-place rename in Settings (`5e8905b4`) | Kept: the Profiles list shows `shownProfiles` (also for the arrow keys), a new Profile goes through `addProfile` and the rename through `renameLocalProfile`; the Space rename goes through `SpaceManager.renameSpace`, the core's path |
| New-Profile prompt (`ProfileNameFieldValidator.presentCreate`) | Kept; the menu, the create-Space panel and Settings create through `addProfile` |

The omnibox reader's contract, and why it is not moved now: its reads and its selection
run as admitted jobs on the legacy store's writer FIFO, in the writer's context and never on
the main thread; the selection revalidates the chosen entity against the persisted rows in
that same job and then dispatches on the main actor; every write job advances an epoch
that a query and a selection compare. The facades have no read of that kind (a read
admitted on the writer with a revision, and a revalidation joined to the dispatch), so
routing it through them is not a small change that keeps the contract. B2 and P2 must
move it (`LocalStore+Omnibox.swift`, `OmniboxNativeSearchSnapshot.swift`, and its caller
`OmniboxNativeSearchAdapter.swift`) to the core's rows, with the read model's revision of
Pins and bookmarks as the epoch. B2 moved the bookmark half to a copy of the core's
delivered bookmarks with an epoch of its own (`OmniboxBookmarkSource`, "The Bookmarks
family", "The omnibox"); the Pins wait for P2.

What a user of the branch sees differently after the merge, besides dev's own changes:
the "Open new tabs at top" setting follows the account like the other ten since N1; a Pin's custom icon and the omnibox work as on dev, on the legacy
rows; nothing of wider splits syncs, as nothing syncs on this branch.

Witness: dev's harness of the omnibox's store path (`build-scripts/test-omnibox-local-store.sh`,
which compiles the writer methods extracted from `LocalStore.swift`) has one more case on
this branch: a facade write, taken or thrown, posts the change notice at submission and
advances the epoch (two mutations, each caught). Limits: built, never run. The other routed
sites are app code and are witnessed by nothing. The legacy engine's new code was traced to
have no live caller, not run.

## The merge of the Mac dev line at `d19373f7`

On 2026-12-08 this branch merged the Mac dev line at `d19373f7` (310 commits after the
previous merge at `461fd42d`, 275 of them not merges). The rules of this page hold after
it: the families in the core read and write only the core; bookmark code goes through the
bookmark facade and Pin code through the Pin facade; the legacy sync engine and key layer
stay removed; nothing is written to both stores. Dev's work outside sync was taken as dev
has it. Where dev's new code wrote a moved family through the legacy store, it was moved
to the facades, the read model or the core's commands (the sites: "The merge of the dev
line at `d19373f7`" in [the call-site page](phi-data-core-call-sites.md)). What dev
brought and what this branch does with it (choices of the implementer, not the owner's):

| Dev change | On this branch |
| --- | --- |
| Undo and Redo per window of tab, Pin, bookmark and Space gestures (`6d0f48c1`, `cc6bc6f5`, `4beb6472`, `280b18cf`; [Space Undo](space-undo.md)) | Kept, with every store write of the commands moved to the facades: a deleted bookmark or folder is made again with the facade's `createBookmark` or `createFolder`, a Pin with the Pin facade's `create`, a move with `move` or `moveToSpace`. The facade answers the new row's ID when the write is submitted, and the history maps the old ID to it, as dev's history does for a recreated tab. Dev's recording beside each gesture follows the branch's facade write, with the IDs that the write answered |
| Undo of a deleted Space (`SpaceDeletionUndoCommand`) | Kept. The snapshot reads the Space's Pins (`pinStore.pins(at:)`, only at the Space scope) and bookmarks (`bookmarkStore.tree(of:)`) from the facades, and its theme from the core's theme state (`coreSpaceThemes`). Undo makes the Space through `createSpaceReadyForContent(afterSpaceId:)`, which waits until the core holds it, sets the theme through the core's theme commands, and then makes the Pins and bookmarks through the facades. The core makes the Space's bookmark root |
| Replace the saved address of a bookmark or Pin with the open page's, optionally with its title (`68ff87a9`) | Kept. Dev checked the expected values and wrote them in one legacy transaction; here the check reads the facade's record on the main actor and the write is the facade's `edit`, awaited. A refused write makes the Undo entry invalid, as a failed check does on dev |
| The native History page with Auto Archive and Archived Tabs (`52a6f6e2`; [Tab archive](architecture/tab-archive.md)) | The History page is kept as dev has it. The tab archive's three models are new rows of the legacy store (schema V15), device-local and not synced; the core has no place for them. The archive reads its Spaces from the core's read model. Until 2026-12-15 the legacy-format shell refused every write once the core had claimed the account, so Auto Archive could not be turned on there. Since then the shell is the host's device-local store of these rows (the owner's decision of 2026-12-03, option (b)) and keeps their writes, and an import carries the legacy store's rows into it ("The tab archives after an import") |
| Agent-only Profiles hidden from the user's lists (`80c25622`, `0ce782af`) | Kept. An agent-only Profile is made on the device (`createProfile(agentOnly:)`); a user's Profile still goes through `addProfile`. The device-only mark that the app gives the core ("Device-only Profiles") now follows `isAgentProfile`, which covers every agent Profile, instead of the fallback Profile alone (`isAgentFallbackProfile`, which dev removed) |
| A palette of three analogous colours (`ThemePalette.Harmony.analogousThree`, `d8af0a95`) | The Mac reads and writes the full versioned palette alongside the compact harmony. It restores three analogous colours, opacity and preset tuning. At first mount, ABI 1.65 recovers the versioned palette for an imported Space still at its import revision. Spaces already edited keep their stored appearance |
| The key layer's start-over requests, their journal and approval, the verification code before a Mac joins, the device naming from the phi key, the device epoch (about 40 commits) | The legacy code is not taken: the legacy key layer and sync engine are removed on this branch and the views that showed them are deleted. The behaviour is the branch's own through the core, built against the development line at `3d5863f2`, and `dev` changed none of it after that commit (its fourteen later commits are interface work): "The join by approval, the asking Mac" and "Starting sync over", which names what is not built (the app-wide "Was that you?" alert); the device names come from the core's key state (the pin of `9e8d36a`) |
| The shared Keychain item that Athena reads (`478009f8`, `01ea5d03`, `9b1ca95a`) and its removal at account deletion | **Not carried.** It is published by the legacy sync layer. On this branch Athena finds no item. Carrying it needs a source of the device identity and setup state from the core, which is a core or owner decision |
| Sync telemetry: launch calls on the main thread (`812441bc`, `e8968d4e`, `a9c5b42c`, `fc1ab7d3`), Spaces hidden by sync left out of the counts (`6f8a8f18`, `cb072a23`, `f84812c6`) | The thread fixes went with the removed legacy files; the branch's `DataCoreLaunchAnalytics` takes no lock. The Profile and Space snapshot reports are kept; the hidden set is not, as the read model lists only the Spaces the account shows (`userSpaceCountForAnalytics`, `PhiChromiumCoordinator.initApplication`) |
| A legacy store whose schema matches no shipped version is moved aside and reopened empty (`fd93aae4`) | Kept. Its alert names Spaces, pinned tabs and bookmarks, which on this branch are in the core once it holds the account; the text is left as dev has it |
| No crash at launch when a bookmark's parent is gone (`d2f8b356`, `BookmarkParentResolver`) | Not taken: the code it fixed, the sidebar's mapping of legacy bookmark rows, is replaced on this branch by the mapping of the core's bookmark tree, which reads no SwiftData row |
| The Chromium bridge header (about 400 lines: native History, MV2, window close records, commands) | Taken as dev has it. The local `Phi Framework` (built on 2026-11-19) has none of the 30 new methods. The app builds, but a path that calls one fails at run time until the framework is rebuilt from a Chromium with dev's bridge |
| `Localizable.xcstrings`, `project.pbxproj` | Merged by key and by object: every file dev added is in its targets, the files of the removed legacy layers stay out, the pin check build phase and the `PhiDataCore` product stay. The strings of the deleted sync views that dev added (19 keys) are left out |

Tests. Tests of the removed layers stay removed, and dev's tests of them are not taken:
`Tests/PhiBrowserTests/Sync/Keys` and `Sync/Phi` (24 files), the harnesses `SyncDevices`,
`SyncInvalidation`, `SyncJoin`, `SyncKeyState`, `SyncPairing` (two fixtures),
`SyncSharedDevice`, `SyncUnlockRetry` with `build-scripts/test-sync-join.sh`,
`test-sync-key-state.sh` and `test-sync-shared-device.sh`, and
`LocalStoreURLRuleThrowingTests` (URL rules are in the core). Dev's change to
`SpaceStoreLifetimeTests` is not taken: the test it changed reads legacy Spaces and URL
rules and was removed on this branch. Dev's tests of kept behaviour that seed moved families
now seed the core (`CoreBackedStore`): `SpaceUndoBookmarkTests`, `TabArchiveTests`,
`SidebarOutlineLayoutFuzzTests`, `BrowserStateBookmarkLayoutTests`,
`BrowserStatePinnedTabEditCrossSpaceTests`, `SpaceSwipeTransitionTests`. Dev's other new
tests (Undo of Pins, splits, tab groups, reorders and history, window close routing, the
sidebar) are taken unchanged; they build but were not run, and those that write a moved
family through a legacy `LocalStore` may fail at run time.

| Count | Before | After |
| --- | --- | --- |
| Hostless suite (`build-scripts/test-data-core-adapter.sh`) | 332 tests, 0 failures | 332 tests, 0 failures (dev changed nothing it covers) |
| Test functions of the app's test target (`Tests/PhiBrowserTests`) | 4075 | 4598 (dev has 6383; the difference is mostly the legacy sync and key layer tests) |
| `build-for-testing`, both configurations | Succeeded | Succeeded |
| Call-site gate | 646 files, 69 allowlisted hits, 0 violations | 701 files, 94 allowlisted hits, 0 violations |

The harnesses in `build-scripts` after the merge: twelve pass (`test-agent-avatar`,
`test-im-channels`, `test-native-tab-order`, the six `test-omnibox-*`, `test-sidebar-media`,
`test-sidebar-native-menu`, `test-sync-profile-pause`). Five fail, each the same way on dev's
own tree at `d19373f7`: `test-native-history` (the harness does not compile: seven errors in
`Tests/NativeHistory/main.swift`), `test-shortcuts` (dev's `ShortcutInventoryTests` names types
the harness does not compile; it passed with 34 tests before the merge),
`test-time-machine-directory-enumeration` (a bus error under `libgmalloc`),
`test-page-screenshots` (148 tests, one failure, also before the merge) and `test-sidebar-footer`
(does not compile, also before the merge). `test-sidebar-media-ui` was not run: it needs a
server on `127.0.0.1:8766`.

## The merge of the Mac dev line at `f7025995`

On 2026-12-10 this branch merged the Mac dev line at `f7025995` (19 commits after the
previous merge at `d19373f7`, 17 of them not merges). The rules of this page hold after it, as
after the merge before. The choices below are the coordinator's, given to the implementer with
the merge; how they are realised is the implementer's.

| Dev change | On this branch |
| --- | --- |
| The data core import check (`55e63040`, `f7025995`): official builds of dev export the live legacy store and run the core's import in a temporary directory, then report an analytics event | (The cutover removed the check on 2026-12-27; what follows was so until then.) **Not compiled in any configuration.** This branch imports the legacy store for real at the bind ("The import of legacy data"), so the check would repeat it and report from builds of another kind. Dev's files stay in the tree byte for byte (`Sources/DataCore/ImportCheck`, `Tests/DataCoreImportCheck`, `build-scripts/test-data-core-import-check.sh`, `scripts/check_data_core_import_check_debug_only.py`, the two pin input lists, the `#if PHI_DATA_CORE_IMPORT_CHECK` start in `AppController`), so that later merges of dev stay quiet. `Configs/Shared.xcconfig` pins `PHI_DATA_CORE_IMPORT_CHECK_ENABLED = NO` for every configuration, where dev derives it from `PHI_DATA_CORE_IMPORT_CHECK`; `Release.xcconfig` and `Release-Canary.xcconfig` keep dev's `PHI_DATA_CORE_IMPORT_CHECK = YES`, which then changes nothing, and so does the same setting on the command line. The exclusion list for `NO` names `DataCoreImportCheck*.swift` only: dev also excludes `DataCoreLegacyExport.swift`, which this branch's import uses |
| The conditional `PhiDataCore` package of dev's `PackageCollection/Package.swift` (named only when the build's environment holds `PHI_DATA_CORE_IMPORT_CHECK=YES`) | Not taken: the manifest names the package for every build, as before ("Dependency") |
| Dev's pin check build phase (it checks only in builds with the check, reads its inputs from `scripts/data-core-pin-inputs-YES.xcfilelist` or the empty `-NO` list, and compares `DataCoreImportCheck.pinnedCoreRevision` with the pin) | Not taken: the branch's phase (same object in the project) runs in every build with its own inputs and checks the pin only. The two input lists are in the tree and named by nothing. `DataCoreImportCheck.pinnedCoreRevision` names dev's core `v0.2.0`; nothing here compares it |
| Dev's pin `v0.2.0` and its copies of `scripts/check_phi_data_core.py`, `scripts/download_phi_data_core.sh` and their two tests | The branch's: the pin stays `v0.4.0`. The branch's four scripts were dev's plus `source_only` pins (`--pin-source`); `PHI_DATA_CORE_DIR` and the asset record were on both. Nothing of dev's is lost |
| Dev's copy of `Sources/DataCore/LegacyExport/DataCoreLegacyExport.swift` (the same row filter, a linear chunking) | Taken as dev has it, byte for byte: it differed from the branch's only in comments and in the chunking, and the branch's import uses it unchanged. One exporter serves both lines |
| The hostless package `Tests/DataCoreImportCheck` | Runs here against the pinned release: it exercises the shared exporter. At the merge one file was added to the package on this branch, a link to `Sources/LocalStorage/BookmarkStore.swift`, because `SplitBookmarkExtraPane`, which dev declared in `TabDataModel.swift`, lived in the facade's file here. Since then both lines declare the type in `Sources/LocalStorage/TabDataModel/SplitBookmarkExtraPane.swift`, a file that names neither SwiftData nor the core, and the package links the same files on both |
| Duplicate for bookmarks and folders (`af7e1d2c`) | Through the bookmark facade. A folder: the facade's new write `copy`, the core's `CloneBookmarks` of the folder listed whole (`BookmarkTree.cloneRows`) to its parent right after it, all or nothing; the facade plans the copies' IDs at submission like a creation, and Undo records the folder's. A split bookmark: the facade's `createBookmark` with the panes of the open split or the saved ones, as dev chooses them. A single bookmark: `BookmarkManager.addBookmark`, as on dev, which is the facade's. Dev's legacy writers `duplicateBookmarkFolder` and `performBackgroundWriteRollingBack` are not taken. Hostless witness: `BookmarkAdapterTests.testACopyOfAFolderRightAfterItNamesTheCopiesAtOnce` |
| The undo hint after deleting a bookmark folder (`c55d63c5`) | Taken as dev has it: the hint runs in `BookmarkManager.bindStore` when a delivered tree drops the folder of the last Undo entry, and on this branch those deliveries are the facade's trees of the core |
| Site previews for items in unopened Spaces (`c430c78d`), the Site previews settings (`255349e3`, `ff0e4122`), the settings in the launch snapshot (`2bf84835`), the theme observer fix (`79f70a48`), screenshot and Space switcher analytics (`98224717`), the middle-click close of a pinned or bookmark split (`9ac76ba3`), and the other interface work and strings | Taken as dev has it; none of it writes a moved family. The launch snapshot's `tab_auto_archive_enabled` mirrors the tab archive's preferences, which are rows of the legacy-format shell ("The merge of the Mac dev line at `d19373f7`", the History page), so for an account that the core holds it reports what those rows hold (the user's settings and, after an import, the carried ones), and nothing while they cannot be read |
| `project.pbxproj`, `docs/analytics.md`, `docs/open-source-build.md`, `PackageCollection/README.md` | Merged by object and by row: the import check's files and group are in the target (excluded by the build setting), the exporter's and the migration driver's entries are kept once; the analytics row of `data_core_import_check_finished` and the open-source page's row say that this branch does not compile the check |

Verified (logs of the implementer's scratchpad, never launched):

| Check | Before | After |
| --- | --- | --- |
| Hostless suite (`build-scripts/test-data-core-adapter.sh`, against the installed release `v0.4.0`) | 337 tests, 0 failures | 338 tests, 0 failures (one new: the folder copy) |
| Hostless import-check suite (`build-scripts/test-data-core-import-check.sh`, against `v0.4.0`) | Not on this branch | 38 tests, 0 failures; its pin and download controls and the DEBUG-only source check pass |
| Pin check against the installed release | `v0.4.0`, ABI 1.65 | Unchanged |
| Call-site gate | 701 files, 94 allowlisted hits, 0 violations | 706 files, 94 allowlisted hits, 0 violations; no new allowlist entry |
| Build settings of the five configurations (`-showBuildSettings`) | | `PHI_DATA_CORE_IMPORT_CHECK_ENABLED = NO` and `DataCoreImportCheck*.swift` excluded in Debug, Debug-Canary, Release, Release-Canary and OpenSource; no configuration has the condition `PHI_DATA_CORE_IMPORT_CHECK` |
| `PhiBrowser-canary`, Debug-Canary, and `PhiBrowser-OpenSource`, OpenSource, built against a temporary source pin of the sibling checkout (same source as `v0.4.0`) | Succeeded | Succeeded; no file of the check is compiled and no product names it, the exporter is compiled |
| `build-for-testing` of `PhiBrowser-canary`, Debug-Canary | Succeeded | Succeeded; dev's new app-hosted tests compile (not run) |
| Test functions of the app's test target | 4599 | 4609 |
| The twelve harnesses that passed at the merge of `d19373f7` (`test-agent-avatar`, `test-im-channels`, `test-native-tab-order`, the six `test-omnibox-*`, `test-sidebar-media`, `test-sidebar-native-menu`, `test-sync-profile-pause`) | Passed | Passed. The five that failed then, and `test-sidebar-media-ui`, were not run |

Not verified: nothing here ran in the app. Duplicate, the folder hint and dev's interface work
were not seen on a device; the app-hosted tests that dev changed (`SpaceUndoBookmarkTests`,
`SitePreviewTests`, `ThemeManagerSubscriptionTests`) compile and did not run.

## The merge of the Mac dev line at `ea473d12`

On 2026-12-25 this branch merged the Mac dev line at `ea473d12` (158 commits after the
previous merge at `f7025995`, 147 of them not merges), to prepare the branch for Canary. The
rules of this page hold after it, as after the merges before. Both lines pin core `v0.7.0`
(ABI 1.70), so the pin did not change. The legacy layers stay removed: every dev change to
`Sources/Sync` and to the legacy store's writers is left out, and what an integration build's
user needs of it is carried to the core path below.

| Dev change | On this branch |
| --- | --- |
| The browser window controller split by window type (`49daae55`): `SpaceSessionController` is `SpaceSessionWindowController`, `SpaceSessionControllersManager` is `BrowserWindowControllersManager`, `ShellWindowController` is `ShellWindowCoordinator`, part of the actions moved into `BrowserWindowController.swift`, the sidebar is `sidebarPage`, `LibrarySpacesView` became `LibrarySpacesViewController` | Taken as dev has it. The branch's own code and tests that named the old types were renamed; the facade calls that this branch had in the moved actions stay facade calls (the bookmark editor's folder source, `addFolder`, `moveBookmark`, and the last-seen time of an opened bookmark, which is the facade's `markSeen`) |
| A custom icon for a tab or a split, and the icon kept when a tab is pinned (`3ecf19f3`, `d9d43aef`, `7572e282`) | Ported. A tab's or a split's icon is Chromium's, as on dev. A Pin's icon is device-local data of the Pin row in the core (`PinWrite.setIcon`, ABI 1.37), and the core's creation and conversion commands write no icon, so the app sets it after the creation was taken: `BrowserState.carryPinIcons` waits for the creation ticket and then submits `.setIcon` for each new Pin that had an icon (a tab pinned, a bookmark pinned, a split pinned, a split made from a Pin, Pins moved to another window's Space). The undo of an icon change sets a Pin's icon the same way (`TabIconUndoCommand`). A Pin's icon does not sync, as before |
| The omnibox shows custom titles and icons (`af07637b`) | Ported to the core's entities: a bookmark carries its icon, a solo Pin its device-local icon, a pinned split none, filtered as dev filters it (`OmniboxNativeSnapshotReader.customIcon`) |
| A deleted Space's windows record nothing when they close (`4e63a26b`) | Ported. The user's deletion already passes `recordsNothing`; the two hides that the core asks for (`SpaceManager.takeWindowsOff`, a deletion's `hideSpace` and the replace of the device's data) pass it too. Dev's retention purge of a remotely deleted Space does not exist here: the core deletes for good |
| Convert a Profile between the user and the agents (`3f2d4e71`), and a synced Profile that becomes an agent Profile by leaving the account (`368a3027`, PHI-2627) | Taken. Creating an agent Profile from Settings: the Profile is made on the device and marked before it is published, so the store keeps it device-only ("Device-only Profiles"); a user's Profile from Settings is still made through the core (`addProfile`). An agent Profile back to a user Profile: the mark is cleared and the store makes the Profile ordinary, so it enters the account by the core's rules (refused `profile_syncing` while it still leaves the account). A user's Profile to an agent Profile: since the core's `MakeProfileDeviceOnly` (ABI 1.71, an unreleased core commit pinned from source), the core marks a Profile that is not in the account, or takes one that is out of it after the user's confirmation (the dev line's card and alert; agents get `profile_synced`), and then the app marks it ("Converting a Profile between the user and the agents"). The switch `convertsUserProfilesToAgentProfiles` and the answer `agent_conversion_unavailable` are removed. Difference from dev: without a mounted store the conversion is refused (`profile_syncing`) where dev marked an unmapped Profile locally |
| Start over without the old data on stable builds (`7065e3b4`) | Ported in a commit of its own after the merge commit, so that it can be reverted alone: `DataCoreSyncBackend.offersStartOver` is true in every build, as dev's `KeyEnvelopeAPIClient.resetRequestsAvailable` is ("Starting sync over", "Which builds"). Production has had the routes since 2026-12-09. This lifts, for builds that talk to production, the owner's decision of 2026-12-08 that kept asking to start over to test builds while production had no routes; Canary talks to staging and offered it before |
| Favicon fast paths for Pins (`479147c8`) and bookmarks (`0537bd5d`) | Not taken as code: both are legacy store notifications. The Pin facade's `pinUpdates(at:)` already delivers only to the places whose list changed, and the bookmark tree delivery already applies a row's favicon in place when the tree's shape is the same; dev's in-place favicon apply (`Bookmark.applyStoredFaviconData`) is taken there. A favicon-only delivery of the core's adapters would be new adapter work; it is a possible performance follow-up, not a data question |
| Library screenshots kept per account (`c922adca`) | Taken: the screenshots live in the account's directory (`Media`), outside the core's store. Dev moves the guest's screenshots to the account in the legacy guest import, which this branch does not call, so a guest's screenshots stay with the guest's data, as the rest of it does ("The guest's store") |
| The AppleScript snapshots of Pins with extra panes and of bookmarks with their folder path | Ported to the facades: Pins grouped by their split links (`PhiScriptingPinnedSplitGrouping` over `PinRecord`), bookmarks with their extra panes and their folder path read from the facade's tree |
| The import check's reporting (`347b14c7`, `fb231cb7`) and its other files | Taken byte for byte and not compiled, as before ("The merge of the Mac dev line at `f7025995`") |
| Dev's Space deletion confirmation in the Phi alert style | Taken; it reads the displayed Pin scope from the Pin facade. The Profile deletion keeps the core's flow (preview, refusal, retry); dev's legacy warning that the account's Spaces were not read yet is not taken |
| The Profiles settings, Phi Memory per Profile, Adaptive Tint, the History retention, the Library and its media, text size, the fullscreen hints, tab and split names, and the other interface work and strings | Taken as dev has it; none of it writes a moved family. Phi Memory's per-Profile switch is the memory service's setting, not a synced setting |
| The updater's refresh of a staged update (`StagedUpdateRefresh`, `UpdateFeedProbe`) | Taken as dev has it |
| `project.pbxproj`, `Localizable.xcstrings`, `docs/analytics.md`, `docs/space-undo.md` | Merged by object, by key and by row. The project: dev's new files are in the target, the legacy sync files stay out, and dev's re-sorting of the `DataCore` groups is resolved to the branch's groups once; every object is defined once, checked against both parents. The strings: both sides' keys, without the six of dev's synced-Profile conversion that this branch does not show |

Unchanged by that merge: `DataCoreDataGuards`. (The updater was off and the pre-release notice
before a join stood until the cutover branch removed both on 2026-12-27.)

Dev changes that touch this branch's assumptions, recorded for the release work: the bridge
header (`PhiChromiumBridgeHeader.h`) gained about 25 selectors (tab and split names and icons,
Adaptive Tint, history retention, memory collection per Profile, fullscreen hints, extension
popup anchors, window groups), so a build needs a Phi Framework that has them; the legacy store
format is unchanged (schema V15); one new Keychain item, `com.phibrowser.bitwarden.session`
(Bitwarden); new device-local settings keys (for example `interfaceTitleFontSize`,
`library.media.sources`, `library.slide`, `sidebarBottomBarOrder`,
`adaptiveDarkModePromptHandled`, `metrics.adaptiveTint.enabled`), none of them a synced
setting; new analytics events (`adaptive_tint_*`, `edited_screenshot_saved`, `folio_*`,
`library_section_*`, `profile_memory_collection_toggled`); no change to `Configs` or to the
release scripts, only three test harness scripts and `scripts/generate-phi-icons.py`.

Verified (logs of the implementer's scratchpad, never launched):

| Check | Before (`390cb8e9`) | After |
| --- | --- | --- |
| Hostless suite (`build-scripts/test-data-core-adapter.sh`, against the installed release `v0.7.0`) | | 370 tests, 0 failures (dev changed nothing it covers; the omnibox icon is witnessed by nothing hostless) |
| Pin check against the installed release | `v0.7.0`, ABI 1.70 | Unchanged |
| Call-site gate | | 729 files, 98 allowlisted hits, 0 violations; no new allowlist entry |
| `PhiBrowser-canary`, Debug-Canary (unsigned, against the Phi Framework of the installed Canary) | | Succeeded |
| `build-for-testing` of `PhiBrowser-canary`, Debug-Canary | Succeeded | Succeeded after four of dev's app-hosted test files were moved to the core-backed fixture (`LibrarySpacesViewControllerTests`, `SpaceUndoTabIconTests`, and dev's new cases in `SpaceDeletionTests` and `SpaceSwipeTransitionTests`); compiled, not run |
| Test functions of the app's test target | 4609 | 4928 |

Not verified: nothing here ran in the app, and the app-hosted tests did not run (on this
machine they would share the installed Canary's data). The open-source build was not built.

## The merge of the Mac dev line at `e3c681ce`

On 2026-12-27 the cutover branch merged the Mac dev line at `e3c681ce` (10 commits after the
previous merge at `ea473d12`, 8 of them not merges), to become a pull request into that line.

| Dev change | On this branch |
| --- | --- |
| The open tabs that a Space's Profile change displaces are kept and reopened (`cf513daa`) | Ported. Dev records the displaced tabs around its legacy write; here `SpaceManager.changeProfile` records them, asks the core for the rebind (`rebindCoreSpace`) and reopens them in the new Profile's window. When the core does not take the rebind, the tabs that were already closed are reopened under the old Profile, so a refusal costs no tab. Dev's second path, a rebind that another device made (`applyRemoteRebind`), has no counterpart: the core delivers it as a snapshot. Dev's test file runs on the core-backed fixture; its two tests of the remote rebind and the case of a legacy import that refuses are left out, and `testARebindTheCoreDoesNotTakeReopensTheLiveWindowsTabs` is new |
| Closed windows are released before the sidebar tip shows (`e3c681ce`) | Taken as dev has it; no data code |
| The agent skill picks options of select menus (`2a1be58b`, `69671189`, `abb6c32e`, `d0822750`, `31ffc1f8`, `d2a71cee`) | Taken as dev has it; only `tools/phi-browser-skill` |

Verified: the pin check, the call-site gate (730 files, 98 allowlisted hits, 0 violations), the
hostless suite (380 tests, 0 failures) and `build-for-testing` of `PhiBrowser-canary`,
Debug-Canary. The app-hosted tests compile and did not run.

## The open-source build

The open-source slice (2026-11-20; the cut O1 to O3 of the survey, the coordinator's after
the owner's decision of 2026-11-18): the open-source build (`PhiBrowser-OpenSource`,
configuration `OpenSource`, `PHI_OSS_BUILD`) uses the core as the other builds do, and no
legacy store path is kept for it.

| Concern | Now |
| --- | --- |
| Before the slice | The scheme built as the tree stood (`** BUILD SUCCEEDED **`): every file of `Sources/DataCore/` was compiled out, the legacy `#else` paths compiled, and the product already linked the `PhiDataCore` package and its 20 `phi_core_*` symbols, unused, because `PackageCollection` lists the product for every configuration |
| The guards | No `PHI_OSS_BUILD` guard is left around the core: the whole-file guards of the 25 files of `Sources/DataCore/` and the core's guards in `SpaceManager` (49), `ProfileManager` (9), `SpacesSettingsView` (3), `LocalStore` (1), `Account` (1 of 5), `AppController` (2 of 9) and `AccountDeletionLocalDataRemoval` (1) are resolved as for the other builds, and their `#else` branches deleted; the two facade accessors moved to `AccountDataCore.swift` and answer the core in every build |
| Guards that stay | Those for another reason, unchanged: Sparkle, Sentry, PostHog and telemetry (Sentinel consent, crash feedback, metrics off), authentication and AI (`PhiBuildCapabilities`), the debug server reset (`AppController+Debug`), the default-browser view (`AccountSettingViewController`) |
| Linking | Nothing changed: `PackageCollection/Package.swift` resolves `PhiDataCore` from the sibling checkout `../phi-data-core/bindings/swift` for every configuration, with `PhiCore.xcframework` as a binary target; the scheme resolves it without the network. The pin check (`scripts/check_phi_data_core.py`) is the same for every build |
| The store | The guest's core store (`users/default-account-id/core`), as Guest Mode of the other builds ("The guest's store"); the open-source build is always a guest |

What the open-source build never does, and what holds it:

| Rule | Where it is held |
| --- | --- |
| It mounts no account's store | `DataCoreAdmission.admits` (`DataCoreMountOwner.swift`): a build without sign-in (`PhiBuildCapabilities.supportsAuthentication` false) admits only the guest's owner; `AccountDataCore.admit` refuses any other as `Unavailable.mount`. The open-source build has no sign-in (`ApplicationState`), so the refusal is a second line. Hostless witness: `GuestOwnerTests.testABuildWithoutSignInMountsOnlyTheGuestsStore` |
| It sends no request to the Phi backend | The guest's endpoint has no base URL and no token and never asks the app for one; its device-key source has no key (`DataCoreMountOwner.endpoint`, `deviceKeys`; `GuestOwnerTests.testTheGuestsEndpointAndDeviceKeyNeverAskTheAccount`). The core asks for HTTP, the device key and the invalidation stream only after `UnlockSync`, and the app calls `unlockSync`, `requestSync` and the setup works only when `DataCoreSyncStart.allowed`, never for the guest or in the open-source build (`SyncSetupFlowTests.testOnlyAnAccountStoreOfABuildWithSignInSetsUpOrUnlocks`; `GuestSessionTests.testAGuestMountAsksForNothingThatSyncs` mounts a guest store and records that it asks nothing that syncs) |
| It starts no sync and reaches no key service | `unlockSync`, `requestSync` and the setup works are called only when `DataCoreSyncStart.allowed` (an account's store in a build with sign-in), which the open-source build never is; the legacy sync engine is not started in any build ("The legacy sync engine is not started"), and since step A2 the legacy key layer is not built in any build |
| Telemetry, authentication, AI | Their own guards, unchanged |

What the hostless witnesses cover is the guest's adapter and the admission rule; that
`AccountDataCore` uses the rule and that the open-source configuration's app is a guest
is read from the code and witnessed by nothing that runs (the app is never run here).
The release acceptance check of `docs/open-source-build.md` (a network capture of a
clean launch) stays the product's check.

Legacy code that stays in the tree, compiled in every build and reached by none of the
app's paths: what is left of the legacy store after its uncalled writers and readers were
removed ("The legacy store's writers"), the legacy omnibox row reader, the legacy theme maps
of `AccountUserDefaults`, the guest import (`GuestDataMigration`) and the backup flows'
reads of the legacy store. They stay as the M6 import source, for the backup and guest flows
(open point 17), and the call-site gate refuses a new use of them outside its allowlist. The
legacy sync engine (`Sources/Sync`) is removed ("The removal of the legacy layers"). Deleted with the slice:
`LegacyBookmarkStore.swift`, `LegacyPinStore.swift` (with `LegacyPinStoreState` and
`LocalStore.legacyPinState`), the app's temporary Pin scope follower in
`PhiChromiumCoordinator` (`preparePinnedTabScopeFollow`, `followPinnedTabScopeNow`,
`hasPinScopeFollower`, `pinScopeFollowerHasWork`), Settings' reads of
`PinnedTabScopeMirror` (`readsScopeMirror` and its receiver), `healDuplicatePinnedTabRows`
and its call, `ProfileManager.persistDisplayNamesToLocalStore`, and four `SpaceManager`
helpers that only the `#else` branches called (`publishAccountDefaultSpace`,
`syncColorHexWithTheme`, `overlaySaturationKey`, `windowBackgroundDarkSaturationKey`).
An existing user of the open-source build has a legacy store in the guest's directory: the
core does not mount a directory with legacy data that it never claimed (`legacyData`), so
such a user has no Phi data in this build until the M6 import, as an account with legacy
data on the other builds.

## Closes

| When | What closes | State |
| --- | --- | --- |
| Sign-out, guest mode, another user | `SpaceManager.unbind` and a bind to another user close the mount. At sign-in that closes the guest's mount, and at sign-out the account's | Existed before this step; the guest's mount since the guest's store |
| Account deletion | `AccountDeletionLocalDataRemoval.removeAll` first lets the core delete its part (step D), then closes every mount, the guest's included, and waits at most 5 seconds before it moves the data directory aside. A close that takes longer goes on; what it still writes lands in the moved-aside directory, which the cleaner deletes after the app exits | Done |
| Clear data (debug and settings menu) | `beginClearUserDataFlow` closes every mount first (`AccountDataCore.closeAll`, at most 5 seconds), then moves the data directory aside and quits | Done (guard C1) |
| Termination | `applicationWillTerminate` closes every mount and waits at most 5 seconds (`AccountDataCore.closeAllAtTermination`) | Done; a crash or a kill closes nothing, and the core verifies the store at the next mount |

## Call sites

[The call-site list](phi-data-core-call-sites.md) names the legacy store's callers by
family, what replaces each of them, the operations that the core has no message
for yet, and the flows without an answer (cold start, guest mode, backup, Time
Machine).

## Open points

- How the binary reaches CI and the release builder (the library is about 48 MB and
  is not checked in).
- Intel builds: the core script builds arm64 only.
- The open-source build (`PHI_OSS_BUILD`). The owner said on 2026-11-18: "我们会公开核心库，先继续做吧"
  (the core will be made public; the work continues first). Since the open-source slice
  (2026-11-20) the open-source build uses the core as the other builds do ("The
  open-source build"). Still open: when the core is published and under which licence
  (both need the owner's explicit instruction; nothing is published, and nothing is
  pushed). Until it is published, the open-source build can be made only on a machine
  that has the core's checkout at the sibling path.
- New source files under `Sources/` need project-file entries. The `xcodeproj` gem
  (1.27.0) rewrites about 190 unrelated lines of the project file on a plain open
  and save, so new entries are inserted as text with fixed identifiers, as the
  project's other hand-made entries are, and the gem only checks them.

## State (2026-11-22)

| Item | State |
| --- | --- |
| Core | Pinned `d942b60` (core `m5`: ABI 1.52, data schema 12, re-pinned on 2026-12-02 with the full chain, because Mac code changed: both configurations built, the hostless suite three times with 265 tests, the eight harnesses, `build-for-testing` of both configurations, the pin check and the call-site gate with 0 violations. The core's change since the pin before is documents only. With this pin, by the owner's decision of 2026-12-01: the browser's window says when the account's data cannot be opened, with "Try Again" ("The sync report"); seen on a device). Before that `f907a34` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the full chain, because Mac code changed: both configurations built, the hostless suite three times with 265 tests, the eight harnesses, `build-for-testing` of both configurations, the pin check and the call-site gate with 0 violations. The core's change since the pin before is documents only. With this pin, from the screen run on a device: the Sync pane reads the account's devices again when a store that was not in use is mounted and when the mount's sync becomes ready while the list holds no answer ("The sync report")). Before that `907f3f4` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the full chain, because Mac code changed: both configurations built, the hostless suite three times with 265 tests, the eight harnesses, `build-for-testing` of both configurations, the pin check and the call-site gate with 0 violations. The core's change since the pin before is documents only. With this pin, the last two gaps of the audit of the core's obligation register that are the Mac's and need no decision: a store that could not say whether a command committed is asked for the receipt of the same operation ("The write helper", rule 7), and the account's own legacy store refuses a writer job that changes its rows once the core has claimed the account ("The legacy store's writers", the refusal at run time)). Before that `ed1ecb3` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the full chain, because Mac code changed: both configurations built, the hostless suite three times with 263 tests, the eight harnesses, `build-for-testing` of both configurations, the pin check and the call-site gate with 0 violations. No surface change of the ABI; the binding gained `AccountSession.onEnded`, and the manifest gained the digest of the source baseline and the pins of SQLite and of the cryptographic crates. With this pin, after an audit of the core's obligation register: a Profile effect acts only while its mount's account is the bound one ("The native Profile record"); the Sync pane shows a store that is not in use with "Try Again", and a runtime that ended without a close is closed and mounted again once ("The sync report"); the pin check compares the manifest's new fields and the hashes of the vendored files, with negative controls; a witness of an app rule ("The URL rules")). Before that `4df71a8` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the reduced chain: the Canary configuration built, the hostless suite once with 260 tests, the pin check and the call-site gate; no surface change and no Mac code change. The request for a round that the app's activation sends at a launch (`requestSync(.foreground)`) arrives while the unlock's first pass is in flight; the core no longer answers it with a second pass of the unlock after a first pass that ended with the key, which the timing lines had shown as the chain of six key requests running twice before the first round). Before that `a799f91` (ABI 1.52, data schema 12, re-pinned on 2026-12-01; no surface change. The core keeps the decoded form of a scope conversion record for the process, which takes most of the Store work out of a round with nothing new on a Mac whose Pin scope was changed. With this pin the app gained its timing lines of the log (the phases of a mount, each answered effect and request, the start and the end of a round; "The cold start: the bounded wait"), a change of Mac code that only writes log lines. The coordinator's ruling for such a change: the reduced chain and the open-source configuration build, because the changed files are compiled into both configurations, and not the whole full chain. Run: both configurations built, the hostless suite once with 260 tests (two new: the request's timing line carries no token, query or body; the round log writes a round's start and end once), the pin check and the call-site gate with 0 violations). Before that `d045635` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the reduced chain: the Canary configuration built, the hostless suite once with 258 tests, the pin check and the call-site gate; no surface change. The mount of a store that holds matches of kept pinned tabs no longer repeats the check of the scope conversions for each match, which had made the bounded wait at the launch time out on such a Mac. No Mac code changes for it). Before that `4b132a4` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the reduced chain: the Canary configuration built, the hostless suite once with 258 tests, the pin check and the call-site gate; no surface change. The matching of kept pinned tabs to the account's copies before a change of the pinned tab scope now also covers splits of three or four panes, which are decided whole, and the same rule runs for a split that the account deleted while the scope does not change. No Mac code changes for it). Before that `3b67f6e` (ABI 1.52, data schema 12, re-pinned on 2026-12-01 with the reduced chain: the Canary configuration built, the hostless suite once with 258 tests, the pin check and the call-site gate; no surface change. Before a change of the pinned tab scope is applied, a Mac that kept pinned tabs of the target scope without a sync identity now matches them to the account's copies by content, so that the change no longer stays pending on such a Mac; and a sync round whose pinned tabs only wait for a pending change of the scope is no longer counted as a round that did not finish. No Mac code changes for it). Before that `fc286ed` (ABI 1.52, data schema 12, re-pinned on 2026-11-30 with the reduced chain for a core change without a Mac code or surface change, by the owner's agreement of that day to less test work: the Canary configuration built, the hostless suite once with 258 tests, the pin check and the call-site gate; the open-source configuration, the harnesses and `build-for-testing` were not run at this pin. A correction of a finding of the device run of `059be3e`: a Mac that kept pinned tabs of another scope without a sync identity (after the scope went to Space and back and the device was removed and merged again) failed every sync round once another device deleted a split pair and changed the scope again, because the page that brought the pair's deletion was refused as a whole; that deletion is now held and the page lands. Still open in the core: on such a Mac the scope change stays pending, its pinned tabs do not follow the scope, and the sync status keeps counting rounds that did not finish. No Mac code changes for it). Before that `059be3e` (ABI 1.52, data schema 12, re-pinned earlier on 2026-11-30 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. After a change of the pinned tab scope the core asks by itself for the round that publishes the converted pinned tabs, which before waited for the next poll (one to five minutes) or another edit; and a Mac whose sync brings another device's change of the scope applies it right after that round and no longer at the start of its next one. The core's runtime tests no longer take 400 ms without an event for the end of a round. No Mac code changes for it). Before that `540da21` (ABI 1.52, data schema 12, re-pinned earlier on 2026-11-30 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. After a merge of a Mac that was removed from sync: a pinned split of three or four panes that another Mac kept apart in the same way is one split on every device, also when only some of its copies have arrived when this Mac settles; a kept copy that was renamed or laid out anew on the account since is taken as the same pinned tab and not doubled; and when one of a kept pair's identities is taken by something else, this Mac's pair is made whole under identities of its own, which ends most of the arrival orders that left a conflict waiting (the rest are recorded in the core's plan, open point 55). No Mac code changes for it). Before that `a18005a` (ABI 1.52, data schema 12, re-pinned earlier on 2026-11-30 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. After a merge of a Mac that was removed from sync: a kept pinned pair of which this Mac changed one half settles on every order of arrival; a pinned pair that another Mac kept apart in the same way is one pair on every device, also when only one of its copies has arrived when this Mac settles; and a pinned tab of another device that arrives between the halves of such a pair no longer holds the pair's second half. No Mac code changes for it). Before that `b5dc774` (ABI 1.52, data schema 12, re-pinned on 2026-11-29 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. After a merge of a Mac that was removed from sync: a pinned pair that is kept beside the account's has one split layout for both halves; copies of a pinned pair that arrive on different pages of a pull are settled whole and are not doubled; and a kept pair is decided half by half, so that every device ends with the same pair whatever the order of arrival. No Mac code changes for it). Before that `0914487` (ABI 1.52, data schema 12, re-pinned on 2026-11-26 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. A pinned pair whose half another Mac paired with another pinned tab now follows that change on a Mac that syncs (before, such a Mac received no pinned tab any more, with no error shown); a pinned tab change that cannot be applied holds its own split only and no longer the page; the same change made while this Mac was removed from sync is settled after the merge. No Mac code changes for it). Before that `3bcc8da` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. The setup's counts of pinned tabs (the method step and "Removed from this Mac") are the pinned tabs of the scope in use, on this Mac and in the account, no longer the rows of every scope (finding V10 of the device run: 27 shown for 9); the replace still removes the rows of every scope. The core's correction of finding V11 now also holds on a Mac that changed its pinned tab scope before. No Mac code changes for it). Before that `26b3d61` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. An open pinned tab conflict no longer holds the other pinned tabs that arrive (a pinned tab's place alone is not a change of it); a pinned tab that this Mac kept through a removal and that the account deleted meanwhile is removed when this Mac did not change it and is kept as a new pinned tab when it did (finding V11 of the device run). No Mac code changes for it). Before that `d42248c` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. A pinned split that another Mac grew by a pane while this Mac was removed from sync, a pair as well as a split of three, is settled by the core after the merge: this Mac's rows join the account's split when this Mac did not change it, and both are kept when it did. No Mac code changes for it). Before that `49926f7` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. An open pinned tab conflict no longer freezes the pinned tabs when another device changes the pinned tab scope, and "Cancel Change" is no longer refused for it; a pinned tab whose deletion on every device cannot be proven is kept by a scope change; a removal of this Mac, a reset, a reconfiguration and "Use your account's data" are no longer refused for a pending scope change or its conflict; the answer `CleanupPendingRepair` is no longer produced. No Mac code changes for it). Before that `b6df6c9` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. The core's own settlement of pinned tab conflicts now also covers a split of three or four panes, judged whole, and a pair or a split whose copies the service delivers on different pages; and "Use your account's data" is no longer refused on a Mac that settled such a conflict before. No Mac code changes for it). Before that `bd5feca` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. The core now settles a conflict between a pinned tab of this device and the account's copy of it by itself: the same content is one pinned tab, a pinned tab that only one side changed is one with that side's version, and two that both sides changed differently are both kept; a removal of this device, a reset and a reconfiguration are no longer refused for such a conflict. No Mac code changes for it). Before that `d246f11` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 258 tests and `build-for-testing`; no surface change. A request for a round at the app's activation no longer fails with the store error `other` when it arrives at the moment the next round becomes due; `requestSync` logged "could not ask for a round" once in the device run of this branch). Before that `62cc504` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 257 tests and `build-for-testing`; no surface change. In the same merge after a removal of this Mac, a reset or a new setup, a pinned tab that this Mac kept and the account's pinned tab of the same identity now become one when their content is the same (the owner's rule of 2026-11-25: pinned tabs are merged by their content), so no conflict waits and a later removal or reset is not refused for it; a pinned tab that was renamed, or a split whose layout or members changed, while this Mac was not syncing still meets the account's copy as a conflict). Before that `da1881a` (ABI 1.52, data schema 12, re-pinned on 2026-11-25 with both configurations built, the hostless suite three times with 257 tests and `build-for-testing`; no surface change. After a removal of this Mac, a reset or a new setup, a merge with the account now matches the bookmarks that this Mac kept to the account's copies during the first sync, so they are no longer doubled (the owner's decision of 2026-11-25); a pinned tab that it kept still meets the account's copy as a conflict under this revision). Before that `9d8e74b` (ABI 1.52, data schema 12, re-pinned on 2026-11-24 with both configurations built, the hostless suite three times with 257 tests and `build-for-testing`; no surface change. The core now refuses a removal of this Mac, a reset or a new setup before it asks the service anything while work on this Mac would keep the cleanup from ending (an open pinned tab conflict, a Profile operation or a key operation in progress); the work then fails with the store's `cleanupPending`, and the Sync pane says so (`DataCoreCleanupFailure`, `AccountDataCore.runCleanupResult`) where it said "Couldn't connect to sync" before. No part of the app lets the user settle a pinned tab conflict yet, so such a Mac cannot be removed or reset by its user; and the setup flow still says "Sync is set up" while an earlier cleanup waits). Before that `ad309e6` (ABI 1.52, data schema 12, re-pinned on 2026-11-24 after the first run of this branch's build in a virtual machine, with both configurations built, the hostless suite three times with 256 tests and `build-for-testing`; no surface change. Two findings of that run are fixed in the core: a device that was removed and joins again by a merge now syncs (a bookmark that it had pulled before no longer blocks every round), and a reset or removal that the service refuses starts the sync again by itself. That run also showed that `Frameworks/` has to hold a Phi Framework that has every bridge method this branch calls (`mac-v2.18.0` does; the copy of 2026-10-27 crashed at the sign-in), and that a build of this branch updates itself to the released nightly, a client of the other store, unless its feed is blocked). Before that `6661710` (ABI 1.52, data schema 12, re-pinned on 2026-11-24 with both configurations built, the hostless suite three times with 256 tests and `build-for-testing`; no surface change against `4e2d0ff`: the core now orders the bookmarks of one rank in a folder again when the service accepts the first commit of a new one, so that two devices that append to one folder at the same time end in one order, which can differ from the legacy client's; nothing here changes for it). Before that `4e2d0ff` (ABI 1.52, data schema 12. ABI 1.52 adds one call, `cancelLocalProfileDeletion`, which gives up a deletion of a Profile that is prepared; nothing here calls it: the app resumes an open deletion or waits for the user's next Delete as before, and whether it should offer a cancel is a product question. Re-pinned on 2026-11-23 with both configurations built, the hostless suite three times (256 tests), the six omnibox harnesses, `test-shortcuts`, `test-sync-profile-pause` and `build-for-testing` of both; nothing was run that is hosted in the app); before it `0fa35f4` (ABI 1.51, data schema 12; no change of the ABI, the host schema or the binding since `b7377e2`. It brings four corrections of the core's sync that its two-device witnesses found on 2026-11-22 (a URL rule of the default Space is published; a Space that arrives empty has its bookmark root, so a bookmark can be made in it; a round that changed nothing names no family, so the app does not re-read families after a deletion; an edit that a round held back goes out one window later and not at the next poll) and the read of a row's image presence in one pass, which makes a read of the Bookmarks or Pins family independent of the bytes of their images. Known and not changed: two devices that append to one folder at the same time can keep different orders, a question that the core's record leaves to the owner. Re-pinned on 2026-11-23 with both configurations built, the hostless suite three times (256 tests), the six omnibox harnesses, `test-shortcuts`, `test-sync-profile-pause` and `build-for-testing` of both; nothing was run that is hosted in the app); before it `b7377e2` (ABI 1.50 adds the account deletion, which step D uses, and precise round announcements; ABI 1.51 adds the Pin repair cases and commands, which nothing here uses; of the reads of ABI 1.47 to 1.49 the held-input read is used since step M8, and the bookmark deletion preview and the presentation map are not, see "Held input (step M8)"); before it `edc5359` (ABI 1.49: a held-input read, a bookmark deletion preview and a presentation map); before it `4006afb`, the inbound acceptance version, ABI 1.46, data schema 12; a store of schema 11 is refused at mount; before that `b9a3967`, the user's deletion of a Profile, ABI 1.45), ABI 1.46, data schema 12: 32 commands and six snapshot families (Profiles, Spaces, Pins, bookmarks, URL rules, settings). The first rows of an empty account take the app's current value of the ten synced settings. A stateless call answers the IDs that a command will create. The deletion of a Space asks the app for two pieces of work (effects): to observe the Space and to take every window off it. The unlock of sync (`AccountSession.unlockSync`) asks the app for the device private key and for requests to the sync service, and reports where it stands (`onSyncStatus`). After the keys it resolves the Profiles in its reading half: it asks the app for the native Profile list (`observeProfiles`) and reads the account's Profile list and Profile keys, and it reaches `ready` for an account whose Profiles are all mapped. Once ready, the core syncs by itself in rounds: a round pulls the account's changes and then publishes what this device changed. A round starts at once after the startup, a quarter of a second after a command of the app changed something, and once a minute. For each round the core asks the app for the native Profile list again and for `POST`s of the sync command, whose answers the app hands back with their `Date` and `Retry-After` header values (`httpResponse(status:body:date:retryAfter:)`), and it names the families to read again (`onChange`). A round also asks the app to take the windows off a Space that another device deleted, through the two Space effects of a deletion. The app can ask for a round when the user asks or when it comes to the foreground (`requestSync`). The core creates, registers and adopts Profiles and asks for the Profile work after a pull (renaming or deleting a native Profile); see "Profiles" and the later steps. Since ABI 1.7 the core has the first step of first-time setup, the keys of a new account: `createAccountKeys(show:)` asks the service whether the account has keys, asks the app to read or create the device key (`createDeviceKey`) and hands the recovery code to `show` apart from every message; `confirmRecovery(code:)` brings what the user typed again, and only then the core creates the keys with the service. Since ABI 1.8 `registerDevice(name:platform:)` registers the device with the service, checks it afresh and reads the account's data key, which it creates when the account has none. Since ABI 1.9 `reviewPairing()` and `confirmPairing()` pair the device with an account that holds nothing of another device: every Profile of the device becomes a Profile of the account, and `unlockSync` then has something to unlock. The app answers the native Profile list (`observeProfiles`) several times during a pairing. Since ABI 1.10 `joinWithRecovery(code:name:platform:)` joins an account that has keys with the recovery code that the user typed, for a device that did not create the keys and for one that the service does not know any more; the app answers `createDeviceKey` and the read of the account's keys, and `registerDevice` then registers the joined device. Since ABI 1.11 a second device is paired through the core: for an account that holds Profiles or Spaces `reviewPairing()` answers with a view of the Profiles and the Spaces of both sides and a proposal for each Profile of the device, and `confirmPairing(choices:)` takes what the user chose, or confirms the proposal without choices. Since ABI 1.12 the core has the app make a native Profile for each Profile of the account that the user chooses to have on the device (`choices.create`): it asks which candidate names the app's creation would refuse (`checkProfileNames`), asks for one Profile under the name that it chose (`createProfile`), and asks later what became of each creation (`createProfile` with `lookup`). The app must keep with each such Profile which creation it was made for and an incarnation of the physical Profile; the app's Profile executors keep both since slice S2 (see "The native Profile record"), and nothing on this branch starts a pairing through the core. Since ABI 1.13 `cancelPairing()` cancels a pairing that was staged and has not completed, which is the way out when a pairing answers `profileNotCreated` or `choicesDiffer` and the way to other choices; a new review then shows what the cancelled pairing made, and a new pairing uses it. Since ABI 1.14 `evaluatePairing(choices:)` answers the rows of the pairing wizard under the user's choices: what each Profile and each Space can be changed to, the suggested Space of the account, what a choice overwrites, and whether the choices are complete. Since ABI 1.15 `previewReplace()` answers what "use your account's data" would do: whether it is offered, the Profiles of this Mac that it removes, and the counts of the method step for this Mac and for the account. `replaceLocalData(operation:removing:)` removes this Mac's Phi data when the Profiles to remove are the ones that the user was shown, and names the native Profiles that the app then deletes. Since ABI 1.16 `inspectSetup()` answers where the setup of the account stands (the stage, which names the call that goes on, whether a step waits for the app and whether a review of the pairing waits), and `cancelJoin()` cancels a join with the recovery code that was staged and has not ended. Since ABI 1.17 `addProfile(operation:name:)` makes a new Profile through the core: the core asks the app whether its creation takes the name, to make the Profile for the operation, and for its Profile list, and then holds the Profile's row; `pendingProfileAdditions()` lists the creations that an interruption left open, and `profileGone(profile:incarnation:)` is the app's answer for a Profile that a creation made and that exists no more. The startup after it registers the new Profile with the account: the core reads and creates the Profile's key through the app's HTTP channel and completes the registration against the app's Profile list, with no new call of the app. Since ABI 1.18 a change can name no family: the steps of the startup of sync change nothing that the app reads and advance the revision, so `onChange` is then called with an empty set and that revision, which `announcedRevision` holds; a command that names it is not refused while sync starts. No code of this branch sets `onChange` yet. Since ABI 1.19 the startup of sync adopts a Profile of the account that this Mac does not have, for example one that another device added: the core asks the app to compare the Profile's name with the names of the Mac's Profiles (`compareProfileNames`; the app answers with `profileNamesCompared(profiles:same:)`, comparing as it compares the names of its Profiles, and chooses nothing), takes a Profile of the Mac with the same name or has the app make one (`checkProfileNames`, `createProfile`), and asks what became of a creation whose answer never came (`createProfile` with `lookup`). The app's duties for `createProfile` are the ones of a pairing; the executors of slice S2 carry them, and nothing on this branch starts the core's sync. Since ABI 1.20 a request of the core can have the method `PATCH` (the replacement of a Profile key envelope, which the legacy key client sends as `replaceProfileKeyEnvelope`): the app's HTTP channel must send it as it sends the others. The core asks for it when a startup of sync is ready: beside its rounds it asks for the Profile list once more, reads the key of each Profile of the account and replaces an envelope whose default flag is missing or wrong, as the legacy key client's backfill does. While sync is ready the core also registers a Profile that was made through it at once, and adopts a Profile of the account after the round that brought it, with the same requests of the app as at a startup and without a new call. Since ABI 1.21 a round asks the app to rename a native Profile (`renameProfile`): when another device renamed the Profile of the account, when two Profiles of this Mac have one name, and to give a Profile back a name that it lost to a suffix. The app renames to the name that the core asks for, adds a suffix of its own when its platform refuses that name, and answers the name that the Profile has (`profileRenamed(profile:name:)`, `profileNotRenamed()`, `profileRenameUnresolved()`); it keeps which rename of which store it ran, so that a question with `lookup` can be answered. `checkProfileNames` can name a Profile whose own name does not count as taken (`excluding`). Since ABI 1.22 a round also asks the app about a native Profile that another device deleted (`observeProfile`: present with its incarnation and whether an import runs, absent, or unavailable) and then to delete it (`deleteProfile`, answered deleted, not deleted or unknown; with `lookup` the app answers from its record and deletes nothing). For that the app has to keep 32 bytes of incarnation for every native Profile, also one that the core did not make, and a record of each deletion that it ran for the core; the legacy code keeps neither, the executors of slice S2 keep both. What the app removes together with a native Profile (windows, memories, conversations) is the app's own decision; the executor deletes as the legacy engine does for a Profile that another device deleted. Nothing on this branch starts the core's sync, so such a round does not run here. Since ABI 1.23 the core also asks the app to open the invalidation stream of the account (`openInvalidationStream` with the path and query; the app adds the bearer token and `Accept: text/event-stream`, uses no cookies and follows no redirect) and answers the head (`streamOpened`, `streamNoResponse`); the app hands the body to the core as it arrives (`streamBytes`, `streamEnded`) and closes the connection when the core says so (`onStreamClosed`) and when the mount closes. When to connect, the watchdog, the backoff and what a hint means are the core's; a hint is demand for a round. Since ABI 1.24 the core hands the hints for Chromium's own sync to the app (`onChromiumInvalidation`): the hints of Profiles of the account with their data types and the client to leave out, or a catch-up for every Profile, which says whether the user asked for it (a request for a round with the user's demand); the app passes them to `notifyPhiSyncInvalidation` as the legacy coordinator does. Unlike the legacy coordinator the core sends no catch-up at each poll. The legacy `PhiSyncInvalidation` stays in use on this branch. The app takes the core's hints since slices S3a and S3b ("Hints for Chromium's own sync"), and none comes, because nothing here starts the core's sync. The core also runs the retention sweeps by itself, in the first round after sync is ready and after a Profile was registered or adopted, as the legacy engine sweeps at its start and at the end of a mapping pause; it asks nothing of the app for them, and a sweep that removed nothing tells the app only a new revision. The core also applies a choice of the Pin scope by itself (the Pin scope follower): after the mount, after the choice, at the start of a round and at the time that it kept for a retry, as the legacy `PinScopeFollower` does; the app is told a change of the Pins and reads the new scope and its generation from the Pins. Unlike the legacy follower the core does not follow at once when a pull lands a choice of another device; it follows at the start of the next round. Since ABI 1.25 the user's rename of a Profile goes through the core (`renameLocalProfile` with an operation, the native Profile and the new name): the core observes the Profile, has the names checked and then asks the app to rename it with `renameProfile` that carries the Profile's 32-byte incarnation. With an incarnation the app renames only while the native Profile is that physical Profile, answers not renamed otherwise, and keeps the incarnation with its record of the rename for a lookup; a rename of a round carries none and is as before. The core takes a rename that a mount left open forward by itself, after the next mount and when a round starts. The app's executor answers `renameProfile` with and without an incarnation (slice S2); the app's own rename of a Profile still goes through the legacy code and not through `renameLocalProfile`. Since ABI 1.26 the core keeps when a bookmark or a Pin was last opened on this device (`markRowSeen` with the row and the time; the later time stays, nothing is synced) and shows it in the rows of the Bookmarks and Pins snapshots (`lastSeenMs`). A mark that changed a row is a change of its family: the read model reads the family again, and a command prepared before it is refused as stale, so an app that marks at every tab activation pays one family read for each. Nothing on this branch marks a row through the core; the legacy `updateLastSeen` still does it. Since ABI 1.27 one command creates a folder with its bookmarks, all or nothing (`folderWithBookmarks`; at most 1,000 bookmarks, each with the members of a single bookmark creation, favicons included); the planned IDs answer the folder's ID and each bookmark's in order, so the app can bind live tabs before it sends the command. Unlike the legacy `createDirectoryWithBookmarks` it refuses a missing parent instead of falling back to the root. Nothing on this branch sends it. Since ABI 1.28 two commands convert between bookmarks and Pins, each in one transaction, all or nothing: `bookmarksToPins` (at most 1,000 bookmarks, each stated as split or not; a split bookmark becomes a linked pair of Pins; the bookmark's favicon goes to its first Pin) and `pinToBookmark` (a Pin with its split partner becomes one bookmark; the lower Pin is the primary pane). The planned IDs answer the new rows before the command is sent. Unlike the legacy conversions the core mints the IDs and the lineage of the new Pins, and it refuses a bookmark whose stored URL is not a serialized URL. Last seen is not carried, as in the legacy code. Nothing on this branch sends them; the legacy `convertBookmarksToPinnedTabs` and `convertPinnedTabToBookmark` still do it. Since ABI 1.29 one command copies bookmark rows to a destination folder, all or nothing (`copyBookmarks`; at most 1,000 rows). The app lists the rows to copy in the tree's order and marks each folder as whole (every live descendant listed) or as a shell that holds only its listed descendants; the planned IDs answer the copies by position, which is also the mapping from each source row to its copy. The destination may be a folder of another Space or of a Space of another Profile. The copies carry what the legacy copy carries (favicons, last seen of bookmarks, override title, source). Unlike the legacy `cloneBookmarks` the core refuses the whole copy where legacy skips a row (an unknown row, a root, a row of another owner), refuses a row whose stored URL is not a serialized URL, and does not create a missing destination root or Profile row. Nothing on this branch sends it; the legacy `cloneBookmarks` still does it. Since ABI 1.30 the images of bookmarks and Pins go through two works that are not commands. The rows of the Pins and Bookmarks families say whether each pane has an image and carry the row's revision as the image tag; `readRowImages` (at most 100 rows) answers the bytes by position, never sends an image over 1 MiB (the pane is answered as too large) and may answer only a first part of the rows, which it then says. `setRowImages` (at most 100 writes, each image at most 256 KiB) writes or clears images on this device only: nothing is published, each write has its own outcome, a write can be limited to a pane that has no image and to a row whose URL is still the one the app read, and a batch that changes nothing announces nothing. A batch that changes something announces its families, so the app reads them again; the tag also moves on any other edit of the row. A Pin has one image, a bookmark one for each pane, a folder none. Unlike the legacy favicon writers the core compares URLs as exact strings, so the canonical match between a live tab and a row stays in the app. Nothing on this branch sends these works; the legacy `updateTabFavicon`, `updatePinnedTabFavicon` and the favicon backfill still do it. Since ABI 1.31 `importBookmarks` writes a browser's bookmarks in chunks of at most 1,000 rows (folders and bookmarks in the tree's order under a destination folder or the root; each row with an imported source of chromium, safari or arc; no favicons, which the app backfills with `setRowImages`). A chunk is all or nothing, except that a bookmark whose URL the core refuses is skipped and an unreadable second page is dropped; the answer names each of them. The planned IDs let a later chunk go under a folder of an earlier one, and a chunk sent again with its operation is answered from its receipt and writes nothing, so the app derives each chunk's operation from an import ID and the chunk number. Unlike the legacy writers the core keeps no partial chunk, does not reorder the root after an import, and a repeated import does not duplicate. Since ABI 1.32 `importPins` writes the Pins of a browser migration for a list of owners: every owner gets a copy of every entry, the core mints the IDs and one lineage for each entry that its copies share, and a refused entry is skipped for every owner and reported. Copies that stand at the same place collapse into one Pin when the Pin scope is widened later, as the legacy lineage does; copies at different places (an owner that already held Pins) block that widening in the core, where legacy merges them, so the app should import only into owners that hold no Pins. Nothing on this branch sends either command; the legacy `saveChromiumBookmarksToLocalStore`, `saveArcBookmarksToLocalStore` and the migration runner still do it. Since ABI 1.33 the core promises that the planned ID of a Space creation (and of its bookmark root) depends on the store and the operation only, so the app can reserve an operation, plan the ID before it knows the Space's content, and create the Space under that operation later; a repeat of the operation with other content is refused and creates nothing. The promise covers `createSpace` only. The agent-Space prewarm is to use it when the Spaces family moves (part 2); nothing on this branch uses it yet. Since ABI 1.34 a store follows the device's native Profiles by itself (the owner's decisions of 2026-11-19): right after `Ready` every mount, of an account or of the guest, asks the app for the native Profile list with the existing `observeProfiles` effect, without waiting for the answer; a native Profile that the store does not know is taken in as an ordinary Profile that is not yet mapped, a Profile that is no longer listed becomes unavailable (its Spaces show `profileAvailable` false; nothing is deleted or published), and one that is listed again becomes available again. The change is announced for the Profiles and Spaces families. An empty list is never followed; a list that the app cannot give yet, or that the store cannot follow at that moment, is asked again about ten seconds later. `addProfile` and `renameLocalProfile` follow the list before their own check instead of refusing when it differs from the store's rows. The app has to set its effect handler right after `open`, because the first effect follows `Ready` at once. Since ABI 1.35 (data schema 11; a store of an older schema is refused and kept as it is) the core holds splits of two to four panes, after the owner's decision of 2026-11-18. A pinned split of three or four Pins is a unit: `createPins` takes the panes of a unit, `setPinSplit` takes its members (a pair keeps the partner form), `deletePin` deletes the whole unit or, with `onlyThisPane`, one pane and re-forms the rest, `transferPin` moves the unit and answers the new IDs in the unit's grid order, and the Pin rows list their unit's panes. A bookmark carries panes 3 and 4 (URL and optional title) on creation, in a folder's bookmarks, as a patch of `editBookmark`, through a copy and through both conversions with Pins; the bookmark rows list them. The rows also carry the bookmark's `source` and the created and updated dates of bookmarks and Pins. After a Pin scope application the app reads the ID changes for each owner with `pinIDChanges(operation:)`; the core's own application of a choice is announced by the event `pinScopeApplied` with its operation. A conversion of bookmarks to Pins creates at most 2,000 Pins. Under this revision the members and the layout of a unit and the extra panes of a bookmark are data of this device; their sync (the wire fields of the Mac dev line at `461fd42d`) is a later slice of the core. Nothing on this branch uses these members yet: the bookmark switch (B2) and the Pin adapter and switch (P1, P2) do (the bookmark members are in use since step B2). Since ABI 1.36: `AccountSession.open(_:onEffect:)` sets the effect handler before the event thread starts, so the mount's native Profile list is answered at the first ask (a session opened without a handler still declines every effect); `followNativeProfiles()` makes the store follow the device now and answers what changed or why it is held; `renameLocalProfile` follows the list first when the store does not hold the Profile yet, instead of failing; `lastPinScopeConversion()` answers the operation of the store's last completed Pin scope conversion, for a host that missed the `pinScopeApplied` event of an earlier mount; a Profile that is absent natively no longer blocks a Pin scope conversion or the replace of the device's data, and an account's deletion of a Profile that is absent here completes without asking the app (it waits while that Profile still owns a Space here). This branch does not use these yet: the app still opens with the older `open`, so the gaps recorded for slice M1 stand until it moves. Since ABI 1.37 a Pin's custom icon is device-local data of the core: the Pin rows carry it (`customIcon`, none for the default), and `setPinIcon(pin:icon:)` sets or resets it without an operation or a stamp and publishes nothing; the value is the icon picker's storage value (at most 256 bytes), each member of a split has its own, a transfer and a scope copy keep it, both conversions with bookmarks and the import write none, as the dev line's legacy code does. The Pin adapter keeps and shows the icon since step P2, part 2. Since ABI 1.38 a widening of the Pin scope merges, by itself, copies of one Pin that differ only in data of this device (their place, an override title, the icon, the last-seen time): the merged Pin keeps one copy's device data by a fixed rule and the other copies' device data is lost, as in the legacy client; copies that differ in their split layout or in the members of their split stay separate Pins. No message, command or member changed; what changed is the promise of the ID changes of an application (`pinIDChanges(operation:)`): several old IDs of one owner can now name one new ID although the copies differed in device data, the new ID can be an ID that the store held before (a widening that returns to a scope takes the earlier Pin's row back), and a member of a split can be left without its split. Imported data and two rarer histories can still leave a scope choice pending until it is cancelled (core `docs/m5-plan.md`, open point 55). The Pin adapter was checked against the changed promise ("The Pins family", "ABI 1.38: merging copies during a widening"): nothing in it or in the window's rebind assumes a new ID to be fresh or one old ID per new ID, and it needed no change. The core has no page plan. Joining by approval is not in the core |
| Updates | As on the dev line: `AppController+Sparkle.swift` is identical to dev's, so the official builds update themselves from their channel's feed. From 2026-11-25 to 2026-12-27 a constant kept the updater off on the integration branch, because the feed's builds were clients of the legacy store |
| Build | `PhiBrowser-canary`, `Debug-Canary`, arm64, without code signing: succeeds with the package, last built at that pin. The app's debug library holds the twenty `phi_core_*` calls and has minimum macOS 14.0 |
| Use | `AppController` logs the linked core versions after launch. `SpaceManager` opens the account's core at bind and waits at most half a second for its first data, takes its Spaces from the read model (without the Spaces of an unavailable Profile) and writes them through the core; new Profiles and the user's rename go through the core's Profile works, and the pickers leave out the Profiles that the store holds as unavailable ("Profiles"); the bookmarks are read and written through the core since step B2 ("The Bookmarks family"), and the legacy Pin code reads the Pin scope's Space owners through the interim lookup; it sends the first rows of an empty account and closes at unbind; the guest mounts a store of its own that never syncs, and sign-in no longer runs the legacy guest import ("The guest's store"). The mount's effects go to `DataCoreEffects`, and the account deletion closes the mounts before it moves the data directory. The native Profile effects are answered with the device's record (`Phi Native Profiles.json`), the Space effects with the windows, and the hints for Chromium go to the bridge; no effect or hint has come yet in the app. Each mount has a read model, which the readers of every moved family use |
| Run | Not run. A local build shares the installed Canary's user data, and no account may use the new store before the coordinated delivery |
| Data | The Spaces with their themes, the URL rules, the eleven synced settings, the Profiles' creation, rename and the user's deletion (R5), the bookmarks (since step B2) and the Pins (since step P2), with their device-local images and last seen, are read and written through the core; the legacy store keeps only the M6 source paths ("The legacy store's writers"), and the call-site gate checks that ("The call-site gate" in the call-site list). An account without legacy data, and a guest without legacy data, gets a core store with its first rows. The app answers every effect of the core (the sync service, the device key, the invalidation stream, the native Profiles and the windows of a Space) and passes the hints for Chromium on. Since steps A3 and A4 the app sets up an account that holds no keys and unlocks a paired store after each mount, so a paired account syncs through the core ("The first-time setup", "Unlock and rounds"; not ready for users). The legacy engine and key layer are removed ("The removal of the legacy layers") |
