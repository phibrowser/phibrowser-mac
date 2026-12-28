// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The app's native Profiles for the Profile executors (`DataCoreProfiles`):
/// `ProfileManager` and the Chromium bridge, as the legacy code uses them.
/// It holds no rule of its own; the executors hold them and are tested
/// without the app.
struct DataCoreChromiumProfiles: DataCoreProfileBridge {
    /// The account of the mount: `importing` reads the Spaces of its legacy
    /// store, as the legacy engine does for a Profile that another device
    /// deleted.
    let accountID: String

    /// Chromium's user data directory. It holds the native Profiles' own
    /// directories, `Local State` and the app's `Phi/` subtree; clear-data,
    /// account deletion and a restore treat it as one unit.
    private static var userDataDirectory: URL {
        DataCoreTestIsolation.userDataDirectory(
            URL(fileURLWithPath: FileSystemUtils.applicationSupportDirctory(), isDirectory: true))
    }

    /// The record of this device: one owner for every account's mount.
    static let record = DataCoreProfileRecord(
        fileURL: userDataDirectory.appendingPathComponent(DataCoreProfileRecord.fileName),
        log: { AppLogError("[PhiDataCore] \($0)") })

    /// Finishes at the native Profiles what an import of a backup left to do,
    /// before a store mounts (docs/phi-data-core.md, "Native Profiles").
    static let restored = DataCoreSharedWork {
        try await DataCoreRestoredProfiles.finish(
            in: URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(), isDirectory: true),
            // No account: only the native list, an identity and the renames.
            record: record, bridge: DataCoreChromiumProfiles(accountID: ""),
            note: { AppLogInfo("[PhiDataCore] \($0)") })
    }

    func profiles() async -> [DataCoreNativeProfile]? {
        await MainActor.run {
            ProfileManager.readProfiles()?.map(Self.native)
        }
    }

    /// The app's rule for a native Profile that it keeps on this device only
    /// (core ABI 1.63, `NativeProfile.device_only`; docs/phi-data-core.md,
    /// "Device-only Profiles"). It is the one place that decides the mark for
    /// every list that the app gives the core.
    ///
    /// It is every Profile that belongs to agents, by the rule that hides it
    /// from every user-facing list (`PhiPreferences.AgentSpaces.isAgentProfile`,
    /// the filter of `ProfileManager.userAssignableProfiles`: the reserved
    /// name, or an ID of `PhiAgentOnlyProfileIds`, which holds
    /// `PhiAgentFallbackProfileId`), so that what the user does not see is what
    /// stays on the device. Since the merge of the Mac development line at
    /// `d19373f7` (agent-only Profiles, PHI-2264); before it, the agent's
    /// fallback Profile only. `Default` is never marked.
    static func deviceOnly(id: String, name: String) -> Bool {
        DataCoreNativeProfile.isDeviceOnly(id: id, name: name) {
            PhiPreferences.AgentSpaces.isAgentProfile(profileId: $0, displayName: $1)
        }
    }

    /// A Chromium Profile as an entry of a list that the core is given, with
    /// its device-only mark: the native list of the executors and the first
    /// rows (`SpaceManager.ensureDataCoreFirstRowsIfReady`).
    static func native(_ profile: PhiBrowserProfile) -> DataCoreNativeProfile {
        DataCoreNativeProfile(id: profile.profileId, name: profile.displayName,
                              deviceOnly: deviceOnly(id: profile.profileId, name: profile.displayName))
    }

    /// Reads the identity of the Profile's directory under Chromium's user
    /// data directory (AGENTS.md, "Phi data core"). Nothing is written there.
    func identity(of basename: String) async -> DataCoreDirectoryIdentity? {
        guard !basename.isEmpty, !basename.contains("/"), basename != ".", basename != ".." else {
            return nil
        }
        return DataCoreDirectoryIdentity.read(
            Self.userDataDirectory.appendingPathComponent(basename, isDirectory: true))
    }

    func importing(_ basename: String) async -> Bool? {
        let accountID = accountID
        return await MainActor.run { () -> Bool? in
            guard let account = AccountController.shared.localDataAccount,
                  account.userID == accountID else { return nil }
            // The store's Spaces: the core's (docs/phi-data-core.md, "The Spaces family").
            return SpaceManager.shared.storeSpaces(of: account).contains {
                $0.profileId == basename
                    && !SpaceManager.isIncognitoSpaceId($0.spaceId)
                    && ImportTargetLock.shared.isImporting(into: $0.spaceId)
            }
        }
    }

    /// An agent task in a Space of the Profile, the check of the replace's
    /// duties (`DataCoreAppReplaceHost.agentTaskRuns`): every task of
    /// `AgentSpaceManager`, running or persistent, whose Space belongs to the
    /// Profile.
    func agent(_ basename: String) async -> Bool? {
        await DataCoreAppReplaceHost(accountID: accountID).agentTaskRuns(spaces: [], profiles: [basename])
    }

    /// The Space manager is bound to the mount's account: the bind is what
    /// mounts an account's store and what closes another user's, for the
    /// guest as for a signed-in account, so a mount that is no longer bound
    /// is one that the app left.
    func isCurrent() async -> Bool {
        let accountID = accountID
        return await MainActor.run { SpaceManager.shared.isBound(toAccountID: accountID) }
    }

    func create(name: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                ProfileManager.shared.createProfile(displayName: name) { continuation.resume(returning: $0) }
            }
        }
    }

    func rename(_ basename: String, to name: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                ProfileManager.shared.renameProfile(basename, to: name) { success, _ in
                    continuation.resume(returning: success)
                }
            }
        }
    }

    /// The legacy engine's deletion of a Profile that another device
    /// deleted, with its reason, so that what the app removes with the
    /// Profile is unchanged (open point 37 of the core's M5 plan).
    func delete(_ basename: String) async -> Bool {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                ProfileManager.shared.deleteProfile(basename, sync: .remoteTombstone) { success, _ in
                    continuation.resume(returning: success)
                }
            }
        }
    }
}
