// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The app's windows for the Space effects (`DataCoreSpaceEffects`): the
/// Space manager, as the local deletion and the legacy engine's remote hide
/// use it. It holds no rule of its own.
struct DataCoreAppSpaceWindows: DataCoreSpaceWindows {
    /// The account of the mount.
    let accountID: String

    func isCurrent() async -> Bool {
        let accountID = accountID
        return await MainActor.run {
            AccountController.shared.account?.userID == accountID
                && SpaceManager.shared.isBound(toAccountID: accountID)
        }
    }

    /// An import into a Space of the bound account (`ImportTargetLock`).
    func importing() async -> Bool? {
        let accountID = accountID
        return await MainActor.run { () -> Bool? in
            let manager = SpaceManager.shared
            guard manager.isBound(toAccountID: accountID) else { return nil }
            return manager.spaces.contains { ImportTargetLock.shared.isImporting(into: $0.spaceId) }
        }
    }

    func showsSpace(_ space: String) async -> Bool? {
        let accountID = accountID
        return await MainActor.run { () -> Bool? in
            let manager = SpaceManager.shared
            guard manager.isBound(toAccountID: accountID) else { return nil }
            return manager.hasWindows(forSpaceId: space)
        }
    }

    func takeWindowsOff(_ space: String) async -> Bool {
        let accountID = accountID
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let manager = SpaceManager.shared
                guard manager.isBound(toAccountID: accountID) else {
                    continuation.resume(returning: false)
                    return
                }
                manager.takeWindowsOff(spaceId: space) { continuation.resume(returning: $0) }
            }
        }
    }
}

/// The app's side of the host duties of "use your account's data"
/// (`DataCoreReplaceDuties`): the Space manager's windows, the import lock and
/// the agent tasks, as the legacy replace reads them
/// (`PhiChromiumCoordinator.pairingResetLocalAccess`). It holds no rule of its
/// own.
struct DataCoreAppReplaceHost: DataCoreReplaceHost {
    /// The account of the mount.
    let accountID: String

    var defaultSpace: String { LocalStore.defaultSpaceId }

    private var windows: DataCoreAppSpaceWindows { DataCoreAppSpaceWindows(accountID: accountID) }

    func isCurrent() async -> Bool { await windows.isCurrent() }

    func importing() async -> Bool? { await windows.importing() }

    /// The store's Spaces of the bound account, without the runtime-only
    /// Incognito Spaces, which the core does not hold.
    func spaces() async -> [DataCoreReplaceSpace]? {
        let accountID = accountID
        return await MainActor.run { () -> [DataCoreReplaceSpace]? in
            let manager = SpaceManager.shared
            guard manager.isBound(toAccountID: accountID), let account = AccountController.shared.localDataAccount,
                  account.userID == accountID, let spaces = manager.storeSpacesIfLoaded(of: account) else { return nil }
            return spaces.filter { !SpaceManager.isIncognitoSpaceId($0.spaceId) }.map {
                DataCoreReplaceSpace(id: $0.spaceId, profile: $0.profileId,
                                     agent: $0.isAnyAgentSpace || AgentSpaceManager.shared.isAgentSpace($0.spaceId))
            }
        }
    }

    /// The legacy replace's check (`hasRunningAgentTask`): a task whose Space
    /// is one of them or belongs to one of the Profiles.
    func agentTaskRuns(spaces: Set<String>, profiles: Set<String>) async -> Bool? {
        let accountID = accountID
        return await MainActor.run { () -> Bool? in
            let manager = SpaceManager.shared
            guard manager.isBound(toAccountID: accountID) else { return nil }
            let bindings = Dictionary(manager.spaces.map { ($0.spaceId, $0.profileId) },
                                      uniquingKeysWith: { first, _ in first })
            return AgentSpaceManager.shared.tasksBySpaceId.keys.contains { space in
                spaces.contains(space) || bindings[space].map(profiles.contains) == true
            }
        }
    }

    func takeWindowsOff(_ space: String, retreatingTo target: String) async -> Bool {
        let accountID = accountID
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let manager = SpaceManager.shared
                guard manager.isBound(toAccountID: accountID) else {
                    continuation.resume(returning: false)
                    return
                }
                manager.takeWindowsOff(spaceId: space, retreatingTo: target) { continuation.resume(returning: $0) }
            }
        }
    }

    func showsSpace(_ space: String) async -> Bool? { await windows.showsSpace(space) }
}

/// The bridge for the core's hints for Chromium's own sync
/// (`DataCoreChromiumHints`), with the selectors that the legacy
/// coordinator uses.
struct DataCoreAppChromiumHints: DataCoreChromiumHintSink {
    func isCurrent(accountID: String) async -> Bool {
        await MainActor.run { AccountController.shared.account?.userID == accountID }
    }

    func notify(accountID: String, profile: String, dataTypes: [UInt32],
                excludingClient: String, userInitiated: Bool?) async {
        await MainActor.run {
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
            let types = dataTypes.map { NSNumber(value: $0) }
            let fiveArguments = #selector(PhiChromiumBridgeProtocol.notifyPhiSyncInvalidation(
                forAccount:profileUUID:dataTypeIds:excludingClientId:userInitiated:))
            if let userInitiated, bridge.responds(to: fiveArguments) {
                bridge.notifyPhiSyncInvalidation?(forAccount: accountID, profileUUID: profile,
                                                  dataTypeIds: types, excludingClientId: excludingClient,
                                                  userInitiated: userInitiated)
            } else {
                bridge.notifyPhiSyncInvalidation?(forAccount: accountID, profileUUID: profile,
                                                  dataTypeIds: types, excludingClientId: excludingClient)
            }
        }
    }
}
