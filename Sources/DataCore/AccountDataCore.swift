// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import CryptoKit
import Foundation
import PhiDataCore

/// The data core of one account on the integration branch
/// (docs/phi-data-core.md).
///
/// It decides once whether the account may use the core, mounts the account's
/// store, gives an empty account its first rows and closes the mount. It keeps
/// no account data: readers use the snapshots of the session, and every write
/// is a command of the session.
///
/// One object exists for each account ID, so every `Account` object of one
/// user shares one mount. The members are thread-safe.
final class AccountDataCore: @unchecked Sendable {
    /// Why an account has no mounted core.
    enum Unavailable: Error, Equatable {
        /// Guest data stays outside the core until that is decided.
        case guest
        /// Files of the legacy store or of the legacy sync engine exist, and
        /// the account was never claimed for the core. The core has no import
        /// yet, so such an account does not use the core on this branch.
        case legacyData
        /// The account's core directory could not be prepared.
        case directory(String)
        /// The mount was refused or failed.
        case mount(String)
    }

    /// A native Profile as the first rows name it.
    struct NativeProfile {
        let id: String
        let name: String
    }

    /// The directory of the core inside the account directory. It holds the
    /// claim and the store directory.
    static let directoryName = "core"
    /// The control directory that the core is mounted on.
    static let storeDirectoryName = "store"
    static let dataFileName = "data.sqlite"
    /// The app's durable record that its discovery found no legacy data when
    /// it first gave this account to the core.
    static let claimFileName = "claim.json"

    private static let registryLock = NSLock()
    private static var registry: [String: AccountDataCore] = [:]

    /// The object of the account's ID.
    static func shared(for account: Account) -> AccountDataCore {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[account.userID] {
            return existing
        }
        let created = AccountDataCore(accountID: account.userID,
                                      accountDirectory: account.userDataStorage)
        registry[account.userID] = created
        return created
    }

    private let accountID: String
    private let accountDirectory: URL
    private let lock = NSLock()
    private var opening: Task<AccountSession, Error>?
    /// Counts the mounts, so that a failed one clears only itself.
    private var mountNumber = 0
    private var closing: Task<Void, Never>?
    /// A refusal that cannot change while the app runs.
    private var refusal: Unavailable?
    private var sendsFirstRows = false
    /// The effect executors of the mount (`DataCoreEffects`).
    private var effects: DataCoreEffects?
    /// The hints of the mount for Chromium's own sync.
    private var hints: DataCoreChromiumHintForwarder?
    /// The read model of the mount (`DataCoreReadModel`), created with it and
    /// ended with it.
    private var mountedReadModel: DataCoreReadModel?

    init(accountID: String, accountDirectory: URL) {
        self.accountID = accountID
        self.accountDirectory = accountDirectory
    }

    private var coreDirectory: URL {
        accountDirectory.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    /// What only the legacy store and the legacy sync engine write in an
    /// account directory: the store directory, the store file at its older
    /// place and the directory of the sync cursors.
    static func legacySources(in accountDirectory: URL,
                              fileManager: FileManager = .default) -> [URL] {
        ["localDB", "LocalStore.sqlite", "sync"]
            .map { accountDirectory.appendingPathComponent($0) }
            .filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// Starts the mount unless one runs, and returns it.
    ///
    /// The first call for an account decides whether the core may take it, so
    /// it must come before anything creates the legacy store's files. An
    /// account without legacy data is claimed durably; a claimed account is
    /// mounted again without a new discovery.
    @discardableResult
    func open() -> Task<AccountSession, Error> {
        lock.lock()
        defer { lock.unlock() }
        if let opening {
            return opening
        }
        if let refusal {
            return Task<AccountSession, Error> { throw refusal }
        }
        let request: Phi_Host_V1_OpenRequest
        do {
            request = try admit()
        } catch {
            AppLogError("[PhiDataCore] account \(accountID) does not use the core: \(error)")
            if let stable = error as? Unavailable, stable == .guest || stable == .legacyData {
                refusal = stable
            }
            return Task<AccountSession, Error> { throw error }
        }
        mountNumber += 1
        let number = mountNumber
        let previousClose = closing
        let accountID = accountID
        let task = Task<AccountSession, Error>.detached { [self] in
            // The account lock is free only after the previous mount has ended.
            await previousClose?.value
            do {
                let session = try await AccountSession.open(request)
                AppLogInfo("[PhiDataCore] mounted account \(accountID) at revision \(session.mounted.revision)")
                // The app answers the requests to the sync service, the device
                // key, the invalidation stream, the native Profiles and the
                // windows of a Space, and passes the hints for Chromium on.
                // Nothing on this branch starts the core's sync, submits a
                // Profile work or deletes a Space through the core yet, so the
                // core asks none of them (docs/phi-data-core.md).
                let profiles = DataCoreProfiles(record: DataCoreChromiumProfiles.record,
                                                bridge: DataCoreChromiumProfiles(accountID: accountID),
                                                store: session.mounted.store)
                let effects = DataCoreEffects(answers: session,
                                              endpoint: Self.endpoint(accountID: accountID),
                                              transport: DataCoreURLSessionTransport(),
                                              deviceKeys: DataCoreKeychainDeviceKeys(accountID: accountID),
                                              streamTransport: DataCoreURLSessionStreams(),
                                              profiles: profiles,
                                              spaces: DataCoreSpaceEffects(
                                                  windows: DataCoreAppSpaceWindows(accountID: accountID)))
                session.onEffect { effects.handle($0) }
                session.onStreamClosed { effects.streamClosed($0) }
                let hints = DataCoreChromiumHintForwarder(accountID: accountID, sink: DataCoreAppChromiumHints())
                session.onChromiumInvalidation { hints.take($0) }
                let readModel = await MainActor.run { () -> DataCoreReadModel in
                    let model = DataCoreReadModel(session: session)
                    model.start()
                    return model
                }
                let current = lock.withLock { () -> Bool in
                    guard mountNumber == number else { return false }
                    self.effects = effects
                    self.hints = hints
                    self.mountedReadModel = readModel
                    return true
                }
                if !current {
                    effects.closeStreams()
                    hints.finish()
                    await MainActor.run { readModel.end() }
                }
                return session
            } catch {
                AppLogError("[PhiDataCore] mount of account \(accountID) failed: \(error)")
                // A later `open` tries again.
                lock.withLock {
                    if mountNumber == number {
                        opening = nil
                    }
                }
                throw Unavailable.mount(String(describing: error))
            }
        }
        opening = task
        return task
    }

    /// The read model of the current mount, or nil before it is mounted and
    /// after it closed. No reader of the app uses it yet.
    var readModel: DataCoreReadModel? {
        lock.withLock { mountedReadModel }
    }

    /// The mounted session. It throws `Unavailable` when the account has none.
    func session() async throws -> AccountSession {
        try await open().value
    }

    /// Gives an empty account its first rows: a row for every native Profile,
    /// the default Space of `owner` with its bookmark root, and the registers
    /// of the synced settings from `preferences`. It does nothing for a store
    /// that has a Profile or a Space, and the core rejects it for any other
    /// store that is not empty.
    ///
    /// `profiles` is the complete native Profile list. A caller that could not
    /// read the list does not call this.
    func ensureFirstRows(owner: String,
                         profiles: [NativeProfile],
                         rootTitle: String,
                         preferences: [Phi_Host_V1_EditSetting]) {
        lock.lock()
        guard !sendsFirstRows else {
            lock.unlock()
            return
        }
        sendsFirstRows = true
        lock.unlock()
        let accountID = accountID
        Task.detached { [self] in
            defer {
                lock.withLock { sendsFirstRows = false }
            }
            do {
                let session = try await session()
                let known = try await session.refresh(.profiles)
                let strip = try await session.refresh(.spaces)
                guard known.profiles.profiles.isEmpty, strip.spaces.spaces.isEmpty else {
                    return
                }
                // A new operation for every attempt is safe for this one
                // command: the core accepts it only for a store without rows.
                let outcome = try await session.execute(operation: UUID()) {
                    $0.initializeAccount.profiles = profiles.map { native in
                        var profile = Phi_Host_V1_NativeProfile()
                        profile.id = native.id
                        profile.name = native.name
                        return profile
                    }
                    $0.initializeAccount.owner = owner
                    $0.initializeAccount.rootTitle = rootTitle
                    $0.initializeAccount.preferences = preferences
                }
                switch outcome.kind {
                case .changed?:
                    AppLogInfo("[PhiDataCore] first rows of account \(accountID) written at revision \(outcome.revision)")
                case .rejected(let rejection)?:
                    AppLogWarn("[PhiDataCore] first rows of account \(accountID) rejected: \(rejection.code)")
                default:
                    AppLogWarn("[PhiDataCore] first rows of account \(accountID): unexpected answer")
                }
            } catch {
                AppLogError("[PhiDataCore] first rows of account \(accountID) not sent: \(error)")
            }
        }
    }

    /// Closes the mount. Accepted work still runs. A later `open` mounts again.
    @discardableResult
    func close() -> Task<Void, Never> {
        lock.lock()
        defer { lock.unlock() }
        let mount = opening
        opening = nil
        let mountEffects = effects
        effects = nil
        let mountHints = hints
        hints = nil
        let readModel = mountedReadModel
        mountedReadModel = nil
        let previousClose = closing
        let accountID = accountID
        let task = Task<Void, Never>.detached {
            await previousClose?.value
            // The read model publishes nothing of a mount that closes, and
            // no further hint goes to Chromium.
            await MainActor.run { readModel?.end() }
            mountHints?.finish()
            guard let mount, let session = try? await mount.value else { return }
            // The stream's connection ends before the session.
            mountEffects?.closeStreams()
            do {
                let report = try await session.close()
                AppLogInfo("[PhiDataCore] closed account \(accountID): \(report)")
            } catch {
                AppLogError("[PhiDataCore] close of account \(accountID) failed: \(error)")
            }
        }
        closing = task
        return task
    }

    /// Closes the mount of every account and waits at most `timeout` for the
    /// closes. Returns whether they ended in time; a close that did not goes
    /// on in the background. Called before the app moves its data directory
    /// aside (`AccountDeletionLocalDataRemoval.removeAll`).
    static func closeAll(within timeout: Duration) async -> Bool {
        let cores = registryLock.withLock { Array(registry.values) }
        let closes = cores.map { $0.close() }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for close in closes {
                    await close.value
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// The sync host and the bearer token of this account. The token is the
    /// signed-in account's only while that account is this one
    /// (`SyncKeyStack.boundToken`, the legacy key client's rule): a request of
    /// a mount whose account is no longer signed in gets no token and is not
    /// sent.
    private static func endpoint(accountID: String) -> DataCoreEndpoint {
        DataCoreEndpoint(baseURL: KeyEnvelopeAPIClient.syncBaseURL, token: {
            await MainActor.run {
                SyncKeyStack.boundToken(stackAccountId: accountID,
                                        currentAccountId: AccountController.shared.account?.userID,
                                        token: AuthManager.shared.getAccessTokenSyncly())
            }
        })
    }

    /// Decides whether the core may mount this account and builds the request.
    private func admit() throws -> Phi_Host_V1_OpenRequest {
        guard accountID != Account.defaultUid else {
            throw Unavailable.guest
        }
        let fileManager = FileManager.default
        let store = coreDirectory.appendingPathComponent(Self.storeDirectoryName, isDirectory: true)
        let claim = coreDirectory.appendingPathComponent(Self.claimFileName)
        if !fileManager.fileExists(atPath: claim.path),
           !Self.legacySources(in: accountDirectory, fileManager: fileManager).isEmpty {
            throw Unavailable.legacyData
        }
        var request = Phi_Host_V1_OpenRequest()
        do {
            try fileManager.createDirectory(at: store, withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: claim.path) {
                try Data("{\"no_legacy_source\":true}\n".utf8).write(to: claim, options: .atomic)
            }
            request.controlDirectory = try CoreClient.resolvedPath(store)
        } catch {
            throw Unavailable.directory(String(describing: error))
        }
        request.backendIdentity = KeyEnvelopeAPIClient.syncBackendIdentity
        request.accountStorageID = accountID
        request.dataFile = Self.dataFileName
        // The claim is the durable form of the discovery result.
        request.noLegacySource = true
        return request
    }
}

/// The device key of an account in the Keychain (`DeviceKeyStore`).
struct DataCoreKeychainDeviceKeys: DataCoreDeviceKeySource {
    let accountID: String

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        let store = DeviceKeyStore(accountId: accountID)
        return create ? try store.loadOrCreatePrivateKey() : try store.loadPrivateKey()
    }
}

extension Account {
    /// The data core of this account. See `AccountDataCore`.
    var dataCore: AccountDataCore {
        AccountDataCore.shared(for: self)
    }
}
#endif
