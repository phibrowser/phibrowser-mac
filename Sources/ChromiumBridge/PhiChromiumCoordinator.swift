// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import Foundation
import PostHog
import SwiftUI
@objc class PhiChromiumCoordinator: NSObject {
    @objc static var shared = PhiChromiumCoordinator()

    @MainActor private var sidebarSources: [Int: SidebarInspectionPanel] = [:]
    @MainActor private var sidebarInspectors: [Int: SidebarInspectionPanel] = [:]

    /// App-scoped download events for aggregate views spanning browser windows.
    let downloadEvents = PassthroughSubject<ChromiumDownloadEvent, Never>()

    /// Live ask-Space overlays keyed by the source windowId, so a second
    /// match for the same window queues behind (rather than stacks on or
    /// replaces) the prompt and dismissal can tear the right one down.
    private var activeChoosers: [Int64: NSWindow] = [:]
    private typealias AuthSelection = (requestID: UUID, host: String?, finish: (String?) -> Void)
    private var authReadinessWaits: [UUID: AnyCancellable] = [:]
    private var authRestoreWaits: [UUID: () -> Void] = [:]
    // Chromium window IDs are positive. Windowless authentication prompts
    // share one standalone chooser and its FIFO, just like a hosted chooser.
    private static let windowlessChooserID: Int64 = -1
    private var activeAuthSelections: [Int64: AuthSelection] = [:]
    /// Ask requests that arrived while a chooser was already up for the same
    /// source window, in arrival order. One chooser is shown at a time; the
    /// next one is presented when the current one is answered or declined, so
    /// no asked URL is silently replaced. Dropped (with a warning) only when
    /// the source window closes, since nothing is left to host them.
    private var pendingChooserRequests: [Int64: [(urlString: String,
                                                  defaultSpaceId: String,
                                                  sourceIsNewTab: Bool,
                                                  ordinaryNewTab: Bool,
                                                  auth: AuthSelection?)]] = [:]
    /// `willClose` observers for the source windows hosting an active chooser,
    /// keyed the same way. Drained in lockstep with `activeChoosers` so a
    /// source window closing mid-prompt can't leak its overlay NSWindow (the
    /// overlay is `isReleasedWhenClosed = false` and AppKit only detaches it
    /// from the parent, it doesn't drop our dictionary reference).
    private var chooserCloseObservers: [Int64: NSObjectProtocol] = [:]
    /// How each active chooser resolves as declined ("keep it here"), keyed
    /// the same way; used when its Space leaves the shell unanswered.
    private var chooserDeclines: [Int64: () -> Void] = [:]
    /// Crash payloads that arrived before their (cross-window-dragged) tab was
    /// created on the Mac side, keyed by Chromium tab guid. Drained by
    /// `BrowserState.handleNewTabFromChromium` when the tab appears.
    private var pendingCrashBuffer: [Int: CrashPageData] = [:]

    /// True while a backup import is creating Chromium profiles; read via the
    /// bridge by preinstalled apps to defer extension preinstall. Main-thread only.
    var isBackupImportInProgress = false

    /// App-scoped sync key layer (M2-4). Built on first use once an account
    /// exists; nil while signed out. Write access is confined to this file so
    /// the build/invalidate lifecycle stays in one place — an outside setter
    /// could leave a previous account's keys reachable over the bridge.
    private(set) var syncKeyController: SyncKeyController?

    /// Re-resolves mappings whenever the Chromium profile list changes. The
    /// startup silent unlock fires on login, which can beat `ProfileManager`'s
    /// async profile load — leaving `localProfilesProvider` empty so nothing is
    /// delivered and a just-joined device sits Disabled with no retry. This
    /// subscription closes that gap (and the mirror case: a profile created
    /// mid-session, which previously also needed a restart to register). Bound
    /// to the controller's lifetime; torn down in `invalidateSyncKeyController`.
    ///
    /// The subscription alone is not enough: `ProfileManager` has no load of its
    /// own — its cache fills only when something calls `refresh()`, and on the
    /// sync path nothing did. A launch where the user enables sync without ever
    /// opening a profile-listing pane kept the cache empty for the whole session,
    /// so the resolver saw zero locals, registered nothing, never notified
    /// Chromium, and sync-internals stayed Disabled (T17, 2026-09-11). The
    /// provider handed to the controller therefore refreshes before every read.
    private var profilesCancellable: AnyCancellable?

    /// Upgrade-path legacy enrollment check (see `buildSyncKeyControllerIfNeeded()`).
    /// A failure at launch (offline, token refresh) must not leave an already-paired
    /// device stopped for the session, so the check retries with backoff until it
    /// gets a definitive answer. `legacyEnrollmentAttempt` is nil once answered.
    private enum LegacyEnrollmentAttempt { case verified, notLegacy, retry }
    private var legacyEnrollmentAttempt: (@MainActor () async -> LegacyEnrollmentAttempt)?
    private var legacyEnrollmentInFlight: Task<LegacyEnrollmentAttempt, Never>?
    private var legacyEnrollmentRetries: Task<Void, Never>?

    // MARK: - Phi settings sync (M3-1)
    //
    // The phi settings engine rides the same lifetime as the key layer above: it is built
    // beside `syncKeyController` and torn down with it, because it consumes the account's
    // ARK (through `PhiDomainKeyManager`) and must not outlive the account it was built for.
    // Scheduling is separate from construction: the ARK is still nil at build time and arrives
    // later from any of four unlock flows — the login-time silent unlock, or one of the three
    // the Devices pane drives (join by approval, join by recovery code, first-device
    // bootstrap), none of which calls back into this file. `startPhiSyncIfReady()` is
    // therefore driven by `.phiAccountKeyDidUnlock` (registered at build time) as well as by
    // the login and `$profiles` paths, and is idempotent so all of them may fire.

    /// Account-wide PhiBrowser domain key holder. Held here (not only inside the engine) so
    /// sign-out can `clear()` the in-memory key rather than waiting for the engine's own
    /// deallocation.
    private var phiDomainKeys: PhiDomainKeyManager?
    /// Settings sync engine. Nil while signed out, or when the device key id could not be
    /// read (the engine cannot address the server without a client id).
    private var phiSyncEngine: PhiSyncEngine?
    /// Debounced `UserDefaults.didChangeNotification` -> push. The engine's sidecar
    /// timestamps (`<key>.phiSyncTs` / `.phiSyncVal`) are what actually suppress the echo of
    /// its own remote apply; the debounce only coalesces bursts of local edits.
    private var phiSyncPushCancellable: AnyCancellable?
    /// Value snapshot of the registered synced preferences at the last accepted change, so the
    /// subscription above can tell a real local edit from the engine writing its own
    /// `phi.sync.*` cursor into the same domain. Lives and dies with the subscription.
    private var phiSyncedSettingsSignature: Data?
    /// M4 connection, coalesced pulls and adaptive polling, bound to this engine/account.
    private var phiInvalidationCoordinator: PhiSyncInvalidationCoordinator?
    private var phiSyncWakeObserver: NSObjectProtocol?
    /// `NSApplication.didBecomeActiveNotification` token for the foreground pull. `AppController`
    /// implements no `applicationDidBecomeActive(_:)`, and an observer keeps this whole feature
    /// inside one file.
    private var phiSyncForegroundObserver: NSObjectProtocol?
    /// `.phiAccountKeyDidUnlock` token. The engine is built before the ARK exists — the
    /// Devices pane builds it with no unlock at all — so construction cannot start the
    /// schedule; this is what does, on whichever of the four unlock flows gets there first.
    private var phiSyncUnlockObserver: NSObjectProtocol?
    private var phiPairingCompletionObserver: NSObjectProtocol?
    private var pairingActivationTask: Task<Void, Never>?
    private var phiSyncPairingEnabled = false
    private var phiObservedSettingsSignature: Data?
    /// Set when a real settings change marked the status pending; the next debounced
    /// round must run even if the value was reverted before it.
    private var phiSettingsInvalidationPending = false

    @MainActor var nativeSyncRequiresReconfiguration: Bool {
        phiSyncEngine?.requiresReconfiguration == true
            || (pendingNativeCleanup != nil && pendingNativeCleanup?.accountID == AccountController.shared.account?.userID)
    }
    @MainActor private(set) var syncHelper: SyncHelper?
    @MainActor var syncStatusSnapshot: SyncContextSnapshot? { phiSyncEngine?.statusSnapshot }
    @MainActor var syncStatusProfileIDs: [String] {
        ProfileManager.shared.userAssignableProfiles.map(\.profileId)
    }
    /// Loads mapped Profiles that are not in memory so their Chromium sync runs without a
    /// window (docs/sync.md, "Profile loading"). Built and retired with the engine, like the
    /// helper; `startPhiSyncIfReady()` starts its initial delay.
    @MainActor private var syncProfileLoader: SyncProfileLoader?
    /// The loader's one pending timer; each request replaces the previous one.
    @MainActor private var syncProfileLoaderWake: Task<Void, Never>?
    /// Every Profile-list refresh, not only membership changes: a refresh is what shows
    /// that a Profile unloaded after its last window closed.
    private var syncProfileLoaderCancellable: AnyCancellable?

    /// The pause while a local Profile is not mapped to an account Profile
    /// (docs/sync.md, "Enrollment and setup"): its episode, the outputs last
    /// applied, the episode's 15-second mark and repair loop. Only
    /// `reconcileProfileMappingPause(profiles:)` drives it, and nothing else sets the engine
    /// gate, `chromiumKeysWithdrawn` or the helper's pause. Main actor only, never persisted.
    /// Built on first use and kept for the process: it holds no timer outside an episode or
    /// an unenumerated Profile list, and every output it applies names the object it went to.
    @MainActor private var profileMappingPauseState: SyncProfileMappingPauseReconciler?

    /// The pane's Retry while sync is paused for an unmapped Profile: an immediate
    /// repair pass, and the repair loop's first delay again. Outside an episode it does nothing.
    @MainActor
    func retryProfileMappingRepair() {
        profileMappingPauseState?.kickRepair()
    }

    /// The pane's Sync now. A Profile that is not loaded stays Checking, which keeps the
    /// helper's request queued, so the loader loads the mapped ones first, at once.
    @MainActor
    func requestSyncNow() async -> SyncHelper.Report? {
        // The helper rejects locked accounts before enumerating participants. Recover
        // here even if the native engine (and therefore its helper) has not started.
        syncKeyController?.kickSilentUnlockIfLocked()
        guard let helper = syncHelper else { return nil }
        syncProfileLoader?.loadNow()
        _ = await helper.requestSyncNow()
        return helper.report
    }


    // MARK: - Phi Space sync (M3-2)
    //
    // The Space section rides inside the same engine and the same lifetime as the settings
    // section above; everything below is what the Space half additionally needs — the gate
    // that decides whether data type 2000 is live at all, its own local-change trigger, and
    // the one piece of UI the engine cannot raise itself.

    /// `.phiProfileMappingsDidResolve` token driving `refreshSpaceSyncGate()`. Registered
    /// beside `phiSyncUnlockObserver` and removed with it: a surviving observer would keep
    /// re-opening the gate after sign-out, and a rebuild would register a second copy.
    private var phiSpaceGateObserver: NSObjectProtocol?
    /// Re-evaluates the Space section after Profile discovery without changing enrollment
    /// or presenting setup. Removed with the account-bound observers.
    private var phiSpacePairingObserver: NSObjectProtocol?
    /// `.phiSyncedSettingsDidApply` token for the pinned-tab scope (M3-3 §7.1 step 4).
    /// Registered and removed with the observers above: a surviving observer would keep
    /// running pin migrations against the previous account's store, and a rebuild would
    /// register a second copy that migrates twice per landed value.
    private var phiPinnedTabScopeObserver: NSObjectProtocol?
    /// Makes the mounted account's pin scope row follow the `PhiPinnedTabScope` key (B-3 stage 1,
    /// design 3.2). Built at mount in `buildPhiSyncEngine` and retired in `stopPhiSync()`, both
    /// synchronously, so a follower never outlives the account it was built for; its status
    /// output goes to the helper built beside it.
    @MainActor private var pinScopeFollower: PinScopeFollower?
    /// The last value handed to `PhiSyncEngine.setSpaceSyncEnabled` for the CURRENT engine, or
    /// nil when nothing has been handed to it yet. The observer above fires once per refresh
    /// round forever, and a redundant `setSpaceSyncEnabled` still queues a `.spaceGate` round
    /// behind whatever is in flight — the engine asks to be driven on real state changes only
    /// (`PhiSyncEngine.setSpaceSyncEnabled`). Reset with the engine at both ends of its life.
    private var lastSpaceGateEnabled: Bool?
    /// Debounced local Space edits -> push (§5.4). The SwiftData publisher merged with the
    /// theme/opacity notification, because those two maps live in the account plist where
    /// SwiftData cannot see them.
    private var phiSpacesCancellable: AnyCancellable?
    /// Mapped Profiles' ids and names, for the Profile entity (docs/sync.md, "Profile entity").
    private var phiProfilesCancellable: AnyCancellable?

    // MARK: - Phi owned-item sync (M3-3)
    //
    // Local bookmark and pin changes (§5.7) share the Space sync lifecycle: the same engine, setup in
    // `startPhiSyncIfReady()`, and teardown in `stopPhiSync()`.

    /// Account-wide bookmark edits trigger an owned-item push (§5.7). `LocalStore.bookmarkChangesPublisher()`
    /// debounces before projection and deduplicates value snapshots, so this is a plain `sink`.
    ///
    /// Remote landing also triggers this subscription, but saves the baseline in the same round: the next push
    /// finds no field changes, commits or local writes, so emits no second notification. Favicon backfill (§8)
    /// changes fields excluded from the snapshot and never reaches this subscription.
    private var phiBookmarksCancellable: AnyCancellable?
    /// Account-wide pin edits trigger an owned-item push (§5.7), as above.
    private var phiPinnedTabsCancellable: AnyCancellable?
    /// Account-wide URL Rule edits trigger an owned-item push (M3-4a §6.5) via the store-level
    /// `LocalStore.urlRuleChangesPublisher()`, not the UI `urlRulesPublisher()`.
    private var phiURLRulesCancellable: AnyCancellable?
    /// Subscriptions pass the kind's `label`, the unique `OwnedKindRegistration` key, to the engine. Carry
    /// labels from engine construction to `startPhiSyncIfReady()` instead of repeating literals: a renamed
    /// duplicate would silently mismatch, merely losing a log entry. Labels share the engine lifetime.
    private var phiBookmarkKindLabel: String?
    /// The corresponding pin registration label.
    private var phiPinKindLabel: String?
    /// The corresponding URL Rule registration label (M3-4a).
    private var phiURLRuleKindLabel: String?

    /// Coalescing window for local edits. A settings pane can write several keys in a row
    /// (and unrelated app code writes the same domain constantly), so never push per write.
    private static let phiSyncPushDebounce: TimeInterval = 2

    /// `UserDefaults.standard` key recording which account the engine's persisted cursor
    /// belongs to. Deliberately NOT one of `PhiSyncEngine.stateKeys`: the engine wipes those
    /// itself on NOT_MY_BIRTHDAY, and losing the owner there would make the next mount look
    /// like an account switch.
    static let phiSyncCursorOwnerKey = PhiSyncEngine.statePrefix + "cursorAccount"

    /// Drops the engine's persisted cursor when `defaults` still carries a *different*
    /// account's, and records the new owner after every cleanup step. Returns whether anything
    /// was dropped.
    ///
    /// The cursor keys (entity id, version, last-committed entity, `hasAdopted`, tombstone
    /// rounds) live in `UserDefaults.standard`, which is not account-scoped, so without this
    /// account A's entity version would be replayed against account B. Keyed on the account
    /// id rather than done unconditionally in `invalidateSyncKeyController` because
    /// `.mainAccountChanged` fires on *every* account assignment — including the ordinary
    /// launch/refresh path — and wiping the cursor there would clear `hasAdopted` on every
    /// launch, making the next pull adopt the server's entity wholesale and discard settings
    /// edited while signed out.
    ///
    /// The progress marker and the store birthday are isolated per account directory as of
    /// M3-4a (`sync/marker.json`, §2.10) and need no wipe here. Their two *legacy* keys are
    /// still on the list: a machine whose one-time migration failed to write the file keeps
    /// them for the next launch (§2.10), and `buildPhiSyncEngine` runs that migration right
    /// after this wipe — so what is cleared here is the previous account's leftover, which
    /// would otherwise be carried into the new account's `marker.json`.
    ///
    /// Review A7: the account directory's `marker.json` goes too, when a store for it is
    /// handed in. The marker is per account, but the entity cursor it was advanced alongside
    /// (`stateKeys`, in the shared `UserDefaults.standard`) has just been wiped: a device that
    /// returns to an account it used before would otherwise resume from an advanced marker
    /// with no entity id, `hasAdopted` and no baseline — the server never re-sends the settings
    /// entity, the next push takes the create path, and the server's `client_tag_hash` upsert
    /// overwrites that account's settings with whatever the shared defaults hold now. A full
    /// replay on every account switch is the price, and it is the only safe resume.
    @discardableResult
    static func resetPhiSyncCursorIfAccountChanged(accountId: String, defaults: UserDefaults,
                                                   markerStore: (any PhiSyncMarkerStore)? = nil) -> Bool {
        guard defaults.string(forKey: phiSyncCursorOwnerKey) != accountId else { return false }
        let keys = PhiSyncEngine.stateKeys + PhiSyncEngine.legacyMarkerStateKeys
        let hadCursor = keys.contains { defaults.object(forKey: $0) != nil }
        for key in keys { defaults.removeObject(forKey: key) }
        // The default-Space role register names one of the PREVIOUS account's Spaces. Unlike the
        // other mirrored settings its value is an account identity, so it must not survive into
        // the next account: that account's first push would publish a foreign uuid. The mount-time
        // reseed writes this account's own answer back at stamp 0.
        for key in [PhiDefaultSpaceMirror.key,
                    SyncableSettings.timestampKey(for: PhiDefaultSpaceMirror.key),
                    SyncableSettings.valueKey(for: PhiDefaultSpaceMirror.key)] {
            defaults.removeObject(forKey: key)
        }
        // The pinned-tab scope key, for the same reason (B-3 stage 1, design 3.5): it is the PREVIOUS
        // account's desired scope, and the follower would migrate this account's row to it. Its
        // sidecars go with it, so the mount-time reseed finds no key and seeds this account's own row
        // at stamp 0 instead of a stamped foreign value.
        for key in [PinnedTabScopeMirror.key,
                    SyncableSettings.timestampKey(for: PinnedTabScopeMirror.key),
                    SyncableSettings.valueKey(for: PinnedTabScopeMirror.key)] {
            defaults.removeObject(forKey: key)
        }
        // A pending explicit reset belongs to this account and survives switching away/back, and
        // so does a journaled account reset (`resetOperationId`), which is an unfinished one.
        let journal = markerStore?.load()
        if journal?.requiresReconfiguration != true, journal?.resetOperationId == nil { markerStore?.deleteFile() }
        // The new owner is recorded last (design 3.5): a cleanup interrupted before this line still
        // sees the previous owner at the next launch and runs again.
        defaults.set(accountId, forKey: phiSyncCursorOwnerKey)
        return hadCursor
    }

    private var nativeSyncCleanupInProgress = false
    private var syncInitializationDeferred = false
    // Retained only until cleanup succeeds; covers failure to write the on-disk journal.
    private var pendingNativeCleanup: (accountID: String, removingDevice: Bool)?

    /// Builds `syncKeyController` on first call if an account is signed in;
    /// no-op if it already exists. Does not kick the silent unlock — callers
    /// that also need that should go through `ensureSyncKeyControllerAndUnlock()`.
    @MainActor
    private func buildSyncKeyControllerIfNeeded() -> SyncKeyController? {
        guard !nativeSyncCleanupInProgress, let account = AccountController.shared.account else { return nil }
        let stack = SyncKeyStack.make(accountId: account.userID)
        // The pairing-reset resume marker (docs/sync.md, "Replacing this Mac's data at pairing"):
        // account-scoped, cleared when enrollment completes and by the confirmed local cleanup.
        let localResetMarker = SyncPairingLocalResetMarkerStore(
            readData: { account.userDefaults.object(forKey: SyncPairingLocalResetMarkerStore.defaultsKey) as? Data },
            writeData: { account.userDefaults.set($0, forKey: SyncPairingLocalResetMarkerStore.defaultsKey) })
        // M3-4a §2.10: shared progress marker and store birthday live in `marker.json` alongside the tables,
        // so user-data import rolls them back together. Create it before engine construction: self-revocation
        // (§4.4) must delete the file even without an engine. Controller and engine share this object.
        let syncDirectory = account.userDataStorage.appendingPathComponent("sync")
        let markerStore = FilePhiSyncMarkerStore(
            fileURL: syncDirectory.appendingPathComponent("marker.json"))
        // The item's `setup_complete` goes by what sync itself goes by (`SyncKeyController
        // .requiresReconfiguration`): the journal on disk, and this coordinator's runtime state,
        // which outlives a rebuilt controller and its new marker store. That is an engine paused
        // in memory and a confirmed cleanup that is not finished, whose first journal write may
        // have failed with the enrollment still in place.
        let sharedDevice = Self.makeSharedDevicePublisher(
            account: account, markerStore: markerStore,
            runtimeRequiresReconfiguration: { [weak self] in self?.nativeSyncRequiresReconfiguration == true })
        // The engine pausing on `not_my_birthday`, a journaled reset and the confirmed cleanup all
        // change marker.json without changing the enrollment, so they publish from here: Athena
        // must stop counting on this Mac's sync state when Phi Browser does. The engine writes
        // from its own actor; the publisher belongs to the main actor.
        markerStore.onSetupBlockChange = { [weak sharedDevice] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { sharedDevice?.publish() }
            } else {
                DispatchQueue.main.async { sharedDevice?.publish() }
            }
        }
        // Naming this device's envelope (docs/sync.md, "Account key state") changes nothing in
        // the item, but Athena makes its key from that envelope: signal it to look again now.
        stack.manager.onKeyStateNamed = { [weak sharedDevice] in
            DispatchQueue.main.async { sharedDevice?.signalChange() }
        }
        // The reset-request journal (docs/sync.md, "Starting over from a Mac that is not set up
        // for sync"): account-scoped, beside `sync.pairingEnrollment`; sign-out keeps it. It
        // writes only while this sign-in is the current one: a later write would save this
        // session's whole copy of the account defaults over the next session's.
        let resetRequestJournal = SyncResetRequestJournalStore(
            readData: { account.userDefaults.object(forKey: SyncResetRequestJournalStore.defaultsKey) as? Data },
            writeData: { account.userDefaults.set($0, forKey: SyncResetRequestJournalStore.defaultsKey) },
            mayWrite: { AccountController.shared.account === account },
            exchanges: .shared(forAccountID: account.userID))
        // The launch snapshot's `sync_enabled` mirror (docs/sync.md, "Launch snapshot caches"), and
        // the shared device item after every enrollment change, the configuration below included.
        ProfilePairingGate.shared.pairingObserver = {
            SyncLaunchAnalytics.recordPaired($0)
            sharedDevice.publish()
        }
        // Bind the fail-closed prerequisite before any unlock callback can start sync.
        do {
            let deviceID = try stack.manager.deviceKeyProviderForTesting.deviceKeyId()
            try ProfilePairingGate.shared.configureEnrollment(
                deviceKeyID: deviceID,
                recordData: account.userDefaults.object(forKey: ProfilePairingGate.enrollmentDefaultsKey).map { ($0 as? Data) ?? Data() },
                saveRecord: { account.userDefaults.set($0, forKey: ProfilePairingGate.enrollmentDefaultsKey) },
                clearLocalResetMarker: { localResetMarker.clear() })
        } catch {
            try? ProfilePairingGate.shared.configureEnrollment(deviceKeyID: "", recordData: nil, saveRecord: { _ in false })
            AppLogWarn("[phi-sync] pairing enrollment unavailable; sync remains stopped")
        }
        let mappingStore = AccountProfileSyncMappingStore(defaults: account.userDefaults)
        let profileKeys = ProfileKeyManager(api: stack.api, keyManager: stack.manager, mappingStore: mappingStore)
        profileKeys.onAccountListing = { SyncLaunchAnalytics.recordAccountProfiles($0) }
        profileKeys.onDefaultFlag = { SyncLaunchAnalytics.recordDefaultFlag(uuid: $0, isDefault: $1) }
        let spaceStateStore = AccountPhiSpaceSyncStateStore(defaults: account.userDefaults)
        let spaceMappingStore = AccountSpaceSyncMappingStore(defaults: account.userDefaults)
        let spaceKeys = SpaceSyncMappingManager(store: spaceMappingStore)
        // M3-2b §3.6: M3-2 was unreleased, so discard formatVersion < 2 or undecodable tables and rerun
        // pairing on upgraded development machines. This is the documented main-actor store-access exception
        // (PhiSpaceSyncState.swift:256-262): the store was just created and no engine exists. Existing
        // recovery handles the empty table (`hasDrainedFullReplay == false` drops the marker at gate opening
        // and replays the type). Enrollment is explicitly invalidated below.
        if spaceStateStore.discardIfStaleFormat() {
            AppLogWarn("[phi-sync] space sync table discarded (format < \(PhiSpaceSyncTable.currentFormatVersion)); re-running the pairing wizard")
            try? ProfilePairingGate.shared.beginEnrollment()
        }
        // M3-3 §3.5: per-kind bookmark and pin cursor tables live in `<App Support>/Phi/users/<userID>/sync/`.
        // Account switches/resets need no cleanup or `PhiSyncEngine.stateKeys` entries;
        // `FileOwnedItemStateStore.save` creates intermediate directories for both kinds.
        //
        // Create these stores here, before `buildPhiSyncEngine`: self-revocation (§9.1) must delete their
        // files even when unavailable device keys prevent engine construction. Both paths must share these
        // objects.
        let bookmarkAccess = AccountPhiBookmarkAccess(account: account)
        let bookmarkStore = FileOwnedItemStateStore(
            fileURL: syncDirectory.appendingPathComponent("bookmarks-cursors.json"))
        let pinStore = FileOwnedItemStateStore(
            fileURL: syncDirectory.appendingPathComponent("pins-cursors.json"))
        // M3-4a: the third cursor table, for URL Rules, shares the directory and schema (§3.5). Include it in
        // `ownedItemStores` for self-revocation file deletion (§9.1), but not `clearAllSyncIds`; see the
        // closure below (§4.4, final two paragraphs).
        let urlRuleStore = FileOwnedItemStateStore(
            fileURL: syncDirectory.appendingPathComponent("urlrules-cursors.json"))
        syncKeyController = SyncKeyController(
            manager: stack.manager, approvals: stack.approvals, profileKeys: profileKeys,
            spaceKeys: spaceKeys,
            localProfilesProvider: {
                // Read the bridge, not the cache: see `profilesCancellable`. `refresh()` is a
                // synchronous in-memory read on the Chromium side and a no-op before the
                // bridge is up, and the publisher above dedups by id, so a refresh from
                // inside a resolve cannot re-trigger one.
                ProfileManager.shared.refresh()
                return ProfileManager.shared.userAssignableProfiles.map { ($0.profileId, $0.displayName) }
            },
            notifyChromium: {
                ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?()
            },
            isProfileListEnumerated: { ProfileManager.shared.isProfileListEnumerated },
            // R4: auto-create and the registration wait follow the drained account's Profile
            // entities (docs/sync.md, "Enrollment and setup").
            profileEntityView: { PhiSpaceSyncState.shared.accountProfileEntityView },
            // A closure, not a direct reference to the singleton — same shape as
            // `notifyChromium` above, and for the same reason: the self-revoke unit tests
            // build their own controller and must not reach the real coordinator.
            //
            // Self-revoke calls this as step 1 of five and then carries on, so this REENTERS
            // the controller: `invalidateSyncKeyController()` runs `clearResolved()` and drops
            // the reference while `removeThisDeviceFromSync()` is still on the stack (it holds
            // its own `self`, so its remaining steps still complete and its own
            // `clearResolved()` is the second, idempotent one). That is deliberate — the
            // ordering §3.3 step 2.0 demands, `shutdown()` before anything is cleared, is what
            // this buys, and the duplicate `.cleared` announcement is a no-op at the gate.
            retirePhiSync: { [weak self] removingDevice in
                MainActor.assumeIsolated {
                    self?.pendingNativeCleanup = (account.userID, removingDevice)
                    self?.nativeSyncCleanupInProgress = true
                    self?.invalidateSyncKeyController()
                }
            },
            invalidateEnrollment: {
                guard let deviceID = try? stack.manager.deviceKeyProviderForTesting.deviceKeyId(),
                      let bytes = try? JSONEncoder().encode(SyncPairingRecord(version: 1, deviceKeyID: deviceID, paired: false)),
                      account.userDefaults.set(bytes, forKey: ProfilePairingGate.enrollmentDefaultsKey),
                      account.userDefaults.removeObject(forKey: SyncHelper.lastSuccessDefaultsKey) else {
                    AppLogWarn("[phi-sync] removed enrollment could not be persisted")
                    throw NativeSyncResetError.cleanupFailed
                }
            },
            deviceKeyRotator: DeviceKeyStore(accountId: account.userID),
            engineDefaults: UserDefaults.standard,
            spaceStateStore: spaceStateStore,
            // M3-3 §9.1: first delete the three cursor files via the store array, then clear `syncId` via a
            // narrow closure like `notifyChromium`. The controller retains neither `Account` nor `LocalStore`.
            ownedItemStores: [bookmarkStore, pinStore, urlRuleStore],
            // §4.4: self-revocation step 4 also deletes `marker.json`.
            markerStore: markerStore,
            // Clear only bookmark `syncId`, never rule identities (M3-4a §4.4, final two paragraphs). Rule
            // identities are minted on insertion (R-M3-4a-23); clearing them would mint new identities and
            // orphan the old account entities on rejoin. Claiming only applies to never-published rules
            // (R-M3-4a-53), so D30 cannot recover them. Keeping identities lets lost-state replay match each
            // local row to its own entity after cursor deletion. `PhiURLRuleLocalAccess` must not expose
            // `clearAllSyncIds`.
            clearAllSyncIds: { try await bookmarkAccess.clearAllSyncIds() },
            finishLocalCleanup: { [weak self] completed in
                self?.finishNativeSyncCleanup(completed: completed)
            },
            verifyCursorDeletion: {
                for store in [bookmarkStore, pinStore, urlRuleStore] {
                    guard !FileManager.default.fileExists(atPath: store.fileURL.path) else {
                        throw NativeSyncResetError.cleanupFailed
                    }
                }
            },
            isCurrentAccount: { AccountController.shared.account === account },
            runtimeRequiresReconfiguration: { [weak self] in self?.nativeSyncRequiresReconfiguration == true },
            runtimeRemovalPending: { [weak self] in
                self?.pendingNativeCleanup?.accountID == account.userID
                    && self?.pendingNativeCleanup?.removingDevice == true
            },
            localResetMarker: localResetMarker,
            resetRequestJournal: resetRequestJournal,
            localResetAccess: Self.pairingResetLocalAccess(account: account),
            sharedDevice: sharedDevice)

        // The "Was that you?" alert for another Mac's request to start sync over.
        syncKeyController?.resetApprovals.presenter = SyncResetApprovalAlertPresenter()

        // The main-thread facade: read-only caches plus the no-engine fallback. Cleared in
        // `invalidateSyncKeyController()` — the store and the two closures are bound to THIS
        // account, and the facade is a process-wide singleton.
        PhiSpaceSyncState.shared.directStore = spaceStateStore
        // Profile deletion (docs/sync.md, "Profile deletion and rename"): the journal and the
        // per-Profile key withdrawal are account-bound like the store above.
        PhiSpaceSyncState.shared.profileDeletionIntentStore =
            AccountProfileDeletionIntentStore(defaults: account.userDefaults)
        PhiSpaceSyncState.shared.withdrawProfileKey = { [weak self] profileId in
            self?.syncKeyController?.withdrawProfileKey(profileId: profileId)
        }
        PhiSpaceSyncState.shared.restoreProfileKey = { [weak self] profileId in
            self?.syncKeyController?.restoreProfileKey(profileId: profileId)
        }
        PhiSpaceSyncState.shared.finishProfileKeyWithdrawal = { [weak self] profileId in
            self?.syncKeyController?.finishProfileKeyWithdrawal(profileId: profileId)
        }
        PhiSpaceSyncState.shared.profileEntityViewDidChange = { [weak self] in
            Task { @MainActor in await self?.syncKeyController?.resolveMappings() }
        }
        PhiSpaceSyncState.shared.globalUuidLookup = { [weak self] profileId in
            self?.syncKeyController?.profileKeys.mappedGlobalUuid(forProfileId: profileId)
        }
        PhiSpaceSyncState.shared.localSpaceIdLookup = { [weak self] uuid in
            self?.syncKeyController?.localSpaceId(forSyncUuid: uuid)
        }
        PhiSpaceSyncState.shared.syncUuidLookup = { [weak self] spaceId in
            self?.syncKeyController?.syncUuid(forSpaceId: spaceId)
        }
        // R-M3-4a-35: the routing tie-break key needs one spaceId -> syncUuid
        // reverse lookup, and `SpaceManager` (state layer) must not depend on
        // `Sources/Sync/Keys`. Same `[weak self]` shape as the three lookups
        // above; re-resolves on every payload build, never cached
        // (R-M3-4a-46). The reserved Incognito target has no mapping row and
        // no SpaceModel, so it answers from the account-level constant here
        // (design §7.2) — that keeps "incognito-space" in exactly one place.
        SpaceManager.shared.ruleTieBreakKeyResolver = { [weak self] spaceId in
            if SpaceManager.isIncognitoSpaceId(spaceId) {
                return SyncableSpaces.incognitoSpaceUuid
            }
            return self?.syncKeyController?.syncUuid(forSpaceId: spaceId)
        }
        PhiSpaceSyncState.shared.localSpaceProfileIds = {
            account.localStorage.getAllSpaces().map { ($0.spaceId, $0.profileId) }
        }
        PhiSpaceSyncState.shared.loadCaches(from: spaceStateStore.load(), for: account.userID)
        ProfilePairingGate.shared.modalHost = AppModalPairingHost()
        ProfilePairingGate.shared.start(controller: syncKeyController)
        // Re-resolve when the profile list changes (keyed by profile ids so a
        // rename doesn't churn). `dropFirst()` skips the value present at
        // subscribe time — the startup path's own silent unlock covers that;
        // this only reacts to a *later* load/create.
        profilesCancellable = ProfileManager.shared.$profiles
            .map { ProfileManager.userAssignableProfiles(in: $0) }
            .removeDuplicates { $0.map(\.profileId) == $1.map(\.profileId) }
            .dropFirst()
            .sink { [weak self] profiles in
                // ProfileManager publishes its main-thread cache synchronously.
                // Fence an outstanding status read before any queued continuation resumes.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncHelper?.membershipDidChange()
                    // The list this sink was given, before any await; `profiles`
                    // still holds the previous one while the sink runs. The follow-up is chosen
                    // once the episode for these inputs is committed, which is later when this
                    // sink runs inside another reconciliation (review R2).
                    self.reconcileProfileMappingPause(profiles: profiles) { [weak self] followUp in
                        self?.runProfileListFollowUp(followUp)
                    }
                }
            }
        buildPhiSyncEngine(stack: stack, accountId: account.userID,
                           account: account, spaceStateStore: spaceStateStore,
                           bookmarkAccess: bookmarkAccess, bookmarkStore: bookmarkStore,
                           pinStore: pinStore, urlRuleStore: urlRuleStore,
                           markerStore: markerStore)
        // Legacy completion requires independent server evidence. The read-only preview is
        // allowed before enrollment; no ordinary schedule runs while this check is in flight.
        let gate = ProfilePairingGate.shared
        let generation = gate.enrollmentGeneration
        let legacy = spaceStateStore.load()
        if account.userDefaults.object(forKey: ProfilePairingGate.enrollmentDefaultsKey) == nil,
           !account.userDefaults.bool(forKey: "sync.joinPairingPending"),
           legacy.spaceSectionEnabled, legacy.hasDrainedFullReplay,
           let controller = syncKeyController, let engine = phiSyncEngine {
            // One attempt. `.retry` covers every failure the next attempt may not repeat
            // (offline, token refresh, preview failure); `.notLegacy` is a definitive answer
            // or a superseded check (account switch, or setup began and bumped the generation).
            legacyEnrollmentAttempt = { [weak self] in
                do {
                    let deviceID = try stack.manager.deviceKeyProviderForTesting.deviceKeyId()
                    guard try await stack.api.getDeviceEnvelope(deviceKeyId: deviceID) != nil else { return .notLegacy }
                    switch try await stack.manager.unlockAtStartup() {
                    case .unlocked: break
                    case .needsJoin: return .notLegacy
                    case .notSignedIn: return .retry
                    }
                    let profiles = try await profileKeys.accountProfiles()
                    guard case .success(let spaces) = await engine.previewAccountSpaces() else {
                        // A reset account fails every preview until explicit reconfiguration,
                        // which starts a fresh enrollment anyway; retrying cannot succeed.
                        return engine.requiresReconfiguration ? .notLegacy : .retry
                    }
                    guard let self, self.syncKeyController === controller, !controller.isRetired,
                          gate.enrollmentGeneration == generation else { return .notLegacy }
                    let profileMap = profileKeys.allMappings()
                    let localProfiles = controller.localProfiles()
                    let remoteProfiles = Set(profiles.filter { $0.name != nil }.map(\.uuid))
                    let validProfiles = !localProfiles.isEmpty && localProfiles.allSatisfy {
                        profileMap[$0.profileId].map { remoteProfiles.contains($0) } == true
                    } && Set(profileMap.values).count == profileMap.count
                    let spaceMap = controller.allSpaceMappings()
                    let remoteSpaces = Set(spaces.spaces.map(\.syncUuid))
                    let validSpaces = self.pairableLocalSpaces().allSatisfy {
                        $0.spaceId == LocalStore.defaultSpaceId ||
                        spaceMap[$0.spaceId].map { remoteSpaces.contains($0) } == true
                    } && Set(spaceMap.values).count == spaceMap.count
                    guard validProfiles, validSpaces else { return .notLegacy }
                    try gate.configureEnrollment(deviceKeyID: deviceID, recordData: nil,
                        saveRecord: { account.userDefaults.set($0, forKey: ProfilePairingGate.enrollmentDefaultsKey) },
                        legacyEvidence: SyncPairingLegacyEvidence(authorizedDeviceVerified: true,
                            freshAccountMappingsVerified: true, explicitlyPending: false,
                            spaceSectionEnabled: true, hasDrainedFullReplay: true,
                            profileMappingsValid: validProfiles, spaceMappingsValid: validSpaces),
                        clearLocalResetMarker: { localResetMarker.clear() })
                    self.activatePairedSync()
                    return .verified
                } catch {
                    AppLogWarn("[phi-sync] legacy enrollment could not be verified yet; will retry")
                    return .retry
                }
            }
            scheduleLegacyEnrollmentRetries()
        }
        return syncKeyController
    }

    /// The shared device item for `account` (docs/sync.md, "Shared device item"), written from the
    /// same state sync itself reads: the device key item, `sync.pairingEnrollment`, the parked
    /// registration, `marker.json` with the coordinator's runtime pause, and the epoch in the
    /// account defaults.
    @MainActor
    private static func makeSharedDevicePublisher(
        account: Account, markerStore: FilePhiSyncMarkerStore,
        runtimeRequiresReconfiguration: @escaping () -> Bool) -> SharedDeviceItemPublisher {
        let deviceKeys = DeviceKeyStore(accountId: account.userID)
        let parkedRegistrations = DefaultsPendingDeviceRegistrationStore()
        return SharedDeviceItemPublisher(
            store: SharedDeviceItemStore(accountId: account.userID, failureLog: .app),
            deviceKeyId: { try deviceKeys.deviceKeyId() },
            privateKey: { try deviceKeys.loadOrCreatePrivateKey().rawRepresentation },
            enrollmentRecord: { account.userDefaults.object(forKey: ProfilePairingGate.enrollmentDefaultsKey) as? Data },
            isRegistrationParked: { parkedRegistrations.load(deviceKeyId: $0) != nil },
            requiresReconfiguration: { markerStore.load().blocksSetup || runtimeRequiresReconfiguration() },
            readEpoch: { account.userDefaults.object(forKey: SharedDeviceEpoch.defaultsKey) as? Data },
            writeEpoch: { account.userDefaults.set($0, forKey: SharedDeviceEpoch.defaultsKey) },
            isCurrentAccount: { AccountController.shared.account === account })
    }

    /// Local data access for the pairing reset (docs/sync.md, "Replacing this Mac's data at
    /// pairing"): the account's store, `SpaceManager` and `ProfileManager`, bound to `account`.
    /// The reset itself re-checks the account before every destructive step.
    @MainActor
    private static func pairingResetLocalAccess(account: Account) -> PhiLocalDataReset.LocalAccess {
        func rows(agent: Bool) -> [PhiLocalDataReset.SpaceRow] {
            account.localStorage.getAllSpaces().filter { $0.isAnyAgentSpace == agent }
                .map { PhiLocalDataReset.SpaceRow(spaceId: $0.spaceId, profileId: $0.profileId) }
        }
        /// A failed bridge read must never look like "no Profiles": that would turn the requested
        /// deletions into a silent no-op.
        func refreshedProfiles() throws -> [PhiBrowserProfile] {
            guard ProfileManager.shared.refresh() else { throw LocalStoreWriteError.storeUnavailable }
            return ProfileManager.shared.profiles
        }
        return PhiLocalDataReset.LocalAccess(
            counts: {
                try account.localStorage.phiDataCounts { name, iconName, colorHex in
                    AgentSpaceManager.isAgentSpaceModel(name: name, iconName: iconName, colorHex: colorHex)
                        || AgentSpaceManager.isPersistentAgentSpaceModel(iconName: iconName, colorHex: colorHex)
                }
            },
            userSpaces: { rows(agent: false) },
            agentSpaces: { rows(agent: true) },
            chromiumProfileIds: { Set(try refreshedProfiles().map(\.profileId)) },
            userAssignableProfileIds: {
                _ = try refreshedProfiles()
                return Set(ProfileManager.shared.userAssignableProfiles.map(\.profileId))
            },
            storedProfileIds: { try account.localStorage.profileRowIds() },
            isImporting: { ImportTargetLock.shared.isImporting(into: $0) },
            hasRunningAgentTask: { spaceIds, profileIds in
                let bindings = Dictionary(account.localStorage.getAllSpaces().map { ($0.spaceId, $0.profileId) },
                                          uniquingKeysWith: { first, _ in first })
                return AgentSpaceManager.shared.tasksBySpaceId.keys.contains { spaceId in
                    spaceIds.contains(spaceId) || bindings[spaceId].map(profileIds.contains) == true
                }
            },
            setDefaultSpaceRole: { SpaceManager.shared.setDefaultSpaceRoleForPairingReset(LocalStore.defaultSpaceId) },
            recreateDefaultSpace: { try await account.localStorage.recreateDefaultSpaceForPairingResetThrowing(profileId: $0) },
            rebindDefaultSpace: { await SpaceManager.shared.rebindDefaultSpaceForPairingReset(toProfileId: $0) },
            defaultSpaceWindowProfileIds: { SpaceManager.shared.defaultSpaceWindowProfileIdsForPairingReset() },
            wipeOwnedItems: {
                try await account.localStorage.wipePhiOwnedItemsForPairingReset()
                // Hard-deleted rules must leave Chromium's routing table too.
                SpaceManager.shared.reloadURLRulesFromStore()
            },
            deleteSpace: { await SpaceManager.shared.deleteSpaceForPairingReset(spaceId: $0) },
            profilesWithLiveWindows: { await SpaceManager.shared.profilesWithLiveWindowsForPairingReset($0) },
            isProfileInUse: { SpaceManager.shared.isProfileInUse($0) },
            deleteProfile: { profileId in
                let failure: ProfileDeletionFailure? = await withCheckedContinuation { continuation in
                    ProfileManager.shared.deleteProfile(profileId, sync: .pairingReset) { success, failure in
                        continuation.resume(returning: success ? nil : (failure ?? .reason(nil)))
                    }
                }
                if let failure { throw failure }
            },
            removeProfileRows: { try await account.localStorage.deleteProfileRowsForPairingResetThrowing(profileId: $0) })
    }

    /// Runs one legacy enrollment attempt, sharing an attempt already in flight so the
    /// retry loop and an explicit setup request never verify (and activate) twice.
    @MainActor
    private func runLegacyEnrollmentAttempt() async -> LegacyEnrollmentAttempt {
        if let inFlight = legacyEnrollmentInFlight { return await inFlight.value }
        guard let attempt = legacyEnrollmentAttempt else { return .notLegacy }
        let task = Task { @MainActor in await attempt() }
        legacyEnrollmentInFlight = task
        let result = await task.value
        // An account switch during the await installed another controller's check.
        guard legacyEnrollmentInFlight == task else { return .notLegacy }
        legacyEnrollmentInFlight = nil
        if result != .retry { legacyEnrollmentAttempt = nil }
        return result
    }

    @MainActor
    private func scheduleLegacyEnrollmentRetries() {
        legacyEnrollmentRetries?.cancel()
        legacyEnrollmentRetries = Task { @MainActor [weak self] in
            var delay: UInt64 = 5
            while !Task.isCancelled {
                guard let self, await self.runLegacyEnrollmentAttempt() == .retry else { return }
                try? await Task.sleep(nanoseconds: delay * NSEC_PER_SEC)
                delay = min(delay * 2, 300)
            }
        }
    }

    /// Called before an explicit setup opens. Starting setup begins a fresh enrollment,
    /// which ends the legacy check for good, so a still-unanswered check gets one
    /// immediate attempt first. True when it proved the device already paired.
    @MainActor
    func verifyPendingLegacyEnrollment() async -> Bool {
        guard legacyEnrollmentAttempt != nil else { return false }
        return await runLegacyEnrollmentAttempt() == .verified
    }

    /// Builds the settings sync engine alongside the key controller. Scheduling is NOT
    /// started here — the ARK is still nil at this point (it arrives from the async silent
    /// unlock, and the Devices-pane entry point never unlocks at all), so the readiness gate
    /// lives in `startPhiSyncIfReady()`.
    @MainActor
    private func buildPhiSyncEngine(
        stack: (api: KeyEnvelopeAPIClient, manager: AccountKeyManager, approvals: DeviceApprovalService),
        accountId: String,
        account: Account,
        spaceStateStore: AccountPhiSpaceSyncStateStore,
        bookmarkAccess: AccountPhiBookmarkAccess,
        bookmarkStore: FileOwnedItemStateStore,
        pinStore: FileOwnedItemStateStore,
        urlRuleStore: FileOwnedItemStateStore,
        markerStore: FilePhiSyncMarkerStore
    ) {
        let deviceKeyId: String
        do {
            // A second `DeviceKeyStore` is safe: it is stateless, and it reads the same
            // Keychain item the stack's own store does ONLY because both are handed the
            // same `accountId` -- the item is account-scoped as of M3-2, so passing a
            // different id here would silently mint a second device identity.
            deviceKeyId = try DeviceKeyStore(accountId: accountId).deviceKeyId()
        } catch {
            // Keychain unavailable (locked, denied). The key layer above degrades on its own;
            // settings sync simply does not run this session.
            AppLogWarn("[phi-sync] engine not built: device key id unavailable (\(PhiSyncLog.describe(error)))")
            return
        }

        // Do this before the engine exists so no round can read a half-cleared cursor.
        let defaults = UserDefaults.standard
        if Self.resetPhiSyncCursorIfAccountChanged(accountId: accountId, defaults: defaults,
                                                   markerStore: markerStore) {
            AppLogInfo("[phi-sync] dropped the previous account's settings cursor")
        }
        // M3-4a §2.10: migrate legacy `phi.sync.marker` / `phi.sync.storeBirthday` keys to account-scoped
        // `marker.json` AFTER the account-ownership reset above, which also removes these keys. Otherwise a
        // failed migration followed by an account switch could import the old account's opaque token and
        // permanently miss updates. Like `discardIfStaleFormat()`, this permitted main-actor window precedes
        // engine construction. Failure keeps the keys for a logged retry next launch.
        PhiSyncMarkerMigration.migrateLegacyMarker(from: defaults, into: markerStore)

        // M3-3 §7.1 step 3: reseed the pin-scope mirror when mounting the account, after `LocalStore` opens
        // and before engine startup (R-M3-3-8). `reseed` is pure; the follower acts on the result.
        //
        // The account-switch reset above clears the key and its sidecars (B-3 stage 1, design 3.5), so a
        // new account's mount finds no key and seeds it from its own row at stamp 0. Run after the
        // device-key guard: without keys no engine could observe a migration, and the next mount retries.
        // Use `pinnedTabScopeIfReadable()`: `pinnedTabScope()` returns `.profile` for an unopened store,
        // which must not become an unpublished account's authoritative value.
        let localStore = account.localStorage
        pinScopeFollower?.retire()
        let follower = makePinScopeFollower(store: localStore, retries: true)
        pinScopeFollower = follower
        switch PinnedTabScopeMirror.reseed(rowValue: localStore.pinnedTabScopeIfReadable(),
                                           into: defaults) {
        case .noop, .seeded:
            break
        case .rowUnavailable:
            AppLogWarn("[phi-sync] pinned-tab scope mirror not reseeded: the local store is not readable")
        case .runLocalMigration(let scope):
            // The key is the desired scope (B-3 stage 1, design 3.2): a local change or a landed account
            // value whose migration was interrupted or failed. The mount trigger below follows it.
            AppLogInfo("[phi-sync] pinned-tab scope row lags the setting (\(scope.rawValue)) at mount")
        }
        // Mount trigger (design 3.2): a no-op when the row already equals the key.
        follower.trigger()

        // C1 step 3: the same mount-time reseed for the default-Space role register, beside the pin-scope one
        // and for the same reason. Seed from the local pointer's ACCOUNT identity so a device that has already
        // handed the role over publishes that answer, and from the well-known default identity when the
        // pointer has none (never a local id -- D6 §2.4). Seeding is stamped 0, so it loses to any real
        // hand-off.
        // Read the MOUNTING account's own pointer rather than `SpaceManager.currentDefaultSpaceId`: the
        // singleton may not be bound to this account yet at mount, exactly as the pin-scope reseed above
        // passes the account store under construction instead of the singleton.
        let roleHolderSpaceId = account.userDefaults
            .string(forKey: AccountUserDefaults.DefaultsKey.defaultSpaceId.rawValue)
            ?? LocalStore.defaultSpaceId
        switch PhiDefaultSpaceMirror.reseed(
            localUuid: syncKeyController?.syncUuid(forSpaceId: roleHolderSpaceId), into: defaults) {
        case .noop, .seeded:
            break
        case .applyRegister(let uuid):
            // The register is authoritative: it landed for this account (or for another one -- the key is
            // device-wide) and the local pointer has not followed it yet. Applying it writes nothing when the
            // uuid does not resolve to a live user Space here.
            SpaceManager.shared.applyAccountDefaultSpace(syncUuid: uuid)
        }

        let domainKeys = PhiDomainKeyManager(api: stack.api, keyManager: stack.manager)
        let client = PhiSyncHTTPClient(
            tokenProvider: { await MainActor.run {
                SyncKeyStack.boundToken(stackAccountId: account.userID,
                    currentAccountId: AccountController.shared.account?.userID,
                    token: AuthManager.shared.getAccessTokenSyncly())
            } },
            deviceKeyId: deviceKeyId,
            deviceKeyIDProvider: { try await MainActor.run { try stack.manager.deviceKeyProviderForTesting.deviceKeyId() } })
        phiDomainKeys = domainKeys
        // `UserDefaults.standard`, not `account.userDefaults`: the syncable settings are
        // `PhiPreferences` keys and every reader hardcodes the standard domain. The Space
        // table is the opposite — account-scoped, so it goes to `account.userDefaults`
        // through `spaceStateStore`.
        let spaceAccess = AccountPhiSpaceAccess(account: account, controller: syncKeyController)
        // M3-3: bookmark and pin kind registrations reuse the access/store objects from
        // `buildSyncKeyControllerIfNeeded()`. Self-revocation (§9.1) must delete those same files even if
        // engine construction fails.
        //
        // Construct pin access here (PR15: the sole `PinKind` engine registration), injecting `LocalStore` for
        // production-access tests (5b-1). Self-revocation clears only bookmark `syncId`: pin identity derives
        // from `(pinLineageId, owner)`, and local scope migration and window transfers require `pinLineageId`
        // independently of sync.
        let pinAccess = AccountPhiPinnedTabAccess(store: account.localStorage)
        // Round-start trigger and busy probe (B-3 stage 1, design 3.2 / 3.4).
        pinAccess.scopeFollower = follower
        let bookmarkKind = OwnedKindRegistration.bookmarks(access: bookmarkAccess,
                                                           store: bookmarkStore)
        let pinKind = OwnedKindRegistration.pins(access: pinAccess, store: pinStore)
        // M3-4a Task 8: URL Rule access also receives `LocalStore`. Registration order is processing order:
        // settings → Space → bookmark → pin → URL Rule (§5.2). B2-7b's interruption after the last kind lands
        // but before marker persistence therefore falls here; the fifth kind needs no engine branch (§6.2).
        // Routing refresh goes through `AccountPhiURLRuleAccess.refreshRoutingTableAfterLanding()`, never
        // direct engine access to `SpaceManager`. Keep the Task 10 `ruleTieBreakKeyResolver` injection above.
        let urlRuleAccess = AccountPhiURLRuleAccess(store: account.localStorage)
        let urlRuleKind = OwnedKindRegistration.urlRules(access: urlRuleAccess,
                                                         store: urlRuleStore)
        let ownedKinds = [bookmarkKind, pinKind, urlRuleKind]
        // Carry labels to the three §5.7 subscriptions installed by `startPhiSyncIfReady()`; see the
        // properties above.
        phiBookmarkKindLabel = bookmarkKind.label
        phiPinKindLabel = pinKind.label
        phiURLRuleKindLabel = urlRuleKind.label
        // A new engine starts from its own persisted `spaceSectionEnabled`, so the memo
        // describes an engine that no longer exists. (`stopPhiSync()` clears it too; this is
        // the belt to that braces, because nothing forces the two to be paired.)
        lastSpaceGateEnabled = nil
        // M3-3 §8.2: construct the `@MainActor` favicon queue here before passing it to the non-main engine
        // actor. Supply both write accessors: landed bookmarks AND pins without icons require backfill.
        let faviconBackfill = PhiFaviconBackfillQueue(fetcher: PhiFaviconFetcher(),
                                                      access: bookmarkAccess,
                                                      pinAccess: pinAccess,
                                                      logSink: PhiFaviconAppLogSink())
        phiSyncPairingEnabled = ProfilePairingGate.shared.isPaired
        phiSyncEngine = PhiSyncEngine(domainKeys: domainKeys, client: client,
                                      defaults: defaults, deviceKeyId: deviceKeyId,
                                      pairingComplete: ProfilePairingGate.shared.isPaired,
                                      enrollmentSpaceReplayToken: ProfilePairingGate.shared.spaceReplayToken,
                                      spaceAccess: spaceAccess, spaceStore: spaceStateStore,
                                      profileAccess: spaceAccess,
                                      markerStore: markerStore,
                                      ownedKinds: ownedKinds,
                                      faviconBackfill: faviconBackfill)
        if pendingNativeCleanup?.accountID == accountId { phiSyncEngine?.pauseForReconfiguration() }
        let builtEngine = phiSyncEngine
        phiInvalidationCoordinator = PhiSyncInvalidationCoordinator(
            stream: { receive in try await client.streamInvalidations(receive: receive) },
            pull: { [weak self] demand in
                guard let self, let engine = builtEngine,
                      self.phiSyncEngine === engine,
                      AccountController.shared.account?.userID == accountId,
                      self.syncKeyController?.manager.currentARK != nil else { return }
                let bridge = ChromiumLauncher.sharedInstance().bridge
                var pullPhi = false
                switch demand {
                case .catchUp, .requestedCatchUp:
                    pullPhi = true
                    // Sync now also lets Chromium skip its backoff; an older framework without
                    // the selector gets the plain catch-up.
                    if demand == .requestedCatchUp, bridge?.responds(to: #selector(PhiChromiumBridgeProtocol.notifyPhiSyncInvalidation(forAccount:profileUUID:dataTypeIds:excludingClientId:userInitiated:))) == true {
                        bridge?.notifyPhiSyncInvalidation?(forAccount: accountId, profileUUID: "",
                                                           dataTypeIds: [], excludingClientId: "",
                                                           userInitiated: true)
                    } else {
                        bridge?.notifyPhiSyncInvalidation?(forAccount: accountId, profileUUID: "",
                                                           dataTypeIds: [], excludingClientId: "")
                    }
                case .changes(let hints):
                    for hint in hints {
                        if hint.namespace == "chromium:phi", hint.dataTypes.contains(2000),
                           hint.sourceClientID.isEmpty || hint.sourceClientID != deviceKeyId {
                            pullPhi = true
                        } else if let uuid = hint.profileUUID {
                            bridge?.notifyPhiSyncInvalidation?(forAccount: accountId, profileUUID: uuid,
                                                               dataTypeIds: hint.dataTypes.map { NSNumber(value: $0) },
                                                               excludingClientId: hint.sourceClientID)
                        }
                    }
                    // A Profile another device has just registered: map it now rather than at
                    // the next periodic round. Dropped during a pause (docs/sync.md).
                    if let controller = self.syncKeyController,
                       let uuid = PhiSyncInvalidation.unmappedProfileUUID(
                           in: hints, mapped: Set(controller.profileKeys.allMappedGlobalUuids()),
                           ignoring: controller.undecryptableRemoteUuids) {
                        AppLogInfo("[phi-sync] invalidation names an unmapped account profile uuid=\(String(uuid.prefix(8)))")
                        self.profileMappingPause.unmappedAccountProfileHint()
                    }
                }
                if pullPhi { await engine.pullOnce() }
            },
            accountNotice: { [weak self] notice in
                // Another Mac's request to start sync over (docs/sync.md, "Answering a request to
                // start over on a Mac that is set up for sync"). The center asks only while this
                // Mac holds the account key.
                guard let self, self.phiSyncEngine === builtEngine,
                      AccountController.shared.account?.userID == accountId,
                      let controller = self.syncKeyController else { return }
                let trigger: SyncResetApprovalCenter.Trigger
                switch notice {
                case .fallbackPoll: trigger = .fallbackPoll
                case .streamReady: trigger = .streamReady
                case .event: trigger = .accountEvent
                }
                Task { @MainActor in await controller.resetApprovals.check(trigger) }
            })
        let chromiumStatus = ChromiumSyncStatus()
        syncHelper?.stop()
        syncHelper = SyncHelper(
            isEligible: { [weak self] in
                guard let self else { return false }
                return AccountController.shared.account === account
                    && self.phiSyncEngine === builtEngine
                    && ProfilePairingGate.shared.isPaired
                    && self.phiSyncPairingEnabled
                    && self.syncKeyController?.manager.currentARK != nil
            },
            participants: { [weak self] in
                guard let self, let engine = builtEngine else { return [] }
                let profiles = self.syncStatusProfileIDs
                guard !profiles.isEmpty else { return [] }
                // The coordinator's catch-up pulls Phi and sends the bridge's account-wide
                // catch-up (empty UUID + empty types; a nonempty UUID with no types is
                // deliberately a no-op), sharing one single-flight pull with SSE and the
                // fallback timer. A stopped coordinator would drop the request, so refuse it.
                var participants = [SyncHelper.Participant(id: "phi", read: { engine.statusSnapshot },
                    requestSync: { [weak self] bySyncNow in
                        guard let self, self.phiSyncEngine === engine,
                              AccountController.shared.account === account,
                              self.phiSyncPairingEnabled,
                              self.syncKeyController?.manager.currentARK != nil,
                              // Built and retired together with `engine`.
                              let invalidation = self.phiInvalidationCoordinator, invalidation.isRunning,
                              ChromiumLauncher.sharedInstance().bridge?.responds(to: #selector(PhiChromiumBridgeProtocol.notifyPhiSyncInvalidation(forAccount:profileUUID:dataTypeIds:excludingClientId:))) == true
                        else { return false }
                        invalidation.requestCatchUp(requested: bySyncNow)
                        return true
                    }, currentSnapshot: { engine.statusSnapshot }, isNative: true)]
                participants += profiles.map { id in
                    SyncHelper.Participant(id: id, read: { await chromiumStatus.read(profileID: id).status },
                                          requestSync: { _ in true }) // Included in the accepted account-wide request above.
                }
                return participants
            },
            lastSuccess: account.userDefaults.date(forKey: SyncHelper.lastSuccessDefaultsKey),
            saveSuccess: { account.userDefaults.set($0, forKey: SyncHelper.lastSuccessDefaultsKey) },
            attentionReporter: .live(defaults: .standard))
        syncHelper?.start()
        // The follower may have failed before this helper existed; it publishes only on change.
        syncHelper?.setPinScopeMigrationFailure(follower.failure)

        syncProfileLoader?.stop()
        syncProfileLoaderWake?.cancel()
        syncProfileLoader = SyncProfileLoader(
            profiles: {
                let manager = ProfileManager.shared
                let assignable = Set(manager.userAssignableProfiles.map(\.profileId))
                return manager.profiles.map {
                    SyncProfileLoader.Profile(id: $0.profileId, isLoaded: $0.isLoaded,
                                              isUserAssignable: assignable.contains($0.profileId))
                }
            },
            // Not `refresh()`: every 60 seconds for the whole session, that would publish an
            // unchanged list and run its chat-archive drain and display-name upserts.
            refreshProfiles: { ProfileManager.shared.refreshIfChanged() },
            // Exactly what Chromium would be handed now: enrolled, keys not withdrawn, and a
            // mapping resolved under the unlocked account key.
            hasDeliverableKey: { [weak self] profileId in
                self?.syncKeyController?.profileSyncInfo(forProfileId: profileId) != nil
            },
            isEligible: { [weak self] in
                guard let self, let controller = self.syncKeyController else { return false }
                return AccountController.shared.account === account
                    && self.phiSyncEngine === builtEngine
                    && !controller.isRetired
                    && ProfilePairingGate.shared.isPaired
                    && self.phiSyncPairingEnabled
                    && controller.manager.currentARK != nil
                    // Reset by another device: keys stay deliverable until the user sets
                    // sync up again, but nothing should be loaded for it meanwhile. The
                    // engine reads the persisted flag when built, so this covers both.
                    && !self.nativeSyncRequiresReconfiguration
            },
            // The engine gate is on exactly while an episode exists or the Profile list
            // has not been enumerated (AM-1).
            isPaused: { [weak self] in self?.phiSyncEngine?.isProfileMappingPaused == true },
            isProfileListEnumerated: { ProfileManager.shared.isProfileListEnumerated },
            isEnabled: { !UserDefaults.standard.bool(forKey: SyncProfileLoader.disabledDefaultsKey) },
            load: { profileId, done in
                guard let bridge = ChromiumLauncher.sharedInstance().bridge else { done(false); return }
                bridge.ensureProfileLoaded(profileId) { success in
                    DispatchQueue.main.async { MainActor.assumeIsolated { done(success) } }
                }
            },
            wake: { [weak self] delay in
                self?.syncProfileLoaderWake?.cancel()
                self?.syncProfileLoaderWake = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    self?.syncProfileLoader?.evaluate()
                }
            },
            log: { AppLogInfo("[phi-sync] \($0)") })
        // `@Published` emits before the value is stored, and the loader's own refresh must
        // not re-enter it, so the list is read on the next main-actor turn.
        syncProfileLoaderCancellable = ProfileManager.shared.$profiles
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncProfileLoader?.evaluate() }
            }

        // With an engine present, every mutating call on the facade becomes an
        // intent executed on the engine (§5.3 single writer).
        PhiSpaceSyncState.shared.intentSink = { [weak self] intent in
            let engine = self?.phiSyncEngine
            Task { @MainActor in
                switch intent {
                case .recordLocalDeletion(_, let syncUuid):
                    // The round has recorded `pendingDelete` when this returns, also while the engine
                    // is paused for pairing or reconfiguration; only a retired engine records nothing.
                    // So the facade's being-deleted mark ends here, engine or not.
                    await engine?.recordLocalDeletion(syncUuid: syncUuid)
                    PhiSpaceSyncState.shared.endLocalDeletion(syncUuid: syncUuid)
                case .runRetentionSweep: await engine?.runRetentionSweep()
                case .recordLocalProfileDeletion(let syncUuid):
                    // The journal holds the deletion until its tombstone commits, so a round
                    // turned away here loses nothing; the next round records it.
                    await engine?.recordLocalProfileDeletion(syncUuid: syncUuid)
                }
            }
        }

        // The ARK is nil right now on every path that reaches here, and on the Devices-pane
        // path nothing in this file ever runs again: `syncKeyControllerCreatingIfNeeded()`
        // builds and returns, and the join/bootstrap/recovery flows that follow only touch
        // `AccountKeyManager` and `SyncKeyController`. Without this observer the freshly
        // joined device — the second device of the M3-1 acceptance — would build the engine
        // and never schedule a single round until the next app launch.
        phiPairingCompletionObserver = NotificationCenter.default.addObserver(
            forName: .phiSyncPairingStateDidChange, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activatePairedSync() }
        }
        phiSyncUnlockObserver = NotificationCenter.default.addObserver(
            forName: .phiAccountKeyDidUnlock, object: nil, queue: .main
        ) { [weak self] _ in
            // `object` is deliberately not filtered: the signed-out Devices pane can hold a
            // second, pane-local `AccountKeyManager`, and `startPhiSyncIfReady()` already
            // re-checks the ARK on the controller this coordinator owns. A post from any
            // other manager is a cheap no-op.
            Task { @MainActor in
                // An unlock changes the pause's prerequisites, and retries the repair of an
                // episode that was already running at once; an episode this
                // reconciliation starts runs its first pass by itself. Neither does anything
                // on a device with no episode.
                let hadEpisode = self?.profileMappingPauseState?.episode != nil
                self?.reconcileProfileMappingPause()
                if hadEpisode { self?.profileMappingPauseState?.kickRepair() }
                self?.startPhiSyncIfReady()
                self?.refreshSpaceSyncGate()
            }
        }

        // The gate's other driver: every mapping pass reports whether a join still has
        // pairing outstanding, which is exactly what `refreshSpaceSyncGate()` reads.
        //
        // `queue: .main` rather than the gate's own `queue: nil`, so this hop never runs on
        // the poster's stack. `ProfilePairingGate`'s observer of the same notification is
        // registered ahead of this one and presents the pairing modal from inside its
        // handler; the modal session itself is deliberately entered from a RUN-LOOP-NATIVE
        // callout (`AppModalPairingHost.present`) precisely so the main dispatch queue is
        // idle when the nested loop starts and keeps draining underneath it, and this queue
        // hop is the same guarantee from the other side. `MainActor.assumeIsolated` is valid
        // because `OperationQueue.main` is the main thread, and the main queue keeps draining
        // in a modal run loop entered that way, so the gate re-evaluates while the window is
        // up.
        phiSpaceGateObserver = NotificationCenter.default.addObserver(
            forName: .phiProfileMappingsDidResolve, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Every pass result, held and cleared ones included, may start or end the
                // pause.
                self?.reconcileProfileMappingPause()
                self?.refreshSpaceSyncGate()
                // C1 step 3, the second half of the re-evaluation: a register naming a Space this device had
                // not paired becomes resolvable the moment the mapping exists, and pairing changes no local
                // Space row, so `handleSpacesUpdate`'s hook would not see it. Every refresh round announces
                // here; the call is a defaults read and an equality check when nothing changed.
                SpaceManager.shared.applyAccountDefaultSpaceIfPublished()
            }
        }

        // Profile discovery may change Space eligibility, but never enrollment or presentation.
        phiSpacePairingObserver = NotificationCenter.default.addObserver(
            forName: .phiProfileAutoCreateDidRun, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileProfileMappingPause()
                self?.refreshSpaceSyncGate()
            }
        }

        // M3-3 §7.1 step 4: mirror → local. If `SyncableSettings.apply` lists the pin-scope key in `userInfo`,
        // trigger the follower, which reads the key itself (B-3 stage 1, design 3.2). `apply` also lists
        // keys whose value did not change; the follower finds row == key and does nothing. This
        // notification serves consumers that cache values at startup (such as `ThemeManager`); the scope
        // row has the same need. Use `.main` because `apply` runs on the engine actor while every
        // operation below requires the main actor.
        phiPinnedTabScopeObserver = NotificationCenter.default.addObserver(
            forName: .phiSyncedSettingsDidApply, object: nil, queue: .main
        ) { [weak self] notification in
            let applied = notification.userInfo?[SyncableSettings.appliedKeysUserInfoKey]
                as? [String] ?? []
            // C1 step 4, the same shape for the default-Space role: the register landed, so point the local
            // pointer at it. `applyAccountDefaultSpace` writes nothing when the uuid does not resolve here.
            if applied.contains(PhiDefaultSpaceMirror.key),
               let uuid = UserDefaults.standard.string(forKey: PhiDefaultSpaceMirror.key),
               !uuid.isEmpty {
                MainActor.assumeIsolated {
                    SpaceManager.shared.applyAccountDefaultSpace(syncUuid: uuid)
                }
            }
            guard applied.contains(PinnedTabScopeMirror.key) else { return }
            MainActor.assumeIsolated {
                self?.pinScopeFollower?.trigger()
            }
        }

        // Before any round is requested: a new engine starts with its gate off, and AM-1 turns
        // it on until the Profile list has been enumerated.
        reconcileProfileMappingPause()
    }

    /// A follower over `store`, reading the key from `UserDefaults.standard` (B-3 stage 1, design 3.2).
    /// `retries` is the mounted one: its failures reach the Sync status and retry on a timer. Settings
    /// builds one without retries for a store no mounted follower covers (`followPinnedTabScopeNow`).
    ///
    /// The migration passes both preferred arguments, read when it starts: the active Space, else the
    /// Space Settings named for that attempt (its selected Space; `preparePinnedTabScopeFollow`).
    /// `sourceCollections` puts the preferred collection first; `mergeCandidates` takes its title, URL and
    /// order as `candidate.source`. With neither, merge order is device-dependent: no owner is preferred,
    /// so `PinnedTabOwner.sortKey` breaks ties using local profile/Space IDs, and a mount-time follow
    /// before any Space is active is particularly exposed (§11.4 allows a skipped mount).
    @MainActor
    private func makePinScopeFollower(store: LocalStore, retries: Bool) -> PinScopeFollower {
        PinScopeFollower(effects: .init(
            desiredScope: {
                // The key is device-global; the unmounted follower reads it only for the data account's
                // current store. After an account switch the key is the next account's and `store` is
                // the previous one's: no key, no attempt.
                if !retries, AccountController.shared.localDataAccount?.localStorage !== store { return nil }
                return UserDefaults.standard.string(forKey: PinnedTabScopeMirror.key).flatMap(PinnedTabScope.init(rawValue:))
            },
            rowScope: { store.pinnedTabScopeIfReadable() },
            migrate: { scope, hintedSpaceId in
                let preferredSpaceId = SpaceManager.shared.activeSpaceId ?? hintedSpaceId
                let preferredProfileId = preferredSpaceId.flatMap { spaceId in
                    SpaceManager.shared.spaces.first(where: { $0.spaceId == spaceId })?.profileId
                }
                try await store.changePinnedTabScope(to: scope,
                                                     preferredProfileId: preferredProfileId,
                                                     preferredSpaceId: preferredSpaceId)
            },
            publishFailure: { [weak self] failure in
                guard retries else { return }
                self?.syncHelper?.setPinScopeMigrationFailure(failure)
            },
            schedule: { delay, fire in
                guard retries else { return {} }
                return Self.scheduleOnMain(after: delay, fire)
            },
            log: { AppLogInfo("[phi-sync] \($0)") }),
            storeIdentity: ObjectIdentifier(store),
            // One attempt, then retired by its caller: a key that moves while the migration runs (an
            // account switch) must not send a second migration into a store nothing mounted.
            singleAttempt: !retries)
    }

    /// Settings, just before it writes the key: hands its selected Space to the mounted follower for
    /// `store`, so whichever attempt runs first for the new key prefers it, including one a trigger
    /// starts before `followPinnedTabScopeNow` (B-3 stage 1, design 3.2).
    @MainActor
    func preparePinnedTabScopeFollow(store: LocalStore, preferredSpaceId: String?) {
        guard let follower = pinScopeFollower, follower.storeIdentity == ObjectIdentifier(store) else { return }
        follower.setPreferredSpaceHint(preferredSpaceId)
    }

    /// Settings, after it has written the key (B-3 stage 1, design 3.1): the outcome of the first
    /// follow attempt for `store`. The mounted follower when it covers `store`, which retries a
    /// failure on its own; its hint came from `preparePinnedTabScopeFollow`. Otherwise (guest mode, no sync mount, or an engine not built this session)
    /// a one-attempt follower: nothing retries it, so a failed attempt is `.failedNoRetry` and Settings
    /// takes its key write back (design 3.1 as amended 2026-10-10); `.deferred` means the key was
    /// cleared under it or `store` is no longer the data account's (an account switch during the wait).
    @MainActor
    func followPinnedTabScopeNow(store: LocalStore, preferredSpaceId: String?) async -> PinScopeFollower.AttemptResult {
        if let follower = pinScopeFollower, follower.storeIdentity == ObjectIdentifier(store) {
            return await follower.followNow()
        }
        let follower = makePinScopeFollower(store: store, retries: false)
        let result = await follower.followNow(preferredSpaceId: preferredSpaceId)
        follower.retire()
        switch result {
        case .applied: return .applied
        case .failed(let kind), .failedNoRetry(let kind): return .failedNoRetry(kind)
        // No attempt ran: the key was cleared under it (an account-switch reset), so there is no
        // change left to undo or report.
        case .deferred: return .deferred
        }
    }

    /// Whether a mounted follower covers `store`: Settings' unmounted path checks it before taking its
    /// key write back, in case one mounted during the attempt.
    @MainActor
    func hasPinScopeFollower(store: LocalStore) -> Bool {
        pinScopeFollower?.storeIdentity == ObjectIdentifier(store)
    }

    /// Whether the mounted follower for `store` still has work: a job running or row != key (B-3
    /// stage 1, design 3.2), so Settings shows the key's scope as finishing in the background. False
    /// without a mounted follower for it: nothing would finish the change. The browser migration
    /// runner does not read this (`BrowserDataActivity.pinScopeMigrationIsPending`).
    @MainActor
    func pinScopeFollowerHasWork(store: LocalStore) -> Bool {
        guard let follower = pinScopeFollower, follower.storeIdentity == ObjectIdentifier(store) else { return false }
        return follower.isPending
    }

    /// The Space section requires explicit enrollment and unlocked account keys.
    /// Background Profile discovery never invalidates a completed enrollment.
    ///
    /// Driven from four places (the three observers above and the `$profiles` sink), never
    /// from `startPhiSyncIfReady()` — that one early-returns as soon as the invalidation schedule
    /// exists, so it would open the gate at most once per process.
    ///
    /// All four of those can fire BEFORE the first `pullOnce()`, which is fine:
    /// `setSpaceSyncEnabled(true)` drops the marker and arms the drain on the FIRST opening,
    /// without needing a shut-gate pull to have happened first. That is what lets a machine
    /// upgrading from M3-1 start syncing Spaces at all.
    @MainActor
    private func refreshSpaceSyncGate() {
        guard let engine = phiSyncEngine else { return }
        let enabled = syncKeyController?.manager.currentARK != nil
            && AccountController.shared.account != nil
            && ProfilePairingGate.shared.isPaired
        // Real state changes only. The engine's own edge check sits BEHIND its round queue,
        // so a redundant call is not free: it queues a `.spaceGate` round behind whatever is
        // in flight. `.phiProfileAutoCreateDidRun` fires once per refresh round for the life
        // of the process, so without this memo an idle account would queue one such round a
        // minute forever. Safe as a mirror because `applySpaceGate` is the only writer of the
        // engine's `spaceSectionEnabled` once the engine exists, and the memo is cleared with
        // the engine at both ends of its life.
        guard lastSpaceGateEnabled != enabled else { return }
        lastSpaceGateEnabled = enabled
        let invalidation = phiInvalidationCoordinator
        Task {
            await engine.setSpaceSyncEnabled(enabled)
            // A joining device may have no edits or incoming hints after pairing.
            // Drain the replay as soon as its queued gate opens, rather than
            // waiting for the healthy-stream fallback interval. Keep the original
            // coordinator: a retired account's completion must not wake a new one.
            if enabled { invalidation?.requestCatchUp() }
        }
    }

    /// Starts the settings sync schedule once the key layer is actually unlocked: a login
    /// catch-up, then SSE hints, adaptive fallback, wake/foreground catch-up and local pushes.
    ///
    /// Idempotent — both `.loginCompleted` and `.loginStatusRefreshCompleted` reach here on a
    /// single login, and the `$profiles` subscription and `.phiAccountKeyDidUnlock` can too,
    /// so a second call must not double-schedule. Gated on the ARK because every round needs
    /// the domain key: without it `PhiDomainKeyManager.domainKey()` throws `notUnlocked` and
    /// each tick would be a wasted no-op.
    @MainActor
    private func activatePairedSync() {
        guard ProfilePairingGate.shared.isPaired else {
            pairingActivationTask?.cancel()
            phiSyncPairingEnabled = false
            phiSyncEngine?.suspendForPairing()
            phiInvalidationCoordinator?.stop()
            // Enrollment is a prerequisite of the pause: its outputs are cleared.
            reconcileProfileMappingPause()
            ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?()
            return
        }
        guard let engine = phiSyncEngine, let controller = syncKeyController else { return }
        pairingActivationTask?.cancel()
        let replayToken = ProfilePairingGate.shared.spaceReplayToken
        pairingActivationTask = Task { @MainActor [weak self] in
            await engine.enableAfterPairing(replayToken: replayToken)
            guard let self, !Task.isCancelled, self.phiSyncEngine === engine,
                  self.syncKeyController === controller, !controller.isRetired,
                  ProfilePairingGate.shared.isPaired else { return }
            await engine.setSpaceSyncEnabled(true)
            guard !Task.isCancelled, self.phiSyncEngine === engine,
                  self.syncKeyController === controller, ProfilePairingGate.shared.isPaired else { return }
            self.phiSyncPairingEnabled = true
            self.lastSpaceGateEnabled = true
            self.reconcileProfileMappingPause()
            self.startPhiSyncIfReady()
            ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?()
        }
    }

    @MainActor
    private func startPhiSyncIfReady() {
        guard let engine = phiSyncEngine, let invalidation = phiInvalidationCoordinator,
              !invalidation.isRunning else { return }
        guard phiSyncPairingEnabled, ProfilePairingGate.shared.isPaired,
              syncKeyController?.manager.currentARK != nil else { return }
        // Before any work is enabled: an unmapped Profile keeps the gate on from here.
        reconcileProfileMappingPause()

        // Foreground and wake also retry an episode's repair at once; without an
        // episode that call does nothing. Unpairing stops the invalidation coordinator without
        // `stopPhiSync()`, so a start after re-pairing finds the previous tokens (review R6).
        removePhiSyncForegroundAndWakeObservers()
        phiSyncForegroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self, weak invalidation] _ in
            Task { @MainActor in
                invalidation?.foregroundOrWake()
                self?.profileMappingPauseState?.kickRepair()
            }
        }
        phiSyncWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self, weak invalidation] _ in
            Task { @MainActor in
                invalidation?.foregroundOrWake()
                self?.profileMappingPauseState?.kickRepair()
            }
        }

        // The value snapshot this subscription dedupes against starts at what the domain holds
        // right now: the login pull below is what reconciles this device with the account, not
        // a synthetic "everything just changed" edge.
        phiSyncedSettingsSignature = SyncableSettings.valueSignature(UserDefaults.standard)
        phiObservedSettingsSignature = phiSyncedSettingsSignature
        phiSyncPushCancellable = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .handleEvents(receiveOutput: { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self else { return }
                    let signature = SyncableSettings.valueSignature(UserDefaults.standard)
                    guard signature != self.phiObservedSettingsSignature else { return }
                    self.phiObservedSettingsSignature = signature
                    self.phiSettingsInvalidationPending = true
                    engine?.markLocalChangePending()
                }
            })
            .debounce(for: .seconds(Self.phiSyncPushDebounce), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                // The notification does not say which key changed, and the engine writes this
                // same domain on every single round — `phi.sync.version` / `phi.sync.entityId`
                // through `writeState`, plus the `<key>.phiSync*` sidecars. (The progress
                // marker moved to the account directory's `marker.json` in M3-4a and no longer
                // touches this domain; the rest still does, so this dedupe stays necessary.)
                // So the trigger must compare the registered preferences' VALUES and fire only
                // on a real change; `handleLocalDefaultsChange()` alone is not enough of a
                // guard, because a round that commits nothing still rewrites its cursor keys
                // and would re-arm this subscription 2 s later. With M3-3's owned-item CONFLICT
                // retry pulling INSIDE the round, that pair is a 2.5 s commit loop (Mac B
                // 2026-09-14).
                //
                // A fallback pull also pushes pending local changes, so a local edit this
                // filter mistakes for an echo is recovered by the adaptive polling schedule:
                // 60 seconds without a healthy SSE stream, 300 seconds while connected.
                Task { @MainActor in
                    guard let self else { return }
                    let signature = SyncableSettings.valueSignature(UserDefaults.standard)
                    // An edit reverted inside the debounce still marked the status pending;
                    // its round commits nothing but is what clears that mark.
                    let invalidated = self.phiSettingsInvalidationPending
                    self.phiSettingsInvalidationPending = false
                    guard signature != self.phiSyncedSettingsSignature || invalidated else { return }
                    self.phiSyncedSettingsSignature = signature
                    await self.phiSyncEngine?.handleLocalDefaultsChange()
                }
            }

        invalidation.start()
        syncProfileLoader?.syncDidStart()

        // Local Space edits: the SwiftData publisher (already value-deduped) plus
        // the theme/opacity notification, because those two maps live in the
        // account plist where SwiftData cannot see them. NOT `SpaceManager.$spaces`
        // -- it carries synthetic Incognito rows and optimistic pre-inserts.
        //
        // A remote apply writes local Spaces too, so this trigger sees its own echo. It
        // cannot storm: `handleLocalSpacesChange()` is a push round, the apply has already
        // written the baselines the push compares against, so the round commits nothing and
        // writes nothing locally — there is no second emission to debounce.
        if let account = AccountController.shared.account {
            phiSpacesCancellable = account.localStorage.spacesPublisher()
                .map { _ in () }
                .merge(with: NotificationCenter.default
                    .publisher(for: .spaceThemeDidChange).map { _ in () })
                .handleEvents(receiveOutput: { [weak engine] _ in engine?.markLocalChangePending() })
                .debounce(for: .seconds(Self.phiSyncPushDebounce), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    Task { @MainActor in await self?.phiSyncEngine?.handleLocalSpacesChange() }
                }

            // Mapped Profiles (docs/sync.md, "Profile entity"): a rename changes the list, a new
            // registration changes only the mapping, so both signals feed one debounced key of
            // (id, name) for every mapped Profile; an unchanged key schedules nothing. The key is
            // read after the debounce because `$profiles` emits before the new list is stored.
            phiProfilesCancellable = ProfileManager.shared.$profiles.map { _ in () }
                .merge(with: NotificationCenter.default
                    .publisher(for: .phiProfileMappingsDidResolve).map { _ in () })
                .debounce(for: .seconds(Self.phiSyncPushDebounce), scheduler: DispatchQueue.main)
                .map { [weak self] _ in MainActor.assumeIsolated { self?.mappedProfilesKey() ?? [] } }
                .removeDuplicates()
                .sink { [weak self] _ in
                    Task { @MainActor in await self?.phiSyncEngine?.handleLocalProfilesChange() }
                }

            // Local bookmark/pin edits (§5.7): 2 s debounce → one projection → value-snapshot deduplication →
            // one push. Debouncing lives in the two `LocalStore` publishers (`changeSignalDebounce`) before
            // projection, preventing repeated main-actor tree projections during import (§5.7 item 1). A
            // second debounce here would add another 2 s. Every emission is already settled and sync-visible.
            //
            // Remote landing triggers the publisher but saves its baseline in the same round; the next push
            // has no field changes, commits or local writes, hence no second emission.
            if let label = phiBookmarkKindLabel {
                phiBookmarksCancellable = account.localStorage.bookmarkChangesPublisher(onChangeDetected: { [weak engine] in engine?.markLocalChangePending() })
                    .sink { [weak self] _ in
                        Task { @MainActor in
                            await self?.phiSyncEngine?.handleLocalOwnedChange(label: label)
                        }
                    }
            }
            if let label = phiPinKindLabel {
                phiPinnedTabsCancellable = account.localStorage.pinnedTabChangesPublisher(onChangeDetected: { [weak engine] in engine?.markLocalChangePending() })
                    .sink { [weak self] _ in
                        Task { @MainActor in
                            await self?.phiSyncEngine?.handleLocalOwnedChange(label: label)
                        }
                    }
            }
            // M3-4a §6.5: use store-level `urlRuleChangesPublisher()`, not UI `urlRulesPublisher()`. The
            // latter compares IDs on the same mutable SwiftData instances and swallows field edits;
            // `SpaceManager` already consumes it. Store-side debounce and snapshot deduplication leave a plain
            // sink here.
            if let label = phiURLRuleKindLabel {
                phiURLRulesCancellable = account.localStorage.urlRuleChangesPublisher(onChangeDetected: { [weak engine] in engine?.markLocalChangePending() })
                    .sink { [weak self] _ in
                        Task { @MainActor in
                            await self?.phiSyncEngine?.handleLocalOwnedChange(label: label)
                        }
                    }
            }
        }

        AppLogInfo("[phi-sync] scheduling started with invalidation and adaptive polling")
        // The 30-day sweep runs once per engine start.
        Task { await engine.runRetentionSweep() }
    }

    /// The (id, name) of every mapped user Profile, the change key of the Profile entity trigger.
    @MainActor
    private func mappedProfilesKey() -> [String] {
        guard let controller = syncKeyController else { return [] }
        return ProfileManager.shared.userAssignableProfiles.compactMap { profile in
            controller.profileKeys.mappedGlobalUuid(forProfileId: profile.profileId)
                .map { "\(profile.profileId)\u{1F}\($0)\u{1F}\(profile.displayName)" }
        }.sorted()
    }

    /// Pairing step 2's left column (§3.4, final paragraph). Create a stateless `AccountPhiSpaceAccess` (two
    /// lets and a weak reference) for the read-only `pairableSpaces()`, avoiding an engine API solely for UI
    /// access.
    @MainActor
    func pairableLocalSpaces() -> [PhiLocalSpace] {
        guard let account = AccountController.shared.account else { return [] }
        return AccountPhiSpaceAccess(account: account,
                                     controller: syncKeyController).pairableSpaces()
    }

    /// Account preview for pairing (§4.5); the wizard never owns the engine. Join builds the engine before
    /// showing the wizard. `.engineUnavailable` covers an in-flight notification after logout/self-revocation
    /// discarded it and uses the ordinary error page.
    @MainActor
    func previewAccountSpaces() async -> Result<PhiAccountSpacePreview, PhiSpacePreviewError> {
        guard let engine = phiSyncEngine else { return .failure(.engineUnavailable) }
        return await engine.previewAccountSpaces()
    }

    /// Build-only entry point for consumers (the Devices pane) that just need
    /// the shared controller instance and will drive their own unlock/UI flow.
    /// Returns nil while signed out.
    @MainActor
    func syncKeyControllerCreatingIfNeeded() -> SyncKeyController? {
        syncKeyController ?? buildSyncKeyControllerIfNeeded()
    }

    /// Startup/login entry point: build the controller if needed, then
    /// fire-and-forget its silent unlock + mapping resolution.
    @MainActor
    func ensureSyncKeyControllerAndUnlock() {
        // Cleanup can suspend while another account finishes signing in. Preserve that
        // startup request, but do not build an engine until the old account's writes stop.
        guard !nativeSyncCleanupInProgress else {
            syncInitializationDeferred = true
            return
        }
        syncInitializationDeferred = false
        let controller = syncKeyControllerCreatingIfNeeded()
        Task { @MainActor in
            await controller?.silentUnlockAndResolve()
            // After the await, not before: the ARK the settings engine needs only exists
            // once the unlock has run.
            self.startPhiSyncIfReady()
        }
    }

    @MainActor
    private func finishNativeSyncCleanup(completed: Bool) {
        nativeSyncCleanupInProgress = false
        if completed { pendingNativeCleanup = nil }
        // Resolve the account now: the deferred login may itself have been superseded
        // or signed out. Ordinary removal without a startup request stays stopped.
        if syncInitializationDeferred { ensureSyncKeyControllerAndUnlock() }
    }

    /// Drops the sync key layer on sign-out or account switch and tells
    /// Chromium to re-pull immediately (it gets nil, which closes the sync
    /// gate). The controller binds an account-scoped stack and mapping store,
    /// so it must not survive the account it was built for — otherwise the
    /// previous account's UUID + passphrase keep crossing the bridge.
    ///
    /// Rebuilding is left to the existing `.loginCompleted` /
    /// `.loginStatusRefreshCompleted` observers, both of which fire *after*
    /// `AccountController.account` is assigned, and to the Devices pane's
    /// per-access `syncKeyControllerCreatingIfNeeded()`.
    ///
    /// `clearResolved()` is called before dropping the reference because this
    /// coordinator is not necessarily the last owner — an open key-layer window
    /// captured the controller when it was presented, and that copy must stop
    /// holding the previous account's passphrases too. It may emit its own
    /// ping; the unconditional one below covers the case where the cache was
    /// already empty, and a duplicate merely makes Chromium re-pull nil twice.
    @MainActor
    func invalidateSyncKeyController() {
        profilesCancellable?.cancel()
        profilesCancellable = nil
        legacyEnrollmentRetries?.cancel()
        legacyEnrollmentRetries = nil
        legacyEnrollmentAttempt = nil
        legacyEnrollmentInFlight = nil
        stopPhiSync()
        // `retire()`, not `clearResolved()` (review A11): a pass parked in a network call
        // survives this teardown and would otherwise resume on the next account's token.
        syncKeyController?.retire()
        syncKeyController = nil
        ProfilePairingGate.shared.stop()
        // Sign-out, or this device leaving sync: the launch snapshot caches describe nothing now.
        // An account assignment (every launch included) keeps them; the rebuild refreshes them.
        if AccountController.shared.account == nil || nativeSyncCleanupInProgress {
            SyncLaunchAnalytics.reset()
            SyncAttentionReporter.reset()
        }
        // The facade's seams are bound to the account that has just gone away: the store
        // writes ITS plist and `localSpaceProfileIds` holds ITS `Account`. Leaving them
        // standing would let the no-engine fallback (a Space deleted while signed out)
        // read-modify-write the previous account's `sync.phiSpaces`. `intentSink` is cleared
        // in `stopPhiSync()` instead — that path deliberately keeps the direct-store
        // fallback alive (§5.3's one exception), and only this one owns the account switch.
        PhiSpaceSyncState.shared.directStore = nil
        PhiSpaceSyncState.shared.profileDeletionIntentStore = nil
        PhiSpaceSyncState.shared.withdrawProfileKey = nil
        PhiSpaceSyncState.shared.restoreProfileKey = nil
        PhiSpaceSyncState.shared.finishProfileKeyWithdrawal = nil
        PhiSpaceSyncState.shared.profileEntityViewDidChange = nil
        PhiSpaceSyncState.shared.globalUuidLookup = nil
        PhiSpaceSyncState.shared.localSpaceIdLookup = nil
        PhiSpaceSyncState.shared.syncUuidLookup = nil
        SpaceManager.shared.ruleTieBreakKeyResolver = { _ in nil }
        PhiSpaceSyncState.shared.localSpaceProfileIds = nil
        PhiSpaceSyncState.shared.resetCaches(leavingSync: nativeSyncCleanupInProgress)
        ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?()
    }

    /// Mirror image of `startPhiSyncIfReady()` + `buildPhiSyncEngine()`. Every schedule
    /// source is torn down and the engine dropped, so no tick can fire against the previous
    /// account. `PhiDomainKeyManager.clear()` is explicit rather than left to deallocation:
    /// an in-flight round still holds the manager, and the account's domain key must stop
    /// being reachable at sign-out, not whenever that round happens to finish.
    ///
    /// Dropping the reference is not enough on its own, which is why `shutdown()` comes
    /// first. Cancelling the sources only stops *new* rounds; the rounds already chained on
    /// `PhiSyncEngine.roundQueue` (a pull parked in `getUpdates`, a debounced push queued
    /// behind it) keep the engine alive through their own task and would otherwise resume
    /// after the next account has mounted — writing the previous account's entity id,
    /// version, marker, baseline and `hasAdopted` back over the freshly reset `phi.sync.*`
    /// cursor and applying its decrypted settings. `shutdown()` is synchronous, so by the time
    /// it returns no queued round can start and the round in flight skips every write it has
    /// left; that window is closed. It is a one-way retirement and not an `await`, precisely so
    /// the ordering against a round parked in the network is certain rather than probabilistic.
    /// `PhiSyncEngine.shutdown()` documents the one-instruction residue that a genuinely
    /// concurrent shutdown can still leave, and why it is harmless here.
    ///
    /// The persisted cursor is deliberately NOT wiped here — see
    /// `resetPhiSyncCursorIfAccountChanged`, which does it at the next build and only when
    /// the account actually differs.
    @MainActor
    private func stopPhiSync() {
        phiInvalidationCoordinator?.stop()
        phiInvalidationCoordinator = nil
        removePhiSyncForegroundAndWakeObservers()
        phiSyncPushCancellable?.cancel()
        phiSyncPushCancellable = nil
        phiSettingsInvalidationPending = false
        // Dropped with the subscription: the next account's preferences are a different
        // domain's worth of values, and a stale signature would swallow its first edit.
        phiSyncedSettingsSignature = nil
        pairingActivationTask?.cancel()
        pairingActivationTask = nil
        phiSyncPairingEnabled = false
        if let observer = phiPairingCompletionObserver {
            NotificationCenter.default.removeObserver(observer)
            phiPairingCompletionObserver = nil
        }
        if let observer = phiSyncUnlockObserver {
            NotificationCenter.default.removeObserver(observer)
            phiSyncUnlockObserver = nil
        }
        phiSpacesCancellable?.cancel()
        phiSpacesCancellable = nil
        phiProfilesCancellable?.cancel()
        phiProfilesCancellable = nil
        if let observer = phiSpaceGateObserver {
            NotificationCenter.default.removeObserver(observer)
            phiSpaceGateObserver = nil
        }
        if let observer = phiSpacePairingObserver {
            NotificationCenter.default.removeObserver(observer)
            phiSpacePairingObserver = nil
        }
        // Cancel both owned-item subscriptions (§5.7). Otherwise they retain the old account store and
        // enqueue/wake rounds on a retired engine after logout, even though `shutdown()` prevents writes.
        phiBookmarksCancellable?.cancel()
        phiBookmarksCancellable = nil
        phiPinnedTabsCancellable?.cancel()
        phiPinnedTabsCancellable = nil
        // Cancel the third subscription (M3-4a), which would otherwise retain the old engine across account
        // switches.
        phiURLRulesCancellable?.cancel()
        phiURLRulesCancellable = nil
        // Clear all three labels with the engine whose registrations they describe.
        phiBookmarkKindLabel = nil
        phiPinKindLabel = nil
        phiURLRuleKindLabel = nil
        if let observer = phiPinnedTabScopeObserver {
            NotificationCenter.default.removeObserver(observer)
            phiPinnedTabScopeObserver = nil
        }
        // Retired with the engine it was mounted beside (B-3 stage 1, design 3.2): synchronous, so no
        // job starts against this account's store after sign-out or an account switch. A store job
        // already queued finishes on its own account's store and writes no shared state.
        pinScopeFollower?.retire()
        pinScopeFollower = nil
        // The memo describes the engine being dropped below; the next one loads its own
        // persisted gate state and must be told again.
        lastSpaceGateEnabled = nil
        // Back to the direct-store fallback: with no engine there is no second
        // writer, so the facade may touch the store itself (§5.3's one exception).
        PhiSpaceSyncState.shared.intentSink = nil
        syncHelper?.stop()
        syncHelper = nil
        // A load already requested completes in Chromium; the stopped loader ignores it.
        syncProfileLoaderCancellable?.cancel()
        syncProfileLoaderCancellable = nil
        syncProfileLoaderWake?.cancel()
        syncProfileLoaderWake = nil
        syncProfileLoader?.stop()
        syncProfileLoader = nil
        phiSyncEngine?.shutdown()
        phiSyncEngine = nil
        phiDomainKeys?.clear()
        phiDomainKeys = nil
        // Without an engine the prerequisites are gone, so this ends the episode
        // (its 15-second mark and repair loop with it) and stops the Profile list retry. A
        // gate and a helper pause applied to the engine just dropped are forgotten with it.
        // So are keys withdrawn from the controller: the only caller,
        // `invalidateSyncKeyController()`, retires it right after this, and `retire()` clears
        // its keys and notifies the bridge. Restoring them here would hand Chromium the old
        // account's keys for that moment (review R4).
        reconcileProfileMappingPause(controllerIsBeingRetired: true)
    }

    /// The two observers `startPhiSyncIfReady()` installs; each start replaces them.
    @MainActor
    private func removePhiSyncForegroundAndWakeObservers() {
        if let observer = phiSyncWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            phiSyncWakeObserver = nil
        }
        if let observer = phiSyncForegroundObserver {
            NotificationCenter.default.removeObserver(observer)
            phiSyncForegroundObserver = nil
        }
    }

    // MARK: - Profile mapping pause (docs/sync.md, "Enrollment and setup")

    /// The one reconciliation. `profiles` is the list to evaluate: the
    /// Profile-list sink passes the value it was given, every other caller the current one.
    /// Callers: that sink, the `.phiProfileMappingsDidResolve` and
    /// `.phiProfileAutoCreateDidRun` observers, the episode's 15-second mark and the Profile
    /// list retry, the end of engine build, `activatePairedSync()`, `startPhiSyncIfReady()`
    /// and the unlock observer before they enable work, and teardown.
    @MainActor
    private func reconcileProfileMappingPause(
        profiles: [PhiBrowserProfile] = ProfileManager.shared.profiles,
        controllerIsBeingRetired: Bool = false,
        profileListFollowUp: (@MainActor (SyncProfileMappingPauseReconciler.ProfileListFollowUp) -> Void)? = nil
    ) {
        var inputs = profileMappingPauseInputs(profiles: profiles)
        inputs.controllerIsBeingRetired = controllerIsBeingRetired
        profileMappingPause.reconcile(inputs, profileListFollowUp: profileListFollowUp)
    }

    /// The Profile-list sink's work after its reconciliation. AM-4: during an episode the
    /// repair loop replaces the silent unlock, so a failed device-envelope lookup cannot clear
    /// the key cache; elsewhere unchanged.
    @MainActor
    private func runProfileListFollowUp(_ followUp: SyncProfileMappingPauseReconciler.ProfileListFollowUp) {
        if followUp == .repairPass { profileMappingPauseState?.kickRepair() }
        let chosenFor = syncKeyController.map(ObjectIdentifier.init)
        Task { @MainActor [weak self] in
            if followUp == .silentUnlockAndResolve, let self, let controller = self.syncKeyController,
               SyncProfileMappingPauseReconciler.shouldRunDeferredSilentUnlock(
                   chosenFor: chosenFor, current: ObjectIdentifier(controller),
                   hasEpisode: self.profileMappingPauseState?.episode != nil) {
                await controller.silentUnlockAndResolve()
            }
            // A profile arriving late can be the first unlock this process gets, so
            // this path has to be able to start the settings scheduling too.
            self?.startPhiSyncIfReady()
            // …and the Space gate, which `startPhiSyncIfReady()` does NOT touch (it
            // early-returns once scheduling starts).
            self?.refreshSpaceSyncGate()
        }
    }

    @MainActor
    private var profileMappingPause: SyncProfileMappingPauseReconciler {
        if let state = profileMappingPauseState { return state }
        let state = SyncProfileMappingPauseReconciler(effects: .init(
            setEngineGate: { [weak self] in self?.phiSyncEngine?.setProfileMappingPause($0) },
            setKeysWithdrawn: { [weak self] in self?.syncKeyController?.chromiumKeysWithdrawn = $0 },
            notifyKeysChanged: { ChromiumLauncher.sharedInstance().bridge?.notifyPhiSyncKeysChanged?() },
            publishStatus: { [weak self] in self?.syncHelper?.setProfileMappingPause($0) },
            publishListNotEnumerated: { [weak self] in self?.syncHelper?.setProfileListNotEnumerated(since: $0) },
            resume: { [weak self] in self?.resumeAfterProfileMappingPause() },
            runRepairPass: { [weak self] done in
                guard let controller = self?.syncKeyController else { done(); return }
                Task { @MainActor in
                    await controller.runMappingRepairPass()
                    done()
                }
            },
            // The engine can enter reconfiguration without telling this coordinator, so the
            // state is read again when a pass falls due, not only at the last reconciliation.
            canRunRepairPass: { [weak self] in self?.nativeSyncRequiresReconfiguration == false },
            failureCategory: { [weak self] in self?.syncKeyController?.lastMappingsFailureCategory },
            refreshProfileList: { _ = ProfileManager.shared.refresh() },
            reconcileNow: { [weak self] in self?.reconcileProfileMappingPause() },
            schedule: { delay, fire in Self.scheduleOnMain(after: delay, fire) },
            log: { AppLogInfo("[phi-sync] \($0)") }))
        profileMappingPauseState = state
        return state
    }

    /// The production timer of the reconciler and the pin scope follower: calls `fire` after
    /// `delay` unless the returned cancel runs first.
    @MainActor
    private static func scheduleOnMain(after delay: TimeInterval,
                                       _ fire: @escaping @MainActor () -> Void) -> (@MainActor () -> Void) {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            fire()
        }
        return { task.cancel() }
    }

    /// Step 1 and step 2 of the reconciliation. The predicate is evaluated only with every
    /// prerequisite present and the list enumerated, on the user-assignable part of `profiles`.
    @MainActor
    private func profileMappingPauseInputs(profiles: [PhiBrowserProfile]) -> SyncProfileMappingPauseReconciler.Inputs {
        let engine = phiSyncEngine
        let controller = syncKeyController
        let enumerated = ProfileManager.shared.isProfileListEnumerated
        var prerequisitesMet = false
        if engine != nil, let controller {
            prerequisitesMet = !controller.isRetired
                && controller.manager.currentARK != nil
                && ProfilePairingGate.shared.isPaired
                && phiSyncPairingEnabled
                // Reset by another device: enrollment and mappings stay until the user sets
                // sync up again, but nothing may be created in or registered into that account.
                // The same source as the Profile loader's eligibility.
                && !nativeSyncRequiresReconfiguration
        }
        var pause = SyncProfileMappingPause.notPaused
        if prerequisitesMet, enumerated, let controller {
            let syncable = profiles.filter {
                !PhiPreferences.AgentSpaces.isAgentProfile(profileId: $0.profileId,
                                                            displayName: $0.displayName)
            }.map(\.profileId)
            pause = SyncProfileMappingPause.evaluate(
                syncableProfileIds: syncable,
                persistedMappings: controller.profileKeys.allMappings(),
                knownUnmappedProfileIds: controller.knownUnmappedProfileIds,
                profileIdsBeingCreated: controller.profileIdsBeingCreated,
                lastPassResult: controller.lastMappingsPassResult)
        }
        return .init(engine: engine.map(ObjectIdentifier.init),
                     controller: controller.map(ObjectIdentifier.init),
                     prerequisitesMet: prerequisitesMet, isProfileListEnumerated: enumerated,
                     pause: pause, failureCategory: controller?.lastMappingsFailureCategory,
                     isAccountKeyUnlocked: controller?.manager.currentARK != nil)
    }

    /// The gate went from on to off on the current engine: the rounds it turned away are not replayed, so a catch-up (its
    /// pull is followed by the publication of every native kind) and the retention sweep are
    /// queued again, and the Profile loader continues. Before `startPhiSyncIfReady()` has
    /// started the schedule nothing was turned away: that start requests its own catch-up and
    /// queues its own sweep, so a first enumeration at launch starts no second one.
    @MainActor
    private func resumeAfterProfileMappingPause() {
        guard let engine = phiSyncEngine else { return }
        if let invalidation = phiInvalidationCoordinator, invalidation.isRunning {
            invalidation.requestCatchUp()
            Task { await engine.runRetentionSweep() }
        }
        syncProfileLoader?.evaluate()
    }
}

extension PhiChromiumCoordinator: PhiChromiumBridgeDelegate {
    func shouldEnablePhiExtensions() -> Bool {
        #if ATHENA_CANARY_TRIAL
        PhiPreferences.AthenaSettings.browserAIEnabled
        #else
        PhiBuildCapabilities.supportsAI && PhiPreferences.AISettings.phiAIEnabled.loadValue()
        #endif
    }

    /// Chromium is about to replay a profile's session at cold start and is
    /// asking which windows to rebuild now. Answered from the restore
    /// snapshot already in memory; nil keeps the full replay. Synchronous by
    /// contract — the replay is waiting on this stack.
    func coldStartEagerWindowIds() -> [NSNumber]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartEagerWindowIds() }
    }

    func coldStartRestorePlan() -> [String: [NSNumber]]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartRestorePlan() }
    }

    /// Which profiles own this cold start's eager windows, so the replay can
    /// start with one that will hand a window back. Same gate, classification
    /// and tick as the plan above; nil keeps Chromium's stored order.
    func coldStartPreferredProfiles() -> [String]? {
        MainActor.assumeIsolated { SpaceManager.shared.coldStartPreferredProfiles() }
    }

    /// What that replay actually parked, per profile, as it happens.
    func coldStartParkedGhostWindows(
        _ parkedWindowIdsByProfileId: [String: [NSNumber]]
    ) {
        let windowIdsByProfileId = parkedWindowIdsByProfileId.mapValues {
            $0.map(\.intValue)
        }
        MainActor.assumeIsolated {
            SpaceManager.shared.applyColdStartParkedGhostReceipt(
                windowIdsByProfileId: windowIdsByProfileId)
        }
    }

    /// The receipt with the replay half: the same parked registry, plus
    /// which profile's replay this receipt settles and the saved window ids
    /// that replay matched — the cold-start repair hook. A framework that
    /// knows this selector calls it INSTEAD of the plain one above.
    func coldStartParkedGhostWindows(
        _ parkedWindowIdsByProfileId: [String: [NSNumber]],
        replayedForProfile profileBasename: String,
        replayedWindowIds: [NSNumber]
    ) {
        let windowIdsByProfileId = parkedWindowIdsByProfileId.mapValues {
            $0.map(\.intValue)
        }
        MainActor.assumeIsolated {
            SpaceManager.shared.applyColdStartReplayReceipt(
                windowIdsByProfileId: windowIdsByProfileId,
                reportingProfileId: profileBasename,
                replayedWindowIds: replayedWindowIds.map(\.intValue))
        }
    }

    /// Source of truth for the browser-process DevTools gate that blocks
    /// remote-debugging clients from the user's own Spaces. Read live per gated
    /// command, so the Settings toggle applies without a relaunch.
    func agentUserSpaceOperationsEnabled() -> Bool {
        PhiPreferences.AgentSpaces.userSpaceOperationsEnabled
    }

    /// A CDP client drove a tab in one of the user's own Spaces. The app has no
    /// other way to see this — page automation rides a socket it handed to
    /// Chromium — so the mask follows these reports rather than a driver's
    /// goodwill. Delivered on the UI thread, which is the main thread.
    func agentDidOperateUserSpaceTab(_ tabId: Int64, windowId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidOperateUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didOperate(
                tabId: tabId.intValue, windowId: windowId.intValue, sessionId: sessionId)
        }
    }

    /// The same session is working on the tab without driving it. Only keeps
    /// an existing mask alive — a reading agent never claims a page.
    func agentDidObserveUserSpaceTab(_ tabId: Int64, windowId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidObserveUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didObserve(
                tabId: tabId.intValue, windowId: windowId.intValue, sessionId: sessionId)
        }
    }

    /// That driving session ended — the real close event behind the mask, as
    /// opposed to the idle timeout that would otherwise be the only signal.
    func agentDidStopOperatingUserSpaceTab(_ tabId: Int64, sessionId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("agentDidStopOperatingUserSpaceTab off the main thread")
            return
        }
        MainActor.assumeIsolated {
            AgentUserSpaceDriveRegistry.shared.didStop(
                tabId: tabId.intValue, sessionId: sessionId)
        }
    }

    func isBackupImporting() -> Bool { isBackupImportInProgress }

    /// The "New tab behavior" setting, read live: New Tab Page lets Chromium
    /// refill an emptied window and seed a new one with a tab; Omnibox makes
    /// it enter placeholder mode instead, and the session controller opens
    /// the omnibox over it (`openOmniBoxForEmptyWindowIfConfigured`).
    func shouldAutoCreateTabInEmptyWindow() -> Bool {
        PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue()
    }

    func shouldAutoInstallICloudPasswords() -> Bool {
        PhiPreferences.PasswordManagerSettings.autoInstallICloudPasswords.loadValue()
    }

    @objc(isShortHighlightLinkEnabled)
    func isShortHighlightLinkEnabled() -> Bool {
        PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.loadValue()
    }

    func isAutoPictureInPictureEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode() != .off
    }

    func isAutoPipParkEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadAutoPictureInPictureMode() == .parked
    }

    @objc(isPictureInPictureOnFullscreenDesktopsEnabled)
    func isPictureInPictureOnFullscreenDesktopsEnabled() -> Bool {
        PhiPreferences.GeneralSettings.loadPictureInPictureOnFullscreenDesktops()
    }
    
    func handleExtensionMessage(_ type: String, payload: String, requestId: String, senderId: String) -> String? {
        return ExtensionMessageRouter.shared.handle(type: type, payload: payload, requestId: requestId, senderId: senderId)
    }

    func toggleChatSidebar(_ show: NSNumber?) {
        toggleChatSidebar(show, windowId: -1)
    }

    /// `windowId` is the calling tab's Browser window (-1 without a tab). In
    /// hosted mode the active controller is the Space on screen, which a tab
    /// in a background Space calling this is not.
    func toggleChatSidebar(_ show: NSNumber?, windowId: Int64) {
        let manager = BrowserWindowControllersManager.shared
        let owner = windowId >= 0 ? manager.getBrowserState(for: Int(windowId)) : nil
        guard let state = owner ?? manager.activeWindowController?.browserState else {
            return
        }
        if let show {
            state.toggleAIChat(!show.boolValue)
        } else {
            state.toggleAIChat()
        }
    }

    func showFeedbackDialog() {
        BrowserWindowControllersManager.shared.activeWindowController?.showFeedbackWindow()
    }

    func downloadEventOccurred(_ eventType: DownloadEventType, guid: String,
                               downloadItem: (any DownloadItemWrapper)?, profileId: String,
                               isOffTheRecord: Bool) {
        let eventName: String
        switch eventType {
        case .created: eventName = "CREATED"
        case .updated: eventName = "UPDATED"
        case .completed: eventName = "COMPLETED"
        case .cancelled: eventName = "CANCELLED"
        case .interrupted: eventName = "INTERRUPTED"
        case .paused: eventName = "PAUSED"
        case .resumed: eventName = "RESUMED"
        case .removed: eventName = "REMOVED"
        case .destroyed: eventName = "DESTROYED"
        case .opened: eventName = "OPENED"
        @unknown default: eventName = "UNKNOWN"
        }
        
        if let item = downloadItem {
            AppLogDebug("📥 [Download] Event: \(eventName), GUID: \(guid), File: \(item.fileNameToReportUser), Progress: \(item.percentComplete)%, State: \(item.state), Speed: \(item.currentSpeed) B/s")
        } else {
            AppLogDebug("📥 [Download] Event: \(eventName), GUID: \(guid), Item: nil")
        }

        downloadEvents.send(.init(eventType: eventType, guid: guid, wrapper: downloadItem,
                                  profileId: profileId, isOffTheRecord: isOffTheRecord))
        
        // Downloads are profile-scoped, so every open window needs the update.
        for controller in BrowserWindowControllersManager.shared.getAllWindows() {
            guard controller.browserState.profileId == profileId,
                  controller.browserState.isIncognito == isOffTheRecord else { continue }
            controller.browserState.downloadsManager.handleDownloadEvent(
                eventType: eventType,
                guid: guid,
                wrapper: downloadItem,
                profileId: profileId
            )
        }
    }
    
    func keyEquivalentOverride(forCommand commandId: Int32) -> [String : Any]? {
        let id = Int(commandId)

        guard let state = Shortcuts.chromiumOverrideState(for: id) else {
            return nil
        }
        
        if state.inheritsDefaults {
            return ["excludedKeyEquivalents": state.excludedKeys.map { key in
                let equivalent = key.menuKeyEquivalent
                return ["keyEquivalent": equivalent.characters,
                        "modifierFlags": equivalent.modifiers.rawValue] as [String: Any]
            }]
        }
        if let key = state.key {
            let menuKey = key.menuKeyEquivalent
            return [
                "keyEquivalent": menuKey.characters,
                "modifierFlags": menuKey.modifiers.rawValue
            ]
        } else {
            return [
                "keyEquivalent": "",
                "modifierFlags": 0
            ]
        }
    }
    
    func getNativeSettings() -> String {
        return PhiPreferences.AISettings.buildConfig()
    }
    
    func handleDeeplink(withUrlString urlString: String, windowId: Int64) -> Bool {
        return DeeplinkHandler.handle(urlString)
    }

    /// The Phi Chat app's links, which Chromium hands over as external links
    /// (chromium ADR 0019). Taken whatever the app's state: the external-open
    /// path decides what happens to them. A batch with a link `URL` cannot
    /// hold is declined whole, and Chromium opens it itself.
    func openPhiChatLinks(_ urlStrings: [String]) -> Bool {
        let urls = urlStrings.compactMap(URL.init(string:))
        guard urls.count == urlStrings.count,
              let appController = AppController.shared else { return false }
        MainActor.assumeIsolated { appController.openPhiChatLinks(urls) }
        return true
    }

    func resolveAuthenticationKiosk(for url: URL, requestID: UUID,
                                    completion: @escaping (PhiAuthenticationKioskDecision, String?, Bool) -> Void) {
        MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard manager.hasLoadedURLRules, let storeID = manager.storeIdentifier,
                  canOpenExternalLinksInKiosk() else {
                waitForAuthenticationReadiness(requestID: requestID, manager: manager) { [weak self] sameStore in
                    guard let self, sameStore else {
                        completion(.unavailable, nil, false)
                        return
                    }
                    resolveAuthenticationKiosk(for: url, requestID: requestID, completion: completion)
                }
                LoginController.shared.orderFrontLoginWindowIfNeeded()
                return
            }
            let finish: (String?) -> Void = { [weak self] spaceID in
                guard let spaceID else {
                    completion(.canceled, nil, false)
                    return
                }
                guard self?.canOpenExternalLinksInKiosk() == true,
                      manager.acceptsStoreAction(from: storeID), manager.isLiveURLRuleTarget(spaceID) else {
                    completion(.unavailable, nil, false)
                    return
                }
                if spaceID == SpaceManager.kioskRuleTargetId {
                    completion(.proceed, nil, false)
                } else if SpaceManager.isIncognitoSpaceId(spaceID) {
                    completion(.proceed, SpaceManager.incognitoProfileId, true)
                } else {
                    let profile = manager.profileId(forURLRuleTargetSpaceId: spaceID)
                    completion(profile?.isEmpty == false ? .proceed : .unavailable, profile, false)
                }
            }
            let rules = manager.allRules.filter { manager.isLiveURLRuleTarget($0.spaceId) }
            switch ExternalKioskURLRuleResolver.decision(for: url, rules: rules) {
            case .useKiosk:
                finish(SpaceManager.kioskRuleTargetId)
            case let .useKioskWithSpaceIdentity(target), let .openInSpace(target):
                finish(target)
            case let .ask(defaultSpaceId):
                authRestoreWaits[requestID] = { [weak self] in
                    guard let self, manager.acceptsStoreAction(from: storeID) else {
                        completion(.unavailable, nil, false)
                        return
                    }
                    let controllers = BrowserWindowControllersManager.shared
                    let candidates = [controllers.activeWindowController].compactMap { $0 } + controllers.getAllWindows()
                    presentAuthenticationChooser(candidates: candidates, requestURL: url, defaultSpaceId: defaultSpaceId,
                                                 requestID: requestID, finish: finish)
                }
                manager.runAfterWindowlessRestore(entry: "authentication Ask rule") { [weak self] in
                    self?.authRestoreWaits.removeValue(forKey: requestID)?()
                }
            }
        }
    }

    @MainActor
    func presentAuthenticationChooser(candidates: [BrowserWindowController], requestURL: URL, defaultSpaceId: String,
                                      requestID: UUID, finish: @escaping (String?) -> Void) {
        let hosts = candidates.filter(\.isPresentedOrLegacy)
        let source = hosts.first { $0.window?.isVisible == true }
            ?? hosts.first { $0.window?.isMiniaturized == true }
        if let window = source?.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        presentChooser(forURL: "", defaultSpaceId: defaultSpaceId,
                       sourceWindowId: source.map { Int64($0.windowId) } ?? Self.windowlessChooserID,
                       sourceIsNewTab: false,
                       auth: (requestID, requestURL.host(), finish))
    }

    @MainActor
    func waitForAuthenticationReadiness(requestID: UUID, manager: SpaceManager,
                                        timeout: DispatchQueue.SchedulerTimeType.Stride = .seconds(300),
                                        completion: @escaping (Bool) -> Void) {
        let originalStore = manager.storeIdentifier
        let center = NotificationCenter.default
        // Deliver after the binding transaction, including @Published's willSet.
        let readiness = manager.$hasLoadedURLRules.map { _ in () }
            .merge(with: center.publisher(for: .browserAccessStateDidChange).map { _ in () },
                   center.publisher(for: .kioskExternalLinkAccessDidChange).map { _ in () })
            .receive(on: DispatchQueue.main)
            .map { false }
        let deadline = Just(true).delay(for: timeout, scheduler: DispatchQueue.main)
        authReadinessWaits[requestID] = readiness.merge(with: deadline)
            .sink { [weak self] expired in
                guard let self, authReadinessWaits[requestID] != nil else { return }
                if expired {
                    authReadinessWaits.removeValue(forKey: requestID)
                    completion(false)
                    return
                }
                guard manager.hasLoadedURLRules, let currentStore = manager.storeIdentifier,
                      canOpenExternalLinksInKiosk() else { return }
                authReadinessWaits.removeValue(forKey: requestID)
                completion(originalStore == nil || originalStore == currentStore)
            }
    }

    func cancelAuthenticationKioskSelection(_ requestID: UUID) {
        MainActor.assumeIsolated {
            authReadinessWaits.removeValue(forKey: requestID)
            authRestoreWaits.removeValue(forKey: requestID)
            for (windowID, queue) in pendingChooserRequests {
                if let index = queue.firstIndex(where: { $0.auth?.requestID == requestID }) {
                    var remaining = queue
                    remaining.remove(at: index)
                    pendingChooserRequests[windowID] = remaining.isEmpty ? nil : remaining
                    return
                }
            }
            if let windowID = activeAuthSelections.first(where: { $0.value.requestID == requestID })?.key {
                dismissChooser(windowId: windowID)
                presentNextQueuedChooser(windowId: windowID)
            }
        }
    }

    /// A navigation matched a Space URL rule whose action is "ask every time"
    /// and Chromium cancelled it. Dims the source window and presents the
    /// destination chooser (current Space first, Kiosk in a separate final
    /// section); opens the URL in the chosen destination, or keeps it in the
    /// source window if the user declines. Owns the prompt + routing so
    /// Chromium stays out of the UI and Space-window lifecycle. A request for
    /// a window that already shows a chooser waits in that window's FIFO queue.
    func askSpace(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64, sourceIsNewTab: Bool) {
        Task { @MainActor in
            self.presentChooser(forURL: urlString,
                                defaultSpaceId: defaultSpaceId,
                                sourceWindowId: sourceWindowId,
                                sourceIsNewTab: sourceIsNewTab)
        }
    }

    @objc(askSpaceForURL:defaultSpaceId:sourceWindowId:sourceIsNewTab:ordinaryNewTab:)
    func askSpace(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64,
                  sourceIsNewTab: Bool, ordinaryNewTab: Bool) {
        Task { @MainActor in
            self.presentChooser(forURL: urlString, defaultSpaceId: defaultSpaceId,
                                sourceWindowId: sourceWindowId, sourceIsNewTab: sourceIsNewTab,
                                ordinaryNewTab: ordinaryNewTab)
        }
    }

    @MainActor
    private func presentChooser(forURL urlString: String, defaultSpaceId: String, sourceWindowId: Int64, sourceIsNewTab: Bool, ordinaryNewTab: Bool = false, auth: AuthSelection? = nil) {
        if activeChoosers[sourceWindowId] != nil {
            pendingChooserRequests[sourceWindowId, default: []].append(
                (urlString: urlString,
                 defaultSpaceId: defaultSpaceId,
                 sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab, auth: auth))
            return
        }
        let manager = SpaceManager.shared
        let spaces = manager.spaces
        let standalone = auth != nil && sourceWindowId == Self.windowlessChooserID
        let controller = BrowserWindowControllersManager.shared.controller(for: Int(sourceWindowId))
        let sourceWindow = controller?.window
        guard standalone || (sourceWindow != nil && (auth != nil || !spaces.isEmpty)) else {
            if let auth {
                auth.finish(nil)
                return
            }
            // A Kiosk default with no source Browser: the Kiosk sentinel in
            // `routeAskedURL` inherits the source Browser's profile, which
            // is gone, so open a Kiosk directly and fall back to the default
            // Space if that fails.
            if defaultSpaceId == SpaceManager.kioskRuleTargetId,
               BrowserWindowControllersManager.shared
                   .controller(for: Int(sourceWindowId)) == nil {
                if AppController.shared?.openNewKioskWindow(
                    url: urlString, bringToFront: false) != true {
                    AppLogWarn("[SpaceChooser] Kiosk default failed without a source window; opening in the default Space")
                    manager.routeAskedURL(urlString,
                                          toSpaceId: manager.currentDefaultSpaceId,
                                          sourceWindowId: sourceWindowId,
                                          sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
                }
                return
            }
            // No Spaces to choose from, or the source window is gone — fall
            // back to the rule's default Space rather than dropping the URL.
            manager.routeAskedURL(urlString,
                                  toSpaceId: spaces.isEmpty ? nil : defaultSpaceId,
                                  sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
            return
        }
        // Hosted mode: `window` is the shell, which shows another Space
        // while this one is in the background (an agent Space navigating,
        // a redirect after a switch). Nobody can answer for it, so the
        // navigation stays where it started, as a decline would keep it.
        guard standalone || controller?.isPresentedOrLegacy == true else {
            if let auth {
                auth.finish(nil)
                return
            }
            AppLogInfo("[SpaceChooser] source window \(sourceWindowId) is not on screen; keeping the URL in its Space")
            manager.routeAskedURL(urlString,
                                  toSpaceId: nil,
                                  sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
            return
        }

        // List the current Space first, then the rest in their order.
        // Live Incognito Spaces collapse into ONE generic "Incognito"
        // choice: its id is the rules' generic target, which
        // `routeAskedURL` resolves to the first live Incognito Space —
        // creating one when none exists — so the choice is always
        // offered. It leads when the navigation started in an Incognito
        // Space (that Space is then the resolution target) and trails
        // the user Spaces otherwise.
        let currentSpaceId = controller?.spaceId ?? manager.currentDefaultSpaceId
        let currentIsIncognito = SpaceManager.isIncognitoSpaceId(currentSpaceId)
        let userSpaces = spaces.filter { !SpaceManager.isIncognitoSpaceId($0.spaceId) }
        var ordered = userSpaces.filter { $0.spaceId == currentSpaceId }
            + userSpaces.filter { $0.spaceId != currentSpaceId }
        let incognitoTarget = manager.incognitoRuleTargetSpace()
        if currentIsIncognito {
            ordered.insert(incognitoTarget, at: 0)
        } else {
            ordered.append(incognitoTarget)
        }
        // Kiosk is an action destination, not a Space. Keep it last and
        // visually separate from all regular/Incognito Space choices.
        ordered.append(manager.kioskRuleTargetSpace())

        // Resolve each Space's theme (pinned theme + custom overlay
        // opacity) for the source window's appearance, so a row's tint
        // matches what that Space actually looks like.
        let appearance = (sourceWindow?.effectiveAppearance ?? NSApp.effectiveAppearance).phiAppearance
        let items: [SpaceChooserItem] = ordered.map { space in
            if space.spaceId == SpaceManager.kioskRuleTargetId {
                return SpaceChooserItem(
                    id: space.spaceId,
                    name: space.name,
                    iconName: space.iconName,
                    isCurrent: false,
                    startsSection: true,
                    themeColor: Color.primary.opacity(0.08),
                    textColor: .primary)
            }
            let theme = manager.resolvedTheme(forSpaceId: space.spaceId)
            let themeNSColor = theme.color(for: .themeColor, appearance: appearance)
            // Contrast is computed on the opaque color, then the row is
            // tinted with the theme's overlay opacity (the Opacity setting)
            // so the item background is translucent like the box.
            let legible: NSColor = themeNSColor.isLight() ? .black : .white
            let opacity = theme.windowOverlayOpacity(for: appearance)
            // The generic Incognito choice is "current" whenever the
            // navigation started in any Incognito Space — that Space is
            // what the choice resolves to.
            let isCurrent = !standalone && (space.spaceId == currentSpaceId
                || (currentIsIncognito && space.spaceId == SpaceManager.incognitoRuleTargetId))
            return SpaceChooserItem(
                id: space.spaceId,
                name: space.name,
                iconName: space.iconName,
                isCurrent: isCurrent,
                startsSection: false,
                themeColor: Color(nsColor: themeNSColor.withAlphaComponent(opacity)),
                textColor: Color(nsColor: legible))
        }

        // The box's translucency follows the current Space's resolved
        // overlay opacity, so it matches the window it sits over.
        let currentTheme = manager.resolvedTheme(forSpaceId: currentSpaceId)
        let boxBackground = Color(
            nsColor: currentTheme.color(for: .windowOverlayBackground, appearance: appearance))

        let resolve = auth?.finish ?? { chosen in
            manager.routeAskedURL(urlString, toSpaceId: chosen, sourceWindowId: sourceWindowId,
                                  sourceIsNewTab: sourceIsNewTab, ordinaryNewTab: ordinaryNewTab)
        }
        let chooser = SpaceChooserView(items: items, defaultSpaceId: defaultSpaceId, boxBackground: boxBackground,
                                       isStandalone: standalone, authenticationHost: auth?.host) { [weak self] chosen in
            if let auth, self?.activeAuthSelections[sourceWindowId]?.requestID != auth.requestID { return }
            self?.dismissChooser(windowId: sourceWindowId)
            resolve(chosen)
            self?.presentNextQueuedChooser(windowId: sourceWindowId)
        }

        let hosting = NSHostingView(rootView: chooser)
        let overlay = SpaceChooserOverlayWindow(
            contentRect: sourceWindow?.frame ?? NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: standalone ? [.titled, .closable] : .borderless,
            backing: .buffered,
            defer: false)
        overlay.isReleasedWhenClosed = false
        overlay.contentView = hosting
        if let sourceWindow {
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hasShadow = false
            overlay.setFrame(sourceWindow.frame, display: false)
            sourceWindow.addChildWindow(overlay, ordered: .above)
        } else {
            overlay.title = NSLocalizedString("sidebar.spaceChooser.signInTitle", value: "Choose a Space to sign in",
                                              comment: "Title of the standalone Space chooser for a sign-in request")
            overlay.level = .floating
            overlay.center()
        }
        overlay.makeKeyAndOrderFront(nil)
        self.activeChoosers[sourceWindowId] = overlay
        activeAuthSelections[sourceWindowId] = auth
        self.chooserDeclines[sourceWindowId] = { resolve(nil) }
        // Tear the prompt down if the source window closes underneath it,
        // so a stranded entry can't accumulate for the session. The token
        // is removed in `dismissChooser`. Hosted mode watches the source
        // Space's own Browser window: the shell outlives it.
        self.chooserCloseObservers[sourceWindowId] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: controller?.lifecycleWindow ?? sourceWindow ?? overlay,
            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let selection = self?.activeAuthSelections[sourceWindowId]
                    self?.dismissChooser(windowId: sourceWindowId)
                    selection?.finish(nil)
                    if standalone {
                        self?.presentNextQueuedChooser(windowId: sourceWindowId)
                    } else {
                        self?.dropQueuedChoosers(windowId: sourceWindowId)
                    }
                }
            }
    }

    /// Presents the oldest queued ask for `windowId` once its chooser was
    /// answered. A request that resolves without a chooser (its window left
    /// the screen, so it is kept in place) moves straight on to the next one.
    @MainActor
    private func presentNextQueuedChooser(windowId: Int64) {
        while activeChoosers[windowId] == nil,
              var queue = pendingChooserRequests[windowId],
              !queue.isEmpty {
            let next = queue.removeFirst()
            pendingChooserRequests[windowId] = queue.isEmpty ? nil : queue
            presentChooser(forURL: next.urlString,
                           defaultSpaceId: next.defaultSpaceId,
                           sourceWindowId: windowId,
                           sourceIsNewTab: next.sourceIsNewTab, ordinaryNewTab: next.ordinaryNewTab, auth: next.auth)
        }
    }

    /// The source window closed with asks still queued behind its chooser.
    /// There is no window left to host them, so they are dropped and logged.
    @MainActor
    private func dropQueuedChoosers(windowId: Int64) {
        guard let queue = pendingChooserRequests.removeValue(forKey: windowId),
              !queue.isEmpty else { return }
        for request in queue { request.auth?.finish(nil) }
        AppLogWarn("[SpaceChooser] source window \(windowId) closed; dropping \(queue.count) queued ask prompt(s)")
    }

    /// The user picked a Space from the web-content right-click "Open link as"
    /// submenu. Open `urlString` in that Space, reusing the ask-Space routing
    /// path which activates (cold-spawning if needed) the target Space's window
    /// and opens the URL there, bypassing Space URL routing for the re-open.
    func openLink(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64) {
        Task { @MainActor in
            // Right-click "Open link as <Space>" always originates from a real
            // page (you right-clicked a link), never a new tab — so no in-place
            // open / NTP reset.
            SpaceManager.shared.routeAskedURL(urlString,
                                              toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: false)
        }
    }

    /// A silent Space URL rule auto-routed `urlString` to `spaceId`, a Space
    /// the source window is not in, so Chromium cancelled the navigation and
    /// asked us to surface the Space. Reuse the ask-Space routing path, which
    /// activates (cold-spawning if needed) the target Space's window in the
    /// source window's slot and opens the URL there, bypassing Space URL
    /// routing for the re-open so the same rule doesn't re-match in a loop.
    func routeURL(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64) {
        Task { @MainActor in
            // Silent auto-route to a Space the source window is not in. The stranded
            // source NTP (if any) is reset on the Chromium side via
            // `refreshNewTabInWindow`, so pass false here to avoid resetting it
            // twice; this path is always a Space switch, never an in-place open.
            SpaceManager.shared.routeAskedURL(urlString,
                                              toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: false)
        }
    }

    @objc(routeURLInSpace:url:sourceWindowId:ordinaryNewTab:sourceIsNewTab:)
    func routeURL(inSpace spaceId: String, url urlString: String, sourceWindowId: Int64,
                  ordinaryNewTab: Bool, sourceIsNewTab: Bool) {
        Task { @MainActor in
            SpaceManager.shared.routeAskedURL(urlString, toSpaceId: spaceId,
                                              sourceWindowId: sourceWindowId,
                                              sourceIsNewTab: sourceIsNewTab,
                                              ordinaryNewTab: ordinaryNewTab)
        }
    }

    /// A Space URL rule routed a new-tab navigation to a different Space (the
    /// URL opened elsewhere). Reset the source window's active new-tab page back
    /// to a clean state. Used by the auto-route-to-an-open-window path, which is
    /// handled entirely on the Chromium side and so signals the refresh here.
    func refreshNewTab(inWindow windowId: Int64) {
        Task { @MainActor in
            SpaceManager.shared.refreshActiveNewTab(inWindow: windowId)
        }
    }

    /// Tears down the ask-Space overlay for `windowId`, if any, and returns
    /// key focus to the parent window. Always called on the main thread (the
    /// presenting Task and the SwiftUI button actions both run there).
    /// Hosted mode: the chooser's Space is leaving the shell with the prompt
    /// unanswered. The overlay belongs to the shell, so it would stay over the
    /// next Space; resolve it the way a decline does.
    func declineChooser(windowId: Int64) {
        guard let decline = chooserDeclines[windowId] else { return }
        dismissChooser(windowId: windowId)
        decline()
        // The Space is leaving the shell, so nobody can answer the asks queued
        // behind this one either; keep each URL in its Space, in order.
        let queued = pendingChooserRequests.removeValue(forKey: windowId) ?? []
        for request in queued {
            if let auth = request.auth {
                auth.finish(nil)
                continue
            }
            MainActor.assumeIsolated {
                SpaceManager.shared.routeAskedURL(request.urlString,
                                                  toSpaceId: nil,
                                                  sourceWindowId: windowId,
                                                  sourceIsNewTab: request.sourceIsNewTab,
                                                  ordinaryNewTab: request.ordinaryNewTab)
            }
        }
    }

    private func dismissChooser(windowId: Int64) {
        activeAuthSelections.removeValue(forKey: windowId)
        chooserDeclines.removeValue(forKey: windowId)
        if let token = chooserCloseObservers.removeValue(forKey: windowId) {
            NotificationCenter.default.removeObserver(token)
        }
        guard let overlay = activeChoosers.removeValue(forKey: windowId) else { return }
        let parent = overlay.parent
        parent?.removeChildWindow(overlay)
        overlay.orderOut(nil)
        parent?.makeKey()
    }
    
    func importStarted(_ browserType: BrowserType) {
        AppLogDebug("importStarted type: \(browserType)")
    }
    
    func importItemProgress(_ browserType: BrowserType, started: Bool) {
        AppLogDebug("importItemProgress type: \(browserType), started: \(started)")
    }
    
    func importCompleted(_ browserType: BrowserType, success: Bool) {
        AppLogDebug("importCompleted type: \(browserType), success: \(success)")
        
        NotificationCenter.default.post(
            name: .browserImportCompleted,
            object: nil,
            userInfo: [
                "browserType": browserType.rawValue,
                "success": success
            ]
        )
    }
    
    func canShowChromiumWindow() -> Bool {
        guard PhiBuildCapabilities.supportsAuthentication else {
            return true
        }

        if ApplicationState.shared.isGuest {
            let canUseBrowser = ApplicationState.shared.canUseBrowser
            AppLogDebug(
                "🌐 [Chromium] persisted Guest browser access check: " +
                "\(canUseBrowser)"
            )
            return canUseBrowser
        }

        let isAuthenticated = AuthManager.shared.checkLoginStatusOnChromiumLaunch()
        ApplicationState.shared.resolveInitialAccess(
            isAuthenticationBlocked: AuthManager.shared.isAccountDeletionInProgress,
            hasRecoverableLoginSession: AuthManager.shared.hasRecoverableLoginSession(),
            isAuthenticated: isAuthenticated
        )
        let canUseBrowser = ApplicationState.shared.canUseBrowser
        AppLogDebug(
            "🌐 [Chromium] browser access check: \(canUseBrowser), " +
            "authenticated: \(ApplicationState.shared.isAuthenticated)"
        )
        return canUseBrowser
    }

    func canOpenExternalLinksInKiosk() -> Bool {
        guard PhiBuildCapabilities.supportsAuthentication else {
            return true
        }
        return ApplicationState.shared.canOpenExternalLinksInKiosk
    }

    func isPhiGuestMode() -> Bool {
        !PhiBuildCapabilities.supportsAuthentication
            || ApplicationState.shared.isGuest
    }

    func isMemoryCollectionEnabled(forProfileId profileId: String) -> Bool {
        MainActor.assumeIsolated { ProfileMemoryCollection.isEnabled(profileID: profileId) }
    }

    /// Returns the current Phi account identity from the same per-account
    /// profile cache used by the Mac account settings page. The ID-token
    /// identity covers the short window before the init prefetch completes.
    func getPhiAccountInfo() -> [String: Any]? {
        guard PhiBuildCapabilities.supportsAuthentication else { return nil }
        guard ApplicationState.shared.isAuthenticated else { return nil }
        guard let account = AccountController.shared.account else { return nil }
        let profile: Profile? = account.userDefaults.codableValue(
            forKey: AccountUserDefaults.DefaultsKey.cachedProfile.rawValue
        )

        var info: [String: Any] = [:]
        if let profile, profile.auth0_id == account.userID {
            if !profile.name.isEmpty { info["nickname"] = profile.name }
            if !profile.email.isEmpty { info["email"] = profile.email }
        } else if let user = account.userInfo {
            if let name = user.name, !name.isEmpty { info["nickname"] = name }
            if let email = user.email, !email.isEmpty { info["email"] = email }
        }
        if let avatarPNG = AccountController.shared.avatarPNG(for: account) {
            info["avatarPNG"] = avatarPNG
        }
        return info.isEmpty ? nil : info
    }

    /// Sync identity belongs to the native session, not to its renewable bearer
    /// token. In particular, a reauthentication grace session remains signed in.
    func getPhiSyncAccountInfo() -> [String: Any]? {
        guard Thread.isMainThread else {
            assertionFailure("getPhiSyncAccountInfo off the main thread")
            return nil
        }
        return MainActor.assumeIsolated {
            guard PhiBuildCapabilities.supportsAuthentication,
                  !ApplicationState.shared.isGuest,
                  !AuthManager.shared.isAccountDeletionInProgress else { return [:] }
            if ApplicationState.shared.isAuthenticated,
               let account = AccountController.shared.account {
                return ["subject": account.userID, "email": account.userInfo?.email ?? ""]
            }
            // During launch the persisted session can precede AccountController
            // hydration. Do not report a sign-out while it is being restored.
            return AuthManager.shared.hasRecoverableLoginSession() ? nil : [:]
        }
    }

    /// Hot path: Chromium pulls per-profile sync info synchronously on the UI
    /// thread. Mirror `showCrashPage`'s assert-and-skip convention rather than
    /// trapping if it ever arrives off-main.
    @objc(getPhiProfileSyncInfo:)
    func getPhiProfileSyncInfo(_ profileId: String) -> [String: Any]? {
        guard Thread.isMainThread else {
            assertionFailure("getPhiProfileSyncInfo off the main thread")
            return nil
        }
        return MainActor.assumeIsolated {
            guard let info = syncKeyController?.profileSyncInfo(forProfileId: profileId) else { return nil }
            return ["uuid": info.uuid, "passphrase": info.passphrase]
        }
    }

    func showLoginUI() {
        guard PhiBuildCapabilities.supportsAuthentication else { return }
        AppLogInfo("🌐 [Chromium] showLoginUI called by Chromium")
        Task { @MainActor in
            LoginController.shared.showLoginWindow()
        }
    }

    /// The settings page asked to export the signed-in account's data. The
    /// native side owns the access token, verification UI and Oblivion calls.
    func startPhiAccountDataExport() {
        guard ApplicationState.shared.isAuthenticated else {
            AppLogWarn(
                "🌐 [Chromium] Ignoring account data export without an " +
                "authenticated browser session"
            )
            return
        }
        AppLogInfo("🌐 [Chromium] startPhiAccountDataExport called by Chromium")
        Task { @MainActor in
            AccountDataExportController.shared.start()
        }
    }

    /// The settings page asked to delete the Phi account and its data. The
    /// hop off this call is required: presenting from inside it would run a
    /// sheet while a Chromium message handler is still on the stack.
    func startPhiAccountDeletion() {
        guard ApplicationState.shared.isAuthenticated else {
            AppLogWarn(
                "🌐 [Chromium] Ignoring account deletion without an " +
                "authenticated browser session"
            )
            return
        }
        AppLogInfo("🌐 [Chromium] startPhiAccountDeletion called by Chromium")
        Task { @MainActor in
            AccountDeletionController.shared.start()
        }
    }
    
    func metricsReportingEnabledChanged(_ enabled: Bool) {
        AccountController.shared.metricsReportingEnabledChanged(enabled)
        #if !PHI_OSS_BUILD
        SentinelTelemetryConsentPublisher.shared.metricsReportingEnabledChanged(
            enabled
        )
        #endif
    }

    func captureAnalyticsEvent(_ eventName: String, module: String, properties: [String: Any]) {
        // Delivered synchronously on the browser main thread by contract
        // (PhiChromiumBridgeHeader.h); assume rather than hop so events keep
        // their capture order.
        MainActor.assumeIsolated {
            ChromiumAnalyticsRelay.shared.relay(
                eventName: eventName, module: module, properties: properties
            )
        }
    }

    func getAuth0AccessTokenSyncly() -> String {
        guard PhiBuildCapabilities.supportsAuthentication else { return "" }
        guard ApplicationState.shared.isAuthenticated else {
            AppLogDebug("🌐 [Chromium] getAuth0AccessTokenSyncly called without an authenticated browser session")
            return ""
        }
        let token = AuthManager.shared.getAccessTokenSyncly() ?? ""
        let hasToken = !token.isEmpty
        AppLogDebug("🌐 [Chromium] getAuth0AccessTokenSyncly called - hasToken: \(hasToken)")
        return token
    }
    
    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64) {
        // Legacy entry point kept for framework/client version skew: a Phi
        // Framework built before `restoredFromWindowId` was added calls this
        // selector. Zero means "not a session-restore re-creation", so the
        // restore-snapshot claim below never fires on this path.
        mainBrowserWindowCreated(window,
                                 type: browserType,
                                 profileId: profileId,
                                 windowId: windowId,
                                 restoredFromWindowId: 0)
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64) {
        // Legacy entry point kept for framework/client version skew: a Phi
        // Framework built before `restoredSpaceId` was added calls this
        // selector. Nil means "not a tab-restore re-creation", so the
        // restored-Space branch below never fires on this path.
        mainBrowserWindowCreated(window,
                                 type: browserType,
                                 profileId: profileId,
                                 windowId: windowId,
                                 restoredFromWindowId: restoredFromWindowId,
                                 restoredSpaceId: nil)
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64) {
        mainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            restoredClosedWindowId: restoredClosedWindowId,
            presentationContext: nil
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64, presentationContext: [String: Any]?) {
        // Framework built before the window-close fields were added.
        mainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            restoredClosedWindowId: restoredClosedWindowId,
            presentationContext: presentationContext,
            windowCloseId: nil,
            isWindowCloseFront: false
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, restoredClosedWindowId: Int64, presentationContext: [String: Any]?, windowCloseId: String?, isWindowCloseFront: Bool) {
        if let windowCloseId {
            AppLogInfo("🌐 [Chromium] window \(windowId) is a member of window close \(windowCloseId) (front=\(isWindowCloseFront))")
        }
        // The undo stack rebuilt the whole window saved as
        // `restoredClosedWindowId`, and Chromium dropped its parked record for
        // that id before making this call. Retire this side's half first, so
        // the placement below — and the snapshot persist a window arrival
        // triggers — never runs against a record describing a window the user
        // is looking at.
        //
        // Deliberately its own field rather than `restoredFromWindowId`: that
        // one is matched against the restore snapshot
        // (`claimRestoredWindow`), and this window claims no saved slot — it
        // is a brand-new group the stack built. Feeding it there would consume
        // the entry's index and re-point the slot the entry belongs to.
        if restoredClosedWindowId > 0 {
            SpaceManager.shared.retireParkedGhostReopenedFromUndoStack(
                windowId: Int(restoredClosedWindowId))
        }
        handleMainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            windowCloseId: windowCloseId,
            presentationContext: presentationContext
        )
    }

    func mainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?) {
        handleMainBrowserWindowCreated(
            window,
            type: browserType,
            profileId: profileId,
            windowId: windowId,
            restoredFromWindowId: restoredFromWindowId,
            restoredSpaceId: restoredSpaceId,
            windowCloseId: nil,
            presentationContext: nil
        )
    }

    /// Undo Close has brought back every member of the window close
    /// `windowCloseId` (ADR 0013); no later window joins its Window.
    @objc func windowCloseSetDidSettle(_ windowCloseId: String) {
        SpaceManager.shared.windowCloseSetDidSettle(windowCloseId)
    }

    /// How long after discarding a window on a profile no Space uses the app
    /// is checked for being left without any window. Long enough for a cold
    /// start's other profiles to have replayed theirs.
    private static let discardedWindowReplacementDelay: TimeInterval = 2

    /// Retires a normal window Chromium opened on a profile no Space is bound
    /// to (`SpaceManager.hasNoSpace(boundTo:)`): it gets no slot, no session
    /// and no shell, is kept off screen, and is closed through Chromium.
    ///
    /// Registered as unmanaged so the tab and extension events Chromium keeps
    /// routing for it until the close lands are dropped quietly. The close is
    /// deferred a turn: this runs inside `Browser::Create`, and closing there
    /// would re-enter a Browser still under construction. Chromium's
    /// post-construction `Show()` runs in that gap, which is why the window
    /// is made transparent first rather than ordered out.
    ///
    /// A member of a window close (`recordsNothing`) is closed without going
    /// back on the recently-closed list: its Space is gone (ADR 0013).
    private func discardWindowOnProfileWithoutSpace(_ window: NSWindow, windowId: Int64, profileId: String,
                                                    recordsNothing: Bool) {
        AppLogWarn("🌐 [Chromium] No Space is bound to profile \(profileId); closing window \(windowId) instead of presenting it as another profile's Space")
        discardWindow(window, windowId: windowId, recordsNothing: recordsNothing)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.discardedWindowReplacementDelay) {
            SpaceManager.shared.openPersistedSpaceIfDiscardLeftNoWindow()
        }
    }

    /// Keeps a window that gets no slot off screen, registers it as
    /// unmanaged and closes it through Chromium a turn later; see
    /// `discardWindowOnProfileWithoutSpace` for why each step is needed.
    private func discardWindow(_ window: NSWindow, windowId: Int64, recordsNothing: Bool) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        BrowserWindowControllersManager.shared.registerUnmanagedWindow(window, windowId: Int(windowId))
        DispatchQueue.main.async {
            if !SpaceManager.closeDiscardedWindow(windowId: windowId, recordsNothing: recordsNothing,
                                                  bridge: ChromiumLauncher.sharedInstance().bridge) {
                window.close()
            }
        }
    }

    private func handleMainBrowserWindowCreated(_ window: NSWindow, type browserType: ChromiumBrowserType, profileId: String, windowId: Int64, restoredFromWindowId: Int64, restoredSpaceId: String?, windowCloseId: String?, presentationContext: [String: Any]?) {
        AppLogInfo("🌐 [Chromium] mainBrowserWindowCreated called - windowId: \(windowId), restoredFrom: \(restoredFromWindowId), restoredSpace: \(restoredSpaceId ?? "nil"), type: \(browserType.rawValue)")
        // This callback runs synchronously inside Browser::Create; hosted
        // sessions defer their activation push to Chromium while it is set.
        BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback = true
        defer { BrowserWindowControllersManager.shared.isInsideWindowCreatedCallback = false }

        guard browserType == .normal || browserType == .incognito
                || browserType == .incognitoSpace || browserType == .shadow
                || browserType == .agentSpace || browserType == .kiosk
                || browserType == .kioskIncognito else {
            AppLogInfo("🌐 [Chromium] Ignoring unsupported window type: \(browserType.rawValue)")
            // The framework keeps routing tab and extension events for this
            // window (e.g. the Phi Chat web-app window); let EventBus drop them
            // quietly instead of logging a missing window for each one.
            BrowserWindowControllersManager.shared.registerUnmanagedWindow(window, windowId: Int(windowId))
            return
        }

        if browserType == .normal {
            SpaceManager.shared
                .observeNormalWindowProfileForDefaultSpace(profileId)
        }

        // Check Chromium window availability BEFORE creating a controller.
        let canUseBrowser = canShowChromiumWindow()

        // Chromium has no concept of Spaces or slots. Resolve which slot
        // (i.e. which user-perceived browser window) this Chromium window
        // belongs to, and what Space it should be tagged with:
        //   1. If some slot has a pending spawn intent for this windowId,
        //      that slot owns the window and the intent carries the spaceId
        //      — covers the "user clicked a Space pip, Chromium spawned a
        //      window for us" path, and stays correct even if the user
        //      clicked another Space in the gap before this async callback.
        //   2. Otherwise this is a Chromium-initiated window: Cmd+N from
        //      the macOS menu bar, session restore, target=_blank with
        //      new-window disposition, etc. Always create a NEW slot so
        //      the new window is its own independent "window group" — if
        //      we attached to the existing keySlot, the new controller
        //      would silently overwrite `keySlot.windowsBySpaceId[spaceId]`
        //      and orphan the original window, leaving its sidebar
        //      routing pip clicks to the wrong window. The new slot
        //      inherits the keySlot's current Space for "Cmd+N opens in
        //      the same context" continuity.
        //
        // Whatever path resolves it, the Space must be bound to the
        // window's actual Chromium profile: pinned tabs and bookmarks are
        // loaded from the controller's profileId, so tagging a window with
        // another profile's Space surfaces that profile's pinned tabs
        // inside the Space. `spaceId(boundTo:preferring:)` re-resolves any
        // inconsistent pair — the spawn path requested the Space's own
        // profile so it's a pass-through there, but the fallback and
        // restore paths pair Chromium's profile with a Swift-chosen Space
        // and the two can disagree.
        let resolvedSlot: SpaceWindowSlot?
        let spaceId: String
        // Tracks whether this window came back as one of several windows of a
        // group — through Chromium session restore, or Undo Close of a Window
        // that closed as a whole — the paths that surface several windows into
        // one slot, and so the ones that need the sibling concealment below.
        var isRestoredWindow = false
        var waitsForChromiumShow = true
        // Incognito Space windows take the same slot-resolution path as
        // normal ones: they are spawned by a slot with a pending spawn
        // intent, and `spaceId(boundTo:preferring:)` passes through because
        // the synthetic Incognito Space's profileId IS the wire id Chromium
        // reports for them. Standalone incognito stays orthogonal below.
        // Agent Space windows resolve the same way — registered into a slot via
        // the pending-spawn claim from `spawnHiddenWindow` so the user can later
        // switch to them; they differ only in that Chromium never Show()s them
        // (agent-mode browsers), so the window stays ordered out until surfaced.
        if browserType == .normal || browserType == .incognitoSpace || browserType == .agentSpace {
            if let claim = SpaceManager.shared.claimPendingSpawn(forWindowId: Int(windowId)) {
                waitsForChromiumShow = false
                resolvedSlot = claim.slot
                spaceId = SpaceManager.shared.spaceId(boundTo: profileId,
                                                      preferring: claim.spaceId)
            } else if browserType == .normal,
                      SpaceManager.shared.hasNoSpace(boundTo: profileId) {
                // A window Chromium opened on its own, on a profile no Space
                // is bound to. Every branch below would pair it with a Space
                // of another profile, so it is never given a slot.
                discardWindowOnProfileWithoutSpace(window, windowId: windowId, profileId: profileId,
                                                   recordsNothing: windowCloseId != nil)
                return
            } else if SpaceManager.shared.discardsWindowCloseMember(
                restoredSpaceId: restoredSpaceId, profileId: profileId, windowCloseId: windowCloseId) {
                // A member of a Window Undo Close is bringing back whose Space
                // was deleted or moved to another Profile since, or is an
                // Agent Space (ADR 0013). Every branch below would put its
                // tabs into another Space; it goes instead, recording nothing,
                // and the rest of the Window comes back without it.
                AppLogInfo("🌐 [Chromium] window \(windowId) of window close \(windowCloseId ?? "") has no Space to return to (\(restoredSpaceId ?? "nil")); closing it without recording")
                discardWindow(window, windowId: windowId, recordsNothing: true)
                return
            } else if let restoredSpace = SpaceManager.shared.restoredSpaceTarget(
                restoredSpaceId, profileId: profileId) {
                // Tab-restore path ("Reopen Closed Window"): the restore entry
                // carried the Space its window belonged to, so honor it instead
                // of inheriting the active Space. Ranked above the
                // session-restore claim below because a Space stamped into the
                // entry is exact, where that claim's zero-id branch only
                // profile-matches a snapshot.
                //
                // A NEW slot, not the key slot: joining the key slot would
                // register this window as a non-active sibling Space and hide
                // it, so the reopen would look like nothing happened. Its own
                // slot opens on the restored Space and is visible.
                //
                // Members of one Window that closed as a whole (ADR 0013)
                // share that new slot: the first to arrive — the front one,
                // which Chromium re-creates first — mints it on its Space, the
                // rest join it as concealed siblings, the way session restore
                // puts a saved group back.
                spaceId = restoredSpace
                resolvedSlot = SpaceManager.shared.slotForTabRestoredWindow(
                    spaceId: spaceId, windowCloseId: windowCloseId)
                isRestoredWindow = windowCloseId != nil
            } else if let restored = SpaceManager.shared.claimRestoredWindow(
                forRestoredFromWindowId: Int(restoredFromWindowId),
                profileId: profileId,
                arrivingWindowId: Int(windowId)) {
                // Session-restore path: Chromium replays each saved window
                // as a separate `mainBrowserWindowCreated` callback with no
                // pending spawn, reporting the PREVIOUS session's windowId
                // as `restoredFromWindowId` (the per-run `windowId` never
                // matches the persisted snapshot). Without this lookup every
                // restored window would inherit `keySlot.activeSpaceId` and
                // tabs from non-active Spaces would migrate into the active
                // one.
                resolvedSlot = restored.slot
                spaceId = SpaceManager.shared.spaceId(boundTo: profileId,
                                                      preferring: restored.spaceId)
                isRestoredWindow = true
                // Where a restored window ends up is decided in three steps —
                // which snapshot entry claimed it, what that entry said its
                // visible Space was, and the profile-consistency re-resolve
                // above — and today a wrong landing Space leaves no record of
                // which one of them was wrong. All three go on this one line,
                // stated positively so the reading never rests on a line being
                // absent.
                AppLogInfo("🌐 [Chromium] restore attribution: restoredFrom=\(restoredFromWindowId) claimed by \(restored.matchedBy.rawValue) → space=\(spaceId) (claimed=\(restored.spaceId), snapshot entry active=\(restored.entryActiveSpaceId ?? "nil"))")
            } else {
                let initial = SpaceManager.shared.keySlot?.activeSpaceId
                    ?? SpaceManager.shared.persistedActiveSpaceId
                    ?? SpaceManager.shared.currentDefaultSpaceId
                // Correct BEFORE creating the slot so it starts on the
                // resolved Space and the window surfaces as the slot's
                // active window below. The mint variant also steers off a
                // Space whose window is parked as a lazy-restore ghost —
                // this is the one path that CREATES a window for the Space
                // it answers, and a fresh window there would stand beside
                // the parked record as a doubled Space.
                spaceId = SpaceManager.shared.fallbackMintSpaceId(boundTo: profileId,
                                                                  preferring: initial)
                resolvedSlot = SpaceManager.shared.createSlot(initialSpaceId: spaceId)
                // The other half of the attribution line above, and the one
                // that matters: a window Chromium replayed but no snapshot
                // entry claimed lands on whatever `initial` seeded — the key
                // slot's Space, else the persisted one, else the default —
                // which is the wrong-Space symptom itself. Logged for every
                // window taking this branch, ordinary Cmd+N included
                // (`restoredFrom=0` with no restore running names those), so
                // the judgement never has to rest on a missing line.
                AppLogInfo("🌐 [Chromium] restore attribution: restoredFrom=\(restoredFromWindowId) claimed nothing in the snapshot → space=\(spaceId) (minted preferring=\(initial))")
            }
        } else {
            // Incognito / shadow windows are orthogonal to Spaces.
            resolvedSlot = nil
            spaceId = SpaceManager.shared.persistedActiveSpaceId ?? SpaceManager.shared.currentDefaultSpaceId
        }

        let switchTiming = resolvedSlot?.timingForHostedSpawn(spaceId: spaceId)
        switchTiming?.mark("window_callback.attributed")
        defer { switchTiming?.mark("window_callback.return") }
        if canUseBrowser,
           let resolvedSlot,
           let dormant = resolvedSlot.dormantSession(forWindowId: Int(windowId)) {
            // The Browser was spawned under a window id the slot reserved for
            // a session it built ahead of time: that session takes the
            // window instead of a new controller being made for it.
            switchTiming?.mark("dormant.browser_attach.begin")
            MainActor.assumeIsolated {
                dormant.attachChromiumWindow(window)
            }
            switchTiming?.mark("dormant.browser_attach.end")
            AppLogInfo("🌐 [Chromium] Hosted session attached to its dormant session — spaceId=\(spaceId), presented=\(dormant.isPresented)")
            return
        }

        let kioskPresentation = KioskWindowPresentationRequest(bridgeContext: presentationContext)
        if canUseBrowser,
           BrowserWindowControllersManager.shared.findControllerWith(window: window) == nil {
            // Restored sibling-Space windows must be concealed for the whole
            // restore burst — Chromium's post-construction Show()/re-orders
            // (and the startup activation of the last-used profile's browser)
            // undo any eager orderOut, but alpha survives them all. The mark
            // must precede the controller init: slot registration runs inside
            // it, and the conceal has to land before the registration-time
            // tab-group enrollment (a transparent window selected into the
            // shared group frame blanks the visible active window). Revealed
            // by the slot's visibility reconcile once the burst settles.
            //
            // Which windows qualify is `SpaceWindowSlot.concealsRestoredSibling`;
            // having a slot at all is the call site's question and stays here.
            if let resolvedSlot,
               SpaceWindowSlot.concealsRestoredSibling(
                   isRestoredWindow: isRestoredWindow,
                   slotActiveSpaceId: resolvedSlot.activeSpaceId,
                   windowSpaceId: spaceId) {
                resolvedSlot.markRestoredSiblingForConcealment(spaceId: spaceId)
            }
            // The NSWindow callback is synchronous on Chromium's UI thread;
            // register its state before the first tab event can be delivered.
            // Hosted-window mode: a slot-bound window is never shown by
            // Chromium. Its session presents into the slot's shell, and the
            // Chromium NSWindow only carries the Browser's lifecycle.
            let hosted = BrowserWindowControllersManager.isHostedSession(
                browserType: browserType, slot: resolvedSlot)
            switchTiming?.mark("native_session.create.begin")
            let mainWindowController = MainActor.assumeIsolated {
                BrowserWindowControllersManager.shared.createWindowController(
                    window: hosted
                        ? resolvedSlot!.prepareShellForChromiumWindow(
                            windowId: Int(windowId), frame: window.frame,
                            waitsForShow: waitsForChromiumShow && !isRestoredWindow).window
                        : window,
                    windowId: Int(windowId),
                    browserType: browserType,
                    profileId: profileId,
                    spaceId: spaceId,
                    slot: resolvedSlot,
                    presentationRequest: kioskPresentation,
                    chromiumWindow: hosted ? window : nil
                )
            }
            switchTiming?.mark("native_session.create.end")
            MainActor.assumeIsolated {
                AppController.shared?.externalLinkPresentationWindowDidOpen()
            }
            // Do NOT force key/front for the active window here. Chromium's
            // BrowserWindow Show() / ShowInactive() runs post-ctor on this same
            // NSWindow and drives visibility + activation with the correct
            // intent; forcing makeKeyAndOrderFront here made
            // chrome.windows.create({focused:false}) come to the foreground (the
            // focused param was effectively ignored).
            if mainWindowController.isHosted {
                // Nothing to order out: the slot presented (or kept
                // concealed) the session at registration, and no Chromium
                // Show() will ever re-order a hosted window on screen.
                AppLogInfo("🌐 [Chromium] Hosted session registered — spaceId=\(spaceId), presented=\(mainWindowController.isPresented)")
            } else if browserType != .shadow {
                // A standalone Incognito window: adopted as its own NSWindow,
                // shown by Chromium. Restored windows are surfaced before the
                // deferred autosave tick in MainSplitViewController can run
                // (the main thread is busy replaying the session), so their
                // first visible frame would show the default sidebar width
                // and jump later. Adopt the persisted split position now,
                // ahead of any Show().
                if isRestoredWindow {
                    (mainWindowController as? SpaceSessionWindowController)?.mainSplitViewController
                        .adoptAutosavedSplitPositionNow()
                }
            } else {
                AppLogInfo("🌐 Shadow window controller initialized but hidden.")
            }
            AppLogInfo("🌐 [Chromium] ✅ Window controller created with browser access")
        } else {
            AppLogInfo("🌐 [Chromium] Browser access unavailable, adding dangling window")
            BrowserWindowControllersManager.shared.addDanglingWindow(
                window,
                windowId: Int(windowId),
                browserType: browserType,
                profileId: profileId,
                spaceId: spaceId,
                slot: resolvedSlot,
                isWebAuthenticationSession: kioskPresentation == .webAuthenticationSession
            )
            
            if !ApplicationState.shared.isGuestMigrationRecoveryInProgress {
                DispatchQueue.main.async {
                    LoginController.shared.showLoginWindow(activatingApp: true)
                }
                AppLogInfo("🌐 [Chromium] ✅ Window stored as dangling, login window will be shown")
            } else {
                // Launch recovery owns its identity-bound reauthentication
                // presentation after the async credential refresh completes.
                AppLogInfo(
                    "🌐 [Chromium] ✅ Window stored as dangling; Guest migration " +
                    "recovery owns login presentation"
                )
            }
        }
    }
    
    var extensionChangedCallback: (([[AnyHashable : Any]], Int64) -> Void)? {
        return { extensions ,windowId in
            EventBus.shared.send(ExtensionEvent(browserId: windowId.intValue, action: .extensionChanged(info: extensions)))
        }
    }

    /// Hosted-window mode: Chromium asked to show or activate a hosted
    /// browser window. Present that window's Space in its slot instead.
    @objc func windowRequestedPresentation(_ windowId: Int64) {
        windowRequestedPresentation(windowId, activate: true)
    }

    @objc func windowRequestedPresentation(_ windowId: Int64, activate: Bool) {
        MainActor.assumeIsolated {
            guard !ApplicationState.isAthenaBackgroundHidden else { return }
            // A temporary Space belongs to Athena until explicit handback.
            // Chromium's startup Show must not activate its bootstrap shell.
            // Handback presents the chosen session directly in AgentDirectChannel.
            if ApplicationState.isTemporarySpace && !AgentDirectChannelRegistry.returnedTemporarySpace { return }
            SpaceManager.shared.presentHostedWindow(windowId: Int(windowId), activate: activate)
        }
    }

    /// Hosted-window mode: Chromium changed a hosted browser's fullscreen
    /// state; the shell presenting it follows.
    @objc func windowRequestedFullscreen(_ fullscreen: Bool, forWindowId windowId: Int64) {
        windowRequestedFullscreen(fullscreen, forWindowId: windowId, targetDisplayId: -1)
    }

    @objc func windowRequestedFullscreen(_ fullscreen: Bool, forWindowId windowId: Int64,
                                        targetDisplayId: Int64) {
        MainActor.assumeIsolated {
            guard let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId))
                    as? SpaceSessionWindowController else {
                // No session follows this Browser (still dangling before
                // login, or already gone): end Chromium's pending transition.
                SpaceSessionWindowController.completeHostedFullscreenTransition(windowId: Int(windowId))
                return
            }
            controller.requestShellFullscreen(fullscreen, targetDisplayId: targetDisplayId)
        }
    }

    // Explicit @objc so the optional-protocol selectors are guaranteed visible
    // to the ObjC bridge's respondsToSelector: dispatch (matches the codebase's
    // tabRelationshipSnapshotChanged precedent).
    @objc func badgeInfoChanged(_ info: [AnyHashable : Any]) {
        let windowId = (info["windowId"] as? NSNumber)?.intValue ?? 0
        EventBus.shared.send(ExtensionEvent(browserId: windowId, action: .badgeChanged(info: info)))
    }

    @objc func actionIconChanged(_ info: [AnyHashable : Any]) {
        let windowId = (info["windowId"] as? NSNumber)?.intValue ?? 0
        EventBus.shared.send(ExtensionEvent(browserId: windowId, action: .iconChanged(info: info)))
    }

    /// Renderer crash page arrived for `tabId` in `windowId` (both pre-resolved
    /// by Chromium; the WebContents may be mid-teardown). Resolve the tab and
    /// install the crash state synchronously so show/hide stay ordered. Must be
    /// `@objc`: this is an optional protocol selector and Chromium gates the
    /// whole crash page on `respondsToSelector:` for it.
    @objc func showCrashPage(_ tabId: Int64, windowId: Int64, data: [AnyHashable : Any]) {
        // Runs on Chromium's UI/main thread today (= AppKit main = MainActor), but
        // that isn't type-enforced. Mirror tabWillBeRemove: assert and skip rather
        // than trap if it ever arrives off-main — a crash notification must never
        // take down the browser process.
        guard Thread.isMainThread else {
            assertionFailure("showCrashPage off the main thread; skipping crash page")
            return
        }
        MainActor.assumeIsolated {
            guard let windowController = BrowserWindowControllersManager.shared
                    .getAllWindows()
                    .first(where: { $0.windowId == Int(windowId) }),
                  let tab = windowController.browserState.resolveTab(Int(tabId)) else {
                // Cross-window drag can replay a crash before the destination
                // window's tab exists on the Mac side. Buffer it; the tab's
                // creation (BrowserState.handleNewTabFromChromium) drains it.
                pendingCrashBuffer[Int(tabId)] = CrashPageData(dictionary: data)
                return
            }
            tab.crashState = CrashPageData(dictionary: data)
        }
    }

    /// Remove and return a buffered crash payload for a tab that has now been
    /// created (cross-window drag). Returns nil if none was buffered.
    func drainPendingCrash(tabId: Int) -> CrashPageData? {
        pendingCrashBuffer.removeValue(forKey: tabId)
    }

    /// Renderer recovered (committed a non-crashed navigation). Clear the crash
    /// state for `tabId`. Optional selector → `@objc` required.
    @objc func hideCrashPage(_ tabId: Int64, windowId: Int64) {
        guard Thread.isMainThread else {
            assertionFailure("hideCrashPage off the main thread; skipping crash page teardown")
            return
        }
        MainActor.assumeIsolated {
            guard let windowController = BrowserWindowControllersManager.shared
                    .getAllWindows()
                    .first(where: { $0.windowId == Int(windowId) }),
                  let tab = windowController.browserState.resolveTab(Int(tabId)) else {
                // The crash may have been buffered before the tab existed (a
                // cross-window drag replays show before creation). Recovery can
                // arrive in that same pre-creation window — drop the stale
                // payload so the tab's later creation doesn't replay a crash the
                // renderer has already recovered from.
                pendingCrashBuffer.removeValue(forKey: Int(tabId))
                return
            }
            // Clear immediately by design: a renderer crash is rare, and a brief
            // blank while the page reloads usefully signals the reload is under
            // way (rather than looking stuck). No fixed delay / staleness token
            // is needed — bridge show/hide run synchronously and in order here.
            tab.crashState = nil
        }
    }
    
    /// Builds the (Tab, NativeTabCreationContext) pair from one
    /// newTabCreatedWithInfo-shaped bridge payload. Shared by the per-tab
    /// path and the restored-window snapshot path (T3A) so the two parses
    /// cannot drift.
    private func makeTab(fromBridgeInfo tabInfo: [AnyHashable: Any],
                         windowId: Int64) -> (tab: Tab, context: NativeTabCreationContext) {
        let title = tabInfo["title"] as? String
        let url = tabInfo["url"] as? String
        let index = tabInfo["index"] as? Int ?? -1
        let id = tabInfo["id"] as? Int ?? -1
        let active = false // fixeme
        let contentView = tabInfo["webView"] as? (WebContentWrapper & NSObject)
        let customGuid = tabInfo["customGuid"] as? String
        // Empty string means "not in any group" — the chromium bridge always
        // emits the key, so absence (older builds) is also treated as none.
        let groupIdHex = (tabInfo["groupIdHex"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }
        let tab = Tab(guid: id,
                      url: url,
                      isActive: active,
                      index: index,
                      title: title,
                      webContentView: contentView,
                      customGuid: customGuid,
                      windowId: Int(windowId))
        // Apply the group affiliation eagerly so the sidebar's first render
        // after `tabs.append(tab)` already places this tab inside its group —
        // no transient "outside group" frame for tabs created directly into a
        // group (createTabInGroup, future regroup-on-create flows).
        if let groupIdHex {
            tab.groupToken = groupIdHex
        }
        if let customTitle = tabInfo["customTitle"] as? String, !customTitle.isEmpty {
            tab.applyStoredTitle(customTitle)
        }
        if let customIcon = tabInfo["customIcon"] as? String, !customIcon.isEmpty {
            tab.customIcon = customIcon
        }
        tab.restoredAIChatPanel = (tabInfo["aiChatPanelRecord"] as? String)
            .flatMap(AIChatPanelRecord.init(encoded:))
        let creationPayload = (tabInfo["creationContext"] as? [AnyHashable: Any]) ?? tabInfo
        let creationContext = NativeTabCreationContext(dictionary: creationPayload)
        return (tab, creationContext)
    }

    func newTabCreated(withInfo tabInfo: [AnyHashable : Any], windowId: Int64) {
        AppLogDebug("[Tab] newTabCreated: \(tabInfo) \n, windowId: \(windowId)")

        let (tab, creationContext) = makeTab(fromBridgeInfo: tabInfo, windowId: windowId)
        if tab.url?.hasPrefix("view-source:") == true, Thread.isMainThread,
           MainActor.assumeIsolated({
               showSidebarSource(tab, openerID: creationContext.openerTabId ?? creationContext.sourceTabId)
           }) { return }
        let id = tab.guid
        AppLogDebug(
            "[NativeTab] mac newTabCreated " +
            "tabId=\(id) windowId=\(windowId) index=\(tab.index) " +
            "creationPayload=\((tabInfo["creationContext"] as? [AnyHashable: Any]) ?? tabInfo)"
        )
        // Claims an agent's pending user-Space open, if this is one; every
        // other tab creation falls straight through.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AgentUserSpaceDriveRegistry.shared.noteTabCreated(
                    tabId: id, windowId: windowId.intValue)
                if let opener = creationContext.openerTabId ?? creationContext.sourceTabId,
                   creationContext.creationKind == .linkForeground || creationContext.creationKind == .linkBackground {
                    AgentDirectChannelRegistry.shared.sidebarChildCreated(
                        tab, openerID: opener, foreground: creationContext.isActiveAtCreation)
                }
            }
        }
        if BrowserWindowControllersManager.shared.hasDanglingWindow(for: windowId.intValue) {
            BrowserWindowControllersManager.shared.addPendingTabToDanglingWindow(tab, windowId: windowId.intValue)
            AppLogInfo("🪟 [Chromium] Tab added to dangling window pending tabs - windowId: \(windowId), tabGuid: \(id)")
        } else {
            EventBus.shared
                .send(TabEvent(browserId: windowId.intValue,
                               action: .newTabWithContext(tab, context: creationContext)))
        }
    }

    /// One restored saved window delivered as a single batch (T3A snapshot
    /// seam). Called SYNCHRONOUSLY inside Chromium's session-restore replay
    /// stack: parse, take ownership, and apply the whole payload here in the
    /// same stack (T3B) — data and the visible list no longer wait for the
    /// main queue to drain the replay backlog. Deliberately NOT routed
    /// through EventBus (T3A amendment decision 1). The applied transaction
    /// must never call back into Chromium synchronously; BrowserState's
    /// snapshot transaction owns that discipline.
    @objc(tabsInsertedSnapshot:windowId:)
    func tabsInsertedSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let infos = (snapshot["tabs"] as? [[AnyHashable: Any]]) ?? []
        let items = infos.map { makeTab(fromBridgeInfo: $0, windowId: windowId) }
        guard !items.isEmpty else { return }
        var payload = BrowserState.RestoredWindowSnapshot(
            tabs: items,
            activeTabId: NativeTabCreationContext.intValue(snapshot["activeTabId"]),
            splitActions: parseSplitActions(fromBridgeEvents: snapshot["splitEvents"]))
        if let indices = snapshot["indices"] as? [NSNumber: NSNumber] {
            payload.indices = Dictionary(uniqueKeysWithValues: indices.map { ($0.key.intValue, $0.value.intValue) })
        }
        if let info = snapshot["relationships"] as? [AnyHashable: Any],
           let version = snapshot["relationshipVersion"] {
            payload.relationships = NativeTabRelationshipSnapshot(dictionary: [
                "windowId": windowId, "version": version,
                "openerByTabId": info["openerByTabId"] ?? info,
                "resetOnActiveChangeTabIds": info["resetOnActiveChangeTabIds"] ?? [],
            ], fallbackWindowId: windowId.intValue)
        }
        // Duplicate commands may still be on Chromium's mutation stack. Apply
        // the owned payload after it unwinds, just like ordinary tab events.
        EventBus.shared.send(TabEvent(browserId: windowId.intValue,
                                      action: .tabsInserted(payload)))
    }

    @objc(restoredWindowSnapshot:windowId:)
    func restoredWindowSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let tabInfos = (snapshot["tabs"] as? [[AnyHashable: Any]]) ?? []
        let items = tabInfos.map { makeTab(fromBridgeInfo: $0, windowId: windowId) }
        let activeTabId = snapshot["activeTabId"] as? Int
        let splitActions = parseSplitActions(fromBridgeEvents: snapshot["splitEvents"])

        guard !items.isEmpty else { return }

        if BrowserWindowControllersManager.shared.hasDanglingWindow(for: windowId.intValue) {
            // Pre-login dangling window: mirror the per-tab path's dangling
            // semantics (tabs buffered; split/active events were never
            // buffered for dangling windows).
            for item in items {
                BrowserWindowControllersManager.shared
                    .addPendingTabToDanglingWindow(item.tab, windowId: windowId.intValue)
            }
            AppLogInfo("🪟 [Chromium] Restored snapshot buffered to dangling window - windowId: \(windowId), tabs: \(items.count)")
            return
        }

        let payload = BrowserState.RestoredWindowSnapshot(tabs: items,
                                                          activeTabId: activeTabId,
                                                          splitActions: splitActions)
        // T3B: apply synchronously in this replay stack. The bridge calls on
        // Chromium's UI thread (= AppKit main = MainActor) but that isn't
        // type-enforced — mirror showCrashPage's assert-and-degrade rather
        // than trap; the off-main fallback keeps the T3A task shape so the
        // window still restores.
        guard Thread.isMainThread else {
            assertionFailure("restoredWindowSnapshot off the main thread; deferring application")
            Task { @MainActor in
                self.applyRestoredWindowSnapshot(payload, windowId: windowId)
            }
            return
        }
        MainActor.assumeIsolated {
            applyRestoredWindowSnapshot(payload, windowId: windowId)
        }
    }

    @MainActor
    private func applyRestoredWindowSnapshot(_ payload: BrowserState.RestoredWindowSnapshot,
                                             windowId: Int64) {
        guard let browserState = BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue) else {
            // Same drop semantics as a queued event whose window closed:
            // the payload (tabs + wrappers) is simply released.
            AppLogWarn("Window not found for restored snapshot: \(windowId)")
            return
        }
        browserState.handleRestoredWindowSnapshot(payload)
    }

    /// Decodes the snapshot's buffered split events into the same actions
    /// the individual split delegate methods would have sent.
    private func parseSplitActions(fromBridgeEvents events: Any?) -> [SplitEvent.SplitAction] {
        guard let dicts = events as? [[AnyHashable: Any]], !dicts.isEmpty else { return [] }
        return dicts.compactMap { event in
            guard let type = event["type"] as? String,
                  let splitId = event["splitId"] as? String else {
                AppLogError("[Split] restored snapshot: malformed split event \(event)")
                return nil
            }
            switch type {
            case "created":
                guard let tabIds = Self.bridgeIntList(event["tabIds"]), tabIds.count >= 2,
                      let layout = event["layout"] as? String,
                      let fractions = Self.bridgeDoubleList(event["fractions"]) else {
                    AppLogError("[Split] restored snapshot: malformed created event \(event)")
                    return nil
                }
                return .created(splitId: splitId,
                                tabIds: tabIds,
                                layout: parseBridgeLayout(layout),
                                fractions: fractions,
                                title: event["title"] as? String,
                                icon: event["icon"] as? String)
            case "visualsChanged":
                guard let layout = event["layout"] as? String,
                      let fractions = Self.bridgeDoubleList(event["fractions"]) else {
                    AppLogError("[Split] restored snapshot: malformed visualsChanged event \(event)")
                    return nil
                }
                return .visualsChanged(splitId: splitId,
                                       layout: parseBridgeLayout(layout),
                                       fractions: fractions,
                                       title: event["title"] as? String,
                                       icon: event["icon"] as? String)
            case "contentsChanged":
                guard let tabIds = Self.bridgeIntList(event["tabIds"]), tabIds.count >= 2 else {
                    AppLogError("[Split] restored snapshot: malformed contentsChanged event \(event)")
                    return nil
                }
                return .contentsChanged(splitId: splitId, tabIds: tabIds)
            case "removed":
                return .removed(splitId: splitId)
            default:
                AppLogError("[Split] restored snapshot: unknown split event type \(type)")
                return nil
            }
        }
    }

    /// Tab ids as the bridge sends them (NSNumber boxes).
    static func bridgeIntList(_ raw: Any?) -> [Int]? {
        guard let numbers = raw as? [NSNumber] else { return nil }
        return numbers.map { $0.intValue }
    }

    /// Pane shares as the bridge sends them (NSNumber boxes).
    static func bridgeDoubleList(_ raw: Any?) -> [Double]? {
        guard let numbers = raw as? [NSNumber] else { return nil }
        return numbers.map { $0.doubleValue }
    }

    @objc(tabRelationshipSnapshotChanged:windowId:version:)
    func tabRelationshipSnapshotChanged(_ snapshotInfo: [AnyHashable : Any], windowId: Int64, version: Int64) {
        AppLogDebug("[Tab] tabRelationshipSnapshotChanged: \(snapshotInfo), windowId: \(windowId)")
        let openerByTabId = (snapshotInfo["openerByTabId"] as? [AnyHashable: Any]) ?? snapshotInfo
        let resetOnActiveChangeTabIds = (snapshotInfo["resetOnActiveChangeTabIds"] as? [Any]) ?? []
        AppLogDebug(
            "[NativeTab] mac relationshipSnapshot " +
            "windowId=\(windowId) version=\(version) " +
            "openerByTabId=\(openerByTabId) " +
            "resetOnActiveChangeTabIds=\(resetOnActiveChangeTabIds)"
        )
        guard let snapshot = NativeTabRelationshipSnapshot(
            dictionary: [
                "windowId": windowId,
                "version": version,
                "openerByTabId": openerByTabId,
                "resetOnActiveChangeTabIds": resetOnActiveChangeTabIds,
            ],
            fallbackWindowId: windowId.intValue
        ) else {
            AppLogWarn("[Tab] Failed to parse relationship snapshot for windowId: \(windowId)")
            return
        }
        EventBus.shared.send(
            TabEvent(
                browserId: windowId.intValue,
                action: .updateTabRelationships(snapshot)
            )
        )
    }
    
    // Legacy frameworks still send one removal event from this callback.
    func tabWillBeRemove(_ tabId: Int64, windowId: Int64) {
        tabWillDetach(tabId, windowId: windowId)
        EventBus.shared.send(TabEvent(browserId: windowId.intValue,
                                      action: .closeTab(tabId.intValue)))
    }

    @objc(tabWillDetach:windowId:)
    func tabWillDetach(_ tabId: Int64, windowId: Int64) {
        AppLogDebug("tabWillBeRemove: \(tabId)")
        // Detach the closing tab's native view from Peek or Reader SYNCHRONOUSLY,
        // before the async EventBus close dispatch. This bridge callback runs on
        // the UI/main thread inside Chromium's synchronous close turn while the
        // WebContents is still alive; the EventBus close (FIFO main-queue dispatch) runs
        // only AFTER Chromium has destroyed it. MainActor.assumeIsolated mirrors
        // windowDidEnterPlaceholderMode's synchronous-detach pattern.
        // The contract above holds today (BrowserThread::UI = the AppKit main thread =
        // MainActor), but it isn't type-enforced. Assert it; if Chromium ever delivers
        // this off-main, skip the detach rather than trapping — the EventBus close
        // below must still fire.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if sidebarSources[tabId.intValue]?.windowID == windowId.intValue {
                    sidebarSources.removeValue(forKey: tabId.intValue)?.invalidate()
                }
                if sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue {
                    sidebarInspectors.removeValue(forKey: tabId.intValue)?.invalidate()
                }
                // nil window (already torn down) → nothing to detach.
                let controller = BrowserWindowControllersManager.shared
                    .controller(for: windowId.intValue) as? SpaceSessionWindowController
                // If the closing tab is hosted by the Peek panel, detach its
                // native view now, while the WebContents is still alive — the
                // async EventBus close below runs after Chromium destroyed it.
                controller?.peekPanelControllerIfLoaded?
                    .detachContentIfHosting(tabId: tabId.intValue)
                // Same rule for a closing reader-overlay surface tab.
                controller?.readerPanelControllersIfLoaded
                    .forEach { $0.detachContentIfHosting(tabId: tabId.intValue) }
                // And for the Library's Folio pane tab: dropping it from the
                // state detaches its native view from the pane now.
                controller?.browserState.libraryPaneTabWillBeRemoved(tabId.intValue)
            }
        } else {
            assertionFailure("tabWillBeRemove off the main thread; skipping the synchronous detach")
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AgentUserSpaceDriveRegistry.shared.tabWasRemoved(tabId: tabId.intValue)
                // Chromium writes a closed tab's recently-closed entry once this
                // returns, before the EventBus close below runs.
                BrowserWindowControllersManager.shared.getBrowserState(for: windowId.intValue)?
                    .splitPaneWillBeRemoved(tabId.intValue)
            }
        }
    }

    @objc(tabsRemovedSnapshot:windowId:)
    func tabsRemovedSnapshot(_ snapshot: [String: Any], windowId: Int64) {
        let action = Self.decodeTabRemovalSnapshot(snapshot)
        EventBus.shared.send(TabEvent(browserId: windowId.intValue, action: action))
    }

    static func decodeTabRemovalSnapshot(_ snapshot: [String: Any]) -> TabEvent.TabAction {
        let removals = (snapshot["removals"] as? [[String: Any]]) ?? []
        let nativeIndices = (snapshot["indices"] as? [NSNumber: NSNumber]) ?? [:]
        let indices = Dictionary(uniqueKeysWithValues: nativeIndices.map {
            ($0.key.intValue, $0.value.intValue)
        })
        let activeTabId = NativeTabCreationContext.intValue(snapshot["activeTabId"])
        // Moves also remove source-window state; Chromium owns destination contents.
        let ids = removals.compactMap { NativeTabCreationContext.intValue($0["id"]) }
        // The recently-closed entry a close left behind, so Undo can restore the page's history.
        var restoreEntryIds: [Int: Int] = [:]
        var movedIds: Set<Int> = []
        for removal in removals {
            guard let id = NativeTabCreationContext.intValue(removal["id"]) else { continue }
            if let entryId = NativeTabCreationContext.intValue(removal["restoreEntryId"]) {
                restoreEntryIds[id] = entryId
            }
            if (removal["isDeleted"] as? Bool) == false { movedIds.insert(id) }
        }
        return .tabsRemoved(ids, indices: indices, activeTabId: activeTabId,
                            restoreEntryIds: restoreEntryIds, movedIds: movedIds)
    }

    func getWebContentSuperView() -> NSView? {
        return nil
    }
    
    
    func tabTitleUpdated(_ tabId: Int64, title: String, windowId: Int64) {
        // Stamped with the send time: see `Tab.takePageTitle(_:sentAt:)`.
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .updateTabTitle(tabId: tabId.intValue, newTitle: title,
                                                   sentAt: DispatchTime.now().uptimeNanoseconds)))
    }
    
    @objc func initApplication() {
        enum _Store {
            static var app: AppController?
        }
        let controller = AppController()
        _Store.app = controller
        if ApplicationState.startsHidden {
            NSApp = PhiBackgroundApplication.shared
            guard NSApp is PhiBackgroundApplication, NSApp.setActivationPolicy(.accessory) else { exit(59) }
        } else {
            NSApp = PhiApplication.shared
        }
        NSApp.delegate = controller
        if !ApplicationState.isAthenaDocumentGuest { controller.startObservingMainMenu() }
        if ApplicationState.isAthenaPage {
            // Subscribe before dispatching startup. A quit can arrive before
            // Chromium finishes creating the hidden browser window.
            if ApplicationState.isAthenaDocumentGuest {
                MainActor.assumeIsolated { _ = AthenaPagePool.shared }
            }
            DispatchQueue.main.async { AthenaPageGuest.start() }
        }
        #if PHI_OSS_BUILD && PHI_LAYER_PROBE
        DispatchQueue.main.async { RemoteLayerProbe.start() }
        #endif

        // Here, not with the account-bound seams in `buildSyncKeyControllerIfNeeded`: a Space
        // count is taken at launch, before the login refresh lets the sync wiring be built.
        MainActor.assumeIsolated {
            PhiSpaceSyncState.shared.dataAccountID = { AccountController.shared.localDataAccount?.userID }
            PhiSpaceSyncState.shared.storedHiddenSpaceIds = {
                guard let account = AccountController.shared.localDataAccount else { return [] }
                return SpaceSyncMappingManager.hiddenSpaceIds(storedIn: account.userDefaults)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .phiAuthSessionDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            // Optional-chained twice: the bridge may not be up yet, and an
            // older framework may not implement the selector — both degrade
            // to Chromium's 30s poll.
            ChromiumLauncher.sharedInstance().bridge?.notifyPhiAuthStateChanged?()
            Task { @MainActor in self?.phiInvalidationCoordinator?.reconnect() }
        }

        // Sign-out and account switch. `.mainAccountChanged` is the minimal
        // signal that covers both: every sign-out path nils
        // `AccountController.account` (AccountSettingViewController's logout
        // and AuthManager's unrecoverable-session reset), and every sign-in /
        // switch assigns it. `.phiAuthSessionDidChange` is deliberately NOT
        // used here — it also fires on routine token renewal, which would tear
        // down a perfectly good key layer roughly hourly.
        NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in PhiChromiumCoordinator.shared.invalidateSyncKeyController() }
        }
        // Another account has its own memory switches: Lexington must not keep
        // the previous account's answer until its next re-read.
        NotificationCenter.default.addObserver(
            forName: .mainAccountChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                ProfileMemoryCollection.notifyChanged(
                    profileIDs: ProfileManager.shared.profiles.map(\.profileId))
            }
        }

        NotificationCenter.default.addObserver(
            forName: .loginStatusRefreshCompleted, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in PhiChromiumCoordinator.shared.ensureSyncKeyControllerAndUnlock() }
        }
        NotificationCenter.default.addObserver(
            forName: .loginCompleted, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in PhiChromiumCoordinator.shared.ensureSyncKeyControllerAndUnlock() }
        }
    }
    
    @MainActor
    func runQuitConfirmAlert() -> Bool {
        // A key browser window hosts the confirmation as its sheet. Any other
        // key window (picture in picture, Task Manager, a tool panel) would
        // only squeeze it, so the alert then stands on its own instead.
        let keyWindow = NSApp.keyWindow
        let hostWindow = keyWindow?.windowController is BrowserWindowController
            ? keyWindow
            : nil
        return PhiAlert.runQuitAlert(relativeTo: hostWindow)
    }
    
    func activeTabChanged(_ tabId: Int64, index: Int32, windowId: Int64) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            sidebarSources[tabId.intValue]?.windowID == windowId.intValue
        }) { return }
        AppLogDebug("[Tab]: activeTabChanged: \(tabId), atIndex:\(index), window:\(windowId)")
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                         action: .focusTabWithTabId(tabId.intValue)))
    }
    
    func tabIndicesUpdated(_ tabIndices: [NSNumber : NSNumber], windowId: Int64) {
        AppLogDebug("[Tab] tabIndicesUpdated: \(tabIndices), window:\(windowId)")
        let map: [Int: Int] = tabIndices.reduce(into: [:]) { partialResult, element in
            partialResult[element.key.intValue] = element.value.intValue
        }
        let targetWindowId: Int?
        if windowId != 0 {
            targetWindowId = windowId.intValue
        } else {
            // Chromium could not resolve the owning window (or the embedded
            // framework predates it sending one). Routing a full-strip map to
            // the active window is a guess: it silently drops the correction
            // for whichever window actually moved, so make it visible.
            targetWindowId = BrowserWindowControllersManager.shared.activeWindowController?.windowId
            AppLogWarn(
                "[NativeTab] tabIndices arrived without a windowId; " +
                "falling back to the active window \(targetWindowId.map(String.init) ?? "nil")"
            )
        }
        guard let targetWindowId else {
            return
        }
        EventBus.shared
            .send(TabEvent(browserId: targetWindowId,
                         action: .updateTabIndex(map)))
    }

    // =========================================================================
    // DevTools embedding
    // =========================================================================

    // Chromium's native View Source creates a separate foreground tab. Keep
    // that exact WebContents (including its original cache/isolation state)
    // out of the main tab presentation so the owner keeps its remote view.
    @MainActor
    private func showSidebarSource(_ source: Tab, openerID: Int?) -> Bool {
        let id = source.guid
        let window = source.windowId
        guard id >= 0, sidebarSources[id] == nil,
              let url = source.url, let view = source.webContentView,
              let original = AgentDirectChannelRegistry.shared.sidebarSourceOwner(
                windowID: window, url: url, openerID: openerID),
              original.guid != id, original.webContentView !== view else { return false }
        sidebarSources[id] = SidebarInspectionPanel(windowID: window, tabID: id,
            title: url, view: view) { [weak self, source] in
            self?.sidebarSources[id] = nil
            source.webContentWrapper?.close()
        }
        return true
    }

    @MainActor
    private func showSidebarInspector(_ view: NSView, tabID: Int, windowID: Int) -> Bool {
        if let panel = sidebarInspectors[tabID], panel.windowID == windowID {
            panel.present(view)
            return true
        }
        guard let tab = AgentDirectChannelRegistry.shared.sidebarInspectionTab(
            windowID: windowID, tabID: tabID), tab.webContentView !== view else { return false }
        sidebarInspectors[tabID] = SidebarInspectionPanel(windowID: windowID, tabID: tabID,
            title: "DevTools", view: view) { [weak self, weak tab] in
            self?.sidebarInspectors[tabID] = nil
            // Chromium delivers detach synchronously when toggled. Never
            // target a different tab if local focus changed in the meantime.
            guard let tab, tab.guid == tabID, tab.webContentWrapper?.isDevToolsOpen == true,
                  BrowserWindowControllersManager.shared.controller(for: windowID)?.browserState.focusingTab === tab
            else { return }
            ChromiumLauncher.sharedInstance().bridge?.executeCommand(
                Int32(CommandWrapper.IDC_DEV_TOOLS.rawValue), windowId: Int64(windowID))
        }
        return true
    }

    /// Called by Chromium when DevTools has attached (docked) to a tab.
    func devToolsDidAttach(toTab tabId: Int64, windowId: Int64, devToolsView: NSView) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            showSidebarInspector(devToolsView, tabID: tabId.intValue, windowID: windowId.intValue)
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleDevToolsDidAttach(tabId: Int(tabId), devToolsView: devToolsView)
    }

    /// Called by Chromium when DevTools has detached from a tab (closed or undocked).
    func devToolsDidDetach(fromTab tabId: Int64, windowId: Int64) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            guard sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue else { return false }
            sidebarInspectors.removeValue(forKey: tabId.intValue)?.invalidate()
            return true
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleDevToolsDidDetach(tabId: Int(tabId))
    }

    /// Called by Chromium when the inspected page bounds change.
    func updateInspectedPageBounds(_ bounds: CGRect, forTabId tabId: Int64, windowId: Int64, hideInspectedContents hide: Bool) {
        if Thread.isMainThread, MainActor.assumeIsolated({
            sidebarInspectors[tabId.intValue]?.windowID == windowId.intValue
        }) { return }
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else { return }
        windowController.handleUpdateInspectedPageBounds(tabId: Int(tabId), bounds: bounds, hide: hide)
    }

    // =========================================================================
    // Tab first paint
    // =========================================================================

    /// Called by Chromium when a tab has completed its first visually non-empty paint.
    func tabReady(toDisplay tabId: Int64, windowId: Int64) {
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .tabReadyToDisplay(tabId.intValue)))
    }

    // =========================================================================
    // Content fullscreen (HTML5 requestFullscreen)
    // =========================================================================

    /// Called when a tab enters or exits HTML5 content fullscreen.
    /// Routed through EventBus to the owning BrowserState, which drives the
    /// re-parent of that tab's hostView to cover the window.
    func tabContentFullscreenChanged(_ tabId: Int64,
                                     windowId: Int64,
                                     isFullscreen: Bool) {
        AppLogDebug("[Fullscreen] tabContentFullscreenChanged: tabId=\(tabId), windowId=\(windowId), isFullscreen=\(isFullscreen)")
        EventBus.shared
            .send(TabEvent(browserId: windowId.intValue,
                           action: .tabContentFullscreenChanged(
                               tabId: tabId.intValue,
                               isFullscreen: isFullscreen)))
    }

    // =========================================================================
    // Placeholder mode (last-tab close → chrome://dino shell)
    //
    // Mirrors the Chromium-side bridge in
    // chrome/browser/phinomenon/phi_app_bridge/PhiChromiumBridgeHeader.h.
    // The synchronous detach contract (spec §9.1) requires the BrowserState
    // state flip + NSView detach to complete BEFORE returning to Chromium,
    // hence MainActor.assumeIsolated rather than Task { @MainActor in ... }.
    // =========================================================================

    func windowDidEnterPlaceholderMode(_ windowId: Int64,
                                       placeholderView wrapper: any WebContentWrapper) {
        AppLogInfo("🦖 [Coordinator] enterPlaceholderMode windowId=\(windowId)")
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            AppLogWarn("🦖 [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        // Placeholder mode means the last-tab close did NOT close the window,
        // so the tab-driven-close marker `Tab.close()` armed for this Space
        // predicts an auto-close that will never happen. Cancel it here —
        // before the cast below, which can fail and would otherwise leave a
        // live marker to misclassify the user's next genuine close of this
        // window as a hand-off to a sibling Space.
        windowController.slot?.cancelTabDrivenClose(for: windowController.spaceId)
        guard let nsWrapper = wrapper as? (WebContentWrapper & NSObject) else {
            AppLogWarn("🦖 [Coordinator] wrapper cast failed")
            return
        }
        // Synchronous (NOT Task { @MainActor in ... }) so state flips before
        // returning to Chromium.
        MainActor.assumeIsolated {
            windowController.browserState.enterPlaceholderMode(wrapper: nsWrapper)
        }
    }

    func windowDidExitPlaceholderMode(_ windowId: Int64) {
        AppLogInfo("🦖 [Coordinator] exitPlaceholderMode windowId=\(windowId)")
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            AppLogWarn("🦖 [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        MainActor.assumeIsolated {
            windowController.browserState.exitPlaceholderMode()
        }
    }

    // =========================================================================
    // Extension side panel (Chromium → Mac)
    //
    // Mirrors the Chromium-side contract in PhiChromiumBridgeHeader.h:
    // non-nil info+wrapper = adopt the panel NSView (open / content change),
    // nil = closed. The close leg shares placeholder mode's synchronous
    // detach contract, hence MainActor.assumeIsolated rather than an async
    // hop — Chromium destroys the outgoing panel view right after this
    // bridge callback returns.
    // =========================================================================

    func extensionSidePanelChanged(_ windowId: Int64,
                                   info: [String: Any]?,
                                   panelView wrapper: (any WebContentWrapper)?) {
        guard let windowController = BrowserWindowControllersManager.shared
                .getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            // Normal during window teardown: Chromium pushes the close from
            // the browser's pre-destruction sweep after the Mac side already
            // dropped the window controller.
            AppLogInfo("[ExtSidePanel] [Coordinator] no controller for windowId=\(windowId) (info=\(info == nil ? "nil" : "set"))")
            return
        }

        let panelState: BrowserState.ExtensionSidePanelState?
        if let info, let wrapper {
            guard let nsWrapper = wrapper as? (WebContentWrapper & NSObject) else {
                AppLogWarn("[ExtSidePanel] [Coordinator] wrapper cast failed windowId=\(windowId)")
                return
            }
            panelState = BrowserState.ExtensionSidePanelState(
                extensionId: info["extensionId"] as? String ?? "",
                displayName: info["displayName"] as? String ?? "",
                iconPNG: info["iconPNG"] as? Data,
                wrapper: nsWrapper
            )
        } else {
            panelState = nil
        }

        // Synchronous (NOT Task { @MainActor in ... }) so the outgoing NSView
        // is out of the hierarchy before returning to Chromium.
        MainActor.assumeIsolated {
            windowController.browserState.updateExtensionSidePanel(panelState)
        }
    }

    // =========================================================================
    // Content surface (Chromium → Mac)
    //
    // Same addressing and synchronous hop as the extension side panel: sent
    // right after mainBrowserWindowCreated for the same windowId, once per
    // Space instance and only while PhiContentSurface is on.
    // =========================================================================

    func contentSurfaceCreated(_ windowId: Int64, hostingView: NSView) {
        let manager = BrowserWindowControllersManager.shared
        guard let windowController = manager.getAllWindows()
                .first(where: { $0.windowId == Int(windowId) }) else {
            // Sent once per Space instance: a window created before browser
            // access keeps it until it is materialized, as it keeps its tabs.
            if manager.hasDanglingWindow(for: Int(windowId)) {
                manager.addContentSurfaceToDanglingWindow(hostingView, windowId: Int(windowId))
                return
            }
            AppLogWarn("[ContentSurface] [Coordinator] no controller for windowId=\(windowId)")
            return
        }
        MainActor.assumeIsolated {
            windowController.browserState.adoptContentSurface(hostingView)
        }
    }

    // =========================================================================
    // Tab groups (Chromium → Mac)
    //
    // Forwards all 5 bridge callbacks through EventBus, matching the
    // dispatch shape used by TabEvent. The actual state
    // updates happen in `BrowserState.handleTabGroup*`.
    // =========================================================================

    private func decodeGroupColor(_ wire: String, context: String) -> GroupColor {
        if let color = GroupColor(rawValue: wire) {
            return color
        }
        AppLogWarn(
            "[TAB_GROUPS] unknown wire color \"\(wire)\" in \(context); falling back to .grey"
        )
        return .grey
    }

    /// Routes a tab-group action: if the destination window is dangling
    /// (created pre-login, no BrowserState yet), the action is buffered
    /// for replay after `processDanglingWindow`. Otherwise it goes straight
    /// onto the EventBus. Without buffering, group events dropped during
    /// the dangling window flatten grouped tabs permanently on cold start.
    private func dispatchGroupAction(_ action: TabGroupEvent.TabGroupAction,
                                      windowId: Int64) {
        let id = windowId.intValue
        let manager = BrowserWindowControllersManager.shared
        if manager.hasDanglingWindow(for: id) {
            manager.addPendingGroupActionToDanglingWindow(action, windowId: id)
            return
        }
        EventBus.shared.send(TabGroupEvent(browserId: id, action: action))
    }

    func tabGroupCreated(_ windowId: Int64,
                         tokenHex: String,
                         title: String,
                         color: String,
                         isCollapsed: Bool,
                         initialTabIds: [NSNumber]) {
        let decodedColor = decodeGroupColor(color, context: "tabGroupCreated token=\(tokenHex)")
        let tabIds = initialTabIds.map { $0.intValue }
        dispatchGroupAction(.groupCreated(token: tokenHex,
                                           title: title,
                                           color: decodedColor,
                                           isCollapsed: isCollapsed,
                                           initialTabIds: tabIds),
                            windowId: windowId)
    }

    func tabGroupVisualDataChanged(_ windowId: Int64,
                                    tokenHex: String,
                                    title: String,
                                    color: String,
                                    isCollapsed: Bool) {
        let decodedColor = decodeGroupColor(
            color,
            context: "tabGroupVisualDataChanged token=\(tokenHex)")
        dispatchGroupAction(.groupVisualDataChanged(token: tokenHex,
                                                     title: title,
                                                     color: decodedColor,
                                                     isCollapsed: isCollapsed),
                            windowId: windowId)
    }

    func tabGroupClosed(_ windowId: Int64, tokenHex: String) {
        dispatchGroupAction(.groupClosed(token: tokenHex), windowId: windowId)
    }

    func tabJoinedGroup(_ windowId: Int64, tabId: Int64, tokenHex: String) {
        dispatchGroupAction(.tabJoinedGroup(tabId: tabId.intValue, token: tokenHex),
                            windowId: windowId)
    }

    func tabLeftGroup(_ windowId: Int64, tabId: Int64, tokenHex: String) {
        dispatchGroupAction(.tabLeftGroup(tabId: tabId.intValue, token: tokenHex),
                            windowId: windowId)
    }

    @objc(showBrowserFullscreenExitHint:toastId:message:keycap:)
    func showBrowserFullscreenExitHint(_ windowId: Int64, toastId: String,
                                       message: String, keycap: String) -> Bool {
        guard Thread.isMainThread, !message.isEmpty, let id = UUID(uuidString: toastId),
              let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId))
        else { return false }
        // A background Space must not present a hint over the current one.
        guard controller.isPresentedOrLegacy else { return true }
        return OverlayToastCenter.shared.showBrowserFullscreenExitHint(
            message: message, keycap: keycap, id: id, windowId: controller.windowId)
    }

    @objc(showContentFullscreenExitHint:message:keycap:)
    func showContentFullscreenExitHint(_ windowId: Int64, message: String, keycap: String) -> (() -> Void)? {
        guard Thread.isMainThread, !message.isEmpty, !keycap.isEmpty,
              let controller = BrowserWindowControllersManager.shared.controller(for: Int(windowId)),
              let window = controller.window else { return nil }
        guard controller.isPresentedOrLegacy else { return {} }
        return ContentFullscreenHintPanel.present(over: window, message: message, keycap: keycap)
    }

    @objc(showToast:windowId:toastId:message:shareURL:duration:)
    func showToast(_ tabId: Int64, windowId: Int64, toastId: String,
                   message: String, shareURL: String, duration: TimeInterval) -> Bool {
        // The synchronous result lets Chromium fall back when no native host exists.
        guard Thread.isMainThread, !message.isEmpty,
              let controller = BrowserWindowControllersManager.shared
                .controller(for: Int(windowId)) else { return false }
        let id: UUID
        if toastId.isEmpty {
            id = UUID()
        } else if let parsedID = UUID(uuidString: toastId) {
            id = parsedID
        } else {
            return false
        }
        let shareURLs = shareURL.isEmpty ? [] : URL(string: shareURL).map { [$0] } ?? []
        if controller.browserState.peekState.peekTab(withId: Int(tabId)) != nil {
            return (controller as? SpaceSessionWindowController)?.peekPanelControllerIfLoaded?.showToast(
                id: id, message: message, shareURLs: shareURLs,
                duration: duration, tabId: Int(tabId)) ?? false
        }
        return OverlayToastCenter.shared.show(
            title: message, duration: duration, placement: .topTrailing,
            shareURLs: shareURLs, in: .windowId(Int(windowId)), id: id) != nil
    }

    @objc(dismissToast:windowId:)
    func dismissToast(_ toastId: String, windowId: Int64) {
        guard Thread.isMainThread, let id = UUID(uuidString: toastId) else { return }
        OverlayToastCenter.shared.dismiss(id: id)
        (BrowserWindowControllersManager.shared.controller(for: Int(windowId)) as? SpaceSessionWindowController)?
            .peekPanelControllerIfLoaded?.dismissToast(id: id)
    }

    @objc(linkToHighlightCopied:windowId:url:isShortLink:)
    func link(toHighlightCopied tabId: Int64, windowId: Int64, url: String, isShortLink: Bool) {
        guard !url.isEmpty, let copiedURL = URL(string: url) else { return }
        DispatchQueue.main.async {
            guard let controller = BrowserWindowControllersManager.shared
                .controller(for: Int(windowId)) else { return }
            // Chromium already wrote the clipboard, including long-link fallback.
            if controller.browserState.peekState.peekTab(withId: Int(tabId)) != nil {
                (controller as? SpaceSessionWindowController)?.peekPanelControllerIfLoaded?
                    .showHighlightLinkCopyConfirmation(url: copiedURL, tabId: Int(tabId))
            } else {
                OverlayToastCenter.shared.showHighlightLinkCopyConfirmation(url: copiedURL, in: controller.browserState)
            }
        }
        
        if PhiPreferences.GeneralSettings.shortHighlightLinksEnabled.loadValue() {
            PostHogSDK.shared.capture("highlight_link_copied", properties: [
                "is_short_link": isShortLink
            ])
        }
    }

    func targetURLChanged(_ tabId: Int64, windowId: Int64, url: String) {
        guard let windowController = BrowserWindowControllersManager.shared
            .getAllWindows()
            .first(where: { $0.windowId == Int(windowId) }) else {
            return
        }

        DispatchQueue.main.async {
            let shouldDisplay = !url.isEmpty &&
                              !url.hasPrefix("about:") &&
                              !url.hasPrefix("chrome:")
            windowController.browserState.targetURL = shouldDisplay ? url : ""
        }
    }
}

extension PhiChromiumCoordinator {
    @MainActor
    func dispatchCommand(_ commandId: Int32, window: NSWindow) -> Bool {
        return CommandDispatcher.dispatchCommand(commandId, window: window)
    }
    
    @MainActor
    func commandDispatch(_ sender: Any, window: NSWindow) -> Bool {
        return CommandDispatcher.dispatchCommand(sender, window: window)
    }
    
    @MainActor
    func handleKeyEquivalent(_ event: NSEvent, window: NSWindow) -> Bool {
        return CommandDispatcher.handleKeyEquivalent(event, window: window)
    }
}

extension PhiChromiumCoordinator {
    func extensionsLoaded(_ extensions: [[AnyHashable : Any]]) {

    }
    
    func extensionTriggered(_ extensionId: String) {

    }
    
    func extensionPinned(_ extensionId: String) {

    }
    
    func extensionUnpinned(_ extensionId: String) {

    }
    
    func extensionMoved(_ extensionId: String, to newIndex: Int32) {

    }

    func extensionInstallResult(_ extensionId: String, status: String) {
    }

}

extension PhiChromiumCoordinator {
    func omniboxResultChanged(_ matches: [[AnyHashable : Any]], originalInput: String, windowId: Int64) {
        guard let infos = matches as? [[String: Any]] else {
            return
        }
        EventBus.shared.send(OmniEvent(browserId: Int(windowId),
                                       action: .searchSuggestionResultChanged(suggestions: infos,
                                                                              originalInput: originalInput)))
    }
}

// MARK: - Split view notifications

extension PhiChromiumCoordinator {
    func splitCreated(_ splitId: String,
                      tabIds: [NSNumber],
                      layout: String,
                      fractions: [NSNumber],
                      title: String,
                      icon: String,
                      windowId: Int64) {
        let ids = tabIds.map { $0.intValue }
        let shares = fractions.map { $0.doubleValue }
        AppLogDebug("[Split] created: id=\(splitId) tabs=\(ids) layout=\(layout) fractions=\(shares) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .created(splitId: splitId,
                             tabIds: ids,
                             layout: parseBridgeLayout(layout),
                             fractions: shares,
                             title: title,
                             icon: icon)))
    }

    func splitVisualsChanged(_ splitId: String,
                             layout: String,
                             fractions: [NSNumber],
                             title: String,
                             icon: String,
                             windowId: Int64) {
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .visualsChanged(splitId: splitId,
                                    layout: parseBridgeLayout(layout),
                                    fractions: fractions.map { $0.doubleValue },
                                    title: title,
                                    icon: icon)))
    }

    private func parseBridgeLayout(_ raw: String) -> SplitLayout {
        if let layout = SplitLayout(bridgeString: raw) { return layout }
        AppLogError("[Split] unknown bridge layout string '\(raw)' — defaulting to vertical")
        return .vertical
    }

    func splitContentsChanged(_ splitId: String,
                              tabIds: [NSNumber],
                              windowId: Int64) {
        let ids = tabIds.map { $0.intValue }
        AppLogDebug("[Split] contentsChanged: id=\(splitId) tabs=\(ids) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .contentsChanged(splitId: splitId, tabIds: ids)))
    }

    func splitRemoved(_ splitId: String, windowId: Int64) {
        AppLogDebug("[Split] removed: id=\(splitId) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .removed(splitId: splitId)))
    }

    /// A companion app's page action chosen in the web-content right-click
    /// menu: reported to the channel that registered it.
    @objc(pageActionInvoked:channelId:info:)
    func pageActionInvoked(_ actionId: String, channelId: String, info: [String: Any]) {
        DispatchQueue.main.async {
            AppController.shared?.invokePageActionFromContextMenu(actionId: actionId, channelId: channelId,
                                                                   info: info)
        }
    }

    func openReaderView(forTabId tabId: Int64, windowId: Int64) {
        AppLogInfo("📖 [Reader] context menu asked for Reader View: " +
                   "tab=\(tabId) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .openReaderView(tabId: tabId.intValue)))
    }

    func collapseAIChat(forTabId tabId: Int64, windowId: Int64) {
        AppLogDebug("[AIChat] openPhiChat asked to collapse its source panel: " +
                    "tab=\(tabId) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .collapseAIChat(chatTabId: tabId.intValue)))
    }

    func tabSharingSnapshotDidChange(_ snapshot: [String: Any], windowId: Int64) {
        guard let state = BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue) else {
            return
        }
        state.tabSharingState.apply(TabSharingSnapshot(dictionary: snapshot))
    }

    func openLinkAsSplitPartner(withPartnerTabId partnerTabId: Int64,
                                url: String,
                                windowId: Int64) {
        AppLogDebug("[Split] openLinkAsSplitPartner: partner=\(partnerTabId) url=\(url) window=\(windowId)")
        EventBus.shared.send(SplitEvent(
            browserId: windowId.intValue,
            action: .openLinkAsSplitPartner(partnerTabId: partnerTabId.intValue,
                                            url: url)))
    }

    func openLinkAsPeek(withSourceTabId sourceTabId: Int64,
                        url: String,
                        windowId: Int64) {
        AppLogDebug("👀 [Peek] openLinkAsPeek: source=\(sourceTabId) url=\(url) window=\(windowId)")
        EventBus.shared.send(TabEvent(
            browserId: windowId.intValue,
            action: .openLinkAsPeek(sourceTabId: sourceTabId.intValue, url: url)))
    }

    // Synchronous query from Chromium's context-menu build: "Open Link in
    // Peek View" is offered only while the Peek feature toggle (Settings ›
    // General) is on and a sidebar layout is active — Peek is a
    // sidebar-layout surface.
    func isPeekLinkSurfaceEnabled() -> Bool {
        PhiPreferences.GeneralSettings.peekViewEnabled.loadValue()
            && !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
    }

    // Synchronous query from Chromium as it creates the new foreground tab of
    // a link: whether that tab opens in the Peek panel on its own. Chromium
    // keeps the tab's first load in its window when it does.
    func opensAutoPeekForLink(fromTabId sourceTabId: Int64,
                              url: String,
                              windowId: Int64) -> Bool {
        BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId.intValue)?
            .opensAutoPeek(forLinkFrom: sourceTabId.intValue, urlString: url) ?? false
    }

    // Synchronous query from Chromium as it opens an extension popup no click
    // asked for: where this window shows the extension's icon.
    func extensionPopupAnchorRect(forExtensionId extensionId: String,
                                  windowId: Int64) -> NSValue? {
        MainActor.assumeIsolated {
            BrowserWindowControllersManager.shared
                .getBrowserState(for: windowId.intValue)?
                .extensionManager.popupAnchors
                .anchorRect(forExtensionId: extensionId)
                .map(NSValue.init(rect:))
        }
    }

    // Content blocking of a profile published a new rule generation or
    // changed status; the Privacy pane's facade re-reads on this.
    func contentBlockingStatusChanged(_ profileId: String) {
        NotificationCenter.default.post(name: .contentBlockingStatusChanged, object: profileId)
    }
}

extension Int64 {
    var intValue: Int { Int(self) }
}

extension Int {
    var int64Value: Int64 { Int64(self) }
}

#if PHI_OSS_BUILD && PHI_LAYER_PROBE
/// The renderer lab starts a private, short-lived guest process. It never
/// exports the window compositor, which might include unrelated pages.
/// Chromium's CALayerHost contextId is SPI. Keep this out of shipping builds.
@MainActor
private enum RemoteLayerProbe {
    static func start() {
        guard CommandLine.arguments.contains("--athena-layer-probe"),
              let profile = FileSystemUtils.launchUserDataDirectory,
              profile.hasSuffix("/profile"),
              let address = ProcessInfo.processInfo.environment["ATHENA_CHAT_DEV_URL"],
              let page = URL(string: address), page.scheme == "http", page.host == "127.0.0.1",
              page.port != nil, page.user == nil, page.password == nil else { return }
        let base = URL(fileURLWithPath: profile).deletingLastPathComponent()
        let output = base.appendingPathComponent("surface")
        var requested = false
        var bound: Tab?
        var current = ""
        let parent = getppid()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { exit(0) }
                let controller = BrowserWindowControllersManager.shared.getAllWindows().first
                if !requested {
                    guard let controller, controller.windowId != 0,
                          let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
                    requested = true
                    bridge.createNewTab(withUrl: address, windowId: Int64(controller.windowId),
                                        customGuid: nil, focusAfterCreate: true)
                    return
                }
                guard let controller, controller.browserState.contentSurfaceView == nil,
                      let tab = controller.browserState.focusingTab, tab.url == address,
                      bound == nil || bound === tab, let view = tab.webContentView,
                      let layer = view.layer, let id = findContext(layer) else {
                    if !current.isEmpty {
                        try? FileManager.default.removeItem(at: output)
                        current = ""
                    }
                    return
                }
                if bound == nil {
                    bound = tab
                    readInput(tab, page: page)
                    view.window?.orderOut(nil)
                }
                let description = "\(id) \(view.bounds.width) \(view.bounds.height)"
                guard current != description else { return }
                do {
                    try description.write(to: output, atomically: true, encoding: .utf8)
                    current = description
                    fputs("Phi probe published a page layer.\n", stderr)
                } catch { exit(1) }
            }
        }
    }

    private static func findContext(_ layer: CALayer) -> UInt32? {
        if NSStringFromClass(type(of: layer)) == "CALayerHost",
           layer.responds(to: NSSelectorFromString("contextId")),
           let id = layer.value(forKey: "contextId") as? NSNumber, id.uint32Value != 0 {
            return id.uint32Value
        }
        for child in layer.sublayers ?? [] {
            if let id = findContext(child) { return id }
        }
        return nil
    }

    private static func readInput(_ tab: Tab, page: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            while let line = readLine() {
                DispatchQueue.main.async {
                    guard tab.url == page.absoluteString, let view = tab.webContentView,
                          let window = view.window else { return }
                    let fields = line.split(separator: " ")
                    if fields.count == 3, fields[0] == "click",
                       let x = Double(fields[1]), let y = Double(fields[2]) {
                        let p = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
                        guard view.bounds.contains(p),
                              let hit = view.hitTest(view.convert(p, to: view.superview)) else { return }
                        let location = view.convert(p, to: nil)
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                            if type == .leftMouseDown { hit.mouseDown(with: event) }
                            else { hit.mouseUp(with: event) }
                        }
                    } else if line.hasPrefix("text "), let data = Data(base64Encoded: String(line.dropFirst(5))),
                              let text = String(data: data, encoding: .utf8),
                              let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                              let input = responder as? NSTextInputClient {
                        input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                    }
                }
            }
        }
    }
}
#endif

/// Production documents use the shared pool. Only the QA fixture can lend a synthetic tab.
@MainActor
private enum AthenaPageGuest {
    #if ATHENA_LIVE_QA
    private static var rendezvous: String?
    private static var restore: (() -> Bool)?
    private static var session: AnyObject?
    #endif

    // Never run exit handlers on the pipe thread. C++ process statics
    // include the widget registry still used by the main-thread compositor.
    private static func finish(_ status: Int32) -> Never {
        #if ATHENA_LIVE_QA
        if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
            AgentCDPListener.shared.stopDisposableListener()
        }
        if let session { _ = PhiDetachGuest(session) }
        session = nil
        #endif
        if ApplicationState.isTemporarySpace { AgentCDPListener.shared.stopDisposableListener() }
        exit(status)
    }

    static func start() {
        guard let profile = FileSystemUtils.launchUserDataDirectory, profile.hasSuffix("/profile"),
              URL(fileURLWithPath: profile).deletingLastPathComponent().lastPathComponent.hasPrefix("AthenaPage-")
        else { exit(32) }
        let parent = getppid()
        if ApplicationState.isAthenaBackgroundFixture {
            AgentCDPListener.shared.start()
            return
        }
        if ApplicationState.isTemporarySpace {
            startTemporarySpace(parent: parent)
            return
        }
        if CommandLine.arguments.dropFirst().first == "--athena-page-guest",
           CommandLine.arguments.dropFirst(3).contains("--athena-multi-page") {
            AthenaPagePool.shared.start(parent: parent)
            return
        }
        #if ATHENA_LIVE_QA
        if CommandLine.arguments.dropFirst().first == "--athena-live-check" {
            DispatchQueue.global(qos: .userInitiated).async {
                guard let address = readLine(), let url = URL(string: address),
                      url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
                      url.path == "/native-handoff", url.user == nil, url.password == nil
                else { DispatchQueue.main.async { finish(48) }; return }
                DispatchQueue.main.async { bind(address, parent: parent) }
                if let service = readLine() {
                    DispatchQueue.main.async { rendezvous = service }
                }
                while let line = readLine() {
                    DispatchQueue.main.async {
                        guard session != nil, line == "return",
                              restore?() == true else { finish(49) }
                        self.session = nil
                        restore = nil
                    }
                }
                DispatchQueue.main.async { finish(0) }
            }
            return
        }
        #endif
        finish(33)
    }

    /// This browser has its own empty data directory and one control
    /// connection to the verified parent. The initial shell stays hidden.
    /// Handing back keeps the guest alive until its last user window closes.
    private static func startTemporarySpace(parent: pid_t) {
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        var shell: Int?
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                if let shell {
                    if AgentDirectChannelRegistry.returnedTemporarySpace && !windows.contains(where: { $0.windowId != shell }) { finish(0) }
                    return
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else { finish(60) }
                guard let first = windows.first, first.windowId != 0,
                      first.browserState.focusingTab != nil,
                      ChromiumLauncher.sharedInstance().bridge != nil,
                      SpaceManager.shared.acceptsStoreAction() else { return }
                first.window?.orderOut(nil)
                shell = first.windowId
                AgentCDPListener.shared.start()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let command = readLine()
            DispatchQueue.main.async {
                guard AgentDirectChannelRegistry.returnedTemporarySpace else { finish(0) }
                // Athena keeps stdin open across handback while it owns the
                // driver. Losing that pipe revokes the remaining agent access.
                AgentCDPListener.shared.stop()
                #if ATHENA_LIVE_QA
                // A signed fixture can exercise closing the returned guest
                // without ever targeting an installed browser or its tabs.
                if command == "qa-close-returned-space" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        for controller in BrowserWindowControllersManager.shared.getAllWindows()
                            where controller.browserState.isIncognito && controller.window?.isVisible == true {
                            controller.window?.performClose(nil)
                        }
                    }
                }
                #endif
            }
        }
    }

    #if ATHENA_LIVE_QA
    private static func bind(_ address: String, parent: pid_t) {
        var requested = false
        var announced = false
        var stage: Int32 = 41
        var stableWindow: Int64?
        var attached: Tab?
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard getppid() == parent else { finish(0) }
                // Once the signed fixture has advertised its socket, its
                // owner may run unrelated workspace checks before attaching
                // a driver. The parent pipe and watchdog still bound its life.
                let waitingForStartup = attached == nil && !announced
                if waitingForStartup && ProcessInfo.processInfo.systemUptime > deadline { finish(stage) }
                let windows = BrowserWindowControllersManager.shared.getAllWindows()
                guard let controller = windows.first, controller.windowId != 0 else {
                    if attached != nil { finish(37) }
                    return
                }
                if !requested {
                    guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
                    stage = 42
                    let id = Int64(controller.windowId)
                    guard controller.browserState.focusingTab != nil, stableWindow == id else {
                        stableWindow = id
                        return
                    }
                    stage = 43
                    requested = bridge.createNewTabStrictly(withUrl: address, windowId: id,
                                                            focusAfterCreate: true)
                    if requested { stage = 44 }
                    return
                }
                guard let tab = controller.browserState.focusingTab, tab.url == address else {
                    if attached != nil { finish(38) }
                    return
                }
                if let attached {
                    if attached !== tab || windows.count != 1 { finish(39) }
                    return
                }
                stage = 45
                guard let view = tab.webContentView, let window = view.window else { return }
                let shared = CommandLine.arguments.contains("--enable-features=PhiContentSurface")
                guard !tab.isLoading, tab.title == "Session handoff" else { return }
                guard (controller.browserState.contentSurfaceView != nil) == shared,
                      !shared || PhiSupportsPairedSurface() else { finish(51) }
                if !announced {
                    announced = true
                    AgentCDPListener.shared.start()
                    FileHandle.standardOutput.write(Data("ready\n".utf8))
                }
                guard let rendezvous else { return }
                guard let container = view.superview as? WebContentHostView,
                      let lease = container.beginRemotePresentation(of: view),
                      let handle = PhiAttachPairedView(view, rendezvous, 580, 520) else { finish(50) }
                restore = {
                    guard controller.browserState.focusingTab === tab, tab.webContentView === view,
                          container.window === window else { return false }
                    let success = lease.finish(restore: true) { PhiDetachGuest(handle) }
                    window.orderBack(nil)
                    return success && view.window === window
                }
                view.isHidden = true
                session = handle as AnyObject
                attached = tab
                window.orderOut(nil)
            }
        }
    }
    #endif
}

// MARK: - Athena multi-page guest

private enum AthenaPageCommand {
    static let messageLimit = 16 * 1024 * 1024
    static let resourceLimit = 32 * 1024 * 1024
    static let frameLimit = 44 * 1024 * 1024

    struct Size {
        let width: Int32
        let height: Int32
    }
    struct Document {
        let url: String
        let playerURL: String?
        let reader: Bool
        var size: Size
    }
    case open(String, Document)
    case resize(String, Size)
    case close(String)
    case reply(String, String, Data?)
    case event(String, String)

    init?(_ line: Data) {
        guard !line.contains(0), String(data: line, encoding: .utf8) != nil,
              let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = Self.identifier(fields["id"]), let op = fields["op"] as? String else { return nil }
        if op == "reply", fields.count == 4, let requestID = Self.identifier(fields["requestID"]) {
            if fields["data"] is NSNull {
                self = .reply(id, requestID, nil)
            } else {
                guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                      data.count <= Self.resourceLimit else { return nil }
                self = .reply(id, requestID, data)
            }
            return
        }
        if op == "event", fields.count == 3 {
            guard let encoded = fields["data"] as? String, let data = Data(base64Encoded: encoded),
                  data.count <= Self.messageLimit, let json = String(data: data, encoding: .utf8),
                  !json.isEmpty else { return nil }
            self = .event(id, json)
            return
        }
        guard line.count < 8192 else { return nil }
        if op == "close", fields.count == 2 {
            self = .close(id)
            return
        }
        guard let width = Self.dimension(fields["width"]), let height = Self.dimension(fields["height"]) else { return nil }
        let size = Size(width: width, height: height)
        if op == "resize", fields.count == 4 {
            self = .resize(id, size)
            return
        }
        let player = fields["playerURL"] as? String
        guard op == "open", fields.count == (player == nil ? 6 : 7),
              let reader = fields["reader"] as? NSNumber, CFGetTypeID(reader) == CFBooleanGetTypeID(),
              let url = fields["url"] as? String,
              Self.validDocument(url, reader: reader.boolValue, player: player) else { return nil }
        self = .open(id, Document(url: url, playerURL: player, reader: reader.boolValue, size: size))
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let id = value as? String, UUID(uuidString: id)?.uuidString.lowercased() == id else { return nil }
        return id
    }

    private static func dimension(_ value: Any?) -> Int32? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let size = number as? Int32, (1...4096).contains(size) else { return nil }
        return size
    }

    private static func validDocument(_ address: String, reader: Bool, player: String?) -> Bool {
        guard address.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 && $0 != 35 }) else { return false }
        switch address.prefix(while: { $0 != "?" }) {
        case "chrome-untrusted://athena-chat/", "chrome-untrusted://athena-settings/":
            return !reader && player == nil
        case "chrome-untrusted://athena-reader/":
            return reader && player == nil
        case "chrome-untrusted://athena-player/":
            guard reader, let player else { return false }
            // Only the two canonical Reader embed formats can leave the guest.
            let youtube = #"\Ahttps://www\.youtube-nocookie\.com/embed/[A-Za-z0-9_-]{11}\?autoplay=1&playsinline=1&start=[0-9]{1,9}\z"#
            let bilibili = #"\Ahttps://player\.bilibili\.com/player\.html\?bvid=BV[a-zA-Z0-9]{10}&page=[0-9]{1,9}&autoplay=1&t=[0-9]{1,9}\z"#
            return [youtube, bilibili].contains { player.range(of: $0, options: .regularExpression) != nil }
        default:
            return false
        }
    }

    // Read in chunks. A full resource response can span thousands of reads.
    // Consume synchronously so the pipe limits queued main-thread work.
    static func readCommands(_ consume: (AthenaPageCommand) -> Void) -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var line = Data()
        while true {
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return line.isEmpty ? 0 : 54 }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { return 54 }
            var remaining = buffer.prefix(count)
            while !remaining.isEmpty {
                let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
                let chunk = remaining[..<end]
                guard line.count + chunk.count < frameLimit else { return 54 }
                line.append(contentsOf: chunk)
                if end == remaining.endIndex { break }
                guard let command = AthenaPageCommand(line) else { return 54 }
                consume(command)
                line = Data()
                remaining = remaining[(end + 1)...]
            }
        }
    }
}

@MainActor
private final class AthenaPagePool: NSObject {
    static let shared = AthenaPagePool()
    private var quitting = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(quitRequested),
                           name: .init("PhiWillTryToTerminateApplicationNotification"), object: nil)
        center.addObserver(self, selector: #selector(quitCancelled),
                           name: .init("PhiDidCancelTerminateApplicationNotification"), object: nil)
    }

    @objc private func quitRequested(_ note: Notification) { quitting = true }
    @objc private func quitCancelled(_ note: Notification) { quitting = false }


    private enum Page {
        case pending(AthenaPageCommand.Document)
        case attached(AnyObject)
    }
    private enum Reply: String {
        case attached, failed, closed
    }

    private struct Request {
        let page: String
        let resource: Bool
        let deadline: TimeInterval
        let reply: (Data?) -> Void
    }
    private let output = DispatchQueue(label: "Phi.AthenaDocumentWriter")
    private var queuedBytes = 0
    private var requests = [String: Request]()
    private var channel: AnyObject?
    private var pages = [String: Page]()
    private var stableWindow: Int64?
    private var deadline: TimeInterval = 0

    func start(parent: pid_t) {
        deadline = ProcessInfo.processInfo.systemUptime + 20
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick(parent: parent) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let status = AthenaPageCommand.readCommands { command in
                DispatchQueue.main.sync { self.receive(command) }
            }
            DispatchQueue.main.async { self.finish(status) }
        }
    }

    private func tick(parent: pid_t) {
        guard getppid() == parent else { finish(0) }
        // Chromium closes its windows before AppKit's termination delegate
        // runs. Let Chromium finish guest teardown without racing exit(37).
        guard !quitting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for (key, request) in requests where now >= request.deadline {
            requests.removeValue(forKey: key)?.reply(nil)
        }
        if channel == nil && now > deadline { finish(55) }
        let windows = BrowserWindowControllersManager.shared.getAllWindows()
        guard windows.count <= 1 else { finish(39) }
        guard let controller = windows.first, controller.windowId != 0 else {
            if channel != nil { finish(37) }
            stableWindow = nil
            return
        }
        if let window = controller.window, window.isVisible { window.orderOut(nil) }
        let id = Int64(controller.windowId)
        if channel == nil {
            guard ChromiumLauncher.sharedInstance().bridge != nil,
                  controller.browserState.focusingTab != nil, stableWindow == id else {
                stableWindow = id
                return
            }
            guard let pool = PhiConnectAthenaPool() else { finish(56) }
            channel = pool as AnyObject
            for (key, page) in pages {
                if case .pending(let doc) = page { attach(key, doc) }
            }
        } else {
            guard stableWindow == id else { finish(37) }
            for (key, page) in pages {
                if case .attached(let child) = page, !PhiPairedViewConnected(child) {
                    end(key, .failed)
                }
            }
        }
    }

    private func receive(_ command: AthenaPageCommand) {
        switch command {
        case let .open(id, document):
            guard pages[id] == nil, pages.count < 32 else { finish(54) }
            pages[id] = .pending(document)
            if channel != nil { attach(id, document) }
        case let .resize(id, size):
            // A resize or close can already be in flight when a child disconnects.
            switch pages[id] {
            case .pending(var document):
                document.size = size
                pages[id] = .pending(document)
            case .attached(let child):
                if !PhiResizeGuest(child, size.width, size.height) { end(id, .failed) }
            case nil: break
            }
        case .close(let id):
            end(id, .closed)
        case let .reply(id, key, data):
            guard let request = requests[key], request.page == id else { return }
            requests.removeValue(forKey: key)
            let limit = request.resource ? AthenaPageCommand.resourceLimit : AthenaPageCommand.messageLimit
            request.reply((data?.count ?? 0) <= limit ? data : nil)
        case let .event(id, json):
            guard case .attached(let child) = pages[id] else { return }
            if !PhiPushAthenaEvent(child, json) { end(id, .failed) }
        }
    }

    private func attach(_ id: String, _ doc: AthenaPageCommand.Document) {
        guard let channel, let child = PhiOpenAthenaView(channel, doc.url, doc.playerURL,
            { [weak self] method, data, reply in
                guard let self else { reply(nil); return }
                self.send(id, method: method, data: data, reply: reply)
            }, "com.phibrowser.athena.view." + id, doc.reader, doc.size.width, doc.size.height) else {
            end(id, .failed)
            return
        }
        pages[id] = .attached(child as AnyObject)
        guard PhiPairedViewConnected(child) else { end(id, .failed); return }
        reply(id, .attached)
    }

    private func send(_ id: String, method: String, data: Data, reply: @escaping (Data?) -> Void) {
        guard pages[id] != nil, ["resource", "request", "ready", "open"].contains(method),
              data.count <= AthenaPageCommand.messageLimit, requests.count < 256 else {
            reply(nil)
            return
        }
        let requestID = UUID().uuidString.lowercased()
        let fields = ["op": "send", "id": id, "requestID": requestID,
                      "method": method, "data": data.base64EncodedString()]
        guard let frame = try? JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes),
              queuedBytes + frame.count < AthenaPageCommand.frameLimit else {
            reply(nil)
            return
        }
        // The host can extend a picker request for up to ten minutes.
        let timeout: TimeInterval = method == "request" ? 610 : 60
        requests[requestID] = Request(page: id, resource: method == "resource",
                                     deadline: ProcessInfo.processInfo.systemUptime + timeout, reply: reply)
        write(frame)
    }

    private func cancelRequests(_ id: String) {
        for (key, request) in requests where request.page == id {
            requests.removeValue(forKey: key)?.reply(nil)
        }
    }

    private func end(_ id: String, _ state: Reply) {
        guard let page = pages.removeValue(forKey: id) else { return }
        cancelRequests(id)
        // A terminal reply permits Athena to unmap the remote view immediately.
        if case .attached(let child) = page, !PhiDetachGuest(child) { finish(57) }
        reply(id, state)
    }

    private func reply(_ id: String, _ state: Reply) {
        write(Data("{\"id\":\"\(id)\",\"state\":\"\(state.rawValue)\"}".utf8))
    }

    // Keep the UI thread available to drain input while stdout is full.
    // A single writer preserves order across lifecycle and document frames.
    private func write(_ frame: Data) {
        let line = frame + Data([10])
        queuedBytes += line.count
        guard queuedBytes <= AthenaPageCommand.frameLimit else { finish(58) }
        output.async {
            do { try FileHandle.standardOutput.write(contentsOf: line) }
            catch { DispatchQueue.main.async { self.finish(58) }; return }
            DispatchQueue.main.async { self.queuedBytes -= line.count }
        }
    }

    private func finish(_ status: Int32) -> Never {
        while let id = pages.keys.first, let page = pages.removeValue(forKey: id) {
            cancelRequests(id)
            if case .attached(let child) = page { _ = PhiDetachGuest(child) }
        }
        channel = nil
        exit(status)
    }
}

// MARK: - End Athena multi-page guest

/// A source tab or a DevTools frontend stays in the browser process. Never
/// insert either into the page's remote host or send it across the bridge.
@MainActor
private final class SidebarInspectionPanel: NSPanel, NSWindowDelegate {
    let windowID: Int
    let tabID: Int
    private var dismiss: (() -> Void)?

    init(windowID: Int, tabID: Int, title: String, view: NSView, dismiss: @escaping () -> Void) {
        self.windowID = windowID
        self.tabID = tabID
        self.dismiss = dismiss
        super.init(contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        delegate = self
        contentMinSize = NSSize(width: 320, height: 240)
        center()
        present(view)
    }

    override var canBecomeKey: Bool { true }

    func present(_ view: NSView) {
        guard let root = contentView else { return }
        if view.superview !== root {
            root.subviews.forEach { $0.removeFromSuperview() }
            view.wantsLayer = true
            view.translatesAutoresizingMaskIntoConstraints = true
            view.autoresizingMask = [.width, .height]
            view.frame = root.bounds
            root.addSubview(view)
        }
        view.isHidden = false
        makeKeyAndOrderFront(nil)
        makeFirstResponder(view)
    }

    func invalidate() {
        dismiss = nil
        close()
    }

    func windowWillClose(_ notification: Notification) {
        contentView?.subviews.forEach { $0.removeFromSuperview() }
        let action = dismiss
        dismiss = nil
        action?()
    }
}
