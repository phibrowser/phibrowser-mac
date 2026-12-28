// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore

/// Whose store a mount opens (docs/phi-data-core.md, "The guest's store").
///
/// A signed-in account's store is bound to the sync backend of the build and
/// can sync. The guest's store (Guest Mode, not signed in) is an ordinary core
/// store that never syncs. At a sign-in from Guest Mode its data moves into
/// the account's store (`DataCoreGuestTransfer`).
enum DataCoreMountOwner: Equatable, Sendable {
    case account(id: String, backend: String)
    case guest

    /// The name that the app already gives the guest's data: the account ID
    /// of Guest Mode (`Account.defaultUid`), whose data directory is
    /// `users/default-account-id`. It is a constant, so the guest's store is
    /// the same at every launch, and it is no account ID that the sign-in
    /// service issues.
    static let guestStorageID = "default-account-id"
    /// The backend identity of the guest's store. It names no sync backend,
    /// so the store is never the store of an account of a backend, and it
    /// does not change with the build's backend (`production` or `staging`).
    static let guestBackend = "local"

    /// The owner of the account `accountID`, whose store an account binds to
    /// `accountBackend`.
    init(accountID: String, accountBackend: String) {
        self = accountID == Self.guestStorageID
            ? .guest
            : .account(id: accountID, backend: accountBackend)
    }

    var storageID: String {
        switch self {
        case .account(let id, _): id
        case .guest: Self.guestStorageID
        }
    }

    var backend: String {
        switch self {
        case .account(_, let backend): backend
        case .guest: Self.guestBackend
        }
    }

    /// Whether the store may ever sync: an account's store, paired with the
    /// core's setup (`DataCoreSyncStart`); for the guest nothing ever may.
    var syncs: Bool {
        if case .account = self { return true }
        return false
    }

    /// The endpoint of the mount's requests. The guest's has no token and
    /// never asks the app for one, so a request of the guest's store, which
    /// the core does not make, would not be sent either; `account` is not
    /// called for the guest.
    func endpoint(_ account: () -> DataCoreEndpoint) -> DataCoreEndpoint {
        switch self {
        case .account: account()
        case .guest: DataCoreEndpoint(baseURL: "", token: { nil })
        }
    }

    /// The device key of the mount. The guest has none and never reads or
    /// creates one; `account` is not called for the guest.
    func deviceKeys(_ account: () -> DataCoreDeviceKeySource) -> DataCoreDeviceKeySource {
        switch self {
        case .account: account()
        case .guest: DataCoreNoDeviceKey()
        }
    }
}

/// What gives an empty store its first rows: a row for every native Profile,
/// the default Space of `owner` with its bookmark root, and the registers of
/// the synced settings.
struct DataCoreFirstRows: Sendable {
    let owner: String
    /// The complete native Profile list.
    let profiles: [DataCoreNativeProfile]
    let rootTitle: String
    let preferences: [Phi_Host_V1_EditSetting]

    /// Writes them to a store without a Profile and a Space; nil for any
    /// other store. The core rejects them for any other store that is not
    /// empty.
    func write(to session: AccountSession) async throws -> Phi_Host_V1_Outcome? {
        let known = try await session.refresh(.profiles)
        let strip = try await session.refresh(.spaces)
        guard known.profiles.profiles.isEmpty, strip.spaces.spaces.isEmpty else { return nil }
        // A new operation for every attempt is safe for this one command:
        // the core accepts it only for a store without rows.
        return try await session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = profiles.map(\.message)
            $0.initializeAccount.owner = owner
            $0.initializeAccount.rootTitle = rootTitle
            $0.initializeAccount.preferences = preferences
        }
    }
}

/// The device key source of a store that never syncs: there is no key.
struct DataCoreNoDeviceKey: DataCoreDeviceKeySource {
    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        nil
    }
}

/// Whether the core may mount an account's or the guest's store, and the
/// request that mounts it (docs/phi-data-core.md, "The account's core").
enum DataCoreAdmission {
    /// Why a store is not mounted.
    enum Refusal: Error, Equatable {
        /// Files of the legacy store or of the legacy sync engine exist, and
        /// the directory was never claimed for the core: its data is imported
        /// first (`DataCoreMigrationDriver`, M6-6).
        case legacyData
        /// The core's directory could not be prepared.
        case directory(String)
    }

    /// The directory of the core inside the account directory. It holds the
    /// claim and the store directory.
    static let directoryName = "core"
    /// The control directory that the core is mounted on.
    static let storeDirectoryName = "store"
    static let dataFileName = "data.sqlite"
    /// The app's durable record of how this directory came to the core:
    /// its discovery found no legacy data (`no_legacy_source`), or an import
    /// of its legacy data activated (`imported_migration`, M6-6).
    static let claimFileName = "claim.json"

    /// What only the legacy store and the legacy sync engine write in an
    /// account directory: the store directory, the store file at its older
    /// place and the directory of the sync cursors.
    static func legacySources(in accountDirectory: URL,
                              fileManager: FileManager = .default) -> [URL] {
        ["localDB", "LocalStore.sqlite", "sync"]
            .map { accountDirectory.appendingPathComponent($0) }
            .filter { fileManager.fileExists(atPath: $0.path) }
    }

    /// Whether a build mounts `owner`'s store at all. A build without sign-in
    /// (the open-source build: `PhiBuildCapabilities.supportsAuthentication`
    /// is false) mounts only the guest's store, so no mount of that build names
    /// an account's backend, asks for a token or holds a device key.
    static func admits(_ owner: DataCoreMountOwner, buildSupportsAuthentication: Bool) -> Bool {
        buildSupportsAuthentication || owner == .guest
    }

    /// The request that mounts `owner`'s store in `accountDirectory`
    /// (`users/<storage ID>`). The first admission claims a directory without
    /// legacy data durably; a claimed directory is mounted again without a
    /// new discovery. The guest's directory follows the same rule as an
    /// account's.
    ///
    /// `startOverRequests` says that the build's sync service has the routes
    /// of a request to start sync over and that the app answers and makes
    /// such requests (`OpenRequest.start_over_requests`, core ABI 1.61 to
    /// 1.64; `DataCoreSyncBackend.offersStartOver`, every build since the
    /// merge of the dev line at `ea473d12`). The guest's store never syncs
    /// and never sets it.
    static func request(owner: DataCoreMountOwner,
                        accountDirectory: URL,
                        startOverRequests: Bool = false,
                        fileManager: FileManager = .default) throws -> Phi_Host_V1_OpenRequest {
        let core = accountDirectory.appendingPathComponent(directoryName, isDirectory: true)
        let store = core.appendingPathComponent(storeDirectoryName, isDirectory: true)
        let claim = core.appendingPathComponent(claimFileName)
        if !fileManager.fileExists(atPath: claim.path),
           !legacySources(in: accountDirectory, fileManager: fileManager).isEmpty {
            throw Refusal.legacyData
        }
        var request = Phi_Host_V1_OpenRequest()
        var imported = false
        do {
            try fileManager.createDirectory(at: store, withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: claim.path) {
                try Data("{\"no_legacy_source\":true}\n".utf8).write(to: claim, options: .atomic)
            } else {
                imported = try importedClaim(claim)
            }
            request.controlDirectory = try CoreClient.resolvedPath(store)
        } catch {
            throw Refusal.directory(String(describing: error))
        }
        request.backendIdentity = owner.backend
        request.accountStorageID = owner.storageID
        request.dataFile = dataFileName
        // The claim is the durable form of the discovery result. A directory
        // whose legacy data was imported never says that it had none: its
        // control records the source, and its authority is the core's.
        request.noLegacySource = !imported
        request.startOverRequests = startOverRequests && owner.syncs
        // The core refuses to move a guest's data into a guest's store (ABI
        // 1.73).
        request.guest = owner == .guest
        return request
    }

    /// Whether the claim names an import (`imported_migration`). A claim that
    /// is not a JSON object is refused rather than read as either.
    static func importedClaim(_ claim: URL) throws -> Bool {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: claim)) as? [String: Any]
        guard let object else { throw Refusal.directory("unreadable claim") }
        return object["imported_migration"] is String
    }

    static let legacyShellName = "legacy-shell"

    /// The directory of the legacy-format shell store that `Account.localStorage`
    /// opens on this branch (M6-6): never the account's own `localDB` or its
    /// older `LocalStore.sqlite`, which only the import reads, by byte copy.
    static func legacyShellDirectory(in accountDirectory: URL) -> URL {
        accountDirectory.appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(legacyShellName, isDirectory: true)
    }
}
