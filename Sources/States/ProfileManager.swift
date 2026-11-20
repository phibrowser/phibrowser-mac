// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import Foundation
import PostHog

/// One row from the Chromium-side profile attributes store, projected to
/// Swift. `profileId` is the on-disk basename and the wire identifier used
/// in every bridge call. `isInUse` reflects whether a live Chromium Browser
/// is currently bound to this profile (orthogonal to whether a `Space`
/// references it — that check lives on `SpaceManager`).
struct PhiBrowserProfile: Hashable, Identifiable {
    let profileId: String
    let displayName: String
    let isLoaded: Bool
    let isInUse: Bool

    var id: String { profileId }
}

/// One default-search-provider candidate for a profile, projected from
/// How a Profile deletion takes part in sync (docs/sync.md, "Profile deletion and rename").
enum ProfileDeletionSync {
    /// No sync involvement: the user-data backup rollback, and callers not yet migrated.
    case none
    /// The user deleted the Profile: record the intent first, delete it on every synced device.
    case userAction
    /// A remote tombstone deletes it here: nothing is recorded or published.
    case remoteTombstone
    /// The pairing reset deletes a Profile the user chose to remove while replacing this Mac's data
    /// (docs/sync.md, "Replacing this Mac's data at pairing"). The device is unpaired and the Profile
    /// has no mapping, so nothing is journaled or published; the deletion fails when it is mapped.
    /// It removes the Profile's local rows (`deleteProfileRowsForPairingResetThrowing`) and reports
    /// completion only after they are gone; a failed cleanup is a failed deletion. Callers delete the
    /// Profile's Spaces first.
    case pairingReset
}

/// Why `ProfileManager.deleteProfile` failed.
enum ProfileDeletionFailure: Error {
    /// A reason from the bridge or the chat-archive journal, shown as-is; nil when none was given.
    case reason(String?)
    /// The sync deletion record could not be saved, so nothing was deleted. The caller owns the
    /// user-facing text.
    case sync(PhiProfileDeletionError)

    /// The reason text, for callers that only log it.
    var reasonText: String? {
        switch self {
        case .reason(let text): return text
        case .sync(let error): return String(describing: error)
        }
    }
}

/// Chromium's TemplateURLService. `id` is the engine's stable sync GUID — the
/// wire identity used to set the default.
struct SearchEngineInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let keyword: String
    let isDefault: Bool
}

/// One installed extension in a profile, projected from Chromium's
/// ExtensionRegistry. `id` is the Chrome Web Store id — enough identity to
/// recognize well-known extensions (password managers) without a window-bound
/// `ExtensionManager`. `icon` is the extension's own icon, nil when Chromium
/// couldn't read one.
struct ProfileExtensionInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let enabled: Bool
    let icon: NSImage?
}

/// App-scoped owner of the Chromium profile list. The actual profile data
/// lives in Chromium's `ProfileAttributesStorage`; this class is a thin Swift
/// projection plus a publisher so views can observe changes.
///
/// CRUD goes through the bridge (`createProfileWithDisplayName:completion:`,
/// `deleteProfile:completion:`); after each mutation the manager refreshes
/// its cache so subscribers see the new shape. Lazy profile loading
/// (`ensureProfileLoaded:`) is driven from `SpaceManager.activate` and, for
/// sync, from `SyncProfileLoader` (docs/sync.md, "Profile loading"); it
/// doesn't change the published list.
final class ProfileManager: ObservableObject {
    static let shared = ProfileManager()

    @Published private(set) var profiles: [PhiBrowserProfile] = []
    /// True once a bridge read has returned a complete, non-empty Profile list; never
    /// reset. Until then `profiles` is empty because nothing has been read, not because
    /// there is nothing to sync, so sync admits no round before it
    /// (docs/sync.md, "Enrollment and setup"). Set before `profiles` is assigned,
    /// so a `$profiles` subscriber (which runs before the value is stored) reads it true.
    private(set) var isProfileListEnumerated = false
    private var archiveObservers: [NSObjectProtocol] = []
    private var archiveTimer: Timer?
    private var archiveInFlight = false
    private var nextArchiveAttempt: TimeInterval = 0

    /// The native Profiles that the bound store's data core holds as
    /// unavailable (docs/phi-data-core.md, "Profiles", R4): Chromium still
    /// lists them, but the store does not (a deletion of this Mac whose mark
    /// Chromium lost). Empty without a mounted store and in the open-source
    /// build. Set by `SpaceManager` on the main thread.
    @Published private(set) var coreUnavailableProfileIds: Set<String> = []

    /// Shows what the bound store's core says of its Profiles' availability.
    func showCoreAvailability(unavailable: Set<String>) {
        guard unavailable != coreUnavailableProfileIds else { return }
        coreUnavailableProfileIds = unavailable
    }

    /// The Profiles that the app shows: the native list without the Profiles
    /// that the bound store's core holds as unavailable. The Profiles settings
    /// list and the Delete Profile menu draw from it; name checks keep the
    /// complete native list (`profiles`).
    var shownProfiles: [PhiBrowserProfile] {
        guard !coreUnavailableProfileIds.isEmpty else { return profiles }
        return profiles.filter { !coreUnavailableProfileIds.contains($0.profileId) }
    }

    /// Profiles a user picker should offer: every shown profile except the
    /// agent's auto-created fallback, which belongs to the agent (see
    /// `AgentSpaceManager.ensureAgentFallbackProfile`). The one list every
    /// user-facing profile picker draws from.
    var userAssignableProfiles: [PhiBrowserProfile] {
        shownProfiles.filter {
            !PhiPreferences.AgentSpaces.isAgentFallbackProfile(
                profileId: $0.profileId, displayName: $0.displayName)
        }
    }

    private init() {
        for name in [Notification.Name.mainAccountChanged, UserDefaults.didChangeNotification,
                     NSApplication.didBecomeActiveNotification] {
            archiveObservers.append(NotificationCenter.default.addObserver(forName: name,
                object: nil, queue: .main) { [weak self] _ in self?.drainChatArchives() })
        }
        refresh()
    }

    // MARK: - Read

    static let listDidChange = Notification.Name("ProfileManager.listDidChange")

    /// Complete, read-only bridge projection. Unlike refresh(), this does not
    /// persist names or drain the chat archive journal.
    static func readProfiles() -> [PhiBrowserProfile]? {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return nil }
        let raw = bridge.listProfiles()
        let decoded = raw.compactMap(Self.decode(_:))
        guard !decoded.isEmpty, decoded.count == raw.count else { return nil }
        return decoded
    }

    /// Pulls the latest profile list from the bridge. Synchronous and
    /// cheap (Chromium-side just reads from in-memory ProfileAttributesStorage).
    /// Safe to call repeatedly on the main thread.
    @discardableResult
    func refresh() -> Bool {
        // An incomplete bridge response must not look like Profile deletion.
        guard let decodedProfiles = Self.readProfiles() else { return false }
        #if !PHI_OSS_BUILD
        let firstComplete = !isProfileListEnumerated
        #endif
        isProfileListEnumerated = true
        let identityChanged = Set(profiles.map(\.profileId)) != Set(decodedProfiles.map(\.profileId))
        profiles = decodedProfiles
        if identityChanged {
            NotificationCenter.default.post(name: Self.listDidChange, object: self)
        }
        #if PHI_OSS_BUILD
        persistDisplayNamesToLocalStore(decodedProfiles)
        #else
        // The data core's integration branch: the store follows the device
        // when the list is first complete and whenever its set changes (ABI
        // 1.36). The legacy Profile rows are no longer written here (step R6):
        // the backup export writes the names that its archive needs itself,
        // right before it zips the data folder.
        if firstComplete || identityChanged {
            Self.followNativeProfilesInStore(reason: firstComplete ? "list ready" : "list changed")
        }
        #endif
        drainChatArchives()
        return true
    }

    /// The sync Profile loader's periodic recheck (docs/sync.md, "Profile loading"):
    /// the same bridge read as `refresh()`, but `profiles` is assigned only when the
    /// decoded list differs (a Profile loading or unloading is the change it exists to
    /// see), and none of `refresh()`'s side effects run. An unchanged list publishes
    /// nothing, so observing views do not re-evaluate every recheck.
    func refreshIfChanged() {
        guard let decodedProfiles = Self.readProfiles() else { return }
        #if !PHI_OSS_BUILD
        let firstComplete = !isProfileListEnumerated
        #endif
        isProfileListEnumerated = true
        guard decodedProfiles != profiles else { return }
        #if !PHI_OSS_BUILD
        let identityChanged = Set(profiles.map(\.profileId)) != Set(decodedProfiles.map(\.profileId))
        #endif
        profiles = decodedProfiles
        #if !PHI_OSS_BUILD
        if firstComplete || identityChanged {
            Self.followNativeProfilesInStore(reason: firstComplete ? "list ready" : "list changed")
        }
        #endif
    }

    /// Convenience lookup — nil if the basename isn't known. Most callers
    /// only need the displayName for UI labelling.
    func profile(for profileId: String) -> PhiBrowserProfile? {
        profiles.first(where: { $0.profileId == profileId })
    }

    /// True when some existing profile already uses `name` (compared
    /// case-insensitively, after trimming). Pass `excluding` while renaming so
    /// a profile isn't flagged as a duplicate of itself. Chromium itself allows
    /// duplicate profile names; this is a Phi-side guard so the create / rename
    /// prompts can keep display names unique — two identically named profiles
    /// are indistinguishable in menus and pickers.
    func displayNameExists(_ name: String, excluding profileId: String? = nil) -> Bool {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        return profiles.contains {
            $0.profileId != profileId &&
            $0.displayName.caseInsensitiveCompare(target) == .orderedSame
        }
    }

    // MARK: - Mutations

    /// Creates a new on-disk profile. Completion fires on the main queue with
    /// the new profileId, or nil on failure (including an empty or duplicate
    /// name). Refreshes the published list before completion fires.
    ///
    /// The native primitive: the app's creators call `addProfile`, which on
    /// the integration branch has the data core ask for this call through its
    /// Profile executors (`DataCoreChromiumProfiles.create`).
    ///
    /// The create prompts grey out their confirm button on a live duplicate
    /// check, but that's UI state — re-check uniqueness here at submit time so a
    /// profile list that went stale (or changed while the prompt was open) can't
    /// slip a duplicate through. `refresh()` first so the check sees the latest.
    ///
    /// Limitation: this is a check-then-act guard, not an authoritative
    /// cross-flight uniqueness constraint — the pending name isn't reserved
    /// during the async bridge create. Several non-modal callers exist today (the
    /// agent fallback profile, the `agentSpace.profiles.create` extension message,
    /// user-data import repair, and the sync layer's per-round account profile
    /// auto-create), so two same-name creates CAN interleave through this window.
    /// The consequence is a DUPLICATE DISPLAY NAME: a Profile's identity is its
    /// account-global uuid, not its name, so an EXISTING mapping is never
    /// corrupted. It is not free, though: `SyncKeyController`'s same-named twin
    /// search (SyncKeyController.swift:604-609) adopts an account uuid onto the
    /// first unmapped local whose display name matches, so two same-named
    /// unmapped locals make that choice arbitrary. What the suffixing callers do
    /// (`uniqueDisplayName`) is best-effort disambiguation, not a uniqueness
    /// guarantee; guaranteeing it would need a pending-name reservation here or
    /// Chromium-side enforcement.
    func createProfile(displayName: String,
                       completion: @escaping (String?) -> Void) {
        refresh()
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        // `excluding:` spelled out, not defaulted: the one-argument
        // `LocalProfileCreating` witness below is `@MainActor` (it witnesses a
        // `@MainActor` requirement), so a bare `displayNameExists(trimmed)` binds
        // to that overload instead and this nonisolated method stops compiling.
        guard !trimmed.isEmpty, !displayNameExists(trimmed, excluding: nil) else {
            completion(nil)
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(nil)
            return
        }
        bridge.createProfile(withDisplayName: trimmed) { [weak self] newId in
            DispatchQueue.main.async {
                self?.refresh()
                // The agent's auto-created fallback profile is not a user
                // action — keep it out of the usage metric.
                if let self, let newId,
                   !PhiPreferences.AgentSpaces.isAgentFallbackProfile(
                       profileId: newId, displayName: trimmed) {
                    PostHogSDK.shared.capture("profile_created", properties: [
                        "total_profiles": self.userAssignableProfiles.count,
                    ])
                }
                completion(newId)
            }
        }
    }

    // Note: mirroring the OOBE iCloud Passwords choice onto newly created
    // profiles is handled Chromium-side (PhiICloudPasswordsExternalLoader),
    // which reads `autoInstallICloudPasswords` through the bridge delegate.
    // The Default profile keeps the Mac-driven OOBE install flow.

    /// One-time backfill for users who completed OOBE before the
    /// `autoInstallICloudPasswords` preference existed. If the choice was never
    /// recorded AND there is exactly one (default) profile whose enabled
    /// extensions already include iCloud Passwords, adopt it as the choice so
    /// new profiles inherit it. Driven by the extensions-loaded signal so the
    /// default profile's extensions are known; idempotent + self-healing.
    func backfillICloudPasswordsPrefIfNeeded(installedExtensionIds: [String]) {
        let pref = PhiPreferences.PasswordManagerSettings.autoInstallICloudPasswords
        guard !pref.isSet else { return }
        refresh()
        guard profiles.count == 1 else { return }
        guard installedExtensionIds.contains(PhiExtensionID.icloudPasswords) else { return }
        pref.save(true)
    }

    /// Schedules a profile for deletion. Completion fires on the main queue
    /// with success/error. Callers MUST refuse the action while any Space is
    /// bound to this profile — `SpaceManager.isProfileInUse` is the
    /// authoritative check, including at action time after a confirmation
    /// modal. There is no backstop below this call: Space bindings are a
    /// Mac-side concept the Chromium bridge knows nothing about, so an
    /// unguarded delete strands the bound Spaces on a nonexistent profile.
    /// The user-data backup rollback flow bypasses the guard deliberately —
    /// it deletes profiles wholesale while restoring a snapshot.
    /// Successful deletion starts best-effort memory cleanup for the original
    /// account. Completion reports Chromium deletion; cleanup failures are logged.
    /// Import rollback disables memory cleanup and conversation archival.
    ///
    /// `sync` other than `.none` also stops the Profile's Chromium sync before the deletion and,
    /// once Chromium has committed it, removes the Profile's rows from the local store. A
    /// `.userAction` deletion of a mapped Profile first persists its intent in the sync deletion
    /// journal and fails without deleting anything when that write fails; the engine then
    /// publishes the tombstone (docs/sync.md, "Profile deletion and rename").
    @MainActor
    func deleteProfile(_ profileId: String,
                       removeMemories: Bool = true,
                       archiveConversations: Bool = true,
                       sync: ProfileDeletionSync = .none,
                       completion: @escaping (Bool, ProfileDeletionFailure?) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(false, .reason("bridge unavailable"))
            return
        }
        let syncState = PhiSpaceSyncState.shared
        let syncUuid: String?
        switch sync {
        case .none:
            syncUuid = nil
        case .userAction:
            do {
                syncUuid = try syncState.beginLocalProfileDeletion(localProfileId: profileId)
            } catch {
                AppLogError("[ProfileManager] could not persist the sync deletion intent")
                completion(false, .sync(error as? PhiProfileDeletionError ?? .intentNotSaved))
                return
            }
        case .remoteTombstone:
            syncUuid = nil
            syncState.withdrawProfileKey?(profileId)
        case .pairingReset:
            // Fail closed: without the mapping lookup this cannot prove the Profile is unmapped.
            guard let lookup = syncState.globalUuidLookup, lookup(profileId) == nil else {
                AppLogError("[ProfileManager] refusing a pairing-reset deletion of a mapped profile")
                completion(false, .reason("The profile is linked to an account profile."))
                return
            }
            syncUuid = nil
        }
        /// Undoes the sync preparation above when the deletion does not happen.
        func cancelSync() {
            switch sync {
            case .none: break
            case .userAction:
                if let syncUuid { syncState.cancelLocalProfileDeletion(syncUuid: syncUuid, localProfileId: profileId) }
            case .remoteTombstone:
                syncState.restoreProfileKey?(profileId)
            case .pairingReset: break
            }
        }
        let memoryService = removeMemories ? try? SiteMemoryService.currentAccount() : nil
        let journal = archiveConversations ? AccountController.shared.account.map(Self.chatArchiveJournal) : nil
        let pending: ProfileChatArchiveJournal.Entry?
        do {
            // Persist before the irreversible browser operation, even with AI off.
            pending = try journal?.prepare(profileId: profileId)
        } catch {
            cancelSync()
            AppLogError("[ProfileChatArchive] could not persist deletion intent")
            completion(false, .reason(NSLocalizedString("profiles.archive.prepareFailed",
                value: "Could not save the conversation recovery record. Please try again.",
                comment: "Profile deletion - Error when the local recovery record could not be saved before deleting a profile")))
            return
        }
        // The account whose sync state and local rows this deletion belongs to. The Chromium
        // deletion is async; if the account changes meanwhile, the bookkeeping below must not land
        // in the new account (the original account's journal entry reconciles it later).
        let account = AccountController.shared.localDataAccount
        bridge.deleteProfile(profileId) { [weak self] success, error in
            DispatchQueue.main.async {
                if let pending, let journal {
                    do { try journal.finish(pending.operationId, deleted: success) }
                    catch { AppLogError("[ProfileChatArchive] could not persist deletion result") }
                }
                // On the data core's branch this read also makes the store
                // follow the device after the user's deletion, which is legacy
                // until step R5: the Profile's ID left the list.
                self?.refresh()
                if success, sync != .none, AccountController.shared.localDataAccount !== account {
                    AppLogWarn("[ProfileManager] account changed during profile deletion; leaving the sync record for the original account to reconcile")
                    // Otherwise the original account would read the deletion as still in flight
                    // until a restart and never publish its tombstone.
                    if let syncUuid { syncState.abandonLocalProfileDeletion(syncUuid: syncUuid) }
                } else if success, sync == .pairingReset {
                    // No journal and no key withdrawal to finish: the Profile was never mapped.
                    // Completion waits for the row cleanup, and a failed cleanup fails the deletion,
                    // so the reset can rerun it (the Chromium Profile is already gone by then).
                    Task { @MainActor in
                        if removeMemories { Self.removeProfileMemories(profileId, using: memoryService) }
                        guard let account else {
                            completion(false, .reason("The account changed during the profile deletion."))
                            return
                        }
                        do {
                            try await account.localStorage.pinStore.performThrowing(
                                .profileRemovedForPairingReset(profileId: profileId))
                            completion(true, nil)
                        } catch {
                            AppLogError("[ProfileManager] could not remove the deleted profile's local rows")
                            completion(false, .reason("The profile's local data could not be removed."))
                        }
                    }
                    return
                } else if success, sync != .none {
                    Task { @MainActor in
                        if let account {
                            await Self.removeLocalRows(ofDeletedProfile: profileId, account: account,
                                                       alsoHiddenSyncUuids: [])
                        }
                        if let syncUuid {
                            syncState.recordLocalProfileDeletion(syncUuid: syncUuid, localProfileId: profileId)
                        } else {
                            syncState.finishProfileKeyWithdrawal?(profileId)
                        }
                    }
                } else if !success {
                    cancelSync()
                }
                if success, removeMemories { Self.removeProfileMemories(profileId, using: memoryService) }
                completion(success, success ? nil : .reason(error))
            }
        }
    }

    /// Best-effort memory cleanup after a successful deletion.
    private static func removeProfileMemories(_ profileId: String, using memoryService: SiteMemoryService?) {
        guard let memoryService else {
            AppLogWarn("[ProfileManager] Skipped memory cleanup for deleted profile \(profileId): account unavailable")
            return
        }
        Task {
            do {
                _ = try await memoryService.removeProfileMemories(profileID: profileId)
            } catch {
                AppLogWarn("[ProfileManager] Failed to remove memory for deleted profile \(profileId): \(error)")
            }
        }
    }

    /// Removes what a deleted Profile leaves in the local store (docs/sync.md, "Profile deletion
    /// and rename"): the Spaces still bound to it that a remote deletion soft-deleted (hidden),
    /// with their content -- they are account-deleted already, and once the sync table is reset
    /// nothing would hide them any more -- then its Profile-scoped pinned rows and `ProfileModel`
    /// row. Best effort and idempotent: the sync engine runs it again after a crash.
    /// `alsoHiddenSyncUuids`: Spaces hidden in the pull page being landed, whose table is written
    /// only after this runs (empty for a user's deletion).
    @MainActor
    static func removeLocalRows(ofDeletedProfile profileId: String, account: Account,
                                alsoHiddenSyncUuids: Set<String>) async {
        // The store's Spaces (the core's on this branch, which holds no hidden Space in its strip).
        let bound = SpaceManager.shared.storeSpaces(of: account).filter { $0.profileId == profileId }.map(\.spaceId)
        let hidden = PhiSpaceSyncState.shared.remotelyDeletedSpaceIds(
            among: bound, alsoHiddenSyncUuids: alsoHiddenSyncUuids).sorted()
        do {
            try await account.localStorage.pinStore.performThrowing(
                .profileDeleted(profileId: profileId, hiddenSpaceIds: hidden))
            for spaceId in hidden { SpaceManager.shared.clearThemeRecords(forSpaceId: spaceId) }
        } catch {
            AppLogWarn("[ProfileManager] could not remove the deleted profile's local rows")
        }
    }

    private static func chatArchiveJournal(_ account: Account) -> ProfileChatArchiveJournal {
        ProfileChatArchiveJournal(fileURL: account.userDataStorage
            .appendingPathComponent("chat-profile-archive", isDirectory: true)
            .appendingPathComponent("pending.json"))
    }

    /// Delivery is gated by AI availability and the original account. It never
    /// launches Sentinel or enables AI. Only one bounded request is in flight.
    private func drainChatArchives() {
        archiveTimer?.invalidate()
        archiveTimer = nil
        guard ProfileChatArchiveJournal.deliveryAllowed(
                aiEnabled: PhiPreferences.AISettings.phiAIEnabled.loadValue(),
                authenticated: AccountController.shared.account != nil),
              let account = AccountController.shared.account,
              !archiveInFlight,
              let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        let journal = Self.chatArchiveJournal(account)
        let raw = bridge.listProfiles()
        let decoded = raw.compactMap(Self.decode(_:))
        guard !decoded.isEmpty, decoded.count == raw.count else { return }
        let ready: [ProfileChatArchiveJournal.Entry]
        do { ready = try journal.ready(existingProfileIds: Set(decoded.map(\.profileId))) }
        catch {
            AppLogError("[ProfileChatArchive] could not read pending operations")
            return
        }
        guard let entry = ready.first else { return }
        let remaining = nextArchiveAttempt - ProcessInfo.processInfo.systemUptime
        if remaining > 0 {
            archiveTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
                self?.drainChatArchives()
            }
            return
        }
        archiveInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await APIClient.shared.archiveProfileConversations(profileId: entry.profileId,
                    operationId: entry.operationId, expectedUserID: account.userID)
                try journal.finish(entry.operationId, deleted: false)
                self.nextArchiveAttempt = 0
            } catch {
                AppLogWarn("[ProfileChatArchive] delivery deferred; will retry while AI is enabled")
                self.nextArchiveAttempt = ProcessInfo.processInfo.systemUptime + 30
            }
            self.archiveInFlight = false
            self.drainChatArchives()
        }
    }

    /// Renames a profile's display name. Completion fires on the main queue with
    /// success/error (failing on an empty or duplicate name). Refreshes the
    /// published list before completion fires so subscribers observe the new name.
    ///
    /// Same submit-time guard as `createProfile`: the rename prompt greys out its
    /// confirm button live, but re-check uniqueness here so a stale list can't
    /// commit a duplicate.
    ///
    /// The native primitive: the user's rename goes through `renameLocalProfile`.
    func renameProfile(_ profileId: String,
                       to displayName: String,
                       completion: @escaping (Bool, String?) -> Void) {
        refresh()
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !displayNameExists(trimmed, excluding: profileId) else {
            completion(false, nil)
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(false, "bridge unavailable")
            return
        }
        bridge.renameProfile(profileId, toDisplayName: trimmed) { [weak self] success, error in
            DispatchQueue.main.async {
                self?.refresh()
                completion(success, error)
            }
        }
    }

    // MARK: - The app's Profile creation and the user's rename

    /// The one way the app makes a new Profile (docs/phi-data-core.md, "Profiles"):
    /// Settings, the menu, the create-Space panel, the agent's fallback Profile, the
    /// agent API, the browser migration and the backup import. Completion fires on the
    /// main queue with the new profileId, or nil when no Profile was added.
    ///
    /// On the integration branch it is the data core's `AddProfile` work in the bound
    /// account's (or the guest's) store: the core checks the name, has the app make the
    /// native Profile through its executors (`createProfile` above) and writes the
    /// Profile's row. Completion waits for that row, so a Space created for the Profile
    /// next is accepted. Without a mount nothing is made. A creation that the core leaves
    /// open fails here and is taken forward at the next mount
    /// (`AccountDataCore`, `DataCoreProfileWriter.resumeOpenAdditions`). The open-source
    /// build makes the native Profile directly.
    func addProfile(displayName: String, completion: @escaping (String?) -> Void) {
        #if !PHI_OSS_BUILD
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            guard !trimmed.isEmpty else {
                completion(nil)
                return
            }
            guard let writer = SpaceManager.shared.coreProfileWriter() else {
                AppLogWarn("[ProfileManager] no Profile was made: the store is not mounted")
                completion(nil)
                return
            }
            let outcome = await writer.add(name: trimmed)
            AppLogInfo("[ProfileManager] new Profile through the core: \(outcome.logDescription)")
            guard case .added(let profileId, _) = outcome else {
                completion(nil)
                return
            }
            self.refresh()
            completion(profileId)
        }
        #else
        createProfile(displayName: displayName, completion: completion)
        #endif
    }

    /// The user's rename of a Profile (Settings, the agent API), with the completion of
    /// `renameProfile`: success, or a reason the caller shows (nil for a name that is
    /// empty or that another Profile has, as before).
    ///
    /// On the integration branch it is the data core's `RenameLocalProfile` work in the
    /// bound account's (or the guest's) store, for every native Profile: the core follows
    /// the device's native list, observes the Profile, checks the name and has the app
    /// rename it through its executors (`renameProfile` above). A Profile that the store
    /// does not hold yet (made outside the core and not followed since) is not renamed
    /// until the store follows the device. Without a mount nothing is renamed. The
    /// open-source build renames natively.
    func renameLocalProfile(_ profileId: String,
                            to displayName: String,
                            completion: @escaping (Bool, String?) -> Void) {
        #if !PHI_OSS_BUILD
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            guard !trimmed.isEmpty else {
                completion(false, nil)
                return
            }
            guard let writer = SpaceManager.shared.coreProfileWriter() else {
                AppLogWarn("[ProfileManager] no Profile was renamed: the store is not mounted")
                completion(false, Self.renameNotNowText)
                return
            }
            let outcome = await writer.rename(profile: profileId, to: trimmed)
            AppLogInfo("[ProfileManager] rename of Profile \(profileId) through the core: \(outcome.logDescription)")
            switch outcome {
            case .renamed, .unchanged:
                self.refresh()
                completion(true, nil)
            case .nameTaken:
                completion(false, nil)
            case .open:
                self.refresh()
                completion(false, Self.renameUnconfirmedText)
            case .notRenamed, .unavailable:
                self.refresh()
                completion(false, Self.renameNotNowText)
            }
        }
        #else
        renameProfile(profileId, to: displayName, completion: completion)
        #endif
    }

    #if !PHI_OSS_BUILD
    private static var renameNotNowText: String {
        NSLocalizedString("profiles.rename.failure.notNow",
            value: "The profile can't be renamed right now. Please try again.",
            comment: "Profile rename - Error reason when the rename was not carried out and nothing changed")
    }

    private static var renameUnconfirmedText: String {
        NSLocalizedString("profiles.rename.failure.unconfirmed",
            value: "The new name couldn't be confirmed. Phi finishes the rename the next time it opens your data.",
            comment: "Profile rename - Error reason when the rename may have started and is completed automatically later")
    }
    #endif

    #if !PHI_OSS_BUILD
    /// The bound store follows the device's native Profiles now
    /// (`AccountDataCore.followNativeProfiles`), on the main queue.
    private static func followNativeProfilesInStore(reason: String) {
        let follow: () -> Void = {
            MainActor.assumeIsolated {
                _ = AccountController.shared.localDataAccount?.dataCore.followNativeProfiles(reason: reason)
            }
        }
        if Thread.isMainThread { follow() } else { DispatchQueue.main.async(execute: follow) }
    }
    #endif

    private func persistDisplayNamesToLocalStore(_ profiles: [PhiBrowserProfile]) {
        var displayNamesByProfileId: [String: String] = [:]
        for profile in profiles {
            displayNamesByProfileId[profile.profileId] = profile.displayName
        }
        Task { @MainActor in
            AccountController.shared.localDataAccount?.localStorage
                .upsertProfileDisplayNames(displayNamesByProfileId)
        }
    }

    // MARK: - Per-profile settings

    /// Lists a profile's search engines (default-search-provider candidates).
    /// Completion fires on the main queue; empty on failure. May load the
    /// profile first, so the callback can be delayed for an off profile.
    func searchEngines(forProfile profileId: String,
                       completion: @escaping ([SearchEngineInfo]) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion([])
            return
        }
        bridge.listSearchEngines(profileId) { raw in
            DispatchQueue.main.async {
                completion((raw ?? []).compactMap(Self.decodeEngine(_:)))
            }
        }
    }

    /// Sets a profile's default search engine (by sync GUID). Completion fires
    /// on the main queue with success/error.
    func setDefaultSearchEngine(_ engineId: String,
                                forProfile profileId: String,
                                completion: @escaping (Bool, String?) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(false, "bridge unavailable")
            return
        }
        bridge.setDefaultSearchEngine(profileId, engineId: engineId) { success, error in
            DispatchQueue.main.async { completion(success, error) }
        }
    }

    /// Reads a profile's default download directory. Completion fires on the
    /// main queue; nil on failure.
    func downloadLocation(forProfile profileId: String,
                          completion: @escaping (String?) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(nil)
            return
        }
        bridge.getDownloadLocation(profileId) { path in
            DispatchQueue.main.async { completion(path) }
        }
    }

    /// Sets a profile's default download directory. Completion fires on the main
    /// queue with success/error.
    func setDownloadLocation(_ path: String,
                             forProfile profileId: String,
                             completion: @escaping (Bool, String?) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(false, "bridge unavailable")
            return
        }
        bridge.setDownloadLocation(profileId, path: path) { success, error in
            DispatchQueue.main.async { completion(success, error) }
        }
    }

    /// Opens one of a profile's data/settings pages ("privacy", "passwords",
    /// "payments", "notifications", "clearBrowserData") in a browser window for
    /// that profile. Completion fires on the main queue with success/error.
    func openDataPage(_ page: String,
                      forProfile profileId: String,
                      completion: @escaping (Bool, String?) -> Void = { _, _ in }) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(false, "bridge unavailable")
            return
        }
        bridge.openProfileDataPage(profileId, page: page) { success, error in
            DispatchQueue.main.async { completion(success, error) }
        }
    }

    /// Lists a profile's installed extensions. Completion fires on the main
    /// queue; empty on failure. May load the profile first, so the callback
    /// can be delayed for an off profile.
    func extensions(forProfile profileId: String,
                    completion: @escaping ([ProfileExtensionInfo]) -> Void) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion([])
            return
        }
        bridge.listProfileExtensions(profileId) { raw in
            DispatchQueue.main.async {
                completion((raw ?? []).compactMap(Self.decodeExtension(_:)))
            }
        }
    }

    /// Installs Chrome Web Store extensions into a profile, loading the
    /// profile first — the bridge's profile-scoped install requires it in
    /// memory. Fire-and-forget: install progress surfaces through the
    /// profile's extension registry, so callers observe completion by
    /// re-querying `extensions(forProfile:)`.
    func installExtensions(_ extensionIds: [String],
                           forProfile profileId: String) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        bridge.ensureProfileLoaded(profileId) { success in
            guard success else { return }
            bridge.installExtensions(withIds: extensionIds, profileId: profileId)
        }
    }

    // MARK: - Wire decoding

    private static func decode(_ dict: [String: Any]) -> PhiBrowserProfile? {
        guard let id = dict["profileId"] as? String,
              let name = dict["displayName"] as? String else {
            return nil
        }
        let loaded = (dict["isLoaded"] as? NSNumber)?.boolValue ?? false
        let inUse = (dict["isInUse"] as? NSNumber)?.boolValue ?? false
        return PhiBrowserProfile(
            profileId: id,
            displayName: name,
            isLoaded: loaded,
            isInUse: inUse
        )
    }

    private static func decodeEngine(_ dict: [String: Any]) -> SearchEngineInfo? {
        guard let id = dict["id"] as? String,
              let name = dict["name"] as? String else {
            return nil
        }
        let keyword = dict["keyword"] as? String ?? ""
        let isDefault = (dict["isDefault"] as? NSNumber)?.boolValue ?? false
        return SearchEngineInfo(id: id, name: name, keyword: keyword, isDefault: isDefault)
    }

    private static func decodeExtension(_ dict: [String: Any]) -> ProfileExtensionInfo? {
        guard let id = dict["id"] as? String,
              let name = dict["name"] as? String else {
            return nil
        }
        let enabled = (dict["enabled"] as? NSNumber)?.boolValue ?? false
        // Same data-URL wire format as the window-scoped extension list, so
        // reuse its decoder (pre-baked reps up to 32 pt cover this row's 20 pt).
        let icon = (dict["icon"] as? String).flatMap(Extension.imageFromBase64(_:))
        return ProfileExtensionInfo(id: id, name: name, enabled: enabled, icon: icon)
    }
}

/// §3.6's injection point into the key layer: `SyncKeyController` creates local
/// Chromium profiles for account profiles that have no counterpart on this Mac,
/// and reaches the bridge only through these three members.
extension ProfileManager: LocalProfileCreating {
    /// Never the whole `profiles` list: the agent fallback profile is in that one
    /// and must never be handed to the account. Refreshed on every read for the
    /// same reason as the key layer's `localProfilesProvider`: the cache fills
    /// only through `refresh()`, and the twin search in §3.6 must not run against
    /// a list that no UI has populated yet, or it creates a duplicate of a profile
    /// this Mac already has.
    var userAssignableProfileIds: [(profileId: String, displayName: String)] {
        refresh()
        return userAssignableProfiles.map { ($0.profileId, $0.displayName) }
    }

    /// The key layer only ever asks the unqualified question; `excluding:` is the
    /// rename prompt's parameter and has no meaning here.
    func displayNameExists(_ name: String) -> Bool {
        displayNameExists(name, excluding: nil)
    }

    /// `createProfile`'s completion, as an `await`. The completion fires on the
    /// main queue after `refresh()`, so the published list is already current.
    func createProfile(displayName: String) async -> String? {
        await withCheckedContinuation { continuation in
            createProfile(displayName: displayName) { continuation.resume(returning: $0) }
        }
    }
}
