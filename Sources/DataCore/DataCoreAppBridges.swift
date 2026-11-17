// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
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
#endif
