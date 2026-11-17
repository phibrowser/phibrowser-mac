# Phi data core integration

Status: **integration branch only.** This page describes the branch
`integration/phi-data-core`. Nothing here ships: the branch stays local, unmerged
and unpushed until the coordinated delivery of both clients (milestone M7 of
`phi-data-core`). No production account uses the new store before that.

## What the core is

`phi-data-core` is the shared Rust library that replaces the Phi-owned local data
store and the native sync engine of the Mac and Windows clients. Its documents are
the authority: `README.md`, `docs/architecture.md`, `docs/migration.md` and
`docs/m5-plan.md` in that repository.

## Dependency

| Item | Value |
| --- | --- |
| Package | `PhiDataCore`, the Swift binding at `bindings/swift` of the sibling checkout `../phi-data-core` |
| Declared in | `PackageCollection/Package.swift`, as a local path package and a product of the `Dependencies` target |
| Binary | `PhiCore.xcframework` inside the binding package. It is a build product of the core checkout, not a file of this repository |
| Pinned revision | `PackageCollection/PhiDataCore.pin.json` |

Build the binary before the first client build, and again after the pin moves:

```bash
# In the sibling checkout, once:
bash scripts/setup_host_tools.sh
# After every change of the core revision:
bash scripts/test-swift-binding.sh
# Here, before a client build:
python3 scripts/check_phi_data_core.py
```

`scripts/check_phi_data_core.py` fails when the binary is missing, when it was built
from a tree with uncommitted changes, or when its revision or one of its versions
(ABI, host schema, data schema) differs from the pin. No build phase runs the check
yet.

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

## The account's core

`AccountDataCore` (`Sources/DataCore/`) owns the mount of one account.
`Account.dataCore` returns the one object of the account's ID, so every `Account`
object of one user shares one mount.

| Concern | Rule |
| --- | --- |
| Files | `users/<id>/core/store/` is the core's control directory, with `data.sqlite` in it. `users/<id>/core/claim.json` is the app's durable record that it found no legacy data when it first gave the account to the core |
| Admission | Decided at the first `open` of a run. A claimed account is mounted. An account without a claim is claimed when its directory has no `localDB`, no `LocalStore.sqlite` and no `sync` entry; otherwise it does not use the core (`legacyData`), because the core has no import yet. The guest account never uses it |
| Backend | The store is bound to `KeyEnvelopeAPIClient.syncBackendIdentity`: `production` or `staging`. It names the environment of the build, not the host, so a store survives a change of the host name |
| Open and close | `SpaceManager.bind(to:)` opens before it touches the legacy store. `unbind` and a bind to another user close. A new mount waits for the close before it, and a failed mount is tried again by the next `open` |
| First rows | When the bound account, the owner of the default Space and the complete native Profile list are known, `SpaceManager` sends `InitializeAccount` with the app's current value of the ten synced settings (`DataCoreSettings.capture`). It runs with the legacy default-Space bootstrap and when the Profile list changes. The core accepts the rows only for a store without rows, so a repeated call changes nothing |

Taken by the implementer and open to change: the directory layout, the three
directory entries as the whole discovery (the sync keys of the account preference
file are not read), and the two backend names.

Limits of this step: the legacy store and the native sync engine still run and
still read and write every family; nothing reads a snapshot of the core yet. A
code path that creates the legacy store before the first bind makes a new account
look like one with legacy data. The mount is not closed when the app terminates
or when the user clears the app's data (see "Closes" below); the core then
verifies the store at the next mount. None of this was run.

## Effects the app answers

A mounted session hands its effects to `DataCoreEffects`
(`Sources/DataCore/DataCoreEffects.swift`). Each answer runs in a task of its own,
so the session's event thread never waits. Nothing on this branch calls
`unlockSync` or a step of the setup, so the core asks none of these effects in the
app yet: the legacy engine and the legacy key layer keep running unchanged.

| Effect | What the app does | Where |
| --- | --- | --- |
| `http` | Sends the core's method, path, query and body to the sync host of the build (`KeyEnvelopeAPIClient.syncBaseURL`; the key service and the sync command share it) with the bearer token, `Cache-Control: no-cache` on a `GET`, the body's content type, a timeout of 45 seconds, no cookies, no cache and no redirect. It answers the status, the body and the `Date` and `Retry-After` values, or "no response" on a transport failure | `DataCoreHTTP.swift` |
| `readDeviceKey`, `createDeviceKey` | Reads the account's device key from the Keychain (`DeviceKeyStore.loadPrivateKey`, which writes nothing, or `loadOrCreatePrivateKey`) and hands its 32 bytes to the session's secret call from a buffer that is wiped right after it; `deviceKeyMissing` when there is none | `DataCoreDeviceKey.swift` |
| `openInvalidationStream` | Opens one connection: a `GET` of the core's path and query with the bearer token, `Accept: text/event-stream`, no cookies, no cache, no redirect. It answers the head, hands the body over as it arrives in parts of at most 65536 bytes (`streamBytes`) and its end (`streamEnded`), and closes the connection when the core says so (`onStreamClosed`), when a delivery is not taken, when a new open comes and when the session closes | `DataCoreStream.swift` |
| Every other effect (the native Profiles, the windows of a Space) | Declined at once (`Phi_Host_V1_Effect.declined()`), so the work that asked fails without waiting | `DataCoreEffects.swift` |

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

## Closes

| When | What closes | State |
| --- | --- | --- |
| Sign-out, guest mode, another user | `SpaceManager.unbind` and a bind to another user close the mount | Existed before this step |
| Account deletion | `AccountDeletionLocalDataRemoval.removeAll` closes every mount and waits at most 5 seconds before it moves the data directory aside. A close that takes longer goes on; what it still writes lands in the moved-aside directory, which the cleaner deletes after the app exits | Done |
| Clear data (debug and settings menu) | `beginClearUserDataFlow` moves the data directory aside synchronously on the main thread and quits | Not closed. Open: wait for the close there (a bounded wait on the main thread, or an asynchronous last step) |
| Termination | `applicationShouldTerminate` and `applicationWillTerminate` | Not closed. Open: the same choice; the core verifies the store at the next mount |

## Call sites

[The call-site list](phi-data-core-call-sites.md) names the legacy store's callers by
family, what replaces each of them, the operations that the core has no message
for yet, and the flows without an answer (cold start, guest mode, backup, Time
Machine).

## Open points

- How the binary reaches CI and the release builder (the library is about 48 MB and
  is not checked in).
- Intel builds: the core script builds arm64 only.
- The open-source build (`PHI_OSS_BUILD`) cannot use the private core. The one call
  site is compiled out there; the package dependency itself is not yet.
- New source files under `Sources/` need project-file entries. The `xcodeproj` gem
  (1.27.0) rewrites about 190 unrelated lines of the project file on a plain open
  and save, so new entries are inserted as text with fixed identifiers, as the
  project's other hand-made entries are, and the gem only checks them.

## State (2026-11-17)

| Item | State |
| --- | --- |
| Core | Pinned `2b41bb8`, ABI 1.25: 26 commands and six snapshot families (Profiles, Spaces, Pins, bookmarks, URL rules, settings). The first rows of an empty account take the app's current value of the ten synced settings. A stateless call answers the IDs that a command will create. The deletion of a Space asks the app for two pieces of work (effects): to observe the Space and to take every window off it. The unlock of sync (`AccountSession.unlockSync`) asks the app for the device private key and for requests to the sync service, and reports where it stands (`onSyncStatus`). After the keys it resolves the Profiles in its reading half: it asks the app for the native Profile list (`observeProfiles`) and reads the account's Profile list and Profile keys, and it reaches `ready` for an account whose Profiles are all mapped. Once ready, the core syncs by itself in rounds: a round pulls the account's changes and then publishes what this device changed. A round starts at once after the startup, a quarter of a second after a command of the app changed something, and once a minute. For each round the core asks the app for the native Profile list again and for `POST`s of the sync command, whose answers the app hands back with their `Date` and `Retry-After` header values (`httpResponse(status:body:date:retryAfter:)`), and it names the families to read again (`onChange`). A round also asks the app to take the windows off a Space that another device deleted, through the two Space effects of a deletion. The app can ask for a round when the user asks or when it comes to the foreground (`requestSync`). The core does not create, register or adopt a Profile, and it does not yet ask for the Profile work after a pull (renaming or deleting a native Profile). Since ABI 1.7 the core has the first step of first-time setup, the keys of a new account: `createAccountKeys(show:)` asks the service whether the account has keys, asks the app to read or create the device key (`createDeviceKey`) and hands the recovery code to `show` apart from every message; `confirmRecovery(code:)` brings what the user typed again, and only then the core creates the keys with the service. Since ABI 1.8 `registerDevice(name:platform:)` registers the device with the service, checks it afresh and reads the account's data key, which it creates when the account has none. Since ABI 1.9 `reviewPairing()` and `confirmPairing()` pair the device with an account that holds nothing of another device: every Profile of the device becomes a Profile of the account, and `unlockSync` then has something to unlock. The app answers the native Profile list (`observeProfiles`) several times during a pairing. Since ABI 1.10 `joinWithRecovery(code:name:platform:)` joins an account that has keys with the recovery code that the user typed, for a device that did not create the keys and for one that the service does not know any more; the app answers `createDeviceKey` and the read of the account's keys, and `registerDevice` then registers the joined device. Since ABI 1.11 a second device is paired through the core: for an account that holds Profiles or Spaces `reviewPairing()` answers with a view of the Profiles and the Spaces of both sides and a proposal for each Profile of the device, and `confirmPairing(choices:)` takes what the user chose, or confirms the proposal without choices. Since ABI 1.12 the core has the app make a native Profile for each Profile of the account that the user chooses to have on the device (`choices.create`): it asks which candidate names the app's creation would refuse (`checkProfileNames`), asks for one Profile under the name that it chose (`createProfile`), and asks later what became of each creation (`createProfile` with `lookup`). The app must keep with each such Profile which creation it was made for and an incarnation of the physical Profile; this branch has no code for that yet, so such a pairing does not run here. Since ABI 1.13 `cancelPairing()` cancels a pairing that was staged and has not completed, which is the way out when a pairing answers `profileNotCreated` or `choicesDiffer` and the way to other choices; a new review then shows what the cancelled pairing made, and a new pairing uses it. Since ABI 1.14 `evaluatePairing(choices:)` answers the rows of the pairing wizard under the user's choices: what each Profile and each Space can be changed to, the suggested Space of the account, what a choice overwrites, and whether the choices are complete. Since ABI 1.15 `previewReplace()` answers what "use your account's data" would do: whether it is offered, the Profiles of this Mac that it removes, and the counts of the method step for this Mac and for the account. `replaceLocalData(operation:removing:)` removes this Mac's Phi data when the Profiles to remove are the ones that the user was shown, and names the native Profiles that the app then deletes. Since ABI 1.16 `inspectSetup()` answers where the setup of the account stands (the stage, which names the call that goes on, whether a step waits for the app and whether a review of the pairing waits), and `cancelJoin()` cancels a join with the recovery code that was staged and has not ended. Since ABI 1.17 `addProfile(operation:name:)` makes a new Profile through the core: the core asks the app whether its creation takes the name, to make the Profile for the operation, and for its Profile list, and then holds the Profile's row; `pendingProfileAdditions()` lists the creations that an interruption left open, and `profileGone(profile:incarnation:)` is the app's answer for a Profile that a creation made and that exists no more. The startup after it registers the new Profile with the account: the core reads and creates the Profile's key through the app's HTTP channel and completes the registration against the app's Profile list, with no new call of the app. Since ABI 1.18 a change can name no family: the steps of the startup of sync change nothing that the app reads and advance the revision, so `onChange` is then called with an empty set and that revision, which `announcedRevision` holds; a command that names it is not refused while sync starts. No code of this branch sets `onChange` yet. Since ABI 1.19 the startup of sync adopts a Profile of the account that this Mac does not have, for example one that another device added: the core asks the app to compare the Profile's name with the names of the Mac's Profiles (`compareProfileNames`; the app answers with `profileNamesCompared(profiles:same:)`, comparing as it compares the names of its Profiles, and chooses nothing), takes a Profile of the Mac with the same name or has the app make one (`checkProfileNames`, `createProfile`), and asks what became of a creation whose answer never came (`createProfile` with `lookup`). The app's duties for `createProfile` are the ones of a pairing; this branch has no code for them, so such a startup does not run here. Since ABI 1.20 a request of the core can have the method `PATCH` (the replacement of a Profile key envelope, which the legacy key client sends as `replaceProfileKeyEnvelope`): the app's HTTP channel must send it as it sends the others. The core asks for it when a startup of sync is ready: beside its rounds it asks for the Profile list once more, reads the key of each Profile of the account and replaces an envelope whose default flag is missing or wrong, as the legacy key client's backfill does. While sync is ready the core also registers a Profile that was made through it at once, and adopts a Profile of the account after the round that brought it, with the same requests of the app as at a startup and without a new call. Since ABI 1.21 a round asks the app to rename a native Profile (`renameProfile`): when another device renamed the Profile of the account, when two Profiles of this Mac have one name, and to give a Profile back a name that it lost to a suffix. The app renames to the name that the core asks for, adds a suffix of its own when its platform refuses that name, and answers the name that the Profile has (`profileRenamed(profile:name:)`, `profileNotRenamed()`, `profileRenameUnresolved()`); it keeps which rename of which store it ran, so that a question with `lookup` can be answered. `checkProfileNames` can name a Profile whose own name does not count as taken (`excluding`). Since ABI 1.22 a round also asks the app about a native Profile that another device deleted (`observeProfile`: present with its incarnation and whether an import runs, absent, or unavailable) and then to delete it (`deleteProfile`, answered deleted, not deleted or unknown; with `lookup` the app answers from its record and deletes nothing). For that the app has to keep 32 bytes of incarnation for every native Profile, also one that the core did not make, and a record of each deletion that it ran for the core; the legacy code keeps neither. What the app removes together with a native Profile (windows, memories, conversations) is the app's own decision. This branch has no code for any of these requests, so such a round does not run here. Since ABI 1.23 the core also asks the app to open the invalidation stream of the account (`openInvalidationStream` with the path and query; the app adds the bearer token and `Accept: text/event-stream`, uses no cookies and follows no redirect) and answers the head (`streamOpened`, `streamNoResponse`); the app hands the body to the core as it arrives (`streamBytes`, `streamEnded`) and closes the connection when the core says so (`onStreamClosed`) and when the mount closes. When to connect, the watchdog, the backoff and what a hint means are the core's; a hint is demand for a round. Since ABI 1.24 the core hands the hints for Chromium's own sync to the app (`onChromiumInvalidation`): the hints of Profiles of the account with their data types and the client to leave out, or a catch-up for every Profile, which says whether the user asked for it (a request for a round with the user's demand); the app passes them to `notifyPhiSyncInvalidation` as the legacy coordinator does. Unlike the legacy coordinator the core sends no catch-up at each poll. The legacy `PhiSyncInvalidation` stays in use on this branch and nothing here opens the core's stream or takes its hints. The core also runs the retention sweeps by itself, in the first round after sync is ready and after a Profile was registered or adopted, as the legacy engine sweeps at its start and at the end of a mapping pause; it asks nothing of the app for them, and a sweep that removed nothing tells the app only a new revision. The core also applies a choice of the Pin scope by itself (the Pin scope follower): after the mount, after the choice, at the start of a round and at the time that it kept for a retry, as the legacy `PinScopeFollower` does; the app is told a change of the Pins and reads the new scope and its generation from the Pins. Unlike the legacy follower the core does not follow at once when a pull lands a choice of another device; it follows at the start of the next round. Since ABI 1.25 the user's rename of a Profile goes through the core (`renameLocalProfile` with an operation, the native Profile and the new name): the core observes the Profile, has the names checked and then asks the app to rename it with `renameProfile` that carries the Profile's 32-byte incarnation. With an incarnation the app renames only while the native Profile is that physical Profile, answers not renamed otherwise, and keeps the incarnation with its record of the rename for a lookup; a rename of a round carries none and is as before. The core takes a rename that a mount left open forward by itself, after the next mount and when a round starts. This branch still declines `renameProfile` and renames Profiles through the legacy code. The core has no page plan. Joining by approval is not in the core |
| Build | `PhiBrowser-canary`, `Debug-Canary`, arm64, without code signing: succeeds with the package, last built at that pin. The app's debug library holds the twenty `phi_core_*` calls and has minimum macOS 14.0 |
| Use | `AppController` logs the linked core versions after launch. `SpaceManager` opens the account's core at bind, sends the first rows of an empty account and closes at unbind. The mount's effects go to `DataCoreEffects`, and the account deletion closes the mounts before it moves the data directory |
| Run | Not run. A local build shares the installed Canary's user data, and no account may use the new store before the coordinated delivery |
| Data | Every Phi-owned family is still read and written by the legacy store and engine. An account without legacy data also gets a core store with its first rows, which nothing reads yet. The app answers the core's requests to the sync service, the device key and the invalidation stream, and declines every other effect, so a deletion through the core would fail without writing. No code calls `unlockSync` or a step of the setup, so the core asks for none of these yet; the legacy engine still does all sync |
