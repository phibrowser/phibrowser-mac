# Phi data core: legacy store call sites

Status: **the working list of the move to the core**, kept with its dates. It says what the
adapter had to replace and what the core could not replace then. Read
[the integration page](phi-data-core.md) first.

Source: a search of `Sources/` at the branch base `574c20c4` on 2026-11-13. The
store owner, the twelve `getAllSpaces` calls of `SpaceManager`, the declarations of
`LocalStore+Space.swift`, the ten `pinnedTabScope()` callers, the last-seen callers
and the theme keys were checked again by hand; the other entries were not. Line
numbers are of that revision. Code under `Tests/` (120 files name the store) is not
listed. The list is a guide; the checked audit of 2026-11-22 and its gate are in "The
call-site audit and the gate (2026-11-22)" at the end.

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
| `deleteSpace*`, `deleteSpaceCascade*`, `deleteTaggedRows` | `AccountSession.deleteSpace`. The core asks the app to observe the Space and to take every window off it (two effects, `onEffect`) and deletes the rows after the app answered that the windows left | Done on this branch since step 2b: the user's deletion goes through the core (`SpaceManager` → `DataCoreSpaceWriter.delete`, `DataCoreSpaces.swift`), and the app answers the two Space effects (`DataCoreSpaceEffects`) |
| `profile(with:)`, `upsertProfileDisplayNames` | The Profiles family; rows come from `InitializeAccount`; a new Profile through `AddProfile` (ABI 1.17); the user's rename through `RenameLocalProfile` (ABI 1.25); a store follows the device's native Profiles at every mount and in both works (ABI 1.34); a round renames a native Profile after the account (ABI 1.21) | Done in slice M1 (2026-11-19): every creator of the app goes through `AddProfile` and both rename sites through `RenameLocalProfile` ([Profiles inventory, slice M1](#profiles-inventory-slice-m1-2026-11-19)). Since R6 (P2 part 2) `upsertProfileDisplayNames` is reached only by the backup export, for the backup's own names (open point 17) |
| `deleteProfileRowCascadeThrowing` | A round deletes a native Profile that another device deleted (ABI 1.22) | The user's local deletion of a Profile goes through the core since R5 (core ABI 1.45, decided by the owner on 2026-11-19; see the R5 section below) |
| `fetchBookmark*`, `bookmarksPublisher`, `getTab(by:)` | The Bookmarks family: every visible tree, parents first | Ready. Images are not listed |
| `createBookmark*`, `createDirectory*` | `CreateBookmark`, `CreateFolder` | Ready |
| `moveBookmark*`, `moveBookmarks*`, `moveSelectedBookmarks` | `MoveBookmarks`, `MoveBookmarkSelection` | Ready |
| `updateBookmark*`, `updateBookmarkSplitLayout` | `RenameBookmark`, `EditBookmark` | Ready |
| `deleteBookmark*` | `DeleteBookmarks` | Ready |
| `createDirectoryWithBookmark(s)`, `cloneBookmarks` | `CreateFolderWithBookmarks` (ABI 1.27), `CloneBookmarks` (ABI 1.29), each one transaction of at most 1,000 rows | Ready. The core refuses a missing parent and the whole copy where legacy skips a row |
| `convertBookmarksToPinnedTabs`, `convertPinnedTabToBookmark` | `ConvertBookmarksToPins`, `ConvertPinToBookmark` (ABI 1.28) | Ready in the core; usable when the Pins family moves too |
| Browser import: `saveArcBookmarksToLocalStore`, `saveChromiumBookmarksToLocalStore`, `reorderImportedBrowserFolders` | `ImportBookmarks` in chunks of at most 1,000 rows (ABI 1.31) | Ready. No counterpart of `reorderImportedBrowserFolders` |
| `updateLastSeen` | The work `MarkRowSeen` (ABI 1.26) | Ready. Every mark that changes a row re-reads the family |
| `updateTabFavicon`, `updateTabFaviconsThrowing` | The works `SetRowImages` and `ReadRowImages` (ABI 1.30); the rows carry presence and the revision as the image tag | Ready. URLs compare as exact strings |
| `updatePinnedTabFavicon` | The work `SetRowImages` (a Pin has one image) | Ready |
| `getAllPinnedTabs`, `pinnedTabsPublisher`, `isPinnedTabInActiveScope` | The Pins family: the Pins of the actual scope by owner and index | Ready |
| `pinnedTabScope`, `pinScopeGeneration` | The Pins family: scope, generation, pending request | Ready |
| `changePinnedTabScope` | `ChangePinScope`, `ApplyPinScope`, `CancelPinScope` | Ready |
| `createPinnedTab*`, `createPinnedTabsForCrossWindowDrop` | `CreatePins` | Ready |
| `moveOrCreatePinnedTab*`, `transferPinnedTab` | `TransferPin`, `CreatePins` | Ready. A move inside one owner keeps the IDs (`Changed` or `Unchanged`); a move to another owner allocates new IDs (core `docs/local-transactions.md`, "Stable-scope pin transfer") |
| `removePinnedTab*`, `removeActivePinnedTab*`, `removePinnedTabUnit` | `DeletePin` | Ready |
| `updatePinnedTab`, `updateActivePinnedTab*` | `EditPin` | Ready |
| `updatePinnedSplit`, `clearPinnedSplit`, `updatePinnedSplitLayout`, `updateTabSplitPartner*` | `SetPinSplit` | Ready |
| `healDuplicatePinnedTabRows`, `relineagePinnedTabThrowing` | Pin identity repair of the core | **Repair cases are not in the read model, and the two repair commands are not in the schema** |
| `getAllURLRules`, `readableURLRules`, `urlRulesPublisher` | The Rules family, by target | Ready |
| `applyURLRuleEditsThrowing` | `EditRules` | Ready |
| The synced preferences in the preference domain with their sidecars (`SyncableSettings`) | The Settings family and `EditSetting` for the ten ordinary settings of the core's registry | Done on the branch (2026-11-18): the mounted store's registers are the source and the preference domain is their cache ("Synced settings inventory" below); the registries agree key by key and value by value |
| Every `apply*SyncBatch`, cursor, mapping and marker writer under `Sources/Sync` | The core's own sync | **Removed with the legacy engine on 2026-11-22; the core's own sync runs since step A4.** History: since core `2c3af30` (pinned now: `58ea673`) the driver has its first parts: the startup up to `ready` for an account whose Profiles are all mapped, and the rounds, which pull and publish. For them the app must read the device private key from the Keychain (`completeEffect(_:deviceKey:)`), send the core's requests with the account's token (`GET` and `PUT` to the key service as JSON, `POST` of the sync command as raw bytes) and hand each answer back at once with its `Date` and `Retry-After` header values (`httpResponse`, `httpNoResponse`), and answer the native Profile list whenever the core asks (`profilesObserved`). Since that pin the app must also answer the two Space effects for a Space that another device deleted, and it can ask for a round (`requestSync`). Since then the core also creates, registers and adopts Profiles, renames and deletes native Profiles after a pull, has first-time setup except joining by approval, opens the invalidation stream and routes its hints for Chromium, sweeps and follows the Pin scope (core `bc1a044`, ABI 1.24). The app answers the requests to the sync service, the device key and the stream (`DataCoreEffects`, [the integration page](phi-data-core.md#effects-the-app-answers)); the native Profile effects are answered since slice S2 with the device's record ([the integration page](phi-data-core.md#the-native-profile-record)), and the Space effects and the hints for Chromium since slices S3a and S3b; nothing starts the core's sync, so the legacy engine still does all sync |
| The key layer under `Sources/Sync/Keys`: `AccountKeyManager.bootstrap` and `joinWithRecoveryCode`, `KeyLayerViewModel`, `DeviceKeyStore.loadOrCreatePrivateKey`, `KeyEnvelopeAPIClient` | First-time setup of the core | **Used since steps A3 to A5; the legacy key layer was removed on 2026-11-22.** History: since ABI 1.7 the core has its first step: `createAccountKeys(show:)` and `confirmRecovery(code:)` create the keys of a new account. The app answers `createDeviceKey` with what `loadOrCreatePrivateKey` returns, shows the code that `show` receives, and sends what the user typed. The order differs from `bootstrap`: the core creates the keys with the service only after the user typed the code again, so the page that shows the code comes before any request that creates something (core plan, open point 22). Since ABI 1.8 `registerDevice(name:platform:)` does what `registerThisDevice` and the first read of the domain key do: the app passes the device name and the platform that it sends today. Unlike `registerThisDevice` the core never rotates the device key after a refused registration: it answers `joinRequired` or `revoked` and registers nothing again by itself. Since ABI 1.9 `reviewPairing()` and `confirmPairing()` do what the pairing sheet does for an account that holds no Profile yet: the sheet shows the Profiles of the device, and its confirmation is `confirmPairing()`. For an account that holds Profiles or Spaces the core answers `choicesRequired` with a view (ABI 1.11): the Profiles and the Spaces of both sides, as `PairingWizardViewModel` loads them, and the initial selection of each Profile, as `ProfilePairingModel.initialSelections` gives it. `confirmPairing(choices:)` takes the decisions that the wizard submits. Since ABI 1.14 `evaluatePairing(choices:)` answers what `ProfilePairingModel` and `SpacePairingModel` compute for the pages: the options of each picker, the Space suggestions and the overwrite differences. `PairingFlowPlan` (which pages show, the automatic decisions and the method step) stays in the app; its predicates can be read from those rows. Since ABI 1.15 `previewReplace()` answers what the confirmation page of "use your account's data" shows (`ReplaceLocalReview`: `extraLocals`, `defaultUnavailable` and the two count columns), and `replaceLocalData(operation:removing:)` does to the Phi rows what `PhiLocalDataReset.clear` does. What stays in the app: stopping imports and agent tasks and closing windows before the call, deleting the Chromium data of the Profiles that the answer names, keeping the operation and those Profiles where the marker `sync.pairingLocalReset` is kept now, and sending the replace decisions for the pairing that follows. Two differences: the core replaces only when the Profiles that the app names are the ones that it works out itself, and it offers no replace for an account without data also when another device created that account, where the wizard shows the method step. Since ABI 1.16 `inspectSetup()` answers what the app reads at its start from `SyncPairingEnrollment` (`isPaired`, `requiresRecoveryConfirmation`) and what decides the first phase of `KeyLayerViewModel`: the stage of the setup and the call that goes on. `cancelJoin()` cancels a join with the recovery code before the pairing; the app's own join registers the device at once and has no such step, and the core's cancellation does not take the device out of the account. Since ABI 1.17 `addProfile(operation:name:)` is the core's way to a new Profile: where the app calls `LocalProfileCreating.createProfile(displayName:)` for the user, it will ask the core, which asks the app back to check the name, to make the Profile for the operation and to list its Profiles. The app must keep which creation each Profile was made for and the Profile's incarnation, and answer from that alone; the creation API as it stands does not keep either. The core refuses a choice that its model would set aside, where the wizard's model resets it. Since ABI 1.12 a `createLocal` decision is `choices.create`: the core asks the app for the name check and for the Profile (`checkProfileNames`, `createProfile`), where `SyncKeyController` checks the names, picks the suffix from 2 to 50 and calls the app's Profile creator itself today. The core's request names the creation, and the app must be able to say after a crash whether that creation made a Profile, which the current creator cannot. Since ABI 1.10 `joinWithRecovery(code:name:platform:)` followed by `registerDevice(name:platform:)` do what `AccountKeyManager.joinWithRecoveryCode` does: the first reads the account's keys and tries the code that the user typed on them, the second registers the device as for a first device. The app answers `createDeviceKey`, which is what `DeviceKeyStore.loadOrCreatePrivateKey` does today. Joining by approval is not in the core |
| Pairing reset: `wipePhiOwnedItemsForPairingReset`, `phiDataCounts`, `recreate`/`rebindDefaultSpaceForPairingResetThrowing`, `deleteProfileRowsForPairingResetThrowing` | The reset flows of the core | In the host schema (`ReplaceLocalData`) and used since X-Mac (2026-11-22); the legacy writers were removed with the engine |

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
| Cold start | `SpaceManager.bind(to:)` fetches the Spaces synchronously on the main thread before Chromium starts, because the restored windows paint before a queued task would run (`SpaceManager.swift:8308` and the comment below it) | Decided by the owner on 2026-11-17: a bounded wait of about half a second, with today's behaviour on a timeout. Built: `bind` calls `AccountDataCore.openWithinDeadline()` (500 ms; Profiles, Spaces, URL rules and, since 2026-11-18, the synced settings read inside the wait), so the read model is loaded when `bind` returns in the common case ([the bounded wait](phi-data-core.md#the-cold-start-the-bounded-wait)). The legacy seed ended when the Spaces readers moved (2026-11-18). Open: a measurement on a real launch |
| IDs of new objects | The app mints the ID of a new Space (`SpaceManager.createSpace` returns it and shows the Space at once) and a Pin row takes the GUID of its live tab (`LocalStore.createPinnedTab(guid:)`) | The core mints IDs. `AccountSession.plannedIDs` answers them before the command is sent, so a new Space can be shown under its real ID and removed on a rejection. Open: a Pin's live tab takes the planned ID, or the adapter keeps a map |
| Guest mode | A store of a default account; on login the guest data is planned, imported and the source closed (`GuestDataMigration.swift`) | Decided by the owner on 2026-11-17: the guest uses its own core store, which never syncs and is left behind at sign-in; moving its data into the account is not M5 work. On this branch the guest mounts that store (`DataCoreMountOwner`, see [the guest's store](phi-data-core.md#the-guests-store)) and sign-in no longer calls the legacy import, which stays as the M6 reference. Like an account's, the guest's legacy store goes when its families switch to the core |
| Backup export and import | The export zips the data directory; the import opens the imported store itself and rewrites Profile IDs (`AppController+UserDataBackup.swift`) | The core's files are in the same directory. A restored core store must get a new store identity, and nothing rewrites Profile IDs in it. The device's record of native Profiles (`Phi Native Profiles.json`) is outside `Phi/` and is not exported; the Profiles that the import makes get incarnations at their first observation. Since slice M1 the import makes its missing Profiles through `AddProfile` in the store that is mounted, which the import then replaces; the store that it puts in place follows the device at its next mount (it takes those Profiles in, and its Profiles that this device lacks are unavailable, their Spaces hidden) |
| Time Machine | The snapshot copies the data directory; a helper restores it | The same question as the backup import |
| Clear data and account deletion | Remove the directory and the key items | The core's control files and the session must be closed first |
| Legacy data of an existing account | The legacy store, the sync cursors under `users/<id>/sync/`, the mappings in the account preference file | The import of the core (its milestone M6). Since M6 it runs at the account's first bind (`phi-data-core.md`, "The import of legacy data") |
| Tests | The app-hosted tests that named the store | Converted to the core-backed fixture or deleted on 2026-11-22 (see the test section of `phi-data-core.md`) |

## Spaces inventory (2026-11-17)

At the Mac branch `0f8842cb`. Readers of `SpaceManager.spaces` and of its API (the
strip, the switcher, Search, scripting, the settings, Library, Kiosk, onboarding,
window restoration) do not touch the store: they follow `SpaceManager`, so the switch
is at the store's call sites below. "Part" refers to the cut in
[the integration page](phi-data-core.md#the-spaces-family).

| Call site | Reads or writes | Replaced by | Part |
| --- | --- | --- | --- |
| `SpaceManager.bind` seed, `getAllSpaces` (`SpaceManager.swift:8417`) | The list at bind, synchronously | Read model, loaded by the bounded wait; not loaded on a timeout (no Spaces until the snapshot) | 2 |
| `SpaceManager.bind`, `spacesPublisher` (`:8449`) and the orphan sweep of agent Spaces (`:8443`) | Every list change | The read model's `published` for `.spaces`, mapped by `DataCoreSpaceRows` | 2 |
| `isProfileInUse` (`:1268`), `performColdStartRepair` (`:3921`), `boundProfileId(forSpaceId:)` (`:4266`), `spaceId(boundTo:preferring:)` (`:4337`), `restoredSpaceTarget` (`:4439`), `handleLoginCompleted` (`:8298`) | Synchronous reads of the list | `DataCoreSpaceRows.spaces` of the model; nil while not loaded | 2 |
| `ensureDefaultSpaceForCurrentAccountIfReady`, `ensureDefaultSpace` (`:4375`) | Creates the default Space | First rows (`ensureDataCoreFirstRowsIfReady`), already sent | 2 (removal) |
| `createSpace` (`:5693`), its callers `CreateSpacePanel`, `BrowserMigrationRunner:282`, `AgentSpaceManager:714`, `AgentSpaceRouter+Management:134` | Create | `DataCoreSpaceWriter.create` (planned ID, optimistic value) | 1 done, 2 wiring |
| `AgentSpaceManager:713-720`, `claimPrewarmedAgentContent` | Names the new Space's ID before it exists | No equivalent: the core mints the ID (open point 46) | Open |
| `renameSpace`, colour, icon, `updateSpace` (`:6418`, `:6423`, `:6437`) | Edit | `DataCoreSpaceWriter.edit` (`EditSpace`) | 1 done, 2 wiring |
| `changeProfile`, `changeSpaceProfile` (`:6952`) | Rebind; the legacy body also retags the Space's bookmarks and, under the Space Pin scope, its Pins (`LocalStore+Space.swift:225-251`) | `DataCoreSpaceWriter.rebind` (`RebindSpace`); the retag of the legacy bookmarks and Pins stays a legacy write without the Space row | 1 done, 2 wiring |
| `reorder`, `reorderSpaces` (`:7183`) | Reorder | `DataCoreSpaceWriter.reorder` (`ReorderSpaces`, the complete strip) | 1 done, 2 wiring |
| Default role (`currentDefaultSpaceId` and its mirror, `:1151-1200`) | Derived from the order and mirrored with the legacy engine | The snapshot's `defaultSpace`; `SetDefaultSpace` through `DataCoreSpaceWriter.setDefault`; the mirror gets no account order since step 2a | 1 done, 2b wiring |
| `finishDeletingSpace`, `deleteSpaceCascadeThrowing` (`:6563`, `:6580`), callers `SpacesStripView:1760`, `SpacesSettingsView:788`, `AppController+Menu:2861`, `AgentSpaceManager:768`, `:1435`, `AgentSpaceRouter+Management:291` | Delete; the legacy body also deletes the Space's bookmarks and Pins and marks its URL rules deleted (`LocalStore+Space.swift:461-497`) | `AccountSession.deleteSpace` with the Space effects (S3a); the legacy rows of the other families go in the legacy store without the Space row | 2 |
| `applyRemoteRebind` (`:6985`), `deleteSpaceForPairingReset` (`:6656`), `rebindDefaultSpaceForPairingReset` (`:6741-6753`) | The legacy engine's writes | Unreachable since step 2a (the engine is not built); the core's sync later | 2a done |
| `PhiChromiumCoordinator:612-653` (counts, `profileRowIds`, `recreateDefaultSpace`, `wipePhiOwnedItems`, `removeProfileRows`), `:1382` (`spacesPublisher` drives the legacy push) | The legacy engine's pairing reset and push | Unreachable since step 2a: the reset runs only for an engine's pairing, the push subscription is in `startPhiSyncIfReady`; the core's `previewReplace`, `replaceLocalData` and sync later | 2a done |
| `ProfileManager:375`, `:429`, `LocalStore.deleteProfileRowCascadeThrowing` (`LocalStore.swift:1236-1242`) | A Profile's deletion removes its Spaces | No Space command for it while Profiles stay legacy (open point 47) | Open |
| `Sources/Sync/Phi` (`PhiSyncEngine`, `PhiSpaceLocalAccess`, `SyncableSpaces`, `PhiSpaceSyncState`, `PhiLocalDataReset`) | Pull and publish of Spaces | Not started since step 2a (`PhiChromiumCoordinator.swift:529-536`); the code stays as the M6 reference | 2a done |
| `BrowserMigrationWizard:458`, `spaceCount` | The count of Spaces | The model's strip count | 2 |
| `GuestDataMigration` | Guest import | Not called since the guest's store; the M6 reference | None |
| Space themes (`setTheme`, `spaceThemeDidChange`) | The account's defaults, not the legacy store | Stay app state in this slice; the core's appearance commands are unused (open point 48) | Open |

What has no replacement yet: a creation under an ID that the app chose (the agent
prewarm), a deletion of the Spaces of a Profile while Profiles stay legacy, and the
legacy engine's Space paths until the core's sync starts.

Found in step 2b (2026-11-18), open point 49 of the core's M5 plan: the legacy code of
the families that stay legacy reads the legacy Space rows (`SpaceModel`), so a Space
that only the core holds is missing for it.

| Legacy reader of Space rows | What it decides | Without a legacy row |
| --- | --- | --- |
| `LocalStore.importTargetSpaceIsWritable` (`LocalStore+Bookmark.swift:1673`; callers `:550`, `:673`, `:1096`, `:1221`) | Whether bookmarks may be imported, cloned or moved into a non-default Space | Refused: the browser import, a clone and a move into a new Space are dropped |
| `isBookmarkRoot`, `canonicalRootGuids`, `existingBookmarkRoot` (`:2332`, `:1830`, `:1793`) | Which folder is a Space's root, so that it cannot be moved or deleted | A new Space's root is an ordinary folder for them |
| `profileId(ofSpaceId:)` (`:2312`) | The Profile of a Space for bookmark writes | Nil |
| Pin scope owners (`LocalStore+PinnedTabScope.swift:613`, `:656`) | The owners of Space-scoped Pins when the scope changes | A new Space has no Pins after a change to the Space scope |
| `PhiBookmarkLocalAccess` and the batch landing (`LocalStore+Bookmark.swift:2522`) | The legacy engine's bookmark landing | Unreachable since step 2a |

### URL rules inventory (2026-11-18)

| Call site | Reads or writes | Now |
| --- | --- | --- |
| `SpaceManager.bind` seed (`readableURLRules`) and the `urlRulesPublisher` subscription | The routing cache | `storeURLRules(of:)` and `DataCoreRuleRows.updates` |
| `reloadURLRulesFromStore` (after edits, deletions, the editors, the reset paths) | The routing cache | `storeURLRules(of:)`; nil keeps the previous cache |
| `URLRouter`, `pushRoutingTableToChromium`, `rules(forSpaceId:)`, `allRules`, the external-open hold (`hasLoadedURLRules`), the editors' display | The cache | Unchanged |
| `URLRulesEditor` (`SpaceURLRulesEditor.swift`), `AgentSpaceRouter+Management` add, update, delete | `SpaceManager.applyRuleEdits` | One `EditRules` batch |
| `AgentSpaceRouter+Management.storedRules` (`:622`) | `getAllURLRules` | `storeURLRules(of:)` |
| `LocalStore.deleteSpaceOwnedRowsThrowing` (step 2b) | Soft-deleted the Space's rules | No longer touches rules: the core's `DeleteSpace` removes them |
| `PhiURLRuleLocalAccess`, the coordinator's `urlRuleChangesPublisher` (`:1434`), the pairing reset counts and wipe | The legacy engine | Unreachable (engine not started), unchanged |
| `GuestDataMigration`, `AppController+UserDataBackup`, `TabDataModel` schema migration | The guest import, the backup flows, an older store's upgrade | Unchanged (not called; open point 17; legacy data only) |

No legacy code of the families that stay on the legacy store reads URL-rule rows.

### Space themes inventory (2026-11-18)

Readers and writers of a Space's theme, opacity and presentation, and their state after
the theme slice (docs/phi-data-core.md, "The Space themes"). Line numbers of
`SpaceManager.swift` at the slice.

| Call site | Reads or writes | Now |
| --- | --- | --- |
| `themeId(forSpaceId:)`, `resolvedThemeId`, `themePalette`, `overlaySaturation`, `effectiveOverlaySaturation`, `pureThemeSliderValue`, `effectivePureThemeSliderValue`, `hasThemeCustomization`, `applyingSaturation`, `applyingPureThemeBrightness`, `resolvedTheme` | Reads the defaults maps | Read `coreSpaceThemes` (`:209`) |
| `setTheme` (`:7480`), callers the theme picker, `CreateSpacePanel`, `BrowserMigrationRunner` | Writes `spaceThemeIds`, drops the palette, recolours the Space | `SetSpaceTheme` with the resolved colour |
| `setThemePalette` (`:7428`), `previewThemePalette` (UI only) | Writes `spaceThemePalettes` | `SetSpacePresentation.theme_palette`; the preview is unchanged |
| `setOverlaySaturation` (`:7593`) | Writes `spaceThemeSaturations` | `SetSpacePresentation.overlay_*_saturation`, or the palette path as before |
| `setPureThemeSliderValue` (`:7681`) | Writes `spacePureThemeSliderValues` | `SetSpacePresentation.pure_theme_slider`, or the palette path as before |
| `migrateLegacyFollowGlobalPinsIfNeeded` (`:549`) | Pins unpinned Spaces to the global theme | `setTheme` for each, through the core |
| `clearThemeRecords` (`:7789`) | Removes every map's entry | Drops the cached theme only |
| `applyRemoteThemeState` | The legacy engine's landing | Unreachable (engine not started), unchanged |
| `AccountUserDefaults` guest-theme copy (`:242`, `:286`) | The legacy guest import | Not called |

### State after step 2b (2026-11-18)

Built, not run. Every row above, by its call site:

| Call site | Now |
| --- | --- |
| `bind` seed | `storeSpaces(of:)`: the read model's strip, loaded by the bounded wait in the common case; no Spaces while not loaded |
| `bind` subscription and the agent orphan sweep | `DataCoreSpaceRows.updates` from `AccountDataCore.readModels`; the sweep runs at the first delivery |
| `isProfileInUse`, cold-start repair, `boundProfileId`, `spaceId(boundTo:)`, `restoredSpaceTarget`, `handleLoginCompleted` | `storeSpaces(of:)`; `isProfileInUse` answers "in use" while not loaded |
| `ensureDefaultSpace` | Not called: the default Space is part of the first rows |
| `createSpace` and its callers | `DataCoreSpaceWriter.create` with the planned ID and the optimistic row; a refusal republishes the core's strip. The browser migration waits for the new Space to reach the interim lookup (`createSpaceReadyForContent`) before it writes its Bookmarks and Pins; since B2 it waits for the core's answer to the creation instead |
| Agent prewarm | The tree is made only with a mount and keyed by the ID planned under a reserved operation (ABI 1.33); `createSpace(spaceId:)` refuses an ID without its reservation |
| Rename, colour, icon | `DataCoreSpaceWriter.edit` |
| Change of Profile | `DataCoreSpaceWriter.rebind`, then `LocalStore.retagSpaceRowsThrowing` on the legacy bookmarks and Pins (since F2 the Pin facade's `spaceRebound`; since B2 Pins only, the core moves the bookmarks) |
| Reorder | `DataCoreSpaceWriter.reorder(requesting:)`, completed with the strip |
| Default role | The snapshot's `defaultSpace`; the persisted pointer and its mirror are not read |
| Deletion and its callers | `DataCoreSpaceWriter.delete` with the Space effects, then `LocalStore.deleteSpaceOwnedRowsThrowing` (since F2 the Pin facade's `spaceDeleted`; since B2 Pins only, the core deletes the bookmarks) |
| Remote rebind, pairing-reset deletion and rebind; coordinator `:606-653`, `:1387`; `Sources/Sync/Phi` | Unchanged legacy code, unreachable: the engine is not started (2a), and the pairing reset runs only after a legacy pairing preview, which needs the engine |
| `ProfileManager.removeLocalRows` | `storeSpaces(of:)`; open point 47 needs no code while Profiles stay legacy: the reachable Profile deletion refuses a Profile with Spaces |
| Migration wizard count, bookmark export's Space name (`AppController+Menu.swift:1705`), the Profile executor's import check (`DataCoreChromiumProfiles.swift:52`), the facade's `localSpaceProfileIds` | `storeSpaces(of:)` |
| `GuestDataMigration`, backup export and import (`AppController+UserDataBackup.swift:937`, `:1178`, open point 17) | Unchanged: the guest import is not called; the backup flows read the Space rows of an imported backup's legacy store and stay undecided |
| Space themes | Unchanged, the account's defaults (open point 48) |
| The five legacy readers of Space rows | The interim lookup (`LocalStore.spaceFacts`), see the integration page; the engine's landing (`:2522`) is untouched and unreachable. Since B2 only the Pin scope's Space owners are reachable |


### Synced settings inventory (2026-11-18)

The ten synced settings (docs/phi-data-core.md, "The synced settings"). Readers and
writers outside `Sources/Sync/` and `Sources/DataCore/`, line numbers at this slice.
"Told by" is how a change reaches the app today; the legacy engine published a local
change from its debounced `UserDefaults.didChangeNotification` push and applied a
pulled value with `SyncableSettings.apply` (write, sidecars, `.phiSyncedSettingsDidApply`).
Core keys and value spaces: `include/phi_host.proto` `SettingKey`, `crates/phi-core/src/settings.rs`
`Key::accepts`.

| Setting (`UserDefaults` key) | Core key, values | Readers | Writers | Told by |
| --- | --- | --- | --- | --- |
| `openNewTabPageOnCmdT` | `OPEN_NEW_TAB_PAGE_ON_CMD_T`, boolean | `BrowserState+Split.swift:1690`, `SpaceManager.swift:11153`, `SpaceSessionController+Actions.swift:20,47`, `FeedbackOutbox.swift:1273`, `AppControlle+LaunchInfo.swift:359`, Chromium through `PhiChromiumCoordinator.swift:1949` (`shouldAutoCreateTabInEmptyWindow`) | `GeneralSettingView.swift:408` (`@AppStorage`), `OnboardingWindowController.swift:205` | Read at use; Chromium asks at use |
| `alwaysShowURLPath` | `ALWAYS_SHOW_URL_PATH`, boolean | `WebContentAddressBar.swift:45,78,80`, `WebContentAddressBarMenu.swift:207`, `AppControlle+LaunchInfo.swift:378` | `AdvancedSettingsView.swift:10` (`@AppStorage`), `WebContentAddressBarMenu.swift:213` | `didChangeNotification` (`WebContentAddressBar.swift:76`) |
| `alwaysShowBookmarkBar` | `ALWAYS_SHOW_BOOKMARK_BAR`, boolean | `WebContentViewController.swift:3263`, `AppController+Menu.swift:3750,3757` | `AppController+Menu.swift:1614` (View menu) | `didChangeNotification` (`WebContentViewController.swift:3282`); the menu reads when it validates |
| `showBookmarkBarOnNewTabPage` | `SHOW_BOOKMARK_BAR_ON_NEW_TAB_PAGE`, boolean | `WebContentViewController.swift:3264`, `AppController+Menu.swift:3763` | `AppController+Menu.swift:1641` | As above |
| `suppressCloseIncognitoSpaceWarning` | `SUPPRESS_CLOSE_INCOGNITO_SPACE_WARNING`, boolean | `SpaceManager.swift:8977` | `SpaceManager.swift:8991` (the confirmation's "Do not ask again") | Read at use |
| `layoutMode` (fallback: the superseded `traditionalLayout`, `navigationAtTop`) | `LAYOUT_MODE`, `balanced`, `performance`, `comfortable` (`LayoutMode`) | `loadLayoutMode()` at about 70 places: `BrowserState.swift`, `SpaceManager.swift`, the Sidebar, `SpaceSessionController*`, `MainSplitViewController.swift`, `ShellSplitViewController.swift`, `WebContent*`, `FloatingSidebar*`, `OmniBoxContainerViewController.swift:466`, `TabAreaContextMenuHelper.swift:67`, `AppController.swift:334`, `AppController+Menu.swift`, `CommandDispatcher.swift:163`, `PhiChromiumCoordinator.swift:3941` | `saveLayoutMode` from `GeneralSettingView.swift:156`, `LayoutModeSettingView.swift:19`, `TabAreaContextMenuHelper.swift:153`, `AppController+Menu.swift:1764-1768`, `LayoutSelectionViewController.swift:134`, `OnboardingWindowController.swift:204`; `@AppStorage` at `GeneralSettingView.swift:143`, `LayoutModeSettingView.swift:9` | `didChangeNotification` (`AppController+Menu.swift:328`, `WebContentViewController.swift:898`, `MainSplitViewController.swift:212`, `ShellSplitViewController.swift:144`, `SidebarHeaderView.swift:488` and others) |
| `autoPictureInPictureMode` | `AUTO_PICTURE_IN_PICTURE_MODE`, `off`, `normal`, `parked` | `AdvancedSettingsView.swift:59`, `AppControlle+LaunchInfo.swift:384`, Chromium through `PhiChromiumCoordinator.swift:1962,1966` | `AdvancedSettingsView.swift:37` (`@AppStorage`), `:64` (`saveAutoPictureInPictureMode`) | Chromium asks at use |
| `PhiUserAppearanceChoice` | `APPEARANCE`, integer 0 (system), 1 (light), 2 (dark) | `ThemeManager` in memory (`ThemeManager.swift:183`, read at its start and on `.phiSyncedSettingsDidApply`), `AppControlle+LaunchInfo.swift:354`; the windows' theme contexts follow `ThemeManager` (`BrowserThemeContext.swift:220`) | `ThemeManager.userAppearanceChoice` (`ThemeManager.swift:74`) through `setUserAppearanceChoice` from `GeneralSettingView.swift:197`, `SpaceThemeEditorView.swift:496`, `AppController+Menu.swift:1778`, `AppController+Debug.swift:335`, `ThemeExample.swift` (debug) | `ThemeManager`: `NSApp.appearance`, `appearancePublisher` |
| `PhiCurrentThemeId` | `THEME`, nonempty text | `ThemeManager` in memory (`ThemeManager.swift:189`, at its start and on `.phiSyncedSettingsDidApply`) | `ThemeManager.currentTheme` (`ThemeManager.swift:64`) through `switchTheme` (`OnboardingWelcomeViewController.swift:152`, `ThemeExample.swift:447`), `applyThemeSnapshot`, and `SpaceManager.publishResolvedDefaultSpaceThemeIfNeeded` (`SpaceManager.swift:7774`: the default Space's resolved theme) | `ThemeManager`: `themePublisher` |
| `PhiSelectionTintEnabled` | `SELECTION_TINT`, boolean | `WindowThemeMessageRouter.swift:177`, `AppControlle+LaunchInfo.swift:368` | `GeneralSettingView.swift:76` (`@AppStorage`) | `didChangeNotification`: the router rebroadcasts the window theme to the extension (`WindowThemeMessageRouter.swift:110`) |

State after this slice, for every row: the readers and writers are unchanged. The
`UserDefaults` place is the cache of the mounted store's register: a delivery writes it
through `SyncableSetting.write` and `.phiSyncedSettingsDidApply` (the legacy pull's
path, so every "Told by" above reacts as before), and a writer's change is sent as
`EditSetting` by the mirror that watches the places (`DataCoreSettings.makeMirror`),
with the core's value put back when it is not taken. No Chromium change.

Settings that are not synced and stay app state (device-wide `UserDefaults`, not in the
core): every other `PhiPreferences.GeneralSettings` case (the kiosk options,
`edgeToEdgeWebContent`, the superseded `navigationAtTop` and `traditionalLayout`, which are
still read as the layout's fallback, tab previews, double-click and directional closing,
link tab groups, the sidebar media player and its presentation mode, the sidebar and top
bar entries, the open and unloaded tab indicators, `keepPinnedTabsLoaded`, short highlight
links, `spacesFeatureEnabled`, Peek View and auto Peek View, the all-Spaces tab switcher),
`sidebarPosition`, `pictureInPictureOnFullscreenDesktops`, the app language,
`PhiThemeSnapshots` and `PhiSavedThemePalettes`, `AISettings`, `AgentSpaces`,
`PasswordManagerSettings`, the download folders, and the account's own defaults
(`activeSpaceId`, the slots). The Pin scope moves with the Pins; the default-Space role is
the Spaces family's.

### Bookmarks inventory after step F1 (2026-11-18)

The survey of 2026-11-18 (67 direct store calls in 12 files, the `@Query` picker, four
model-container hand-offs) and the state of each site after step F1
([the integration page](phi-data-core.md#the-bookmark-facade)). "Facade" means the
site reads or writes only through `BookmarkStore`; line numbers are those of the survey.

| Site | Before F1 | After F1 |
| --- | --- | --- |
| `BookmarkManager` (`BookmarkModel.swift`): root creation `:339`, publisher `:342`, `mappedModels` `:851-918`, `Bookmark(TabDataModel)` `:948-991`, last-seen path `:436` | `createDefaultRootDir`, `bookmarksPublisher` with `TabDataModel` rows | Facade: `treeUpdates` delivers `BookmarkTree` values; `mappedBookmarks`, `Bookmark(BookmarkRecord)`; the legacy root is made inside the legacy `treeUpdates` |
| `BookmarkManager` writes: `addBookmark`, `addSplitBookmark`, `addFolder`, `addFolderWithEditing`, `addFolderFromTabStrip`, `updateFolderIcon`, `updateSplitLayout`, `updateSplitPanes`, `updateBookmark`, `removeBookmark`, `moveBookmark`, `moveBookmarks(plan)`, the live favicon `:869` (W1-W7, W9, W11, W13, W31) | Fire-and-forget `LocalStore` calls; app-minted folder GUIDs | Facade. `addFolder` answers its ticket (the folder's ID), `addFolderFromTabStrip` is one `createFolderWithBookmarks`, the root placeholder resolves to the root |
| `BrowserState.swift`: Space move `:2326`, copy `:2338`, selection move `:2738`, multi-delete `:2766`, bookmark into a new folder `:2792`/`:2811`, tab to bookmark `:8491`, group to folder `:8626`, Pin to bookmark `:8698`, Pin split to bookmark `:8769` (W10, W14-W21) | Direct calls; nine app-minted GUIDs | Facade; every GUID is the store's answer; the selection moves into the new folder after its answer. The Pin halves of W20, W21 and W22 stay legacy writes (F2), as they were separate writes before |
| `BrowserState+Bookmark.swift`: `createDirectory` `:118`, `addBookmark` `:122`, split bookmark `:169`, `:208`, last seen `:239`, `:447`, saved URL `:510` (W8, W24, W25, W30) | Direct calls | Facade (`createFolder`, `createBookmark`, `markSeen`, `edit`); `addSplitBookmarkInNewFolder` for the menu's "New Folder…" of a split (`Tab+Sidebar.swift`) |
| Editors: `BookmarkModel+Sidebar.swift:473-512`, `SpaceSessionController+Actions.swift:362-401`, `BookmarkManagerViewController.swift:659`, `:1214-1296`, `LibrarySpaceManagementView.swift:819-855` (W12, W26, R11 hand-offs) | The model container for `@Query`; `createDirectory(guid:)` with a minted GUID; `moveBookmark` behind it relying on FIFO | Facade: `BookmarkFolderSource` (a tree and its deliveries) replaces the container; "New Folder" answers the store's ID; the move waits for the folder (`moveBookmark(guid:toFolderGuid:)`) |
| `EditPinnedTabView.swift:951-1010` folder picker (R11) | `@Query` over `TabDataModel`, `node.children` | Facade values (`BookmarkTree.folderOutline`); `import SwiftData` dropped from the file |
| Library: drag checks `:204`, `:664`, `:801`, Space move `:643` (R9, W15) | `getTab(by:)`, `moveBookmarks` | Facade (`record(id:)`, `moveToSpace`) |
| Library conversions `:546`, `:567` (W27, W28) | `convertBookmarksToPinnedTabs`, `convertPinnedTabToBookmark`, one transaction with the Pins | Step F2: the Pin facade's `convertBookmarksToPins`, `convertPinToBookmark`, still one transaction |
| Agent API `AgentSpaceRouter+Management.swift:1327-1486` (R5-R7, W29) | `fetchBookmarks`, `fetchBookmark`, `getTab`, writes with minted GUIDs | Facade (part 2): the tree, `record(id:)`, and the writes; the agent gets the IDs the store answered |
| Scripting `PhiScriptingService.swift:739` (R8) | `fetchBookmarkTabs` | Facade (part 2): the trees of the Spaces, sorted by last seen |
| Favicon backfill `FaviconBackfill.swift:116`, `:161` (R10, W32) | `getTab`, `updateTabFavicon` for bookmarks and Pins | Facade for bookmarks (part 2: `record(id:)`, `setImage`); Pins through the Pin facade since F2 |
| `BrowserMigrationRunner.swift:327`, `:351`; `BrowserDataImporter.swift:1165-1189` (R3, R4, W33-W35) | Row walks, `saveArcBookmarksToLocalStore`, `saveChromiumBookmarksToLocalStore`, `reorderImportedBrowserFolders` | Facade (part 2): the tree for the backfill's walk; imports in chunks of at most 1,000 rows (`importBookmarks`), then `reorderImportedFolders` |
| Engine and reset readers `LocalStore.swift:887-1080`, `phiDataCounts` (R15, R16) | | Unreachable on the branch, unchanged |
| Space interim `SpaceManager.swift:6673`, `:15548` (W36); guest and backup (W37) | | Unchanged (Space family, M6, open point 17) |

### Pins inventory after step F2 (2026-11-18)

The survey of 2026-11-18 (27 live reads, 47 direct writes, 16 callers of the three
`BrowserState` split helpers, 7 Space and Profile flows that write Pin rows, about 20
custom-value sites; R and W numbers are the survey's) and the state of each site after step
F2 ([the integration page](phi-data-core.md#the-pin-facade)). "Facade" means the site reads
or writes only through `PinStore`.

| Site | Before F2 | After F2 |
| --- | --- | --- |
| `BrowserState` list: observer, initial load, `makePinnedTab`, metadata sync, editing URL (R1-R5) | `pinnedTabsPublisher`, `getAllPinnedTabs`, `Tab(with: TabDataModel)`, `getTab(by:)` | Facade: `pinUpdates`, `pins(at:)`, `Tab(pin:)`, `record(id:)`; the image writer is `setImage` |
| Scope rebinding (R6, R7) | Lineage and variant matching of the new rows | Gone: the delivery's remap, applied in `rebindPinIdentifiers`; matching by ID |
| Library card (R8), drag and owner checks (R9, R10), edit validation | `pinnedTabsPublisher`, `pinnedTabScope()`, `pinnedTransferOwner`, `getAllPinnedTabs` | Facade: `pinUpdates`, `PinList.units(of:)`, `displayedScope`, `PinOwner.of`, `pins(at:)` |
| Agent API list, add, update, remove (R12, R13, W28-W30) | `getAllPinnedTabs`, `createPinnedTab` with a minted GUID, `getTab`/`isPinnedTabInActiveScope`, `updateActivePinnedTab`, `removeActivePinnedTab` | Facade: `pins(at:)`, `create` answering the ID the agent gets, `record(id:)`, `edit` and `deletePanes` without a place (exact row, active scope) |
| Scripting (R14) | `pinnedTabScope()`, `getAllPinnedTabs` | Facade: `displayedScope`, `pins(at:)` |
| Favicon backfill, Pin half (R17, W27) | `getTab`, `updateTabFavicon(onlyIfMissing:)` | Facade: `record(id:)`, `setImage` with the page and `onlyIfMissing` |
| Scope readers: deletion alert, menu alert, migration wizard, Settings (R18-R21) | `pinnedTabScope()` | Facade: `displayedScope`. Settings' reads of the synced setting (the desired scope) stay: the legacy choice |
| Coordinator mount reseed and follower (R22, W34, W35) | `pinnedTabScopeIfReadable`, `changePinnedTabScope` | Facade: `scopeState()`, `applyScope` (its refusal thrown as the legacy error the follower classifies); the follower's desired scope still reads the setting |
| Engine signal (R23), devices view (R24) | | Unreachable on the branch, unchanged |
| Runtime list consumers (R15, R16, R25) | `BrowserState.pinnedTabs` | Unchanged: the `[Tab]` list is kept |
| Pin a normal tab (W1), its callers, `applyCrossWindowPinnedIdentifiers` | Minted GUID, `moveOrCreatePinnedTab(newGuid:)` | Facade `create` at the anchor; `bindNewPinIdentifier` binds the answered ID |
| Reorder a Pin, a split (W2) | `moveOrCreatePinnedTab` per pane | Facade `move` of the unit |
| Bookmark to Pin, split bookmark to Pins (W3, W4) | Minted GUIDs, `moveOrCreatePinnedTab`, `persistPinnedSplit`, `removeBookmark` | Facade `pinBookmark` (the unit with its layout, then the bookmark's removal); the window closes the bookmark's tabs as `removeBookmark` did |
| Pin to bookmark, split to bookmark (W5) | Bookmark facade create, then `removePinnedTab` per record | Facade `saveAsBookmark` (bookmark, then the named Pins) |
| Unpin, close a split, move out, to a group (W6-W9) | `clearPinnedSplitPartnerReference`, `removePinnedTab`, `clearPinnedSplit` | Facade `deletePanes` or `delete` (verdicts below); the records' links are cleared in memory as before |
| Live split membership change (W10), layout (W11), the three helpers (W12, W13), reconcile (W14) | `removePinnedTab`, `moveOrCreatePinnedTab` per pane, `updatePinnedSplit`, `clearPinnedSplit`, `updatePinnedSplitLayout` | Facade `deletePanes`, `move`, `setSplit`, `clearSplit`, `setSplitLayout`; the helpers keep their names and in-memory patch (`patchPinnedSplitInMemory`, `clearPinnedSplitInMemory`) |
| Split pin `pinSplit` | `moveNormalTabToPinned` per pane, then `persistPinnedSplit` | One facade `create` of the unit with its layout |
| Placeholders (W15) | `removePinnedTab`, minted GUIDs, `moveOrCreatePinnedTab`, `persistPinnedSplit` | Facade `delete`/`deletePanes`, then one `create` of the unit |
| Edit sheet, saved URL, Library edit and new (W16-W18) | `updatePinnedTab(resolving:)`, `createPinnedTab` | Facade `edit` with the place, `create` at the end |
| Library drop, Move to Space, Delete (W19, W22) | `transferPinnedTab`, `removePinnedTabUnit` | Facade `transfer`, `delete`; live tabs detached from the answer |
| Library conversions (W20, W21) | `convertBookmarksToPinnedTabs`, `convertPinnedTabToBookmark` | Facade `convertBookmarksToPins`, `convertPinToBookmark`, one transaction as before |
| Cross-window drops (W23, W24) | `transferPinnedTab`, `createPinnedTabsForCrossWindowDrop` | Facade `transfer` (rebind from the answer in `rebindPinIdentifiers`), `create` at the index, bound after the answer as before |
| Last seen (W25), live favicon (W26) | `updateLastSeen`, `updatePinnedTabFavicon` | Facade `markSeen`, `setImage` |
| Migration runner (W31, W32) | `createPinnedTab` per planned row, `updatePinnedSplit`, drain | Facade `importPins` for the Space's owner, awaited; the report counts the plan's rows, the backfill gets the store's IDs; the planner's lineage goes as the entries' keys |
| Space deletion, Space rebind (SpaceManager, step 2b) | `deleteSpaceOwnedRowsThrowing`, `retagSpaceRowsThrowing` | Facade `spaceDeleted`, `spaceRebound` (bookmark and Pin rows, one transaction as before) |
| Profile deletion, pairing reset (ProfileManager twice, Coordinator) | `deleteProfileRowCascadeThrowing`, `deleteProfileRowsForPairingResetThrowing` | Facade `profileDeleted`, `profileRemovedForPairingReset` |
| Backup Profile ID remap (`AppController+UserDataBackup`) | Rewrites every row of a restored store | Unchanged: an offline rewrite before any store opens, no facade applies (open point 17) |
| Guest import and its receipt rebind | | Not called at sign-in; M6 reference, unchanged |
| Pin repair (W36) | `healDuplicatePinnedTabRows`, `relineagePinnedTabThrowing` | Unchanged, behind the legacy implementation (decision H) |
| Custom values set (BS pin, bookmark-to-Pin, split bookmark, transfer, scope rebind; Split placeholders) | Minted GUIDs, the transfer's mapping, the lineage match | The ticket's IDs, or the answer's remap through `rebindPinIdentifiers`; custom values cleared to "" unchanged |

Unit or row, per caller (what legacy did, and what the facade names):

| Caller | Legacy | Facade | Verdict |
| --- | --- | --- | --- |
| `toggleTabPinStatus`, open and closed solo Pin | `removePinnedTab` of one row after a no-op split check | `deletePanes([id])` | One row, as before |
| `movePinnedTabOut(pinnedGuid:to:)`, solo | `removePinnedTab` of one row | `deletePanes([id])` | One row, as before |
| `movePinnedTabOut(toGroup:)`, solo | one row | `deletePanes([id])` | One row, as before |
| `movePinnedTabOut(toGroup:)`, closed split | `clearPinnedSplit` and every listed pane's row | `delete(all panes)` | The unit; the same rows unless the store links a row the window does not list yet |
| `unpinSplitPanesIntoNormalList` | every listed pane's row | `delete(all panes)` | The unit, as above |
| `unpinClosedPinnedSplit` | `clearPinnedSplit` and every pane's row | `delete(all panes)` | The unit, as above |
| `savePinnedSplitPanes` (a pane left a live split) | the left panes' rows, the rest relinked by `persistPinnedSplit` | `deletePanes(left panes)`, then `move`, `setSplit` | The panes, as before |
| `demotePinnedSplitLeavingPlaceholder` | live panes' rows, then the closed panes' rows | `delete(live panes)`, then `delete(closed panes)` | The unit, as before (the second deletion finds nothing when the first took them) |
| Sidebar Pin to bookmark, solo and split | `removePinnedTab` per named record | `saveAsBookmark` with `deletePanes` semantics | The named rows, as before |
| Library Delete | `removePinnedTabUnit` | `delete([id])` | The unit, as before |
| Library Pin to bookmark | `convertPinnedTabToBookmark` (the unit) | `convertPinToBookmark` | The unit, as before |
| Agent API remove | `removeActivePinnedTab`, one exact row | `deletePanes([id], at: nil)` | One row, as before; the rest of its split is relinked instead of keeping a dangling link (renders the same) |

### Bookmarks after step B1 (2026-11-18)

Step B1 adds the core's implementation of the bookmark facade, `DataCoreBookmarkStore`
([the integration page](phi-data-core.md#the-cores-bookmark-adapter-step-b1-not-wired)),
and changes no call site: every site of the F1 inventory above still reaches the legacy
implementation through `LocalStore.bookmarkStore`. What B2 changes per site, from the
adapter's answers:

| Site (F1 inventory) | In B2 |
| --- | --- |
| `BookmarkManager` reads, the sidebar's restore gate | The first tree comes when the Bookmarks family and its images are read (not in the bounded wait, decision G); nothing is delivered before |
| Creations that bind the ticket's IDs (manager, `BrowserState`, editors, agent API) | Unchanged: the IDs are the core's planned IDs, known at submission |
| Writes into a folder that a flow just created (`whenFolderExists`) | Unchanged; the adapter also runs every write after the answer of the one before |
| Writes that name a missing folder | Refused (`notFound`) instead of the legacy root fallback, `moveSelection` included |
| `commitBookmarkSpaceClone` | A copy of more than 1,000 rows is refused (`tooManyRows`); the alert is B2's (decision D) |
| Favicon backfill, live favicon (`setImage`) | The page guard is the app's canonical match, then the core's exact URL; an image over 256 KiB is refused |
| Browser importer, `reorderImportedFolders` | Computed by the adapter as one `MoveBookmarks`; the sources it knows are those of its own imports |
| Split bookmarks of three or four panes | Panes 3 and 4 are dropped until the core carries them (decision A); B2 waits for it |
| The interim Space lookup (`LegacySpaceFacts`) | Its bookmark readers go; only the Pin scope's Space owners stay until P2 |

### Bookmarks after step B2 (2026-11-19)

Step B2 points `LocalStore.bookmarkStore` at the account's core adapter
(`AccountDataCore.bookmarkStore`; [the integration page](phi-data-core.md#the-bookmarks-family)).
Built, never run. Every row of the F1 inventory above, and the bookmark rows of the other
inventories, by call site:

| Site | After B2 |
| --- | --- |
| `BookmarkManager` reads (`treeUpdates`, the mapping), the sidebar's restore gate | The core's trees; no tree before the family and its images are read, so the gate holds until the first tree or its timeout. A refused structural write delivers the tree again; `applyNonLayoutUpdates` now also takes a split's layout back |
| `BookmarkManager` writes (`addBookmark`, `addSplitBookmark`, `addFolder`, `addFolderWithEditing`, `addFolderFromTabStrip`, `updateFolderIcon`, `updateSplitLayout`, `updateSplitPanes`, `updateBookmark`, `removeBookmark`, `moveBookmark`, `moveBookmarks(plan)`, the live favicon) | The core's commands and works through the adapter; IDs are the core's planned IDs; a folder that is gone is refused (`notFound`) instead of the root; panes 3 and 4 are written |
| `BrowserState.swift`: Space move, copy (`commitBookmarkSpaceClone`), selection move, multi-delete, bookmark into a new folder, tab to bookmark, group to folder | The core through the facade; the copy shows an alert when the core's bound of 1,000 rows refuses it (decision D, `reportBookmarkCopyTooLarge`) |
| `BrowserState.swift` conversions with Pins: Pin to bookmark and Pin split to bookmark (`saveAsBookmark`), bookmark to Pin and split bookmark to Pins (`pinBookmark`) | The interim rule of decision F (`LegacyPinStore`): the core's write first, the legacy Pin write after its answer in the legacy writer's queue, the core's write undone when the Pin write is not taken |
| `BrowserState+Bookmark.swift` (`createDirectory`, `addBookmark`, split bookmark, last seen, saved URL), `Tab+Sidebar.swift` (`addSplitBookmarkInNewFolder`) | The core through the facade; last seen is the work `MarkRowSeen` |
| Editors (`BookmarkModel+Sidebar.swift`, `SpaceSessionController+Actions.swift`, `BookmarkManagerViewController.swift`, `LibrarySpaceManagementView.swift`) and their folder picker (`BookmarkFolderSource`), `EditPinnedTabView.swift` folder picker | The core's trees; before the first tree the picker offers the root placeholder only |
| Library: drag checks, Space move | The core through the facade |
| Library conversions (`convertBookmarksToPins`, `convertPinToBookmark`) | The interim rule of decision F (`LegacyPinStore`): no longer one legacy transaction |
| Agent API (`AgentSpaceRouter+Management.swift`) | The core's trees and writes; the agent gets the core's planned IDs |
| Scripting (`PhiScriptingService.swift`) | The core's trees, sorted by last seen |
| Favicon backfill (`FaviconBackfill.swift`), bookmark half | `record(id:)` and the work `SetRowImages` with the app's canonical page match and the row's exact URL; an image over 256 KiB is refused |
| Browser importer (`BrowserDataImporter.swift`), migration runner (`BrowserMigrationRunner.swift`) | `ImportBookmarks` in chunks of at most 1,000 rows, then `reorderImportedFolders` as one `MoveBookmarks` ranked by the rows' `source`; their favicon backfills read the tree after the import's answer, which comes once the tree shows the import |
| Browser migration's new Space (`SpaceManager.createSpaceReadyForContent`) | Waits for the core's answer to the creation (`DataCoreSpaceCreations.settled`), not for the interim lookup; refused when the core did not create it |
| Bookmark HTML export (`AppController+Menu.swift`) | The manager's tree; ADD_DATE from the row's creation date (none when unknown), LAST_MODIFIED on folders from the row's update date |
| Unified omnibox (`LocalStore+Omnibox.swift`, `OmniboxNativeSearchSnapshot.swift`, `OmniboxNativeSearchAdapter.swift`) | The bookmark half reads `OmniboxBookmarkSource`, a copy of the core's delivered bookmarks, in the same admitted job as the legacy Pins; a bookmark selection is validated against it in the job and again right before the dispatch; each replacement advances its epoch and refreshes the snapshot. Pins stay legacy until P2 |
| `BrowserState+Omnibox.swift` last seen of a bookmark | The facade's `markSeen`, the core's `MarkRowSeen` |
| Space deletion and change of Profile (`SpaceManager`, the Pin facade's `spaceDeleted`, `spaceRebound`) | The core's `DeleteSpace` removes the Space's bookmark tree and `RebindSpace` moves it; the two Pin facade writes touch only legacy Pin rows |
| Profile deletion (`ProfileManager.removeLocalRows`, `profileDeleted`) | Unchanged legacy cascade; on this branch it finds only Pin rows. The Profile's default tree stays in the core (the Profile is absent at the store's next follow; its deletion is R5) |
| The interim Space lookup's bookmark readers (`importTargetSpaceIsWritable`, `profileId(ofSpaceId:)`, `isBookmarkRoot`, `canonicalRootGuids`, `existingBookmarkRoot`, the roots made for a Space only the core holds) | Read only by the legacy bookmark code, which nothing reaches; `waitUntilKnown` is removed. The Pin scope's Space owners (`LocalStore+PinnedTabScope.swift`, two sites) still read the lookup until P2 |
| `LegacyBookmarkStore`, the legacy bookmark bodies (`LocalStore+Bookmark.swift`), `ProfileModel.bookmarkRoot` | Unreachable on the branch: the M6 reference (and the open-source build's path until the open-source slice deleted `LegacyBookmarkStore`; `#if PHI_OSS_BUILD`) |
| Engine and reset readers (`bookmarkChangesPublisher`, `phiDataCounts`), the guest import, the backup flows | Unchanged and unreachable or undecided (legacy engine not started; open point 17) |

### Pins after step P1 (2026-11-19)

Step P1 adds the core's implementation of the Pin facade, `DataCorePinStore`
([the integration page](phi-data-core.md#the-cores-pin-adapter-step-p1-not-wired)), and changes
no call site: every site of the F2 inventory above still reaches `LegacyPinStore` through
`LocalStore.pinStore`. What P2 changes per site, from the adapter's answers:

| Site (F2 inventory) | In P2 |
| --- | --- |
| The window's list, `Tab(pin:)`, the scope readers | The core's lists; nothing before the family and its images are loaded (decision G adds the family to the bounded wait); `displayedScope` `.profile` while not loaded |
| Every Pin write of the window, the Library, the agent API, the cross-window drops | The core's commands; a write during a pending scope choice waits up to two seconds and is sent once more, then answers `staleScope` to the caller's existing refusal path |
| Creations that bind the ticket's IDs (`bindNewPinIdentifier`, the split pin, the placeholders, the conversions, the agent API) | Unchanged: the core's planned IDs at submission |
| Scope rebinding (`rebindPinIdentifiers`) | The remap of a delivery: from the adapter's `ApplyPinScope` or the core's `PinScopeApplied` event, else the URL rule of the ABI 1.35 host note |
| Settings' choice, its cancel, the temporary follower (`followPinnedTabScopeNow`), `PinnedTabScopeMirror` | `ChangePinScope`, `CancelPinScope`; the core's follower applies; the app's follower and the synced setting's reads go |
| Migration runner (`importPins` once per Space owner today) | One `importPins` for all of a Profile's Space owners, so the copies of an entry share a lineage and a later widening merges them |
| Sidebar and Library conversions (`pinBookmark`, `convertBookmarksToPins`, `saveAsBookmark`, `convertPinToBookmark`) | The core's single commands; the interim rule of decision F (`LegacyPinStore`, `enqueueBackgroundWrite(after:proceeds:)`) goes |
| Space deletion and rebind, Profile deletion, pairing reset (`spaceDeleted`, `spaceRebound`, `profileDeleted`, `profileRemovedForPairingReset`) | Nothing sent: the core's own |
| `setIcon` and `PinRecord.icon` (`Tab+Sidebar.swift`, `Tab(pin:)`) | Waits for the core's device-local icon (open point 52 (b)); without it every icon is lost |
| Pin repair, the guest receipt's lineage rebind | Dropped (decision H); not called |
| Omnibox's Pin half | `DataCorePinSearchSource` (built in P1), read in the same admitted job as before; the interim lookup (`LegacySpaceFacts`) goes |

### Pins after step P2 (2026-11-19)

Step P2, part 1 ([the integration page](phi-data-core.md#the-pins-family)): `LocalStore.pinStore`
answers the account's core adapter. Built, never run. Every row of the F2 inventory:

| Site (F2 inventory) | After P2 |
| --- | --- |
| `BrowserState` list (observer, initial load, `Tab(pin:)`, metadata, editing URL) | The core's lists; the initial load at bind reads the model's family before the first delivery (the Pins are in the bounded wait); the images follow |
| Scope rebinding (`rebindPinIdentifiers`) | The delivery's remap from the core (own `ApplyPinScope`, `PinScopeApplied`, or the last conversion at a mount's first list), else the URL rule |
| Library card, drags, owner checks, edit validation, scope readers | The core's lists and scope |
| Agent API, scripting, favicon backfill (Pin half) | The core |
| Window writes: pin, unpin, move, split, placeholders, edit, last seen, live image, cross-window drops | The core's commands; refused after two seconds while a scope choice stays pending |
| `Tab+Sidebar.swift` `setPinnedTabIcon`, `PinRecord.icon` | Refused with a note; no icon kept until the core's ABI 1.37 member (known gap) |
| Settings' choice and cancel (`SpacesSettingsView`) | `ChangePinScope`, `CancelPinScope`; a pending choice shown with a cancel; the temporary follower and the `PinnedTabScopeMirror` reads only under `#else` (open-source build; deleted with the open-source slice) |
| Coordinator mount reseed and follower (`PhiChromiumCoordinator`) | Only in `buildPhiSyncEngine` and `startPhiSyncIfReady`, which do nothing on the branch (the engine is not built) |
| Library and sidebar conversions with bookmarks | The core's single commands; the interim decision-F writes are gone |
| Migration runner (`importPins`) | One import per Profile with all its Spaces' owners |
| Space deletion and rebind (`SpaceManager`) | Nothing sent: the core's own |
| Profile deletion (`profileDeleted`), pairing reset | Taken without a command by the adapter; the core keeps an absent Profile's Pins (R5) |
| Pin repair (`healDuplicatePinnedTabRows`, `relineagePinnedTabThrowing`) | Legacy engine only since the open-source slice (decision H) |
| Omnibox Pin half (`LocalStore+Omnibox.swift`) | `OmniboxPinSource`; no legacy row read when both copies are set |
| Backup Profile ID remap, guest import and its receipt | Unchanged (open point 17) |

What in `Sources/LocalStorage` is now unreachable on the branch (the M6 reference and, until
the open-source slice, the open-source build's path): `LegacyBookmarkStore` and `LegacyPinStore`
(both deleted with that slice), the bookmark and Pin
bodies of `LocalStore+Bookmark.swift`, `LocalStore+PinnedTabScope.swift` and
`LocalStore+PinnedTabTransfer.swift`, the Pin repair, the legacy omnibox reader of the rows
(`OmniboxNativeSnapshotReader.read(context:)`, `validate`), the legacy Space rows and their
bodies, and the guest import. Still reached on the branch: the store's open and its writer
queue (the omnibox's admitted jobs; the `ProfileModel` upsert of `ProfileManager` until R6,
gone in part 2), the backup flows and the clear-data and account-deletion paths (open point 17).

### Profiles inventory, slice M1 (2026-11-19)

Steps R1 to R4 ([the integration page](phi-data-core.md#profiles)). Every creation of
the app and the user's rename go through one seam each in `ProfileManager`; the native
primitives (`createProfile`, `renameProfile`) are what the core's Profile executors call.

| Site | Before | Now |
| --- | --- | --- |
| Settings "+" (`ProfilesSettingsView.swift:222`), the Profiles menu (`AppController+Menu.swift:1146`), the create-Space panel (`CreateSpacePanel.swift:421`), the agent's fallback Profile (`AgentSpaceManager.swift:602`), the agent API (`AgentSpaceRouter+Management.swift:499`), the browser migration (`BrowserMigrationRunner.swift:217`), the backup import's repair (`AppController+UserDataBackup.swift:1040`) | `ProfileManager.createProfile`, native | `ProfileManager.addProfile`: `AddProfile` through `DataCoreProfileWriter`; since the open-source slice in every build |
| Settings rename (`ProfilesSettingsView.swift:231`), the agent API rename (`AgentSpaceRouter+Management.swift:533`) | `ProfileManager.renameProfile`, native | `ProfileManager.renameLocalProfile`: `RenameLocalProfile` for every native Profile (since ABI 1.36 one that the store does not hold yet is taken in first); since the open-source slice in every build |
| The core's `createProfile` and `renameProfile` effects (`DataCoreChromiumProfiles.swift:64`, `:72`) | The native primitives | Unchanged: the only callers of the native primitives besides the paths below (the open-source build's direct calls are gone with the open-source slice) |
| The legacy key layer's creation (`SyncKeyController.swift:1425`, through `ProfileManager.createProfile(displayName:) async`), the legacy engine's rename (`PhiSpaceLocalAccess.swift:405`) | Native | Unchanged and not reached while the legacy engine is not started; a Profile that they make is taken in at the store's next follow |
| The user's deletion (`ProfileDeletionFlow`, `ProfileManager.deleteProfile`) | Legacy | Unchanged until R5 (M2): since P2 part 2 the bound store follows right after it (the deletion's `refresh()`), the other stores at their next mount |
| `persistDisplayNamesToLocalStore` (`upsertProfileDisplayNames`) | Legacy upsert at every refresh | Open-source build only since R6 (P2 part 2), deleted with the open-source slice; the bound store is asked to follow instead ("P2 part 2" below) |
| A creation that the core left open | None | `AccountDataCore` after the next mount's first data: `DataCoreProfileWriter.resumeOpenAdditions` |
| Profile pickers: `ProfileManager.userAssignableProfiles` (create-Space panel, Spaces settings, Library, kiosk, AI and general settings, the Spaces menu, the legacy sync readers) | The native list without the agent's Profile | Also without the Profiles that the bound store holds as unavailable (R4) |
| The Profiles settings list and selection (`ProfilesSettingsView`), the Delete Profile menu (`AppController+Menu.swift:1111`) | `ProfileManager.profiles` | `ProfileManager.shownProfiles`: without those Profiles |
| Name checks (`displayNameExists`, the prompts, the native primitives, the executors' refusals) | The native list | Unchanged: the complete native list |
| The Space strip and its readers (`SpaceManager.handleSpacesUpdate`, the seed at `bind`) | Every Space of the core's strip | Without the Spaces of an unavailable Profile; the default Space falls back (Q6) |

### P2 part 2: the Pin icon, ABI 1.36 adopted, step R6 (2026-11-20)

| Site | Before | Now |
| --- | --- | --- |
| The sidebar's icon picker (`Tab+Sidebar.swift:531`, `setPinnedTabIcon`) | `setIcon` refused by the adapter with a note (part 1) | The core's `setPinIcon` (ABI 1.37) through the adapter; a refusal delivers the lists again and the picked icon springs back |
| `PinRecord.icon` of every delivered Pin | None | The row's `customIcon` |
| `AccountDataCore` mount (`AccountDataCore.swift`, the detached mount task) | `AccountSession.open`, then `onEffect` | `AccountSession.open(_:onEffect:)` with a `DataCoreEffectRelay`, attached to the executors right after they are built |
| `ProfileManager.refresh()`, `refreshIfChanged()` | `refresh()` wrote the legacy names (`persistDisplayNamesToLocalStore`) | Ask the bound store's `followNativeProfiles()` (`AccountDataCore.followNativeProfiles(reason:)`) when the list is first complete or its set of IDs changes; the open-source build keeps the upsert |
| `LocalStore.retagSpaceRowsThrowing` | No caller since P2 part 1 | Removed |
| The backup export (`AppController+UserDataBackup.swift:581-589`) | Upserts the names before zipping | Unchanged: the backup's own names (open point 17); see the integration page, "R6: the legacy Profile rows" |

### The open-source slice (2026-11-20)

The open-source build uses the core like the other builds ([the integration page](phi-data-core.md#the-open-source-build)).

| Site | Before | Now |
| --- | --- | --- |
| `LocalStore.bookmarkStore`, `LocalStore.pinStore` | `LegacyBookmarkStore.swift`, `LegacyPinStore.swift`: the core, or the legacy facade under `PHI_OSS_BUILD` | `AccountDataCore.swift`: the account's core in every build; both legacy files deleted with their project entries |
| `Sources/DataCore/` (25 files) | Compiled out of the open-source build | Compiled in every build |
| `SpaceManager` (49 guards, 29 `#else`), `ProfileManager` (9, 3), `SpacesSettingsView` (3, 3), `LocalStore` (1), `Account` (1), `AppController` (2), `AccountDeletionLocalDataRemoval` (1) | The core, or the legacy path in the open-source build | The core; the legacy branches deleted |
| Settings' Pin scope picker | Open-source: the app's temporary follower (`PhiChromiumCoordinator.followPinnedTabScopeNow` and its three helpers) and the reads of `PinnedTabScopeMirror` | The core's `ChangePinScope` and `CancelPinScope` only; the follower helpers, `readsScopeMirror` and the mirror's receiver deleted |
| The store's open | Open-source: `healDuplicatePinnedTabRows` | No Pin repair; the wrapper deleted (its body stays for the tests) |
| `ProfileManager.refresh()` | Open-source: `persistDisplayNamesToLocalStore` | Every build asks the store to follow; the upsert deleted (the backup export keeps its own) |
| `AccountDataCore.admit` | Any owner | A build without sign-in admits only the guest (`DataCoreAdmission.admits`) |
| The omnibox | Open-source: no copies, legacy rows | Both copies in every build; the legacy row paths stay for the harnesses |

### The start of sync, steps A1 and A2 (2026-11-22)

[The integration page](phi-data-core.md#the-sync-status-step-a1) and ["The legacy key layer is not built"](phi-data-core.md#the-legacy-key-layer-is-not-built-step-a2).

| Site | Before | Now |
| --- | --- | --- |
| Settings → Sync (`DevicesSettingHostingViewController`) | The legacy pane: its own unlock (`AccountKeyManager.unlockAtStartup`), device list, approvals, removal, reset, reconfigure, the setup wizard, the legacy status | `DataCoreSyncPaneView`: the core's state (`AccountDataCore.syncStatus`) and a disabled "Set up sync on this device" until A3; the legacy pane's files stay, unused |
| `PhiChromiumCoordinator.buildSyncKeyControllerIfNeeded()` (sign-in, launch, the pane) | Built `SyncKeyController` and ran the silent unlock and `resolveMappings` | Answers nil; the legacy build is `buildLegacySyncKeyController()`, which nothing calls |
| `PhiChromiumCoordinator.getPhiProfileSyncInfo` (Chromium) | The legacy UUID and passphrase of a mapped Profile | nil for every Profile until A6 |
| The debug menu's "Force Reset Account Sync Data…" | Legacy key client: revokes active devices | Not offered; `debugForceResetAccountSync` stays |
| `AccountDataCore` mount | No status observer | `onSyncStatus` into `DataCoreSyncStatusFeed`, reset at close |
| `ProfilePairingGate.shared.isPaired` (`SyncedDeletionNotice`) | The legacy enrollment | Never configured: false |
| Keychain device key | Legacy unlock, registration, rotation, self-removal; the core's source | The core's source and the account deletion only |

### The start of sync, steps A3 and A4 (2026-11-22)

[The first-time setup](phi-data-core.md#the-first-time-setup-step-a3) and [unlock and rounds](phi-data-core.md#unlock-and-rounds-step-a4).

| Site | Before | Now |
| --- | --- | --- |
| Settings → Sync, "Set up sync on this device" (`DataCoreSyncPaneModel.setUp`) | Disabled (A2) | Opens `DataCoreSetupView` over `DataCoreSetupFlow` with the mount's works (`AccountDataCore.setupWorks`) while the state is "Sync is off" or "This Mac isn’t set up for sync" |
| Settings → Sync, Sync Now (`DataCoreSyncPaneModel.syncNow`) | None (A1) | `AccountDataCore.requestSync(.user)` while the state is "Sync is on" |
| `AccountDataCore.install` (every mount) | — | `startSync(reason: "mount")`: `unlockSync`; `notEnrolled` for a store that is not paired |
| The setup's `onPaired` | — | `startSync(reason: "setup")` |
| `NSApplication.didBecomeActiveNotification`, `NSWorkspace.didWakeNotification` (observed by each `AccountDataCore`) | The legacy engine's foreground and wake catch-ups (not started since step 2a) | `requestSync(.foreground)` of a mounted account store |
| Guest and open-source build | — | None of the above: `DataCoreSyncStart.allowed` is false |

### A7b, device management (2026-11-22)

| Site | Before | Now |
| --- | --- | --- |
| `DataCoreEffects.handle` | `quiesceSync`, `syncArtifacts`, `deviceKeyRotation` declined | `DataCoreCleanupEffects` for an account's mount that may sync |
| `DataCoreKeychainDeviceKeys` | Reads and creates the active key | Also stages, activates and retires under a reference |
| `AccountDataCore` | — | `listDevices`, `runCleanup`, `resumePendingCleanup` at each mount, `cleanupRecord` blocking `refreshChromiumKeys` and `requestSync` while a barrier holds |
| `DataCoreSyncPaneView` | — | `DataCoreDevicesCard`: the list and the three actions |

### N1, A6, A7a, G and T (2026-11-22)

| Site | Before | Now |
| --- | --- | --- |
| `DataCoreSettings.keys`, `DataCoreSettingRows.ordinary` | Ten keys; `newTabsAtTop` device-wide | Eleven; `newTabsAtTop` follows the account (N1) |
| `PhiChromiumCoordinator.getPhiProfileSyncInfo` | nil for every Profile | `AccountDataCore.chromiumKeys` (A6) |
| `AccountDataCore` mount | — | `onChromiumKeysChanged` and the `ready` status refresh the passphrases; `onSyncReport` feeds `syncReport`; the close drops both |
| `DataCoreSyncPaneView` | Status only | The report's lines and the setup for `setupRequired` (A7a) |
| `performPhiUserDataBackupExport`, `importUserDataFromBackup`, the Time Machine restore, `retryPendingGuestDirectoryCleanupIfNeeded`, `beginClearUserDataFlow` | As before | The guards E3, I1, T1, the guest recovery guard, C1 (`DataCoreDataGuards`) |
| `AccountDataCore.shared(for:)`, `DataCoreChromiumProfiles.record` | Application Support | A temporary directory in a process that hosts XCTest (T) |

### The cleanup step, C1 and C4 (2026-11-22)

| Site | Before | Now |
| --- | --- | --- |
| `AppController.captureUserDefaultsSnapshot` (`AppControlle+LaunchInfo.swift`) | `SyncLaunchAnalytics.snapshotProperties`: the legacy key layer's cached values | `DataCoreLaunchAnalytics.snapshotProperties`: `sync_enabled` from the last mount ([The launch snapshot](phi-data-core.md#the-launch-snapshot-c1)) |
| `AccountDataCore` (mount, unlock answer, status) | — | Mirrors whether the store is paired (`DataCoreLaunchAnalytics.record`) |
| `PhiChromiumCoordinator.invalidateSyncKeyController` | `SyncLaunchAnalytics.reset` | Also `DataCoreLaunchAnalytics.reset` |
| `SyncKeyController.uniqueDisplayName` | Its own suffix loop | Calls `DataCoreProfileNames.unique` (C4) |

### The join and the pairing, step A5 (2026-11-22)

[Joining an account](phi-data-core.md#joining-an-account-step-a5).

| Site | Before | Now |
| --- | --- | --- |
| The setup sheet's way for keys that another device made (`DataCoreSetupFlow`) | A stop page (A3) | The join choice, the account's recovery code (`joinWithRecovery`), the registration, the review, the pairing pages (`evaluatePairing`, `confirmPairing` with the rows' choices) |
| The setup sheet's Cancel | Closed the sheet | With a staged join: `cancelPairing`, then `cancelJoin`, and the page says whether this Mac stays in the account's devices; without one it closes |
| Stages `joined`, `pairingStaged` | A stop page | Resumed: registration, review, the pairing pages |
| `previewReplace`, `replaceLocalData` | — | Not called: "use your account's data" waits for a core slice (the coordinator's decisions of 2026-11-22 on the three points, [Joining an account](phi-data-core.md#joining-an-account-step-a5)). Called since X-Mac, below |

### X-Mac, "use your account's data" (core ABI 1.44, 2026-11-22)

[Use your account's data](phi-data-core.md#use-your-accounts-data-x-mac).

| Site | Before | Now |
| --- | --- | --- |
| `DataCoreSetupFlow.review` (a review with choices) | The pairing pages | `previewReplace` first; the method page where the core offers the replace and this Mac holds data, otherwise the pairing pages as before |
| `DataCoreSetupFlow.confirmReplace` | — | `DataCoreReplaceDuties` (imports, agent tasks, the default Space, the windows of every Space that goes through `SpaceManager.takeWindowsOff(spaceId:retreatingTo:)`), the record `core/pairing-replace.json`, then `replaceLocalData` with the plan's Profiles |
| `DataCoreSetupFlow.start` | Stage only | A record that the core has not answered `REPLACED` for is sent again first; a replaced record makes the pairing take the replace's choices (`pairAfterReplace`) |
| `AccountDataCore.install` | — | `resumePendingReplace` at each mount |
| `DataCoreSyncPaneModel.setUp` | Flow without replace | Passes `AccountDataCore.replaceContext` (`DataCoreAppReplaceHost`, `replaceRecord`) |
| Native Profile deletion during the replace | — | Only the core's `ObserveProfile` and `DeleteProfile` effects through the existing executor (`DataCoreProfiles`, bridge `ProfileManager.deleteProfile(_, sync: .remoteTombstone)`); the app deletes nothing by the answer |
| Legacy `PairingWizardViewModel.replaceLocal`, `PhiLocalDataReset`, `SyncPairingLocalResetMarker`, `ProfileManager.deleteProfile(_, sync: .pairingReset)` | Not reached since A2 | Not reached; their wording and catalog keys are reused, their types are not |

### R5, the user's deletion of a Profile (core ABI 1.45, 2026-11-22)

[The user's deletion of a Profile (R5)](phi-data-core.md#the-users-deletion-of-a-profile-r5).

| Site | Before | Now |
| --- | --- | --- |
| Settings → Profiles, − (`ProfilesSettingsView.deleteSelected` → `ProfileDeletionFlow.confirmAndDelete`) | Enabled only for a Profile that no Space uses and that the legacy engine did not block; `ProfileManager.deleteProfile(_, sync: .userAction)` | Enabled for every Profile but the default one; the core's preview, one confirmation, `DataCoreProfileDeletions.delete` (`deleteLocalProfile`) |
| Spaces menu → Delete Profile (`AppController.deleteSelectedProfile`, its validation and the submenu's labels) | As Settings; "— in use by a Space" | The same flow; "— being deleted" for an open deletion |
| `ProfileManager.deleteProfile(_, sync: .userAction)` | The user's deletion | No caller |
| `ProfileManager.deleteProfile(_, sync: .remoteTombstone)` via `DataCoreChromiumProfiles.delete` | The core's `DeleteProfile` of a round | Also the user's deletion's `DeleteProfile`, bound to the incarnation |
| `ProfileManager.deleteProfile(_, sync: .pairingReset)` (`PhiChromiumCoordinator.pairingResetLocalAccess`) | Legacy replace | Not reached (legacy builder, no caller since A2) |
| `ProfileManager.deleteProfile(…, removeMemories: false, archiveConversations: false)` (`AppController+UserDataBackup.rollbackCreatedChromiumProfiles`) | Rollback of an import | Not reached: "Import Phi User Data" is refused by guard I1 |
| Chromium bridge `deleteProfile:` | Called by `ProfileManager` only | Unchanged; no Chromium UI path into Swift was found (Chromium's own WebUI not checked, no Chromium change) |
| `DataCoreProfiles.observeProfile` | `present` with `importing` | Also `agent` (`DataCoreProfileBridge.agent`, app: `DataCoreAppReplaceHost.agentTaskRuns`) |
| `AccountDataCore.install` | — | `profileDeletions.resume` at each mount (accounts, the guest, the open-source build) |

### The pin at ABI 1.46, the three gaps and the move (2026-11-22)

| Site | Before | Now |
| --- | --- | --- |
| `AppController.applicationWillTerminate` | No mount closed at exit | `AccountDataCore.closeAllAtTermination(within: 5 s)` |
| `SyncedDeletionNotice.appliesToSpace`, `.appliesToProfile` | `ProfilePairingGate.isPaired` and the engine's lookups (always false here) | The mounted store's enrollment (`DataCoreDeletionNotice`) and the read model |
| App target build phases | — | "Check Phi Data Core Pin" first |
| `AccountDataCore` (store backend, endpoint, token), `DataCoreHTTP` | `KeyEnvelopeAPIClient.syncBaseURL`, `.syncBackendIdentity`, `SyncKeyStack.boundToken` | `DataCoreSyncBackend.baseURL`, `.identity`, `.boundToken` (the legacy names forward) |
| `DeviceKeyStore` | `Sources/Sync/Keys` | `Sources/DataCore`, unchanged |

### The removal of the legacy layers (2026-11-22)

The legacy key layer and sync engine are deleted ([the integration page](phi-data-core.md),
"The removal of the legacy layers"). Writers of the legacy store that went with them:

| Writer | Served |
| --- | --- |
| `applyBookmarkSyncBatch*`, `insertBookmarksBulk*`, `clearAllBookmarkSyncIds*` | The engine's bookmark landing |
| `applyPinSyncBatch*`, `createPinnedTabThrowing`, `moveOrCreatePinnedTabThrowing`, `updateTabSplitPartnerThrowing`, `relineagePinnedTab*`, the split landing bodies | The engine's Pin landing |
| `upsertURLRule*`, `hardDeleteURLRule*`, `rekeyURLRule*`, `softDeleteURLRule*`, `setURLRuleMergePartner*`, `setURLRuleContentGroup*`, `transferURLRuleEdit*`, `clearPendingLocalEdit*`, `applyURLRuleSyncBatch*` | The engine's rule landing |
| `wipePhiOwnedItemsForPairingReset`, `recreate`/`rebindDefaultSpaceForPairingResetThrowing`, `deleteProfileRowsForPairingReset*`, `deleteBookmarksExceptRootsBody`, `deleteAllPinnedTabRowsBody`, `hardDeleteAllURLRulesBody` and the `SpaceManager` pairing-reset entries | The legacy pairing reset |
| `SpaceManager.applyRemoteRebind`, `applyRemoteThemeState`, `applyRemoteHidden`, `applyAccountDefaultSpace*` | The engine's Space landing |
| The account-wide change publishers of `LocalStore` | The engine's local-change triggers (readers, not writers) |

Remaining direct writers then: the backup import (`AppController+UserDataBackup`:
`upsertProfileDisplayNames` and direct `ModelContext` writes), refused by guard I1, and the legacy
guest migration (`GuestDataMigration`), which sign-in no longer runs. The legacy store functions
that were compiled and no longer called are removed since ([the integration page](phi-data-core.md),
"The legacy store's writers"); the checked list is "The call-site audit and the gate (2026-11-22)".

### Step D, the account deletion through the core (core ABI 1.50, 2026-11-22)

| Call site | Before | Now |
| --- | --- | --- |
| `AccountDeletionLocalDataRemoval.removeAll` | Closed the mounts, moved the data root aside, deleted the device key and the rotation keys | First `AccountDataCore.deleteAccountData(accountID:)` (at most 10 seconds), then the same |
| `DataCoreEffects.handle` | Declined `deviceKeyRemoval` and `removeAccountData` | `DataCoreAccountDeletionEffects` answers them for an account's mount; the guest's mount and the open-source build decline them |
| `AccountDataCore.start` | Mounted the account's directory as it stood | Finishes a recorded removal of the directory first |
| `DataCoreKeychainDeviceKeys` | Read, created, staged, activated and retired keys | Also answers whether the account's items exist without reading them, and deletes them for the deletion |

### Step M8, held input (core ABI 1.47, 2026-11-22)

| Call site | Before | Now |
| --- | --- | --- |
| `AccountDataCore` (the sync report's observer) | Nothing read what the store holds | Reads `readHeldInput` after each report and keeps the summary |
| `DataCoreSyncPaneModel` | Showed the report's lines | Also one line while the store holds anything |
| `FeedbackOutbox.currentSyncStatusMetadata` | `sync_phase` | Also the held counts per reason name |

### The merge of the dev line at `461fd42d` (2026-11-19)

Every place that dev's 49 commits after `574c20c4` added or changed and that reads or writes
a family that this branch moved or put behind a facade
([the integration page](phi-data-core.md#the-merge-of-the-mac-dev-line-at-461fd42d)). Found by
comparing the legacy store calls (`localStore.`, `localStorage.`) outside `Sources/LocalStorage`
and `Sources/Sync` before and after the merge, and by reading dev's added lines that name a
store, a Space, a URL rule, a setting, a theme or a Profile.

| Site (after the merge) | Dev | Now |
| --- | --- | --- |
| `BrowserState+Split.swift` `persistPinnedSplit`, `updatePinnedSplitLayout` | `localStore.updatePinnedSplit`, `updatePinnedSplitLayout`, and the in-flight mark | Pin facade `setSplit`, `setSplitLayout`; the mark kept (in `patchPinnedSplitInMemory` for every write that links a unit, in `updatePinnedSplitLayout` for the layout alone) |
| `BrowserState.swift` `clearPinnedSplitPartnerReference` | `clearPinnedSplit` and `persistPinnedSplit` of the rest (store writes) | In memory only, as before the merge; the store's half is the facade's `deletePanes`, which relinks the rest; the rest is marked in flight |
| `BrowserState.swift` unpin of an open Pin, `bindNewPinIdentifier`, the bookmark-to-Pin conversion; `BrowserState+PinnedTabScope.swift` `rebindPinIdentifiers` | `localStore.removePinnedTab`, `moveOrCreatePinnedTab` with a stand-in, then `setBinding` | Facade `deletePanes`, `create`, `pinBookmark`, `transfer` as before; the live tab through `setBinding` |
| `BrowserState+PinnedTabTransfer.swift` cross-window drop | `localStore.transferPinnedTab`, rebind per mapping | Facade `transfer`, rebind in `rebindPinIdentifiers`, as before |
| `Tab+Sidebar.swift` `setPinnedTabIcon` | `localStore.updatePinnedTabIcon(resolving:)` | New Pin facade write `setIcon` |
| `Tab.swift` `Tab(with:)`, `BrowserState.syncPinnedTabMetadata` | The `icon` column | `PinRecord.icon` through `Tab(pin:)` |
| `BrowserState+Omnibox.swift` `dispatchOmniboxEntity`, `openOmniboxSplit` | `localStore.updateLastSeen` | Facade `markSeen` (Pin or bookmark facade by the entity's kind) |
| `LocalStore+Omnibox.swift` `readOmniboxSnapshot`, `performOmniboxEntitySelection`; `OmniboxNativeSearchSnapshot.swift` (`OmniboxNativeSnapshotReader`); called by `OmniboxNativeSearchAdapter.swift` | Reads Pins, bookmarks and the Pin scope on the writer FIFO with an epoch | Left on the legacy store at the merge; since B2 the bookmark half reads the core's bookmarks (`OmniboxBookmarkSource`, "Bookmarks after step B2"); P2 must move the Pins |
| `LocalStore.enqueueBackgroundWrite` (the facades' writer) | (Not on dev) | Posts `omniboxNativeDataWillChangeNotification` and advances the omnibox epoch, as dev's writer jobs do |
| `SpaceManager.spacesKnownForWindowAttribution` (`spaceId(boundTo:)`, `restoredSpaceTarget`, `hasNoSpace(boundTo:)`) | `account.localStorage.getAllSpaces()` | `storeSpaces(of:)`, the core's read model |
| `ProfilesSettingsView.swift` (in-place rename, list, arrow keys), `AppController+Menu.swift` `newProfile`, `CreateSpacePanel.swift` | `profiles`, `createProfile`, `renameProfile` | `shownProfiles`, `addProfile`, `renameLocalProfile` |
| `SpacesSettingsView.swift` in-place rename | `SpaceManager.renameSpace` | Unchanged call; the core's path |
| `ProfileDetailSettingsView.swift` data links | `SpaceManager.spaces` | Unchanged; the core's strip |
| `GeneralSettingView.swift`, `BrowserState.swift:301`, `TabSectionController.swift` (`newTabsAtTop`) | A synced setting in `UserDefaults.standard` | Device-wide app state, not in `DataCoreSettings.keys`; the mirror ignores it (gap: core open point 52) |
| `CommandDispatcher.swift` layout shortcut | `saveLayoutMode` | Unchanged; the settings mirror sends the change, as for every writer of the ten |
| `PhiSyncEngine.swift`, `PinKind.swift`, `BookmarkKind.swift`, the two local-access files, `LocalStore+PinnedTabScope.swift` (`applyPinSplitPanesBody`, `applyPinSplitLayoutBody`), `LocalStore+Bookmark.swift` (landing with `layout:`) | The wire sync of wider splits | Merged, not reached: only the engine calls them, and the engine is not built |

### The merge of the dev line at `d19373f7` (2026-12-08)

Every place that dev's 310 commits after `461fd42d` added or changed and that reads or writes
a family that this branch moved or put behind a facade
([the integration page](phi-data-core.md#the-merge-of-the-mac-dev-line-at-d19373f7)). Found by
the call-site gate on the merged tree, which fails on every legacy store call outside its
allowlist, and by the compiler, which fails on every removed legacy type and writer.

| Site (after the merge) | Dev | Now |
| --- | --- | --- |
| `SpaceUndo/BookmarkUndoCommands.swift` `BookmarkPresenceUndoCommand` (delete, recreate), `BookmarkMoveUndoCommand` | `deleteBookmark`, `createDirectory` and `createBookmark` with an ID the app mints, `updateBookmark(iconName:)`, `moveBookmark` | Bookmark facade `delete`, `createFolder` and `createBookmark` (the facade answers the new ID at submission; the Undo ID map aliases the old ID to it), `edit` with the icon, `move` |
| `SpaceUndo/BookmarkUndoCommands.swift` `LocalStore.isWritten` | `getTab(by:)` | `bookmarkStore.record(id:)`, then `pinStore.record(id:)` (a Pin of the Profile or the app belongs to every Space) |
| `SpaceUndo/ReplaceSavedPageUndoCommand.swift` | `getTab(by:)`, `activePinnedTab(resolving:)` on `mainContext`, and `replaceSavedPage`, one legacy transaction that checks the expected values and writes | Reads the row through the bookmark or Pin facade, checks the expected address and title on the main actor, then awaits the facade's `edit` (`BookmarkEdit(title:url:)`, `PinEdit`) |
| `SpaceUndo/SpaceDeletionUndoCommand.swift` `SpaceSnapshot` | `pinnedTabScope()`, `pinnedTabs` and a `FetchDescriptor<TabDataModel>` on `mainContext`; `createPinnedTab`, `createDefaultRootDir` | `pinStore.pins(at:)` (only at the Space scope) and `bookmarkStore.tree(of:)` mapped by `BookmarkManager.mappedBookmarks(from:)`; Pin facade `create`, bookmarks through `BookmarkPresenceUndoCommand.create`; the core makes the bookmark root with the Space |
| `SpaceManager.swift` `recreateSpace(from:)`, `themeRecords`, `restoreThemeRecords` | `createSpace(afterSpaceId:)`, then the account defaults' theme maps | `createSpaceReadyForContent(afterSpaceId:)` (waits until the core took the creation); the theme from `coreSpaceThemes`, restored through `setTheme`, `setThemePalette`, `setOverlaySaturation`, `setPureThemeSliderValue` |
| `SpaceUndo/SpaceMoveUndoCommands.swift` `BookmarkSpaceMoveUndoCommand` | `getTab(by:)`, `moveBookmarks`, `performBackgroundWriteAndWait` | `bookmarkStore.record(id:)`, facade `moveToSpace`, the ticket's answer |
| `SpaceUndo/TabMoveUndoSteps.swift` `PinnedPresenceUndoStep` | `removePinnedTab`, `moveOrCreatePinnedTab` with a stand-in | Pin facade `deletePanes`, `create` (the answered ID is aliased) |
| `BrowserState.swift`, `BrowserState+Bookmark.swift`, `BrowserState+Split.swift`, `BookmarkModel.swift` (dev's Undo recording beside its legacy writes) | The recording, then a legacy write with an ID the app minted | The branch's facade writes kept; the recording follows them with the IDs the ticket answered (`recordAddition`, `recordPin`, `recordTabBinding`, `recordPinnedAddition`, `recordSplitPin`) |
| `LibrarySpaceManagementView.swift`, `SpaceSessionController+Actions.swift`, `BookmarkModel+Sidebar.swift`, `BookmarkManagerViewController.swift` (edit dialogs) | `localStore.moveBookmark` for a folder the editor created | `BookmarkManager.moveBookmark(guid:toFolderGuid:)`, the facade's `move`, inside dev's Undo gesture |
| `SpaceSessionController+Actions.swift` (Ctrl-Tab through a split bookmark) | `localStore.updateLastSeen` | Bookmark facade `markSeen` |
| `TabArchive/TabArchiveCoordinator.swift`, `History/LocalArchiveProvider.swift` | `getAllSpaces()`, `getAllSpaces(profileId:)` | `SpaceManager.storeSpaces(of:)`, the core's read model. The archive's own rows stay in the legacy-format shell (allowlisted below) |
| `ProfileManager.swift` (the deletion's archive cleanup) | `performBackgroundWriteAndWaitThrowing` with `deleteTabArchiveData(profileId:in:)` | `LocalStore.deleteTabArchiveData(profileId:)` in `LocalStore+TabArchive.swift`: the store's own device-local rows, whose writes the legacy-format shell keeps once the core claimed the account (`DataCoreDataGuards.shellKeepsWrites`) |
| `ProfileManager.swift`, `AgentSpaceManager.swift`, `AgentSpaceRouter+Management.swift`, `DataCoreChromiumProfiles.swift` (agent-only Profiles) | `createProfile(agentOnly:)` on the device, `PhiAgentOnlyProfileIds` | Kept: an agent-only Profile is made on the device and marked device-only for the core (`isAgentProfile`); a user Profile still goes through `addProfile` |
| `SpaceManager.userSpaceCountForAnalytics`, `PhiChromiumCoordinator.initApplication` | The sync-hidden Spaces of `PhiSpaceSyncState` | No hidden set: the read model lists only the Spaces the account shows, and the legacy sync state is not built |
| `AccountDeletionLocalDataRemoval.swift` | Deletes the shared device item | Carried since 2026-12-27: `removeSharedSyncDeviceItem`, through `AccountDataCore.removeSharedDeviceItem`, right after the device key |
| `SpaceManager.coreHarmony` | (No change; dev added `ThemePalette.Harmony.analogousThree`) | Sent as `analogous`: the core's palette has no such harmony |

### The merge of the dev line at `f7025995` (2026-12-10)

Dev's 19 commits after `d19373f7`
([the integration page](phi-data-core.md#the-merge-of-the-mac-dev-line-at-f7025995)). Found as
before: the call-site gate on the merged tree and the compiler.

| Site (after the merge) | Dev | Now |
| --- | --- | --- |
| `BrowserState+Bookmark.swift` `duplicateBookmark` (a folder) | `LocalStore.duplicateBookmarkFolder`, a new legacy writer that copies the folder's subtree in one rolling-back transaction (`performBackgroundWriteRollingBack`), with a folder ID the app mints | Bookmark facade `copy` (the core's `CloneBookmarks` of the folder listed whole by `BookmarkTree.cloneRows`, to its parent right after it); the facade plans the copies' IDs at submission and Undo records the first. The two legacy writers are not taken |
| `BrowserState+Bookmark.swift` `duplicateBookmark` (a split bookmark) | `LocalStore.createBookmark` with an ID the app mints | Bookmark facade `createBookmark` with the ID its ticket answers |
| `BrowserState+Bookmark.swift` `duplicateBookmark` (a single bookmark) | `BookmarkManager.addBookmark` | The same; it goes through the facade on this branch |
| `BookmarkModel.swift` `bindStore`, `latestUndoableFolderRemoval` (the folder deleted hint) | The hint after the legacy tree's reload | Unchanged: on this branch the same code runs on the facade's tree deliveries |
| `TabArchive/TabArchiveCoordinator.swift` (the Auto Archive mirror of the launch snapshot) | Reads the archive's preferences from the legacy store | Unchanged: the archive's rows are the device-local rows of the legacy-format shell (allowlisted below) |

## Order of work

1. An `AccountSession` owner in `Account` beside the legacy store, opened on bind
   and closed on unbind, logout and before directory removal. **Done except the
   close before the clear-data flow moves the directory and at termination**
   (`AccountDataCore`; the account deletion closes since 2026-11-17).
2. Profiles and Spaces: `SpaceManager` reads the Spaces family and sends the Space
   commands; the appearance keys and the role leave the account preference file.
   Profiles: a new Profile, the user's rename and following the device are done in
   slice M1 (2026-11-19, built, never run); the user's deletion is slice M2 (R5).
3. URL rules, then settings. **Done (2026-11-18), built by nobody yet.**
4. Bookmarks, then Pins with the scope. Bookmarks: step F1 (the facade over the legacy
   store) is done for every bookmark reader and writer of the app; step F2 (the Pin
   facade) is done for every Pin reader and writer and takes the Library's two
   bookmark-and-Pin conversions; step B1 (the core's bookmark adapter, hostless and
   not wired) is done; step B2 (the bookmark switch, 2026-11-19, built, never run) is
   done; step P1 (the core's Pin adapter, hostless and not wired, 2026-11-19) is done;
   step P2 part 1 (the Pin switch, 2026-11-19) is done; part 2 (the Pin icon, the ABI 1.36
   adoption and R6, 2026-11-20, built, never run) is done.
5. The open-source build on the core (2026-11-20, built, never run): done; no legacy
   store path is kept for it.
6. Remove `Sources/Sync` writers and the legacy store type; the compiler lists
   what is left.

Steps 2 to 4 need the items marked in bold above from the core first where a
family depends on them. Step 2 has what it needs since core `2fbd97f` (Space
deletion through effects), except the cold-start read and the sync of Spaces,
which needs the core's driver.

## The call-site audit and the gate (2026-11-22)

Since the step of the same day the gate runs with the hostless suite: `build-scripts/test-data-core-adapter.sh` calls `check-data-core-call-sites.py` first and stops when it fails. It is not an Xcode build phase: the project's script sandbox lets a phase read only the files that it declares, and the gate reads every built source. A build that is made without the hostless suite does not run it.

The core plan's obligations O34 (the call-site audit) and O35 (the retained-writer negative control)
on the Mac side. Everything here was produced from a search of the built sources (`Sources/**/*.swift`,
comments and string literals left out by the gate's own reader), not from memory: the commands are
in the implementer's scratchpad `a7/audit.md`, every site with its line in `a7/audit_sites.tsv`.
Both configurations compile the same `Sources` tree; `#if` branches are searched as text, so a
site of either configuration is listed.

### Who reads and writes each family

Per family, every reader (R) and writer (W) of the app's built code by file and enclosing function
(the number of sites when more than one), and the facade or read-model path it goes through. No
reader or writer of a family goes around these paths, except the legacy paths in the next table.
The tables are from the audit of 2026-11-22. The readers and writers that the merge of
`d19373f7` added (Space Undo, the tab archive, agent-only Profiles) are listed in "The merge of
the dev line at `d19373f7`" above, and those of `f7025995` (Duplicate) in "The merge of the dev
line at `f7025995`"; they go through the same paths.

#### Profiles

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `DataCore/AccountDataCore.swift` | `refreshChromiumKeys` | read model `profiles` |
| R | `DataCore/DataCoreAvailability.swift` | `unavailableProfiles`, `profileUpdates`, `decide` | read model `profiles` |
| R | `DataCore/DataCoreReadModel.swift` | `(type level)`, `ended`, `apply` | read model `profiles` |
| R | `States/Space/SpaceManager.swift` | `coreSpaceFallback` | read model `profiles` |
| R | `UserInterface/Common/SyncedDeletionConfirmation.swift` | `appliesToProfile` | read model `profiles` |
| W | `Application/AppController+Menu.swift` | `newProfile` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `Application/AppController+UserDataBackup.swift` | `createNextProfile` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `DataCore/AccountDataCore.swift` | `followNativeProfiles` (2) | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `DataCore/AccountDataCore.swift` | `resumeOpenAdditions` | Profile writer (`DataCoreProfileWriter`) |
| W | `DataCore/DataCoreProfileWriter.swift` | `logDescription` | Profile writer (`DataCoreProfileWriter`) |
| W | `DataCore/DataCoreProfileWriter.swift` | `add`, `rename`, `resumeOpenAdditions` (2) | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `DataCore/DataCoreProfiles.swift` | `creationAnswer` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `States/AgentSpace/AgentSpaceManager.swift` | `ensureAgentFallbackProfile` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `States/AgentSpace/AgentSpaceRouter+Management.swift` | `handleProfilesCreate`, `handleProfilesRename` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `States/BrowserMigrationRunner.swift` | `create` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `States/ProfileManager.swift` | `addProfile`, `renameLocalProfile`, `followNativeProfilesInStore` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `States/Space/SpaceManager.swift` | `coreProfileWriter` (2) | Profile writer (`DataCoreProfileWriter`) |
| W | `UserInterface/Preferences/Profiles/ProfilesSettingsView.swift` | `newProfile`, `commitRename` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |
| W | `UserInterface/Sidebar/Spaces/CreateSpacePanel.swift` | `promptCreateProfile` | Profile works (`addProfile`, `renameLocalProfile`, deletion) |

#### Spaces and themes

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `Application/AppController+Menu.swift` | `exportBookmarks` | read model strip (`DataCoreSpaceRows`) |
| R | `DataCore/DataCoreAppBridges.swift` | `spaces` | read model strip (`DataCoreSpaceRows`) |
| R | `DataCore/DataCoreChromiumProfiles.swift` | `importing` | read model strip (`DataCoreSpaceRows`) |
| R | `DataCore/DataCoreSpaces.swift` | `reorder` | read model strip (`DataCoreSpaceRows`) |
| R | `States/Space/SpaceManager.swift` | `migrateLegacyFollowGlobalPinsIfNeeded`, `isProfileInUse`, `performColdStartRepair`, `boundProfileId`, `spacesKnownForWindowAttribution`, `createSpace`, `finishDeletingSpace` (2), `handleLoginCompleted`, `bind` (5), `storeSpacesIfLoaded`, `storeSpaces`, `republishCoreSpaces` (4) | read model strip (`DataCoreSpaceRows`) |
| R | `UserInterface/Onboarding/Importer/BrowserMigrationWizard.swift` | `currentSpaceCount` | read model strip (`DataCoreSpaceRows`) |
| W | `DataCore/DataCoreSpaceThemes.swift` | `setTheme`, `setPresentation` | theme writes (`setTheme`, `presentation` commands) |
| W | `DataCore/DataCoreSpaces.swift` | `reserveCreation`, `create`, `edit`, `reorder` (2), `rebind`, `setDefault` | Space writer (`coreSpaceWriter()`, `DataCoreSpaceCommands`) |
| W | `States/Space/SpaceManager.swift` | `prewarmAgentContent`, `createSpace`, `finishDeletingSpace`, `applyRuleEdits`, `coreSpaceWriter`, `editCoreSpace`, `reorderCoreSpaces`, `rebindCoreSpace`, `sendCoreThemeWrite` | Space writer (`coreSpaceWriter()`, `DataCoreSpaceCommands`) |

#### Bookmarks

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `AccountController/Account.swift` | `shouldDiscardAnonymousLaunchLifecycleEvent` | omnibox's core source |
| R | `Application/Apple Scripts/PhiScriptingService.swift` | `makeLiveBookmarkSnapshots` | bookmark facade reads |
| R | `ChromiumBridge/OmniboxNativeSearchAdapter.swift` | `init` (3) | omnibox's core source |
| R | `DataCore/AccountDataCore.swift` | `shared`, `init` (2) | omnibox's core source |
| R | `LocalStorage/LocalStore+Omnibox.swift` | `readOmniboxSnapshot`, `performOmniboxEntitySelection` | omnibox's core source |
| R | `LocalStorage/LocalStore.swift` | `performThrowing` | omnibox's core source |
| R | `LocalStorage/OmniboxNativeSearchSnapshot.swift` | `paneListDescriptor` | omnibox's core source |
| R | `States/AgentSpace/AgentSpaceRouter+Management.swift` | `handleBookmarksList`, `bookmarkParent`, `agentBookmark` | bookmark facade reads |
| R | `States/BrowserMigrationRunner.swift` | `backfillFavicons` | bookmark facade reads |
| R | `States/FaviconBackfill.swift` | `rowWithoutIcon` | bookmark facade reads |
| R | `UserInterface/Library/Space/LibrarySpaceManagementView.swift` | `loadView`, `validBookmark`, `validBookmarkFolder` | bookmark facade reads |
| R | `UserInterface/Onboarding/Importer/BrowserDataImporter.swift` | `backfillFavicons` | bookmark facade reads |
| R | `UserInterface/Sidebar/TabList/BookmarkModel.swift` | `bindStore` | bookmark facade reads |
| W | `States/AgentSpace/AgentSpaceRouter+Management.swift` | `handleBookmarksAdd`, `handleBookmarksAddFolder`, `handleBookmarksUpdate`, `handleBookmarksMove`, `handleBookmarksRemove` | bookmark facade writes |
| W | `States/BrowserState+Bookmark.swift` | `createDirectory`, `addBookmark`, `addSplitBookmarkFromTab`, `addSplitBookmarkInNewFolder`, `openBookmark`, `handleBookmarkTabOpened`, `replaceSavedURLForBookmark` | bookmark facade writes |
| W | `States/BrowserState+Omnibox.swift` | `dispatchOmniboxEntity` | bookmark facade writes |
| W | `States/BrowserState.swift` | `commitBookmarkSpaceMove`, `commitBookmarkSpaceClone`, `moveSelectedBookmarks`, `deleteMultiSelectedBookmarks`, `moveNormalTab`, `convertGroupToBookmarks` | bookmark facade writes |
| W | `States/FaviconBackfill.swift` | `askFirstAndWrite` | bookmark facade writes |
| W | `UserInterface/Library/Space/LibrarySpaceManagementView.swift` | `moveBookmarks` | bookmark facade writes |
| W | `UserInterface/Onboarding/Importer/BrowserDataImporter.swift` | `persistImportedBookmarks` | bookmark facade writes |
| W | `UserInterface/Sidebar/TabList/BookmarkModel.swift` | `updateFolderIcon`, `updateSplitLayout`, `paneTitle`, `moveBookmark`, `moveBookmarks`, `mappedBookmarks` | bookmark facade writes |

#### Pins and the Pin scope

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `AccountController/Account.swift` | `shouldDiscardAnonymousLaunchLifecycleEvent` | omnibox's core source |
| R | `ChromiumBridge/OmniboxNativeSearchAdapter.swift` | `init` (3) | omnibox's core source |
| R | `DataCore/AccountDataCore.swift` | `shared`, `init` (4) | omnibox's core source |
| R | `LocalStorage/LocalStore+Omnibox.swift` | `readOmniboxSnapshot`, `performOmniboxEntitySelection` | omnibox's core source |
| R | `LocalStorage/LocalStore.swift` | `performThrowing` | omnibox's core source |
| R | `LocalStorage/OmniboxNativeSearchSnapshot.swift` | `read` | omnibox's core source |
| R | `States/AgentSpace/AgentSpaceRouter+Management.swift` | `handlePinnedTabsList`, `handlePinnedTabsUpdate`, `handlePinnedTabsRemove` | Pin facade reads |
| R | `States/BrowserState.swift` | `pinnedTabEditingURL`, `addPinnedTabObserver`, `loadInitialPinnedTabs` | Pin facade reads |
| R | `States/FaviconBackfill.swift` | `rowWithoutIcon` | Pin facade reads |
| R | `UserInterface/Library/Space/LibrarySpaceContents.swift` | `init` | Pin facade reads |
| R | `UserInterface/Library/Space/LibrarySpaceManagementView.swift` | `editPin` (2) | Pin facade reads |
| R | `UserInterface/Preferences/Spaces/SpacesSettingsView.swift` | `requestPinnedTabScopeChange`, `loadPinnedTabScope` | Pin facade reads |
| W | `States/AgentSpace/AgentSpaceRouter+Management.swift` | `handlePinnedTabsAdd`, `handlePinnedTabsUpdate`, `handlePinnedTabsRemove` | Pin facade writes |
| W | `States/BrowserMigrationRunner.swift` | `persistPinnedTabs` | Pin facade writes |
| W | `States/BrowserState+Omnibox.swift` | `dispatchOmniboxEntity`, `openOmniboxSplit` | Pin facade writes |
| W | `States/BrowserState+PinnedTabScope.swift` | `installPinImageWriter`, `replaceSavedURLForPinnedTab` | Pin facade writes |
| W | `States/BrowserState+PinnedTabTransfer.swift` | `commitCrossWindowPinnedDrop`, `commitCrossWindowNormalTabDropToPinned` | Pin facade writes |
| W | `States/BrowserState+Split.swift` | `unpinClosedPinnedSplit`, `dbGuid` (2), `pinSplit`, `persistPinnedSplit`, `clearPinnedSplit`, `updatePinnedSplitLayout`, `demotePinnedTabLeavingPlaceholder`, `demotePinnedSplitLeavingPlaceholder` (2) | Pin facade writes |
| W | `States/BrowserState.swift` | `openOrFocusPinnedTab` (2), `reattachToPinnedRecordIfNeeded`, `toggleTabPinStatus` (2), `movePinnedTab`, `movePinnedSplit`, `moveNormalTabToPinned`, `movePinnedTabOut` (5), `unpinSplitPanesIntoNormalList`, `savePinnedSplitAsBookmark`, `moveBookmarkOut`, `savePinnedSplitFromBookmark` | Pin facade writes |
| W | `States/FaviconBackfill.swift` | `askFirstAndWrite` | Pin facade writes |
| W | `States/ProfileManager.swift` | `removeLocalRows` | Pin facade writes |
| W | `UserInterface/Library/Space/LibrarySpaceManagementView.swift` | `collectionView`, `acceptBookmarksAsPins`, `acceptPinAsBookmark`, `populatePinMenu`, `addMoveActions`, `editPin` (3) | Pin facade writes |
| W | `UserInterface/Preferences/Spaces/SpacesSettingsView.swift` | `requestPinnedTabScopeChange`, `cancelPendingPinnedTabScope` | Pin facade writes |
| W | `UserInterface/Sidebar/TabList/Tab+Sidebar.swift` | `setPinnedTabIcon`, `applyPinnedTabEdit` | Pin facade writes |

#### URL rules

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `States/Space/SpaceManager.swift` | `storeURLRules` | rule rows (`DataCoreRuleRows`) |
| W | `DataCore/DataCoreRules.swift` | `editRules` | rule writer (`editRules`) |
| W | `States/Space/SpaceManager.swift` | `applyRuleEdits` | rule writer (`editRules`) |

#### The eleven synced settings

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| R | `DataCore/DataCoreSyncedSettings.swift` | `deliver` | settings snapshot (`DataCoreSettingRows`, the cache's `follow`) |
| R | `States/Space/SpaceManager.swift` | `ensureDataCoreFirstRowsIfReady`, `coreSettingsMirror`, `followCoreSettings` | settings snapshot (`DataCoreSettingRows`, the cache's `follow`) |
| W | `DataCore/DataCoreSyncedSettings.swift` | `editSetting`, `send` (2) | setting writes (`editSetting`, `DataCoreSettingRows.edit(s)`) |

#### Device-local images and last seen

| R/W | File | Functions (sites) | Through |
| --- | --- | --- | --- |
| W | `States/BrowserState+Bookmark.swift` | `openBookmark`, `handleBookmarkTabOpened` | images (`setImage`) and last seen (`markSeen`) through the facades |
| W | `States/BrowserState+Omnibox.swift` | `dispatchOmniboxEntity` (2), `openOmniboxSplit` | images (`setImage`) and last seen (`markSeen`) through the facades |
| W | `States/BrowserState+PinnedTabScope.swift` | `installPinImageWriter` | images (`setImage`) and last seen (`markSeen`) through the facades |
| W | `States/BrowserState.swift` | `openOrFocusPinnedTab` (2), `reattachToPinnedRecordIfNeeded` | images (`setImage`) and last seen (`markSeen`) through the facades |
| W | `States/FaviconBackfill.swift` | `askFirstAndWrite` (2) | images (`setImage`) and last seen (`markSeen`) through the facades |
| W | `UserInterface/Sidebar/TabList/BookmarkModel.swift` | `mappedBookmarks` | images (`setImage`) and last seen (`markSeen`) through the facades |

### The legacy store's readers and writers that remain

A direct reader or writer of legacy rows that stays in built code, with what makes it unreachable or
why it is allowed. This is the gate's allowlist; the gate fails on any other.

| File | What it names | Why it is allowed |
| --- | --- | --- |
| `LocalStorage/LocalStore.swift`, `LocalStore+*.swift` | The legacy store's container, migrations and writer queue, the guest migration's bookmark root and Profile row, the backup import's `upsertProfileDisplayNames`, the omnibox's legacy fallback reads | The legacy store itself, kept as the M6 import source ([the integration page](phi-data-core.md), "The legacy store's writers") |
| `LocalStorage/TabDataModel/*`, `Compatibility/*`, `LegacyModel/*` | The legacy models, schema versions and their migration plan | Data of the M6 import source |
| `LocalStorage/GuestDataMigration.swift` | Legacy rows of the guest and of an account (29 sites) | The legacy guest data migration, kept by the ruling; sign-in no longer runs it, so no path reaches it ("The guest's store") |
| `Application/AppController+UserDataBackup.swift` | The backup export's reads of the legacy files and the backup import's writes (10 sites) | The import is refused by guard I1; the export reads the legacy files as data ("The data folder guards (G)") |
| `LocalStorage/OmniboxNativeSearchSnapshot.swift` | `OmniboxNativeSnapshotReader`'s legacy row reader | Reached only for a store without the core's bookmark and Pin sources; `Account.localStorage` gives every store both |
| `States/BrowserState+Omnibox.swift` | `localStore.container != nil` | Whether the store is open, which gates the omnibox's admitted jobs on the store's writer queue; it reads no row |
| `States/TabArchive/TabArchiveCoordinator.swift` | `store.getMainContext() != nil` | Whether the account's legacy-format shell is open, which holds the device-local tab archives that the core does not carry (since the merge of `d19373f7`); it reads no row of a moved family |
| `DataCore/LegacyExport/DataCoreLegacyExport.swift` | The kept models' container and context on the sealed copy | The import's exporter (M6-6): it opens the sealed copy of a legacy store, never the original, and only reads its rows into the export |
| `DataCore/LegacyExport/DataCoreArchiveCarryOver.swift` | The kept models' container and context on a copy of the legacy store | The carry-over of an imported store's tab archives ([the integration page](phi-data-core.md), "The tab archives after an import"): it reads the three device-local archive entities of a copy (the import's sealed copy or a byte copy of the retained store), never the original, and writes them into the shell through the shell's writer |

`python3 build-scripts/check-data-core-call-sites.py --list` prints every allowlisted hit (98 on this
tree) with its reason.

### The call-site gate

`build-scripts/check-data-core-call-sites.py` reads `Sources/**/*.swift` (comments and string literals
left out) and fails, naming file, line and rule, when built code outside the allowlist above names:
a name of the legacy store functions removed on this branch (129 names as calls; 34 names that another
declaration of the app shares, or that the getters and split writers share, by the legacy call shape; only the store's private generic helpers such as `insert`, `children` and `clamp` are not matched), one of the legacy store's kept readers and
writers (the guest migration's bookmark root and Profile row, the backup import's Profile writer,
the Pin scope row, `getMainContext`, `mainContext`, the writer queue, called with parentheses or a
trailing closure since the merge of `d19373f7`, the omnibox's legacy reads),
or a direct access to the legacy models (`FetchDescriptor` of a legacy model, a legacy row made,
`ModelContext(`/`ModelContainer(`, a store's `container`). It runs nothing of the app and needs no
build. On this tree: 708 files, 176 rules, 98 allowlisted hits, 0 violations, exit 0.

Negative control (scratchpad `a7/negative_control.sh`, output `a7/negative_control.out`): with one
direct legacy writer call appended to `Sources/States/ProfileManager.swift` in a scratch edit
(`store.upsertProfileDisplayNames(["Default": "Scratch"])` in a new method), the gate failed with exit
1 and named it (`Sources/States/ProfileManager.swift:718: error: KEPT legacy store call site
'upsertProfileDisplayNames' outside the allowlist`); with the file restored (SHA-256 and `cmp` equal to
the copy taken before) it passed again (exit 0, 0 violations).

The writer-queue rule missed a call with a trailing closure
(`performBackgroundWriteAndWaitThrowing { … }`), which is how dev's archive cleanup in
`ProfileManager` called it. Since the merge of `d19373f7` the rule matches either form. Negative
control: on a copy of `Sources` with `await store.performBackgroundWriteAndWait { _ in }`
appended to `ProfileManager.swift` in a new method, the gate failed with exit 1 and named it
(`KEPT legacy store call site 'the writer queue' outside the allowlist`); the tree itself passes.
