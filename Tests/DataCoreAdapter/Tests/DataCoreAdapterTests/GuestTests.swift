// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Counts the calls of the account's token and device key, which a guest must
/// never make.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _tokens = 0
    private var _keys = 0
    var tokens: Int { lock.withLock { _tokens } }
    var keys: Int { lock.withLock { _keys } }

    func token() -> String? {
        lock.withLock { _tokens += 1 }
        return syntheticToken
    }

    func key() {
        lock.withLock { _keys += 1 }
    }
}

private struct CountingKeys: DataCoreDeviceKeySource {
    let calls: Calls

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        calls.key()
        return Curve25519.KeyAgreement.PrivateKey()
    }
}

/// The effects of sync that a session hands the app: a request to the sync
/// service, a device key, an invalidation stream.
private final class SeenEffects: @unchecked Sendable {
    private let lock = NSLock()
    private var _all = 0
    private var _syncing: [String] = []
    var all: Int { lock.withLock { _all } }
    var syncing: [String] { lock.withLock { _syncing } }

    func add(_ effect: Phi_Host_V1_Effect) {
        let name: String?
        switch effect.kind {
        case .http: name = "http"
        case .readDeviceKey: name = "readDeviceKey"
        case .createDeviceKey: name = "createDeviceKey"
        case .openInvalidationStream: name = "openInvalidationStream"
        default: name = nil
        }
        lock.withLock {
            _all += 1
            if let name { _syncing.append(name) }
        }
    }
}

final class GuestOwnerTests: XCTestCase {
    func testTheGuestIsTheAppsGuestAccountIDUnderABackendOfItsOwn() {
        let guest = DataCoreMountOwner(accountID: "default-account-id", accountBackend: "production")
        XCTAssertEqual(guest, .guest)
        XCTAssertEqual(guest.storageID, "default-account-id")
        XCTAssertEqual(guest.backend, "local")
        XCTAssertFalse(guest.syncs)
        // Whatever the build's backend is, the guest's store is the same.
        XCTAssertEqual(DataCoreMountOwner(accountID: "default-account-id", accountBackend: "staging"), guest)
        let account = DataCoreMountOwner(accountID: "auth0|synthetic", accountBackend: "staging")
        XCTAssertEqual(account, .account(id: "auth0|synthetic", backend: "staging"))
        XCTAssertEqual(account.storageID, "auth0|synthetic")
        XCTAssertEqual(account.backend, "staging")
        XCTAssertTrue(account.syncs)
    }

    /// The open-source build has no sign-in: it mounts the guest's store and
    /// no account's, whatever the account directory.
    func testABuildWithoutSignInMountsOnlyTheGuestsStore() {
        XCTAssertTrue(DataCoreAdmission.admits(.guest, buildSupportsAuthentication: false))
        XCTAssertFalse(DataCoreAdmission.admits(DataCoreMountOwner(accountID: "auth0|someone", accountBackend: "production"),
                                                buildSupportsAuthentication: false))
        XCTAssertTrue(DataCoreAdmission.admits(DataCoreMountOwner(accountID: "auth0|someone", accountBackend: "production"),
                                               buildSupportsAuthentication: true))
        XCTAssertTrue(DataCoreAdmission.admits(.guest, buildSupportsAuthentication: true))
    }

    func testTheGuestsEndpointAndDeviceKeyNeverAskTheAccount() async throws {
        let calls = Calls()
        let guest = DataCoreMountOwner.guest
        let endpoint = guest.endpoint {
            XCTFail("the guest asked for the account's endpoint")
            return DataCoreEndpoint(baseURL: "https://sync.example.test", token: { calls.token() })
        }
        let token = await endpoint.token()
        XCTAssertNil(token)
        let keys = guest.deviceKeys {
            XCTFail("the guest asked for the account's device key")
            return CountingKeys(calls: calls)
        }
        XCTAssertNil(try keys.deviceKey(create: true))
        XCTAssertEqual([calls.tokens, calls.keys], [0, 0])
        // An account's owner hands them through.
        let account = DataCoreMountOwner.account(id: "auth0|synthetic", backend: "staging")
        let accountEndpoint = account.endpoint {
            DataCoreEndpoint(baseURL: "https://sync.example.test", token: { calls.token() })
        }
        let accountToken = await accountEndpoint.token()
        XCTAssertEqual(accountToken, syntheticToken)
        XCTAssertEqual(calls.tokens, 1)
    }
}

final class GuestAdmissionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guest-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("users", isDirectory: true)
            .appendingPathComponent("default-account-id", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent().deletingLastPathComponent())
    }

    func testAGuestDirectoryWithoutLegacyDataIsClaimedAndMountedUnderTheGuestIdentity() throws {
        let request = try DataCoreAdmission.request(owner: .guest, accountDirectory: directory)
        XCTAssertEqual(request.backendIdentity, "local")
        XCTAssertEqual(request.accountStorageID, "default-account-id")
        XCTAssertEqual(request.dataFile, "data.sqlite")
        XCTAssertTrue(request.noLegacySource)
        let core = directory.appendingPathComponent("core", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: core.appendingPathComponent("claim.json").path))
        XCTAssertEqual(request.controlDirectory,
                       try CoreClient.resolvedPath(core.appendingPathComponent("store", isDirectory: true)))
        // A claimed directory is admitted again, also once the legacy store
        // has written its files beside it.
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("localDB"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(try DataCoreAdmission.request(owner: .guest, accountDirectory: directory), request)
    }

    func testAGuestDirectoryWithLegacyDataAndNoClaimIsRefusedAsAnAccountsIs() throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("localDB"),
                                                withIntermediateDirectories: true)
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: .guest, accountDirectory: directory)) {
            XCTAssertEqual($0 as? DataCoreAdmission.Refusal, .legacyData)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("core/claim.json").path))
    }
}

/// A real guest mount: its first rows, commands and reads ask the app for no
/// request, stream, token or device key, and nothing is sent.
final class GuestSessionTests: XCTestCase {
    func testAGuestMountAsksForNothingThatSyncs() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guest-session-\(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("users/default-account-id", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = DataCoreMountOwner(accountID: "default-account-id", accountBackend: "staging")
        let request = try DataCoreAdmission.request(owner: owner, accountDirectory: directory)
        let session = try await AccountSession.open(request)
        FakeHost.reset(.answer(status: 200, headers: [:], chunks: [], finish: true))
        let calls = Calls()
        let seen = SeenEffects()
        let effects = DataCoreEffects(
            answers: session,
            endpoint: owner.endpoint {
                DataCoreEndpoint(baseURL: "https://sync.example.test", token: { calls.token() })
            },
            transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
            deviceKeys: owner.deviceKeys { CountingKeys(calls: calls) },
            streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()))
        session.onEffect { effect in
            seen.add(effect)
            effects.handle(effect)
        }
        // The first rows, a Space, a bookmark in it, and the reads.
        let first = try await session.execute(operation: UUID()) {
            var native = Phi_Host_V1_NativeProfile()
            native.id = "Default"
            native.name = "Person 1"
            $0.initializeAccount.profiles = [native]
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            func captured(_ key: Phi_Host_V1_SettingKey,
                          _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
                var setting = Phi_Host_V1_EditSetting()
                setting.key = key
                fill(&setting)
                return setting
            }
            $0.initializeAccount.preferences = [
                captured(.openNewTabPageOnCmdT) { $0.boolean = true },
                captured(.alwaysShowURLPath) { $0.boolean = false },
                captured(.alwaysShowBookmarkBar) { $0.boolean = false },
                captured(.showBookmarkBarOnNewTabPage) { $0.boolean = true },
                captured(.suppressCloseIncognitoSpaceWarning) { $0.boolean = false },
                captured(.layoutMode) { $0.text = "balanced" },
                captured(.autoPictureInPictureMode) { $0.text = "normal" },
                captured(.appearance) { $0.integer = 0 },
                captured(.theme) { $0.text = "default" },
                captured(.selectionTint) { $0.boolean = true },
                captured(.newTabsAtTop) { $0.boolean = false },
            ]
        }
        guard case .changed? = first.kind else { return XCTFail("first rows: \(first)") }
        let space = try await session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = space.kind else { return XCTFail("\(space)") }
        let bookmark = try await session.execute(operation: UUID()) {
            $0.createBookmark.url.serialized = "https://guest.test/"
            $0.createBookmark.title = "Guest"
            $0.createBookmark.emptyTitle = .preserve
            $0.createBookmark.destination.owner.profile = "Default"
            $0.createBookmark.destination.owner.space.space = work.id
            $0.createBookmark.destination.useRoot = Phi_Host_V1_Empty()
        }
        guard case .created? = bookmark.kind else { return XCTFail("\(bookmark)") }
        for family in [Phi_Host_V1_Family.profiles, .spaces, .pins, .bookmarks, .rules, .settings] {
            _ = try await session.refresh(family)
        }
        // A request that the guest's executors were handed would not be sent:
        // its endpoint has no token.
        var http = Phi_Host_V1_Effect()
        http.token = token(serial: 77)
        http.http.method = .get
        http.http.path = "/keys/v1/account"
        let answer = await DataCoreHTTP.answer(http, endpoint: owner.endpoint {
            DataCoreEndpoint(baseURL: "https://sync.example.test", token: { calls.token() })
        }, transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()))
        XCTAssertEqual(answer, http.httpNoResponse())
        // Nothing of sync was asked, sent, or read.
        XCTAssertEqual(seen.syncing, [])
        XCTAssertTrue(FakeHost.requests.isEmpty)
        XCTAssertEqual([calls.tokens, calls.keys], [0, 0])
        effects.closeStreams()
        _ = try await session.close()
    }
}
