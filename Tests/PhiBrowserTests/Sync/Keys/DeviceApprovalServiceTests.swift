import XCTest
import CryptoKit
@testable import Phi

final class DeviceApprovalServiceTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI
    typealias FakeDeviceKeyProvider = AccountKeyManagerTests.FakeDeviceKeyProvider

    func testApproveWhenLockedThrows() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider) // currentARK == nil
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let joiner = Curve25519.KeyAgreement.PrivateKey()
        let item = PendingApproval(id: "jr-1", name: "Air", platform: "macos", verificationCode: "AAAA-AAAA",
            deadline: Date(), requestingPublicKey: joiner.publicKey.rawRepresentation)
        do { try await svc.approve(item); XCTFail("expected notUnlocked") }
        catch DeviceApprovalError.notUnlocked {}
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    func testApproveSealsArkToRequesterAndSetsResolvedBy() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        _ = try await mgr.bootstrap()                       // mgr.currentARK set
        let arkBytes = mgr.currentARK!.withUnsafeBytes { Data($0) }
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)

        let joinerPriv = Curve25519.KeyAgreement.PrivateKey()
        let item = PendingApproval(id: "jr-1", name: "Air", platform: "macos", verificationCode: "X",
            deadline: Date(), requestingPublicKey: joinerPriv.publicKey.rawRepresentation)
        try await svc.approve(item)

        XCTAssertEqual(api.approveCalls.count, 1)
        let call = api.approveCalls[0]
        XCTAssertEqual(call.id, "jr-1")
        XCTAssertEqual(call.resolvedBy, try provider.deviceKeyId())
        // The joiner can open the sealed envelope and recover the exact ARK.
        let opened = try PhiKeyCrypto.openWithPrivateKey(call.envelope, privateKey: joinerPriv)
        XCTAssertEqual(opened, arkBytes)
    }

    func testListMapsSummariesToApprovals() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider)
        let pub = Data((0..<32).map { UInt8($0) })
        api.pendingSummaries = [JoinRequestSummaryDTO(requestId: "jr-9", requestingPublicKey: pub,
            name: "Air", platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)]
        let list = try await svc.listPendingApprovals()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, "jr-9")
        XCTAssertEqual(list[0].verificationCode, PhiKeyCrypto.verificationCode(forPublicKey: pub))
        XCTAssertEqual(list[0].deadline, FakeAPI.fixedCreatedAt.addingTimeInterval(900))
    }

    /// PHI-2002: the list's deadline is the server's `expires_at` when present (a reset request's
    /// join row lives until the request's date), else 15 minutes from creation.
    func testListDeadlineFollowsExpiresAt() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let svc = DeviceApprovalService(api: api, keyManager: AccountKeyManager(api: api, deviceKeyProvider: provider),
                                        deviceKeyProvider: provider)
        let expiry = FakeAPI.fixedCreatedAt.addingTimeInterval(48 * 3600)
        api.pendingSummaries = [
            JoinRequestSummaryDTO(requestId: "reset-join", requestingPublicKey: Data(count: 32), name: "New",
                platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt, expiresAt: expiry),
            JoinRequestSummaryDTO(requestId: "jr", requestingPublicKey: Data(count: 32), name: "Air",
                platform: "macos", status: "pending", createdAt: FakeAPI.fixedCreatedAt)]
        let list = try await svc.listPendingApprovals()
        XCTAssertEqual(list.first { $0.id == "reset-join" }?.deadline, expiry)
        XCTAssertEqual(list.first { $0.id == "jr" }?.deadline, FakeAPI.fixedCreatedAt.addingTimeInterval(900))
    }

    static func resetRequest(publicKey: Data, joinRequestId: String = "reset-join",
                             deviceKeyId: String = "requesting-mac") -> PendingResetRequestDTO {
        PendingResetRequestDTO(operationId: "8c5e2a52-7d0b-4f3e-9a51-0b8f6c2d9e11", deviceKeyId: deviceKeyId,
            requestingPublicKey: publicKey, requestingName: "New Mac", requestingPlatform: "macos",
            createdAt: FakeAPI.fixedCreatedAt, executeAfter: FakeAPI.fixedCreatedAt.addingTimeInterval(48 * 3600),
            joinRequestId: joinRequestId)
    }

    /// The server's view the approval re-reads: the pending request and its join row.
    static func serve(_ request: PendingResetRequestDTO, on api: FakeAPI, joinStatus: String = "pending",
                      joinPublicKey: Data? = nil, pending: PendingResetRequestDTO?? = nil) {
        api.pendingResetResults = [.success(pending ?? request)]
        var rows = api.joinRequests
        rows[request.joinRequestId] = JoinRequestDTO(requestId: request.joinRequestId,
            requestingPublicKey: joinPublicKey ?? request.requestingPublicKey, name: request.requestingName,
            platform: request.requestingPlatform, status: joinStatus, grantedArkEnvelope: Data(),
            createdAt: request.createdAt, resolvedByDeviceKeyId: nil, expiresAt: request.executeAfter)
        api.joinRequests = rows
    }

    private func unlockedService() async throws -> (FakeAPI, FakeDeviceKeyProvider, AccountKeyManager, DeviceApprovalService) {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: provider)
        _ = try await mgr.bootstrap()
        return (api, provider, mgr, DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider))
    }

    /// **Yes** approves the request's join row exactly as an ordinary approval: the ARK sealed to the
    /// requester's public key, this device as the resolver. No code is involved; the request and its
    /// join row are read again first and still name the key the user was shown.
    func testApproveResetRequestSealsArkOnItsJoinRow() async throws {
        let (api, provider, mgr, svc) = try await unlockedService()
        let arkBytes = mgr.currentARK!.withUnsafeBytes { Data($0) }
        let requester = Curve25519.KeyAgreement.PrivateKey()
        let request = Self.resetRequest(publicKey: requester.publicKey.rawRepresentation)
        Self.serve(request, on: api)
        try await svc.approveResetRequest(request)
        XCTAssertEqual(api.pendingResetGets, 1, "The pending request is read again before the ARK is sealed")
        XCTAssertEqual(api.approveCalls.count, 1)
        XCTAssertEqual(api.approveCalls[0].id, "reset-join")
        XCTAssertEqual(api.approveCalls[0].resolvedBy, try provider.deviceKeyId())
        XCTAssertEqual(try PhiKeyCrypto.openWithPrivateKey(api.approveCalls[0].envelope, privateKey: requester), arkBytes)
        XCTAssertTrue(api.resetRequestDenies.isEmpty)
    }

    /// The key the user judged is the key that gets the envelope: a changed request, a different
    /// join row key, a join row that is not pending, or no pending request releases nothing.
    func testApproveResetRequestRefusesWhatTheUserWasNotShown() async throws {
        let shownKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let otherKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let shown = Self.resetRequest(publicKey: shownKey)
        let cases: [(String, PendingResetRequestDTO??, Data?, String, ResetApprovalCheckError)] = [
            ("request key changed", .some(Self.resetRequest(publicKey: otherKey)), nil, "pending", .mismatch),
            ("request device changed", .some(Self.resetRequest(publicKey: shownKey, deviceKeyId: "other-mac")), nil, "pending", .mismatch),
            ("join row moved", .some(Self.resetRequest(publicKey: shownKey, joinRequestId: "other-join")), nil, "pending", .mismatch),
            ("join row key differs", nil, otherKey, "pending", .mismatch),
            ("join row denied meanwhile", nil, nil, "denied", .noLongerPending),
            ("join row approved meanwhile", nil, nil, "approved", .noLongerPending),
            ("join row expired (past the date)", nil, nil, "expired", .joinRowExpired),
            ("join row in an unknown status", nil, nil, "weird", .mismatch),
            ("expired row with another key", nil, Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation, "expired", .mismatch),
            ("no longer pending", .some(nil), nil, "pending", .noLongerPending),
        ]
        for (name, pending, joinKey, joinStatus, expected) in cases {
            let (api, _, _, svc) = try await unlockedService()
            Self.serve(shown, on: api, joinStatus: joinStatus, joinPublicKey: joinKey, pending: pending)
            do {
                try await svc.approveResetRequest(shown)
                XCTFail("\(name): expected a refusal")
            } catch let error as ResetApprovalCheckError {
                XCTAssertEqual(error, expected, name)
            }
            XCTAssertTrue(api.approveCalls.isEmpty, "\(name): no envelope may be sent")
            XCTAssertEqual(SyncResetApprovalCenter.failureCopy(expected),
                           expected == .mismatch ? ResetApprovalStrings.requestFailedError
                                                 : ResetApprovalStrings.requestExpiredError, name)
        }
    }

    // MARK: Ordinary approval of a start-over request's join row (review finding 1)

    private func ordinaryRow(id: String, key: Data) -> PendingApproval {
        PendingApproval(id: id, name: "New Mac", platform: "macos",
                        verificationCode: PhiKeyCrypto.verificationCode(forPublicKey: key),
                        deadline: Date().addingTimeInterval(900), requestingPublicKey: key)
    }

    /// Where reset requests exist, the ordinary approval reads the pending request afresh: its
    /// join row is refused (the caller takes the code step), another row is approved.
    func testOrdinaryApprovalRefusesAStartOverRequestsJoinRow() async throws {
        let (api, provider, mgr, _) = try await unlockedService()
        let svc = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider, resetRequestsAvailable: true)
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let request = Self.resetRequest(publicKey: key)
        api.pendingResetResults = [.success(request)]
        do {
            try await svc.approve(ordinaryRow(id: request.joinRequestId, key: key))
            XCTFail("a start-over request's join row must not be approved the ordinary way")
        } catch ResetApprovalCheckError.startOverRequest(let found) {
            XCTAssertEqual(found, request)
        }
        XCTAssertTrue(api.approveCalls.isEmpty)
        XCTAssertEqual(api.pendingResetGets, 1, "a fresh read, not a cached one")

        api.pendingResetResults = [.success(request)]
        try await svc.approve(ordinaryRow(id: "ordinary-join", key: key))
        XCTAssertEqual(api.approveCalls.map(\.id), ["ordinary-join"], "another row is an ordinary approval")
        api.pendingResetResults = [.success(nil)]
        try await svc.approve(ordinaryRow(id: "ordinary-join-2", key: key))
        XCTAssertEqual(api.approveCalls.count, 2, "no pending request: ordinary approval")
    }

    /// A failed read approves nothing (fail closed); a build without the routes reads nothing.
    func testOrdinaryApprovalFailsClosedAndIsUnchangedWithoutTheRoutes() async throws {
        let (api, provider, mgr, _) = try await unlockedService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let gated = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider, resetRequestsAvailable: true)
        api.pendingResetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        do {
            try await gated.approve(ordinaryRow(id: "jr", key: key))
            XCTFail("a failed read must approve nothing")
        } catch KeyAPIError.transport {}
        XCTAssertTrue(api.approveCalls.isEmpty)

        let legacy = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider, resetRequestsAvailable: false)
        let before = api.pendingResetGets
        try await legacy.approve(ordinaryRow(id: "jr", key: key))
        XCTAssertEqual(api.pendingResetGets, before, "no reset read where the routes do not exist")
        XCTAssertEqual(api.approveCalls.map(\.id), ["jr"])
    }

    /// Second review, finding A: the ordinary deny is classified like the approval. A start-over
    /// request's join row is refused (the caller takes the request's decline), another row is
    /// denied, a failed read denies nothing, and builds without the routes read nothing.
    func testOrdinaryDenyRefusesAStartOverRequestsJoinRowAndFailsClosed() async throws {
        let (api, provider, mgr, _) = try await unlockedService()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let request = Self.resetRequest(publicKey: key)
        let gated = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider, resetRequestsAvailable: true)
        api.pendingResetResults = [.success(request)]
        do {
            try await gated.deny(ordinaryRow(id: request.joinRequestId, key: key))
            XCTFail("a start-over request's join row must not be denied the ordinary way")
        } catch ResetApprovalCheckError.startOverRequest(let found) {
            XCTAssertEqual(found, request)
        }
        XCTAssertTrue(api.denyCalls.isEmpty)

        api.pendingResetResults = [.success(request)]
        try await gated.deny(ordinaryRow(id: "ordinary-join", key: key))
        XCTAssertEqual(api.denyCalls, ["ordinary-join"])

        api.pendingResetResults = [.failure(KeyAPIError.transport(URLError(.notConnectedToInternet)))]
        do { try await gated.deny(ordinaryRow(id: "jr", key: key)); XCTFail("a failed read must deny nothing") }
        catch KeyAPIError.transport {}
        XCTAssertEqual(api.denyCalls, ["ordinary-join"])

        let legacy = DeviceApprovalService(api: api, keyManager: mgr, deviceKeyProvider: provider, resetRequestsAvailable: false)
        let before = api.pendingResetGets
        try await legacy.deny(ordinaryRow(id: "jr", key: key))
        XCTAssertEqual(api.pendingResetGets, before)
        XCTAssertEqual(api.denyCalls, ["ordinary-join", "jr"])
    }

    func testApproveResetRequestWhenLockedSendsNothing() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let svc = DeviceApprovalService(api: api, keyManager: AccountKeyManager(api: api, deviceKeyProvider: provider),
                                        deviceKeyProvider: provider)
        do {
            try await svc.approveResetRequest(Self.resetRequest(publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation))
            XCTFail("expected notUnlocked")
        } catch DeviceApprovalError.notUnlocked {}
        XCTAssertTrue(api.approveCalls.isEmpty)
    }

    /// **No** denies the reset request itself, with this device's key id.
    func testDeclineResetRequestSendsOwnDeviceKeyId() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let svc = DeviceApprovalService(api: api, keyManager: AccountKeyManager(api: api, deviceKeyProvider: provider),
                                        deviceKeyProvider: provider)
        let request = Self.resetRequest(publicKey: Data(count: 32))
        try await svc.declineResetRequest(request)
        XCTAssertEqual(api.resetRequestDenies.map { $0.operationId.uuidString.lowercased() }, [request.operationId])
        XCTAssertEqual(api.resetRequestDenies.map(\.deviceKeyId), [try provider.deviceKeyId()])
        XCTAssertTrue(api.approveCalls.isEmpty && api.denyCalls.isEmpty, "No does not touch the join routes")
    }

    func testDenyCallsEndpoint() async throws {
        let api = FakeAPI()
        let provider = FakeDeviceKeyProvider()
        let svc = DeviceApprovalService(api: api,
            keyManager: AccountKeyManager(api: api, deviceKeyProvider: provider), deviceKeyProvider: provider)
        let item = PendingApproval(id: "jr-3", name: "Air", platform: "macos", verificationCode: "X",
            deadline: Date(), requestingPublicKey: Data())
        try await svc.deny(item)
        XCTAssertEqual(api.denyCalls, ["jr-3"])
    }
}
