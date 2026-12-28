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
    /// Another device deleted the Profile of the account: the core's round asks the app to delete
    /// it here (docs/phi-data-core.md, "The user's deletion of a Profile (R5)"). Nothing is
    /// recorded or published by the app.
    case remoteTombstone
}

/// Why `ProfileManager.deleteProfile` failed.
enum ProfileDeletionFailure: Error {
    /// A reason from the bridge or the chat-archive journal, shown as-is; nil when none was given.
    case reason(String?)

    /// The reason text, for callers that only log it.
    var reasonText: String? {
        switch self {
        case .reason(let text): return text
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

    /// Profiles a user picker should offer: every shown profile except those
    /// that belong to agents — the dedicated agent profile
    /// (`AgentSpaceManager.ensureAgentProfile`) and agent-only profiles an
    /// agent created (`PhiPreferences.AgentSpaces.agentOnlyProfileIds`). The
    /// one list every user-facing profile list and picker draws from;
    /// `profiles` itself is for agents and internal bookkeeping. On the data
    /// core's branch the same rule marks a Profile device-only for the core
    /// (`DataCoreChromiumProfiles.deviceOnly`).
    var userAssignableProfiles: [PhiBrowserProfile] {
        Self.userAssignableProfiles(in: shownProfiles)
    }

    static func userAssignableProfiles(
        in profiles: [PhiBrowserProfile],
        agentOnly: Set<String> = PhiPreferences.AgentSpaces.agentOnlyProfileIds
    ) -> [PhiBrowserProfile] {
        let reservedName = PhiPreferences.AgentSpaces.agentFallbackProfileName
        return profiles.filter {
            $0.displayName != reservedName && !agentOnly.contains($0.profileId)
        }
    }

    /// The profiles `userAssignableProfiles` leaves out: the dedicated agent
    /// profile and agent-only profiles. Only for surfaces that reveal them on
    /// the user's request (Settings ▸ Profiles ▸ "Show agent profiles").
    var agentProfiles: [PhiBrowserProfile] {
        let userIds = Set(userAssignableProfiles.map(\.profileId))
        return shownProfiles.filter { !userIds.contains($0.profileId) }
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
        let firstComplete = !isProfileListEnumerated
        isProfileListEnumerated = true
        let identityChanged = Set(profiles.map(\.profileId)) != Set(decodedProfiles.map(\.profileId))
        profiles = decodedProfiles
        if identityChanged {
            NotificationCenter.default.post(name: Self.listDidChange, object: self)
        }
        // The data core: the store follows the device
        // when the list is first complete and whenever its set changes (ABI
        // 1.36). The legacy Profile rows are no longer written here (step R6):
        // the backup export writes the names that its archive needs itself,
        // right before it zips the data folder.
        if firstComplete || identityChanged {
            Self.followNativeProfilesInStore(reason: firstComplete ? "list ready" : "list changed")
        }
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
        let firstComplete = !isProfileListEnumerated
        isProfileListEnumerated = true
        guard decodedProfiles != profiles else { return }
        let identityChanged = Set(profiles.map(\.profileId)) != Set(decodedProfiles.map(\.profileId))
        profiles = decodedProfiles
        if firstComplete || identityChanged {
            Self.followNativeProfilesInStore(reason: firstComplete ? "list ready" : "list changed")
        }
    }

    /// Convenience lookup — nil if the basename isn't known. Most callers
    /// only need the displayName for UI labelling.
    func profile(for profileId: String) -> PhiBrowserProfile? {
        profiles.first(where: { $0.profileId == profileId })
    }

    /// True when some user-visible profile already uses `name` (compared
    /// case-insensitively, after trimming), or — for a user name — `name` is
    /// the dedicated agent profile's reserved name. Pass `excluding` while renaming so a profile
    /// isn't flagged as a duplicate of itself. Chromium itself allows
    /// duplicate profile names; this is a Phi-side guard so the create / rename
    /// prompts can keep display names unique — two identically named profiles
    /// are indistinguishable in menus and pickers. Agent profiles are hidden
    /// from the user, so they never make a user's name a duplicate;
    /// `includingAgentProfiles` is for an agent creating its own profile.
    func displayNameExists(_ name: String, excluding profileId: String? = nil,
                           includingAgentProfiles: Bool = false) -> Bool {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        // A user profile must not take the dedicated agent profile's reserved
        // name (it would be hidden as that profile). Agent creates may: that is
        // how `AgentSpaceManager.ensureAgentProfile` creates it.
        if !includingAgentProfiles,
           target.caseInsensitiveCompare(PhiPreferences.AgentSpaces.agentFallbackProfileName) == .orderedSame {
            return true
        }
        // The complete native list, not `shownProfiles`: a Profile that the
        // core holds as unavailable still takes its name (data core's branch).
        let candidates = includingAgentProfiles ? profiles : Self.userAssignableProfiles(in: profiles)
        return candidates.contains {
            $0.profileId != profileId &&
            $0.displayName.caseInsensitiveCompare(target) == .orderedSame
        }
    }

    // MARK: - Mutations

    /// Creates a new on-disk profile. Completion fires on the main queue with
    /// the new profileId, or nil on failure (including an empty or duplicate
    /// name). Refreshes the published list before completion fires.
    ///
    /// The native primitive: the app's creators call `addProfile`, which in
    /// every build has the data core ask for this call through its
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
    ///
    /// `agentOnly: true` creates a profile that belongs to agents: it is
    /// recorded in `PhiPreferences.AgentSpaces.agentOnlyProfileIds` before
    /// completion fires, so it never appears in a user-facing list, and its
    /// name must be unique among agent profiles too.
    func createProfile(displayName: String,
                       agentOnly: Bool = false,
                       completion: @escaping (String?) -> Void) {
        refresh()
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !displayNameExists(trimmed, excluding: nil, includingAgentProfiles: agentOnly) else {
            completion(nil)
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            completion(nil)
            return
        }
        bridge.createProfile(withDisplayName: trimmed) { [weak self] newId in
            DispatchQueue.main.async {
                // Marked before the refresh publishes the new list, so no
                // observer ever sees an agent profile as a user one.
                if agentOnly, let newId {
                    PhiPreferences.AgentSpaces.markAgentOnlyProfile(newId)
                }
                self?.refresh()
                // An agent's profile is not a user action — keep it out of the
                // usage metric.
                if let self, let newId,
                   !PhiPreferences.AgentSpaces.isAgentProfile(
                       profileId: newId, displayName: trimmed) {
                    PostHogSDK.shared.capture("profile_created", properties: [
                        "total_profiles": self.userAssignableProfiles.count,
                    ])
                }
                completion(newId)
            }
        }
    }

    /// Changes whether an existing profile belongs to agents, preserving its
    /// browser data. Repeating a successful conversion is safe. Answers nil,
    /// or the refusal that Settings and the agents read.
    ///
    /// To an agent profile: after the app's own checks, the data core makes
    /// the Profile device-only (core ABI 1.71, `MakeProfileDeviceOnly`;
    /// docs/phi-data-core.md, "Device-only Profiles"), then the app writes its
    /// agent mark, then the store follows the native list. A Profile that is
    /// in the account leaves it only when `removingFromAccount` is set, which
    /// Settings passes after the user confirmed: the account Profile is then
    /// tombstoned, so the user's other synced devices delete their copy,
    /// while this Mac keeps it as an agent profile (PHI-2627). Without it
    /// such a profile is refused with `profile_synced`; agents never pass it.
    /// Without a mounted store it is refused with `profile_syncing`, since a
    /// mark that the store does not follow could hide a Profile that stays in
    /// the account.
    ///
    /// To a user profile: the agent mark is dropped and the store follows the
    /// native list without it, so the profile enters the account as a new
    /// account Profile by the core's rules. Refused with `profile_syncing`
    /// while the store still sends the tombstone of the account Profile that
    /// the profile left (`ProfileRow.leaving_account`).
    @MainActor
    func setProfileAgentOnly(_ profileId: String, agentOnly: Bool,
                             removingFromAccount: Bool = false) async -> String? {
        guard refresh(), let profile = profile(for: profileId) else { return "unknown_profile" }
        let wasAgentOnly = PhiPreferences.AgentSpaces.isAgentProfile(
            profileId: profileId, displayName: profile.displayName)
        guard wasAgentOnly != agentOnly else { return nil }
        guard profileId != LocalStore.defaultProfileId else { return "default_profile" }
        guard !isConversionBlockedOnHost(profileId) else { return "profile_in_use" }
        let dataCore = AccountController.shared.localDataAccount?.dataCore
        if agentOnly {
            guard let dataCore else { return DataCoreProfileConversion.Refusal.profileSyncing.rawValue }
            let result = await dataCore.makeProfileDeviceOnly(profileId, removeFromAccount: removingFromAccount) {
                await MainActor.run { PhiPreferences.AgentSpaces.markAgentOnlyProfile(profileId) }
            }
            if case .refused(let refusal) = result { return refusal.rawValue }
        } else {
            // User profiles need a unique name, including when reclaiming the
            // dedicated profile whose reserved name identifies it as agent-only.
            guard !displayNameExists(profile.displayName, excluding: profileId) else {
                return "invalid_or_duplicate_name"
            }
            if let refusal = DataCoreProfileConversion.backToUserRefusal(dataCore?.profileRow(profileId)) {
                return refusal.rawValue
            }
            PhiPreferences.AgentSpaces.forgetAgentOnlyProfile(profileId)
        }
        // Republish so subscribers re-evaluate the user's profiles even though
        // the underlying Chromium profile identities are unchanged, and let the
        // store follow the list with the changed device-only mark.
        let currentProfiles = profiles
        profiles = currentProfiles
        NotificationCenter.default.post(name: Self.listDidChange, object: self)
        Self.followNativeProfilesInStore(reason: "agent profile conversion")
        return nil
    }

    /// The app's own checks of a conversion, before the core's: a Space of
    /// the Profile, the user's deletion of the Profile under way, or an agent
    /// window of the Profile.
    @MainActor
    private func isConversionBlockedOnHost(_ profileId: String) -> Bool {
        SpaceManager.shared.isProfileInUse(profileId)
            || ProfileDeletionFlow.isBeingDeleted(profileId)
            || AgentSpaceManager.shared.shadowWindowsByTaskId.values.contains(where: { $0.profileId == profileId })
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
    /// `.remoteTombstone`, once Chromium has committed the deletion, also removes the Profile's
    /// rows from the local store (`removeLocalRows`).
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
        let memoryService = removeMemories ? try? SiteMemoryService.currentAccount() : nil
        let journal = archiveConversations ? AccountController.shared.account.map(Self.chatArchiveJournal) : nil
        let pending: ProfileChatArchiveJournal.Entry?
        do {
            // Persist before the irreversible browser operation, even with AI off.
            pending = try journal?.prepare(profileId: profileId)
        } catch {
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
                if success { PhiPreferences.AgentSpaces.forgetAgentOnlyProfile(profileId) }
                self?.refresh()
                if success, let account {
                    Task {
                        do {
                            try await account.localStorage.deleteTabArchiveData(profileId: profileId)
                            NotificationCenter.default.post(name: LocalStore.tabArchiveChanged, object: account.localStorage)
                        } catch { AppLogWarn("[TabArchive] profile deletion cleanup failed") }
                    }
                }
                if success, sync != .none, AccountController.shared.localDataAccount !== account {
                    AppLogWarn("[ProfileManager] account changed during profile deletion; leaving the local rows to the original account")
                } else if success, sync != .none {
                    Task { @MainActor in
                        if let account {
                            await Self.removeLocalRows(ofDeletedProfile: profileId, account: account)
                        }
                    }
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

    /// Removes what a deleted Profile leaves in the local store: its Profile-scoped pinned rows
    /// and `ProfileModel` row. Best effort. The core's strip holds no Space that another device
    /// deleted, so no hidden Space is removed with it.
    @MainActor
    static func removeLocalRows(ofDeletedProfile profileId: String, account: Account) async {
        do {
            try await account.localStorage.pinStore.performThrowing(
                .profileDeleted(profileId: profileId, hiddenSpaceIds: []))
        } catch {
            AppLogWarn("[ProfileManager] could not remove the deleted profile's local rows")
        }
    }

    /// An import of a backup leaves it out by its directory's name
    /// (`DataCoreBackupArchive`).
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
        // An agent profile's name must stay unique among agent profiles too,
        // the same rule `createProfile(agentOnly:)` applies.
        let isAgentOnly = PhiPreferences.AgentSpaces.agentOnlyProfileIds.contains(profileId)
        guard !trimmed.isEmpty,
              !displayNameExists(trimmed, excluding: profileId,
                                 includingAgentProfiles: isAgentOnly) else {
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
    /// In every build it is the data core's `AddProfile` work in the bound
    /// account's (or the guest's) store: the core checks the name, has the app make the
    /// native Profile through its executors (`createProfile` above) and writes the
    /// Profile's row. Completion waits for that row, so a Space created for the Profile
    /// next is accepted. Without a mount nothing is made. A creation that the core leaves
    /// open fails here and is taken forward at the next mount
    /// (`AccountDataCore`, `DataCoreProfileWriter.resumeOpenAdditions`).
    func addProfile(displayName: String, completion: @escaping (String?) -> Void) {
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
    }

    /// The user's rename of a Profile (Settings, the agent API), with the completion of
    /// `renameProfile`: success, or a reason the caller shows (nil for a name that is
    /// empty or that another Profile has, as before).
    ///
    /// In every build it is the data core's `RenameLocalProfile` work in the bound
    /// account's (or the guest's) store, for every native Profile: the core follows the
    /// device's native list (so a Profile that the store does not hold yet is taken in
    /// first), observes the Profile, checks the name and has the app rename it through
    /// its executors (`renameProfile` above). Without a mount nothing is renamed.
    func renameLocalProfile(_ profileId: String,
                            to displayName: String,
                            completion: @escaping (Bool, String?) -> Void) {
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
    }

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
