// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import WebKit

/// The on-disk half of the account deletion finalize: what this Mac keeps for
/// the deleted `sub`, outside the credential layer (which
/// `AuthManager.clearLocalAccountData()` owns).
///
/// Only that account's data goes. Other accounts, Guest data, app preferences,
/// and the Chromium profiles, which every account on this Mac shares, all
/// stay. The profiles still need the "Phi Safe Storage" keychain item, so it
/// must stay as well.
///
/// Some items are not keyed by account but are cleared too: the WKWebView
/// website data, which holds the signed-in session of the account web windows,
/// and the Bitwarden session with the agents' credential approvals, which
/// would otherwise carry over to whoever signs in next.
@MainActor
enum AccountDeletionLocalDataRemoval {
    /// Leaves the account's files moved aside; `deleteMovedAsideData` must run
    /// right before the process exits.
    static func removeAll(auth0Sub: String?) async {
        // As on Sign out: the profiles stay, but whoever signs in next must
        // not get this account's windows back.
        ChromiumLauncher.sharedInstance().bridge?.markSignOutSessionDiscard()
        moveAccountDataAside(auth0Sub: auth0Sub, in: .currentProduct)
        removeSyncDeviceKey(auth0Sub: auth0Sub)
        removeSharedSyncDeviceItem(auth0Sub: auth0Sub)
        forgetSyncCursor(auth0Sub: auth0Sub)
        await removeWebsiteData()
        BitwardenSessionStore.clear()
        CredentialGrantStore.shared.revokeAll()
        // A delayed write, such as the AI sidebar cache's, can have recreated
        // the directory meanwhile.
        moveAccountDataAside(auth0Sub: auth0Sub, in: .currentProduct)
    }

    // MARK: - Account directory

    struct DataLocations: Sendable {
        let phiDataURL: URL
        let timeMachineSnapshotsURL: URL

        static var currentProduct: DataLocations {
            DataLocations(
                phiDataURL: URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(), isDirectory: true),
                timeMachineSnapshotsURL: TimeMachinePaths().snapshotsRootURL
            )
        }

        /// Outside `users/`, whose entries are read as accounts.
        var pendingRemovalURL: URL {
            phiDataURL.appendingPathComponent(".deleted-accounts", isDirectory: true)
        }

        /// The live directory and its copy in every upgrade snapshot. A
        /// restore would otherwise bring the deleted account's data back.
        func accountDirectories(auth0Sub: String) -> [URL] {
            let snapshots = (try? FileManager.default.contentsOfDirectory(
                at: timeMachineSnapshotsURL, includingPropertiesForKeys: nil
            )) ?? []
            let snapshotPhiURLs = snapshots.flatMap { snapshot in
                let applicationSupport = snapshot.appendingPathComponent("ApplicationSupport", isDirectory: true)
                let products = (try? FileManager.default.contentsOfDirectory(
                    at: applicationSupport, includingPropertiesForKeys: nil
                )) ?? []
                return products.map { $0.appendingPathComponent("Phi", isDirectory: true) }
            }
            return ([phiDataURL] + snapshotPhiURLs).map {
                $0.appendingPathComponent("users", isDirectory: true)
                    .appendingPathComponent(auth0Sub, isDirectory: true)
            }
        }
    }

    /// Only renames: the account's SwiftData store is still open, and reading
    /// a model whose store file is deleted crashes. A renamed store stays
    /// readable.
    static func moveAccountDataAside(auth0Sub: String?, in locations: DataLocations) {
        // An empty component would resolve to `users/` itself.
        guard let auth0Sub, !auth0Sub.isEmpty else {
            AppLogWarn("🗑️ [AccountDeletion] No auth0 subject; skipped removing the account directory")
            return
        }
        let fileManager = FileManager.default
        for directory in locations.accountDirectories(auth0Sub: auth0Sub)
        where fileManager.fileExists(atPath: directory.path) {
            do {
                try fileManager.createDirectory(at: locations.pendingRemovalURL, withIntermediateDirectories: true)
                try fileManager.moveItem(
                    at: directory,
                    to: locations.pendingRemovalURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
                )
            } catch {
                AppLogWarn("🗑️ [AccountDeletion] Failed to move an account directory aside: \(error.localizedDescription)")
            }
        }
    }

    /// Also runs at launch, for a finalize that died before its delete finished.
    nonisolated static func deleteMovedAsideData(in locations: DataLocations) {
        let pendingRemovalURL = locations.pendingRemovalURL
        guard FileManager.default.fileExists(atPath: pendingRemovalURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: pendingRemovalURL)
            AppLogInfo("🗑️ [AccountDeletion] Account data removed")
        } catch {
            AppLogWarn("🗑️ [AccountDeletion] Failed to remove account data: \(error.localizedDescription)")
        }
    }

    /// The sync cursor sits in the app-wide defaults. Without an owner the
    /// next sign-in, even of the same `sub`, starts from a clean one.
    static func forgetSyncCursor(auth0Sub: String?, defaults: UserDefaults = .standard) {
        let ownerKey = PhiChromiumCoordinator.phiSyncCursorOwnerKey
        guard let auth0Sub, defaults.string(forKey: ownerKey) == auth0Sub else { return }
        defaults.removeObject(forKey: ownerKey)
    }

    // MARK: - Website data

    /// How long the finalize waits for the WKWebsiteDataStore sweep. The
    /// sweep runs in WebKit's storage daemons and offers no cancellation,
    /// so without a bound a stalled daemon would leave the finalize dialog
    /// spinning with no enabled buttons — and a force-quit there would
    /// abandon the rest of the cleanup. On timeout the finalize proceeds:
    /// leftover website data is the accepted residue direction.
    static let websiteDataRemovalTimeout: TimeInterval = 10

    private static func removeWebsiteData() async {
        let finished = await awaitWithDeadline(seconds: websiteDataRemovalTimeout) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
                let dataStore = WKWebsiteDataStore.default()
                dataStore.fetchDataRecords(ofTypes: dataTypes) { records in
                    dataStore.removeData(ofTypes: dataTypes, for: records) {
                        AppLogInfo("🗑️ [AccountDeletion] WKWebView website data cleared (\(records.count) records)")
                        continuation.resume()
                    }
                }
            }
        }
        if !finished {
            AppLogWarn(
                "🗑️ [AccountDeletion] WKWebView website data removal timed out after \(Int(websiteDataRemovalTimeout))s; continuing the finalize"
            )
        }
    }

    /// Runs the operation but stops waiting after `seconds`; returns
    /// whether it finished in time. Unstructured on purpose: the WebKit
    /// callbacks ignore cancellation, and a task group would await its
    /// children on exit anyway, defeating the deadline. The loser's late
    /// resume is dropped by the one-shot guard.
    static func awaitWithDeadline(
        seconds: TimeInterval,
        of operation: @escaping @MainActor () async -> Void
    ) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let firstResult = OneShotResume(continuation)
            Task { @MainActor in
                await operation()
                firstResult.resume(with: true)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                firstResult.resume(with: false)
            }
        }
    }

    /// Deletes the account-scoped sync device key item for `auth0Sub`. The
    /// legacy shared item stays: other accounts on this Mac may still copy from
    /// it. The subject itself is never logged. `makeStore` lets
    /// tests point at a throwaway keychain service instead of the real one.
    static func removeSyncDeviceKey(
        auth0Sub: String?,
        makeStore: (String) -> DeviceKeyStore = { DeviceKeyStore(accountId: $0) }
    ) {
        guard let auth0Sub, !auth0Sub.isEmpty else {
            AppLogWarn("🗑️ [AccountDeletion] No auth0 subject; skipped removing the sync device key")
            return
        }
        do {
            try makeStore(auth0Sub).deleteItem()
            AppLogInfo("🗑️ [AccountDeletion] Sync device key removed")
        } catch DeviceKeyStoreError.keychainFailure(let status) {
            AppLogWarn("🗑️ [AccountDeletion] Failed to remove the sync device key: \(status)")
        } catch {
            AppLogWarn("🗑️ [AccountDeletion] Failed to remove the sync device key")
        }
    }

    /// Deletes the account's shared device item (docs/sync.md, "Shared device item"), the mirror of
    /// the device key removed just above, so Athena is not left holding a copy of a key whose
    /// device row the account purge removes. Its failures are logged once inside the store and
    /// never stop the finalize. Separate from `removeSyncDeviceKey` so that function's tests,
    /// which point at a throwaway service, never reach the shared group.
    private static func removeSharedSyncDeviceItem(auth0Sub: String?) {
        guard let auth0Sub, !auth0Sub.isEmpty else { return }
        SharedDeviceItemStore(accountId: auth0Sub, failureLog: .app).delete()
    }
}

/// One-shot resumption guard for `awaitWithDeadline`: whichever racer
/// finishes first resumes the continuation, the loser's call is dropped.
private final class OneShotResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resume(with value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }
}
