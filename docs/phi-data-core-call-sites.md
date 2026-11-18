# Phi data core: legacy store call sites

Status: **working list of the integration branch** `integration/phi-data-core`. It
says what the adapter must replace and what the core cannot replace yet. Read
[the integration page](phi-data-core.md) first.

Source: a search of `Sources/` at the branch base `574c20c4` on 2026-11-13. The
store owner, the twelve `getAllSpaces` calls of `SpaceManager`, the declarations of
`LocalStore+Space.swift`, the ten `pinnedTabScope()` callers, the last-seen callers
and the theme keys were checked again by hand; the other entries were not. Line
numbers are of that revision. Code under `Tests/` (120 files name the store) is not
listed. The list is a guide, not the gate: the gate is that the branch compiles
after the legacy store type is gone.

## How the legacy store is used

| Fact | Where |
| --- | --- |
| One owner: `Account.localStorage`, created lazily on first use | `Sources/AccountController/Account.swift:72` |
| File: `users/<id>/localDB/LocalStore.sqlite`, format version 14 | `Sources/LocalStorage/LocalStore.swift:44-48`, `:90-91`, `:134` |
| First touch in a normal launch | `SpaceManager.bind(to:)`, `Sources/States/Space/SpaceManager.swift:8308-8315` |
| Guest mode uses the store of a default account | `Account.swift:122-139`, `:441` |
| No close on logout or account switch; the account object is dropped | `Account.swift:322-345` |
| The only close in production is the guest snapshot | `Sources/LocalStorage/GuestDataMigration.swift:1118` |
| Reads are synchronous on the main context; UI publishers fetch on subscribe and after every save | `LocalStore.swift:79`, the four `*Publisher` methods |
| Writes are queued (fire and forget), awaited, or awaited and throwing | `LocalStore.swift:630-671` |

The core is different in each of these: the app opens an `AccountSession`, reads
snapshots that it caches, sends commands and awaits their answers, and closes the
session.

## Call sites by family

Counts are call sites outside `Sources/LocalStorage`.

| Family | Legacy methods | Call sites | Synchronous reads | Files with the most |
| --- | --- | --- | --- | --- |
| Profiles | 6 | 7 | 2 | `ProfileManager` (3), `PhiChromiumCoordinator` (2) |
| Spaces | 19 | 39 | 22 | `SpaceManager` (23), `PhiSpaceLocalAccess` (8), `PhiChromiumCoordinator` (5) |
| Bookmarks | 40 | 62 | 11 | `BookmarkModel` (14), `BrowserState` (10), `AgentSpaceRouter+Management` (10) |
| Pinned tabs, scope, split, transfer | 48 | 70 | 23 | `BrowserState` (17), `LibrarySpaceManagementView` (11), `BrowserState+Split` (9) |
| URL rules | 30 | 15 | 7 | `PhiURLRuleLocalAccess` (9), `SpaceManager` (4) |
| Generic rows (`getTab`, favicon, last seen) | 14 | 19 | 10 | `AgentSpaceRouter+Management` (5), `BrowserState` (4) |
| Pairing reset across families | 2 | 2 | 1 | `PhiChromiumCoordinator` |
| Guest migration (inside `Sources/LocalStorage`) | 6 | about 10 | 0 | `GuestDataMigration` |

Other uses of the store's types:

| Use | Where |
| --- | --- |
| The model container handed to SwiftUI for a `@Query` over bookmark folders | `Sources/UserInterface/Common/EditPinnedTabView.swift:957`, container passed at `BookmarkModel+Sidebar.swift:473`, `SpaceSessionController+Actions.swift:362`, `BookmarkManagerViewController.swift:1214`, `LibrarySpaceManagementView.swift:819` |
| A second container opened by the backup import, with direct model writes | `Sources/Application/AppController+UserDataBackup.swift:956-990`, `:1173-1230` |
| A synchronous write on the main context | `LocalStore.upsertProfileDisplayNames`, `LocalStore.swift:1265-1287` |
| The pure helper `normalizedURL(from:)`, 23 calls | It needs a home outside the store type |
| Store identity (`identifier`, `===`) and the will-close notification | `SpaceManager.swift:260-296`, `:657`, `:1061`; `BookmarkModel.swift:364`; `LibrarySpaceContents.swift:48` |

## What replaces each family

"Family" is a snapshot family of the core; a command is a message of the host
schema. Core revision: the one in `PackageCollection/PhiDataCore.pin.json`.

| Legacy | Core | State |
| --- | --- | --- |
| `getAllSpaces`, `spacesPublisher`, `spaceCount` | The Spaces family: the visible strip in order, and the Space with the default role | Ready. Hidden Spaces are not listed |
| `createSpace*` | `CreateSpace`; the answer names the Space and its bookmark root | Ready |
| `updateSpace*` | `EditSpace` | Ready |
| `changeSpaceProfile*` | `RebindSpace` | Ready |
| `reorderSpaces*` | `ReorderSpaces` with the complete strip | Ready |
| Space theme, opacity, saturation, slider and palette in the account preference file | `SetSpaceTheme`, `EditSpaceOpacity`, `SetSpacePresentation`; the appearance is part of the Spaces family | Ready |
| The default-Space role in the account preference file and its device-wide mirror | `SetDefaultSpace`; the Spaces family names the holder | Ready |
| `ensureDefaultSpace`, the lazy Profile and root writers | `InitializeAccount`, once, for an empty account. It also takes the app's current value of the ten synced settings | Ready |
| `deleteSpace*`, `deleteSpaceCascade*`, `deleteTaggedRows` | `AccountSession.deleteSpace`. The core asks the app to observe the Space and to take every window off it (two effects, `onEffect`) and deletes the rows after the app answered that the windows left | Ready in the core. The app has no effect handler yet |
| `profile(with:)`, `upsertProfileDisplayNames` | The Profiles family; rows come from `InitializeAccount`; a new Profile through `AddProfile` (ABI 1.17); a round renames a native Profile after the account (ABI 1.21) | The user's rename has its message since ABI 1.25 (`renameLocalProfile`); the app answers its effects (slice S2) and does not send it yet |
| `deleteProfileRowCascadeThrowing` | A round deletes a native Profile that another device deleted (ABI 1.22) | **The user's local deletion of a Profile is not in the host schema** (the core's Store has the owner, `request_local_profile_deletion`, not connected) |
| `fetchBookmark*`, `bookmarksPublisher`, `getTab(by:)` | The Bookmarks family: every visible tree, parents first | Ready. Images are not listed |
| `createBookmark*`, `createDirectory*` | `CreateBookmark`, `CreateFolder` | Ready |
| `moveBookmark*`, `moveBookmarks*`, `moveSelectedBookmarks` | `MoveBookmarks`, `MoveBookmarkSelection` | Ready |
| `updateBookmark*`, `updateBookmarkSplitLayout` | `RenameBookmark`, `EditBookmark` | Ready |
| `deleteBookmark*` | `DeleteBookmarks` | Ready |
| `createDirectoryWithBookmark(s)`, `cloneBookmarks` | A sequence of commands | **One transaction today, several commands in the core** |
| `convertBookmarksToPinnedTabs`, `convertPinnedTabToBookmark` | A sequence of commands | **No single command** |
| Browser import: `saveArcBookmarksToLocalStore`, `saveChromiumBookmarksToLocalStore`, `reorderImportedBrowserFolders` | A sequence of commands | **No bulk command** |
| `updateLastSeen` | None | **No command** |
| `updateTabFavicon`, `updateTabFaviconsThrowing` | The image members of `CreateBookmark` and `EditBookmark` | **Images are not in the read model** |
| `updatePinnedTabFavicon` | None | **The Pin commands have no image member** |
| `getAllPinnedTabs`, `pinnedTabsPublisher`, `isPinnedTabInActiveScope` | The Pins family: the Pins of the actual scope by owner and index | Ready |
| `pinnedTabScope`, `pinScopeGeneration` | The Pins family: scope, generation, pending request | Ready |
| `changePinnedTabScope` | `ChangePinScope`, `ApplyPinScope`, `CancelPinScope` | Ready |
| `createPinnedTab*`, `createPinnedTabsForCrossWindowDrop` | `CreatePins` | Ready |
| `moveOrCreatePinnedTab*`, `transferPinnedTab` | `TransferPin`, `CreatePins` | To check: a move inside one owner |
| `removePinnedTab*`, `removeActivePinnedTab*`, `removePinnedTabUnit` | `DeletePin` | Ready |
| `updatePinnedTab`, `updateActivePinnedTab*` | `EditPin` | Ready |
| `updatePinnedSplit`, `clearPinnedSplit`, `updatePinnedSplitLayout`, `updateTabSplitPartner*` | `SetPinSplit` | Ready |
| `healDuplicatePinnedTabRows`, `relineagePinnedTabThrowing` | Pin identity repair of the core | **Repair cases are not in the read model, and the two repair commands are not in the schema** |
| `getAllURLRules`, `readableURLRules`, `urlRulesPublisher` | The Rules family, by target | Ready |
| `applyURLRuleEditsThrowing` | `EditRules` | Ready |
| The synced preferences in the preference domain with their sidecars (`SyncableSettings`) | The Settings family and `EditSetting` for the ten ordinary settings of the core's registry | Ready in the core. The app still has to apply a value that arrives, and the registries were not compared key by key |
| Every `apply*SyncBatch`, cursor, mapping and marker writer under `Sources/Sync` | The core's own sync | **Not usable yet.** Since core `2c3af30` (pinned now: `411ee8b`) the driver has its first parts: the startup up to `ready` for an account whose Profiles are all mapped, and the rounds, which pull and publish. For them the app must read the device private key from the Keychain (`completeEffect(_:deviceKey:)`), send the core's requests with the account's token (`GET` and `PUT` to the key service as JSON, `POST` of the sync command as raw bytes) and hand each answer back at once with its `Date` and `Retry-After` header values (`httpResponse`, `httpNoResponse`), and answer the native Profile list whenever the core asks (`profilesObserved`). Since that pin the app must also answer the two Space effects for a Space that another device deleted, and it can ask for a round (`requestSync`). Since then the core also creates, registers and adopts Profiles, renames and deletes native Profiles after a pull, has first-time setup except joining by approval, opens the invalidation stream and routes its hints for Chromium, sweeps and follows the Pin scope (core `bc1a044`, ABI 1.24). The app answers the requests to the sync service, the device key and the stream (`DataCoreEffects`, [the integration page](phi-data-core.md#effects-the-app-answers)); the native Profile effects are answered since slice S2 with the device's record ([the integration page](phi-data-core.md#the-native-profile-record)), and the Space effects and the hints for Chromium since slices S3a and S3b; nothing starts the core's sync, so the legacy engine still does all sync |
| The key layer under `Sources/Sync/Keys`: `AccountKeyManager.bootstrap` and `joinWithRecoveryCode`, `KeyLayerViewModel`, `DeviceKeyStore.loadOrCreatePrivateKey`, `KeyEnvelopeAPIClient` | First-time setup of the core | **Not usable yet.** Since ABI 1.7 the core has its first step: `createAccountKeys(show:)` and `confirmRecovery(code:)` create the keys of a new account. The app answers `createDeviceKey` with what `loadOrCreatePrivateKey` returns, shows the code that `show` receives, and sends what the user typed. The order differs from `bootstrap`: the core creates the keys with the service only after the user typed the code again, so the page that shows the code comes before any request that creates something (core plan, open point 22). Since ABI 1.8 `registerDevice(name:platform:)` does what `registerThisDevice` and the first read of the domain key do: the app passes the device name and the platform that it sends today. Unlike `registerThisDevice` the core never rotates the device key after a refused registration: it answers `joinRequired` or `revoked` and registers nothing again by itself. Since ABI 1.9 `reviewPairing()` and `confirmPairing()` do what the pairing sheet does for an account that holds no Profile yet: the sheet shows the Profiles of the device, and its confirmation is `confirmPairing()`. For an account that holds Profiles or Spaces the core answers `choicesRequired` with a view (ABI 1.11): the Profiles and the Spaces of both sides, as `PairingWizardViewModel` loads them, and the initial selection of each Profile, as `ProfilePairingModel.initialSelections` gives it. `confirmPairing(choices:)` takes the decisions that the wizard submits. Since ABI 1.14 `evaluatePairing(choices:)` answers what `ProfilePairingModel` and `SpacePairingModel` compute for the pages: the options of each picker, the Space suggestions and the overwrite differences. `PairingFlowPlan` (which pages show, the automatic decisions and the method step) stays in the app; its predicates can be read from those rows. Since ABI 1.15 `previewReplace()` answers what the confirmation page of "use your account's data" shows (`ReplaceLocalReview`: `extraLocals`, `defaultUnavailable` and the two count columns), and `replaceLocalData(operation:removing:)` does to the Phi rows what `PhiLocalDataReset.clear` does. What stays in the app: stopping imports and agent tasks and closing windows before the call, deleting the Chromium data of the Profiles that the answer names, keeping the operation and those Profiles where the marker `sync.pairingLocalReset` is kept now, and sending the replace decisions for the pairing that follows. Two differences: the core replaces only when the Profiles that the app names are the ones that it works out itself, and it offers no replace for an account without data also when another device created that account, where the wizard shows the method step. Since ABI 1.16 `inspectSetup()` answers what the app reads at its start from `SyncPairingEnrollment` (`isPaired`, `requiresRecoveryConfirmation`) and what decides the first phase of `KeyLayerViewModel`: the stage of the setup and the call that goes on. `cancelJoin()` cancels a join with the recovery code before the pairing; the app's own join registers the device at once and has no such step, and the core's cancellation does not take the device out of the account. Since ABI 1.17 `addProfile(operation:name:)` is the core's way to a new Profile: where the app calls `LocalProfileCreating.createProfile(displayName:)` for the user, it will ask the core, which asks the app back to check the name, to make the Profile for the operation and to list its Profiles. The app must keep which creation each Profile was made for and the Profile's incarnation, and answer from that alone; the creation API as it stands does not keep either. The core refuses a choice that its model would set aside, where the wizard's model resets it. Since ABI 1.12 a `createLocal` decision is `choices.create`: the core asks the app for the name check and for the Profile (`checkProfileNames`, `createProfile`), where `SyncKeyController` checks the names, picks the suffix from 2 to 50 and calls the app's Profile creator itself today. The core's request names the creation, and the app must be able to say after a crash whether that creation made a Profile, which the current creator cannot. Since ABI 1.10 `joinWithRecovery(code:name:platform:)` followed by `registerDevice(name:platform:)` do what `AccountKeyManager.joinWithRecoveryCode` does: the first reads the account's keys and tries the code that the user typed on them, the second registers the device as for a first device. The app answers `createDeviceKey`, which is what `DeviceKeyStore.loadOrCreatePrivateKey` does today. Joining by approval is not in the core |
| Pairing reset: `wipePhiOwnedItemsForPairingReset`, `phiDataCounts`, `recreate`/`rebindDefaultSpaceForPairingResetThrowing`, `deleteProfileRowsForPairingResetThrowing` | The reset flows of the core | **Not in the host schema** |

## What stays in the app

| Item | Where | Why |
| --- | --- | --- |
| `activeSpaceId`, `slotsRestoreSnapshot`, `migratedBrowserSources` | Account preference file | Device state of the window, not account data |
| `PhiLastBoundAccountUserID` | Preference domain | Device state |
| Open tabs and sessions | Chromium | Never part of the legacy store's synced data |

## Flows without an answer yet

Each needs a decision or core work before the legacy store type can go.

| Flow | Today | Open |
| --- | --- | --- |
| Cold start | `SpaceManager.bind(to:)` fetches the Spaces synchronously on the main thread before Chromium starts, because the restored windows paint before a queued task would run (`SpaceManager.swift:8308` and the comment below it) | Decided by the owner on 2026-11-17: a bounded wait of about half a second, with today's behaviour on a timeout. Built: `bind` calls `AccountDataCore.openWithinDeadline()` (500 ms; Profiles, Spaces and URL rules read inside the wait), so the read model is loaded when `bind` returns in the common case ([the bounded wait](phi-data-core.md#the-cold-start-the-bounded-wait)). The legacy seed stays until the Spaces readers move (S3c). Open: a measurement on a real launch |
| IDs of new objects | The app mints the ID of a new Space (`SpaceManager.createSpace` returns it and shows the Space at once) and a Pin row takes the GUID of its live tab (`LocalStore.createPinnedTab(guid:)`) | The core mints IDs. `AccountSession.plannedIDs` answers them before the command is sent, so a new Space can be shown under its real ID and removed on a rejection. Open: a Pin's live tab takes the planned ID, or the adapter keeps a map |
| Guest mode | A store of a default account; on login the guest data is planned, imported and the source closed (`GuestDataMigration.swift`) | Decided by the owner on 2026-11-17: the guest uses its own core store, which never syncs and is left behind at sign-in; moving its data into the account is not M5 work. On this branch the guest mounts that store (`DataCoreMountOwner`, see [the guest's store](phi-data-core.md#the-guests-store)) and sign-in no longer calls the legacy import, which stays as the M6 reference. Like an account's, the guest's legacy store goes when its families switch to the core |
| Backup export and import | The export zips the data directory; the import opens the imported store itself and rewrites Profile IDs (`AppController+UserDataBackup.swift`) | The core's files are in the same directory. A restored core store must get a new store identity, and nothing rewrites Profile IDs in it. The device's record of native Profiles (`Phi Native Profiles.json`) is outside `Phi/` and is not exported; the Profiles that the import makes get incarnations at their first observation |
| Time Machine | The snapshot copies the data directory; a helper restores it | The same question as the backup import |
| Clear data and account deletion | Remove the directory and the key items | The core's control files and the session must be closed first |
| Legacy data of an existing account | The legacy store, the sync cursors under `users/<id>/sync/`, the mappings in the account preference file | The import of the core (its milestone M6). Until then an account with legacy data does not run on this branch |
| Tests | 120 files under `Tests/` name the store | Not surveyed |

## Order of work

1. An `AccountSession` owner in `Account` beside the legacy store, opened on bind
   and closed on unbind, logout and before directory removal. **Done except the
   close before the clear-data flow moves the directory and at termination**
   (`AccountDataCore`; the account deletion closes since 2026-11-17).
2. Profiles and Spaces: `SpaceManager` reads the Spaces family and sends the Space
   commands; the appearance keys and the role leave the account preference file.
3. URL rules, then settings.
4. Bookmarks, then Pins with the scope.
5. Remove `Sources/Sync` writers and the legacy store type; the compiler lists
   what is left.

Steps 2 to 4 need the items marked in bold above from the core first where a
family depends on them. Step 2 has what it needs since core `2fbd97f` (Space
deletion through effects), except the cold-start read and the sync of Spaces,
which needs the core's driver.
