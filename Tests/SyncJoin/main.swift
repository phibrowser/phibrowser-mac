import CryptoKit
import Foundation

// Real crypto, account manager and verification state machine; no Keychain, app host or network.
final class DeviceKeyStore {
    var key = Curve25519.KeyAgreement.PrivateKey()
    var id = "test-device"
    func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey { key }
    func deviceKeyId() throws -> String { id }
    func rotateForCurrentAccount() throws { key = .init() }
}
final class MemoryRegistration: PendingDeviceRegistrationStoring {
    func load(deviceKeyId: String) -> PendingDeviceRegistration? { nil }
    func save(_ registration: PendingDeviceRegistration, deviceKeyId: String) {}
    func clear(deviceKeyId: String) {}
}
struct RemoteProfile: Equatable { let uuid: String }
enum SyncReconfigurationStrings { static let returnToSettings = "Return to settings" }
enum PhiSyncLog { static func describe(_ error: Error) -> String { String(describing: error) } }
func AppLogInfo(_ value: String) {}
func AppLogWarn(_ value: String) {}
func AppLogError(_ value: String) {}
@MainActor final class ProfilePairingGate {
    static let shared = ProfilePairingGate()
    var isPaired = false
    var requiresRecoveryConfirmation = false
    func setRecoveryConfirmationRequired(_ required: Bool) throws { requiresRecoveryConfirmation = required }
    func beginEnrollment() throws {}
}
@MainActor final class SyncKeyController {
    var isRetired = false
    var requiresReconfiguration = false
}
enum InteractiveReauthenticationResult: Equatable { case signedIn, cancelled, wrongAccount, failed }
@MainActor final class AuthManager {
    static let shared = AuthManager()
    func reauthenticateInteractively() async -> InteractiveReauthenticationResult { .failed }
    func cancelOngoingWebAuthentication() {}
}
final class MemoryJournal {
    var data: Data?
    var writes = 0
    lazy var store = SyncResetRequestJournalStore(readData: { [unowned self] in self.data },
        writeData: { [unowned self] in self.data = $0; self.writes += 1; return true })
}

actor JoinAPI: KeyEnvelopeAPI {
    var requests: [String: JoinRequestDTO] = [:]
    var counter = 0
    var registrations = 0
    var account: AccountKeyStateDTO?
    var envelopes: [String: Data] = [:]
    var failDeny = false
    var tooManyPending = false
    var holdPost = false
    var postContinuation: CheckedContinuation<Void, Never>?
    var holdGet = false
    var loseBootstrapResponse = false
    var getContinuation: CheckedContinuation<Void, Never>?
    /// The key state new accounts get, and whether named registrations are refused as stale.
    var keyState: String?
    var refuseNamedRegistration = false
    func configureKeyState(_ keyState: String?, refuseNamed: Bool) {
        self.keyState = keyState; refuseNamedRegistration = refuseNamed
    }
    func configure(holdPost: Bool = false, holdGet: Bool = false, failDeny: Bool = false,
                   tooManyPending: Bool = false) {
        self.holdPost = holdPost; self.holdGet = holdGet; self.failDeny = failDeny
        self.tooManyPending = tooManyPending
    }
    func releasePost() { holdPost = false; postContinuation?.resume(); postContinuation = nil }
    func releaseGet() { holdGet = false; getContinuation?.resume(); getContinuation = nil }
    func simulateLostBootstrapResponse() { loseBootstrapResponse = true }
    func pendingIDs() -> Set<String> { Set(requests.values.filter { $0.status == "pending" }.map(\.requestId)) }
    func setStatus(_ id: String, _ status: String, envelope: Data = Data(), keyStateId: String? = nil) throws {
        guard let old = requests[id] else { throw JoinRequestError.notFound }
        requests[id] = JoinRequestDTO(requestId: id, requestingPublicKey: old.requestingPublicKey,
            name: old.name, platform: old.platform, status: status, grantedArkEnvelope: envelope,
            createdAt: old.createdAt, resolvedByDeviceKeyId: nil, grantedKeyStateId: keyStateId)
    }
    func listDevices() async throws -> [AccountDeviceDTO] { [] }
    func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> AccountCreation {
        if account != nil { return .alreadyInitialized }
        account = AccountKeyStateDTO(recoverySalt: salt, kdfVersion: kdfVersion, kdfParams: kdfParams, recoveryArkEnvelope: recoveryEnvelope, arkGeneration: 1, keyStateId: keyState)
        if loseBootstrapResponse { throw URLError(.networkConnectionLost) }
        return .created(keyStateId: keyState)
    }
    func getAccount() async throws -> AccountKeyStateDTO? { account }
    func postDevice(deviceKeyId: String, publicKey: Data, name: String, platform: String, arkEnvelope: Data?,
                    keyStateId: String?) async throws {
        if refuseNamedRegistration, keyStateId != nil { throw KeyAPIError.keyStateChanged }
        registrations += 1; envelopes[deviceKeyId] = arkEnvelope
    }
    func getDeviceEnvelope(deviceKeyId: String) async throws -> DeviceEnvelopeDTO? {
        envelopes[deviceKeyId].map { DeviceEnvelopeDTO(arkEnvelope: $0) }
    }
    func putDeviceEnvelope(deviceKeyId: String, arkEnvelope: Data, keyStateId: String?) async throws {}
    func revokeDevice(deviceKeyId: String) async throws {}
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws {}
    func postJoinRequest(publicKey: Data, name: String, platform: String) async throws -> String {
        if tooManyPending { throw JoinRequestError.tooManyPending }
        counter += 1
        let id = "join-\(counter)"
        requests[id] = JoinRequestDTO(requestId: id, requestingPublicKey: publicKey, name: name, platform: platform,
            status: "pending", grantedArkEnvelope: Data(), createdAt: Date(), resolvedByDeviceKeyId: nil)
        if holdPost { await withCheckedContinuation { postContinuation = $0 } }
        return id
    }
    func listPendingJoinRequests() async throws -> [JoinRequestSummaryDTO] {
        requests.values.filter { $0.status == "pending" }.map {
            JoinRequestSummaryDTO(requestId: $0.requestId, requestingPublicKey: $0.requestingPublicKey,
                name: $0.name, platform: $0.platform, status: $0.status, createdAt: $0.createdAt)
        }
    }
    func getJoinRequest(id: String) async throws -> JoinRequestDTO {
        guard let dto = requests[id] else { throw JoinRequestError.notFound }
        if holdGet { await withCheckedContinuation { getContinuation = $0 } }
        return dto
    }
    var failApprove = false
    var approvals: [(id: String, resolvedBy: String)] = []
    func failApprovals(_ fail: Bool) { failApprove = fail }
    func approveJoinRequest(id: String, grantedArkEnvelope: Data, resolvedByDeviceKeyId: String,
                            keyStateId: String?) async throws {
        if failApprove { throw URLError(.notConnectedToInternet) }
        guard let dto = requests[id] else { throw JoinRequestError.notFound }
        guard dto.status == "pending" else { throw JoinRequestError.notPending }
        try setStatus(id, "approved", envelope: grantedArkEnvelope)
        approvals.append((id, resolvedByDeviceKeyId))
        // The server's side effect: approving a reset request's join row approves the request.
        for (op, row) in resets where row.joinRequestId == id && row.status == "pending" { resetStatus(op, "approved") }
    }
    func denyJoinRequest(id: String) async throws {
        if failDeny { throw URLError(.notConnectedToInternet) }
        guard let dto = requests[id] else { throw JoinRequestError.notFound }
        guard dto.status == "pending" else { throw JoinRequestError.notPending }
        try setStatus(id, "denied")
    }
    func listProfiles() async throws -> [ProfileSummaryDTO] { [] }
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO? { nil }
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool {
        throw URLError(.unsupportedURL)
    }
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool { true }
    func getDomainKey(domain: String) async throws -> DomainKeyDTO? { nil }
    func putDomainKey(domain: String, envelope: Data) async throws -> Bool { true }
    func putBoundDomainKey(keyStateId: String, domain: String, envelope: Data) async throws -> BoundDomainKeyWrite { .written }

    // Reset requests: one row per operation; `resetStatus` moves it like the server would.
    var resets: [UUID: ResetRequestDTO] = [:]
    var resetRequesters: [UUID: (deviceKeyId: String, publicKey: Data, name: String, platform: String)] = [:]
    var pendingResetGets = 0
    var resetDenials: [(operationId: UUID, deviceKeyId: String)] = []
    func getPendingResetRequest() async throws -> PendingResetRequestDTO? {
        pendingResetGets += 1
        guard let (op, row) = resets.first(where: { $0.value.status == "pending" }),
              let who = resetRequesters[op] else { return nil }
        return PendingResetRequestDTO(operationId: row.operationId, deviceKeyId: who.deviceKeyId,
            requestingPublicKey: who.publicKey, requestingName: who.name, requestingPlatform: who.platform,
            createdAt: row.createdAt, executeAfter: row.executeAfter, joinRequestId: row.joinRequestId)
    }
    func denyResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        guard let row = resets[operationId] else { throw ResetRequestError.notFound }
        guard row.status == "pending" else { throw ResetRequestError.notPending(status: row.status) }
        resetDenials.append((operationId, deviceKeyId))
        resetStatus(operationId, "denied")
        try setStatus(row.joinRequestId, "denied")
    }
    var resetPutError: Error?
    var resetExecuteError: Error?
    var resetCancelError: Error?
    var journalAtPut: Data??
    var observeJournal: (() -> Data?)?
    func setObserver(_ observe: @escaping () -> Data?) { observeJournal = observe }
    func failResetPut(_ error: Error?) { resetPutError = error }
    func failResetExecute(_ error: Error?) { resetExecuteError = error }
    func failResetCancel(_ error: Error?) { resetCancelError = error }
    func resetStatus(_ operation: UUID, _ status: String, executeAfter: Date? = nil) {
        guard let old = resets[operation] else { return }
        resets[operation] = ResetRequestDTO(operationId: old.operationId, status: status, createdAt: old.createdAt,
                                            executeAfter: executeAfter ?? old.executeAfter, joinRequestId: old.joinRequestId)
    }
    func putResetRequest(operationId: UUID, deviceKeyId: String, publicKey: Data,
                         name: String, platform: String) async throws -> ResetRequestDTO {
        journalAtPut = .some(observeJournal?())
        if let resetPutError { throw resetPutError }
        if let row = resets[operationId] { return row }
        counter += 1
        let joinId = "join-\(counter)"
        requests[joinId] = JoinRequestDTO(requestId: joinId, requestingPublicKey: publicKey, name: name, platform: platform,
            status: "pending", grantedArkEnvelope: Data(), createdAt: Date(), resolvedByDeviceKeyId: nil)
        let row = ResetRequestDTO(operationId: operationId.uuidString.lowercased(), status: "pending", createdAt: Date(),
                                  executeAfter: Date().addingTimeInterval(48 * 3600), joinRequestId: joinId)
        resets[operationId] = row
        resetRequesters[operationId] = (deviceKeyId, publicKey, name, platform)
        return row
    }
    func getResetRequest(operationId: UUID) async throws -> ResetRequestDTO {
        guard let row = resets[operationId] else { throw ResetRequestError.notFound }
        return row
    }
    func cancelResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        if let resetCancelError { throw resetCancelError }
        guard let row = resets[operationId] else { throw ResetRequestError.notFound }
        guard row.status == "pending" else { throw ResetRequestError.notPending(status: row.status) }
        resetStatus(operationId, "cancelled")
        try setStatus(row.joinRequestId, "denied")
    }
    func executeResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        if let resetExecuteError { throw resetExecuteError }
        guard let row = resets[operationId] else { throw ResetRequestError.notFound }
        guard Date() >= row.executeAfter else { throw ResetRequestError.tooEarly(executeAfter: row.executeAfter) }
        resets = [:]; requests = [:]; account = nil; envelopes = [:]
    }
}

@main struct JoinTests {
    static func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw NSError(domain: message, code: 1) }
    }
    static func eventually(_ message: String, _ predicate: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw NSError(domain: message, code: 1)
    }
    @MainActor static func main() async throws {
        let api = JoinAPI(), provider = DeviceKeyStore()
        let manager = AccountKeyManager(api: api, deviceKeyProvider: provider, pendingRegistrations: MemoryRegistration())
        let vm = KeyLayerViewModel(manager: manager, beginEnrollment: {})
        await vm.startJoinRequest()
        vm.cancelJoin()
        try await eventually("Cancel must withdraw the server request") { await api.pendingIDs().isEmpty }
        await vm.startJoinRequest()
        vm.showRecoveryEntry()
        try await eventually("Recovery entry must withdraw the server request") { await api.pendingIDs().isEmpty }
        await vm.startJoinRequest()
        vm.cancelFlow()
        try await eventually("Closing setup must withdraw the server request") { await api.pendingIDs().isEmpty }

        // Requests left by an older build or a failed cancellation must not accumulate.
        let own = provider.key.publicKey.rawRepresentation
        _ = try await api.postJoinRequest(publicKey: own, name: "Sansa", platform: "macos")
        _ = try await api.postJoinRequest(publicKey: own, name: "Sansa", platform: "macos")
        let other = try await api.postJoinRequest(publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                               name: "Sansa", platform: "macos")
        let ticket = try await manager.requestJoinApproval()
        try require(await api.pendingIDs() == [other, ticket.requestId], "Replace only pending requests with this exact device public key")

        await api.configure(failDeny: true)
        let before = await api.counter
        do { _ = try await manager.requestJoinApproval(); throw NSError(domain: "Must fail when withdrawal fails", code: 1) }
        catch is URLError {}
        try require(await api.counter == before, "Failed withdrawal must not create another request")
        await api.configure()

        // Cancellation while POST is suspended must also withdraw its late response.
        await api.configure(holdPost: true)
        let old = Task { await vm.startJoinRequest() }
        try await eventually("POST must suspend") { await api.postContinuation != nil }
        vm.cancelJoin()
        let replacement = Task { await vm.startJoinRequest() }
        await api.releasePost()
        await old.value
        await replacement.value
        try require(await api.pendingIDs().count == 2, "Fast restart must leave only the other device and the current request")
        guard case .waitingForApproval = vm.phase else { throw NSError(domain: "Replacement must wait for approval", code: 1) }

        // A delayed approved GET from a cancelled request must not register/unlock this device.
        let current = await api.pendingIDs().subtracting([other]).first!
        let envelope = try PhiKeyCrypto.sealToPublicKey(Data(count: 32), recipient: provider.key.publicKey)
        try await api.setStatus(current, "approved", envelope: envelope)
        await api.configure(holdGet: true)
        let poll = Task { await vm.pollOnce() }
        try await eventually("GET must suspend") { await api.getContinuation != nil }
        vm.cancelJoin()
        await api.releaseGet()
        await poll.value
        try require(await api.registrations == 0 && manager.currentARK == nil, "Cancelled approval response must not enroll the device")
        try require(vm.phase == .chooseJoinMethod, "Cancelled poll cannot advance setup")
        // The surviving request must still complete the ordinary approval flow.
        await vm.startJoinRequest()
        let final = await api.pendingIDs().subtracting([other]).first!
        try await api.setStatus(final, "approved", envelope: envelope)
        await vm.pollOnce()
        try require(vm.phase == .readyToPair && manager.currentARK != nil, "Current approval must advance to matching")
        try require(await api.registrations == 1, "Only the current approval may register this device")

        // A full server-side request queue is not a connection failure: retrying the same
        // request cannot help, so the user is pointed at the recovery code instead.
        let freshAPI = JoinAPI()
        let fresh = KeyLayerViewModel(manager: AccountKeyManager(api: freshAPI, deviceKeyProvider: DeviceKeyStore(),
                                                                 pendingRegistrations: MemoryRegistration()),
                                      beginEnrollment: {})
        await freshAPI.configure(tooManyPending: true)
        await fresh.startJoinRequest()
        try require(fresh.phase == .error(KeyLayerStrings.tooManyJoinRequests), "Too many pending requests must keep its own message")
        // Retry from an error re-derives the route. An account no device has initialized
        // must return to first-device setup, not to a join choice where nothing can work.
        await freshAPI.configure()
        await fresh.retrySetup()
        try require(fresh.phase == .introduction, "Retry on an uninitialized account must return to first-device setup")
        let bootstrapAPI = JoinAPI()
        let bootstrapManager = AccountKeyManager(api: bootstrapAPI,
            deviceKeyProvider: DeviceKeyStore(), pendingRegistrations: MemoryRegistration())
        let bootstrap = KeyLayerViewModel(manager: bootstrapManager, beginEnrollment: {})
        var verified = 0
        bootstrap.onVerified = { verified += 1 }
        await bootstrap.startBootstrap()
        guard case .showingRecoveryCode(let savedCode) = bootstrap.phase else { fatalError("Expected one-time code display") }
        await bootstrap.confirmSaved()
        try require(verified == 0 && bootstrap.phase != .readyToPair,
                    "Acknowledging a saved code must require re-entry before verification")
        try require(bootstrap.phase == .confirmingRecoveryCode && bootstrap.recoveryInput.isEmpty,
                    "Next screen must hide the code and start with empty input")
        try require(bootstrap.canShowRecoveryCodeAgain, "Confirmation must offer Back while the shown code is still in memory")
        bootstrap.showRecoveryCodeAgain()
        try require(bootstrap.phase == .showingRecoveryCode(savedCode) && ProfilePairingGate.shared.requiresRecoveryConfirmation,
                    "Back must re-display the same code and keep sync gated")
        await bootstrap.confirmSaved()
        await bootstrap.submitRecoveryCode("bad-code")
        try require(bootstrap.phase == .confirmingRecoveryCode && bootstrap.inputError != nil && verified == 0,
                    "Invalid input must stay in confirmation and keep sync gated")
        let unrelatedCode = try RecoveryCode.generate().display
        await bootstrap.submitRecoveryCode(unrelatedCode)
        try require(bootstrap.phase == .confirmingRecoveryCode && bootstrap.inputError != nil,
                    "A valid but different recovery code must be rejected")
        let reopened = KeyLayerViewModel(manager: bootstrapManager, beginEnrollment: {})
        await reopened.beginSetup()
        try require(reopened.phase == .confirmingRecoveryCode && !reopened.canShowRecoveryCodeAgain,
                    "Unlocked device must still verify after reopening setup, with no code left to show")
        await bootstrap.submitRecoveryCode(savedCode.lowercased().replacingOccurrences(of: "-", with: " "))
        try require(verified == 1 && bootstrap.phase == .readyToPair && bootstrap.recoveryInput.isEmpty
                    && !bootstrap.canShowRecoveryCodeAgain,
                    "Only a matching code advances to pairing, clears input and drops the code from memory")
        try require(!ProfilePairingGate.shared.requiresRecoveryConfirmation && !ProfilePairingGate.shared.isPaired,
                    "Verification clears the pending flag but does not complete pairing")
        let lostAPI = JoinAPI()
        await lostAPI.simulateLostBootstrapResponse()
        let lostManager = AccountKeyManager(api: lostAPI, deviceKeyProvider: DeviceKeyStore(),
                                           pendingRegistrations: MemoryRegistration())
        var lostPending = false
        let lostBootstrap = KeyLayerViewModel(manager: lostManager, beginEnrollment: {},
            recoveryConfirmationRequired: { lostPending }, setRecoveryConfirmationRequired: { lostPending = $0 })
        await lostBootstrap.startBootstrap()
        try require(!lostPending, "Failed bootstrap must not demand confirmation of a code that was never displayed")
        await lostBootstrap.beginSetup()
        try require(lostBootstrap.phase == .chooseJoinMethod,
                    "An uncertain bootstrap must use ordinary account recovery instead of claiming the code was saved")

        let storageAPI = JoinAPI()
        let storageManager = AccountKeyManager(api: storageAPI, deviceKeyProvider: DeviceKeyStore(),
                                              pendingRegistrations: MemoryRegistration())
        var storagePending = false
        var rejectSave = true
        let storage = KeyLayerViewModel(manager: storageManager, beginEnrollment: {},
            recoveryConfirmationRequired: { storagePending }, setRecoveryConfirmationRequired: {
                if rejectSave { throw NSError(domain: "disk write failed", code: 1) }
                storagePending = $0
            })
        await storage.startBootstrap()
        let failedAccount = await storageAPI.account
        try require(storage.phase != .error(KeyLayerStrings.connectionFailed) && failedAccount == nil,
                    "Local enrollment write failure must stop bootstrap and report a local storage error")
        rejectSave = false
        await storage.startBootstrap()
        guard case .showingRecoveryCode(let storageCode) = storage.phase else { fatalError("Expected saved-code display") }
        await storage.confirmSaved()
        rejectSave = true
        await storage.submitRecoveryCode(storageCode)
        try require(storage.phase == .confirmingRecoveryCode && storagePending
                    && storage.inputError != nil && storage.inputError != KeyLayerStrings.connectionFailed,
                    "Confirmation write failure must retain the gate and report storage rather than connectivity")
        rejectSave = false
        await storage.submitRecoveryCode(storageCode)
        try require(storage.phase == .readyToPair && !storagePending,
                    "A successful local write retry may release the confirmation gate")
        let alreadyInitialized = KeyLayerViewModel(manager: storageManager, beginEnrollment: {},
            recoveryConfirmationRequired: { storagePending }, setRecoveryConfirmationRequired: {
                if !$0 { throw NSError(domain: "disk write failed", code: 1) }
                storagePending = true
            })
        await alreadyInitialized.startBootstrap()
        try require(alreadyInitialized.phase == .error(KeyLayerStrings.saveFailed),
                    "Failed flag cleanup after an existing account must report storage failure")
        // key_state_changed: the ARK in hand is from before an account reset. Each flow lands
        // on a path that starts again from the account as it is now.
        let staleAPI = JoinAPI()
        await staleAPI.configureKeyState("ks-1", refuseNamed: true)
        let staleManager = AccountKeyManager(api: staleAPI, deviceKeyProvider: DeviceKeyStore(),
                                             pendingRegistrations: MemoryRegistration())
        var stalePending = false
        let staleBootstrap = KeyLayerViewModel(manager: staleManager, beginEnrollment: {},
            recoveryConfirmationRequired: { stalePending }, setRecoveryConfirmationRequired: { stalePending = $0 })
        await staleBootstrap.startBootstrap()
        try require(staleBootstrap.phase == .error(KeyLayerStrings.connectionFailed) && !stalePending
                    && staleManager.currentARK == nil, "A stale bootstrap shows the retryable error and keeps no ARK")
        await staleBootstrap.retrySetup()
        try require(staleBootstrap.phase == .chooseJoinMethod, "Retry routes from the account as it is now")
        let recoveryAPI = JoinAPI()
        await recoveryAPI.configureKeyState("ks-1", refuseNamed: false)
        let code = try await AccountKeyManager(api: recoveryAPI, deviceKeyProvider: DeviceKeyStore(),
                                               pendingRegistrations: MemoryRegistration()).bootstrap()
        await recoveryAPI.configureKeyState("ks-1", refuseNamed: true)
        let staleRecovery = KeyLayerViewModel(manager: AccountKeyManager(api: recoveryAPI, deviceKeyProvider: DeviceKeyStore(),
            pendingRegistrations: MemoryRegistration()), beginEnrollment: {})
        staleRecovery.showRecoveryEntry()
        await staleRecovery.submitRecoveryCode(code)
        try require(staleRecovery.phase == .enteringRecoveryCode && staleRecovery.inputError == KeyLayerStrings.connectionFailed,
                    "A stale recovery stays on code entry with the retryable error")
        let joinAPI = JoinAPI(), joinProvider = DeviceKeyStore()
        await joinAPI.configureKeyState(nil, refuseNamed: true)
        let joinManager = AccountKeyManager(api: joinAPI, deviceKeyProvider: joinProvider,
                                            pendingRegistrations: MemoryRegistration())
        let staleJoin = KeyLayerViewModel(manager: joinManager, beginEnrollment: {})
        await staleJoin.startJoinRequest()
        let staleTicket = await joinAPI.pendingIDs().first!
        try await joinAPI.setStatus(staleTicket, "approved",
            envelope: try PhiKeyCrypto.sealToPublicKey(Data(count: 32), recipient: joinProvider.key.publicKey), keyStateId: "ks-0")
        await staleJoin.pollOnce()
        try require(staleJoin.phase == .joinExpired && joinManager.currentARK == nil,
                    "A stale grant shows the expired request page, which offers to start again")
        print("PASS key_state_changed: bootstrap error with Try again, recovery entry error, join request expired")
        try await resetRequestCases()
        try await resetApprovalCases()
        print("PASS bootstrap failures: lost response uses ordinary recovery; local write errors keep their own message and gate")
        print("PASS recovery confirmation: one-time display, Back to the shown code, wrong/checksummed codes, normalized input, reopen, gating")
        print("PASS join lifecycle: cancel/recovery/close, stale tickets, exact-key isolation, failed withdrawal, late POST, cancelled approval, too-many-pending, retry routing")
    }

    /// Starting over without the old data (docs/sync.md): journal first, the waiting page on
    /// reopen, the approved join, execution into first-device setup, and transport failures.
    @MainActor static func resetRequestCases() async throws {
        func fixture(signIn: InteractiveReauthenticationResult = .signedIn)
            async -> (JoinAPI, DeviceKeyStore, AccountKeyManager, MemoryJournal, KeyLayerViewModel) {
            let api = JoinAPI(), provider = DeviceKeyStore(), journal = MemoryJournal()
            _ = try? await api.putAccount(salt: Data(count: 16), kdfVersion: "v1", kdfParams: Data("{}".utf8),
                                          recoveryEnvelope: Data())
            let manager = AccountKeyManager(api: api, deviceKeyProvider: provider, pendingRegistrations: MemoryRegistration())
            let vm = KeyLayerViewModel(manager: manager, beginEnrollment: {}, resetJournal: journal.store, startOverOffered: true,
                                       reauthenticate: { signIn }, cancelReauthentication: {})
            await api.setObserver { journal.data }
            return (api, provider, manager, journal, vm)
        }

        // The third choice exists only after the probe saw an account without an envelope.
        var (api, provider, manager, journal, vm) = await fixture()
        try require(!vm.canStartOver, "No third choice before the account probe")
        await vm.beginSetup()
        try require(vm.phase == .chooseJoinMethod && vm.canStartOver, "Existing account without envelope offers the third choice")
        // An outstanding approval ticket is withdrawn, and the journal is written before the PUT.
        await vm.startJoinRequest()
        vm.showStartOver()
        try require(vm.phase == .resetExplanation, "The third choice opens the explanation")
        await vm.continueStartOver()
        guard case .waitingForReset(let executeAfter) = vm.phase else { throw NSError(domain: "Expected the waiting page", code: 1) }
        try require(await api.pendingIDs().count == 1, "Only the reset request's own join row is pending")
        let atPut = await api.journalAtPut
        try require(atPut != nil && atPut! != nil, "The journal must exist before the PUT is sent")
        let saved = journal.store.load()!
        try require(saved.executeAfter != nil && abs(saved.executeAfter!.timeIntervalSince(executeAfter)) < 0.01
                    && saved.joinRequestId != nil, "The answered request records its date and join row")
        // Close and reopen: the window lands on the waiting page from the journal.
        vm.cancelFlow()
        let reopened = KeyLayerViewModel(manager: manager, beginEnrollment: {}, resetJournal: journal.store, startOverOffered: true,
                                         reauthenticate: { .signedIn }, cancelReauthentication: {})
        await reopened.beginSetup()
        guard case .waitingForReset(let shown) = reopened.phase, abs(shown.timeIntervalSince(saved.executeAfter!)) < 0.01 else {
            throw NSError(domain: "A reopened window lands on the waiting page", code: 1)
        }
        // "Yes, it was me": the join row is approved, the reset row is approved.
        let envelope = try PhiKeyCrypto.sealToPublicKey(Data(count: 32), recipient: provider.key.publicKey)
        try await api.setStatus(saved.joinRequestId!, "approved", envelope: envelope)
        await api.resetStatus(saved.operationId, "approved")
        await reopened.pollResetOnce()
        try require(reopened.phase == .readyToPair && manager.currentARK != nil && journal.data == nil,
                    "Approval continues through the approved join and clears the journal")
        reopened.stopPolling()

        // The date passes with nobody answering and the waiting page still open: the window
        // asks, and Continue executes, then first-device setup.
        (api, provider, manager, journal, vm) = await fixture()
        await vm.beginSetup()
        vm.showStartOver()
        await vm.continueStartOver()
        let op = journal.store.load()!.operationId
        await api.resetStatus(op, "pending", executeAfter: Date().addingTimeInterval(-1))
        await vm.pollResetOnce()
        let waitingForContinue = await api.resets[op]?.status
        try require(vm.phase == .resetReady && waitingForContinue == "pending" && journal.data != nil,
                    "Nothing is executed at the date without Continue")
        await vm.continueReadyStartOver()
        try require(vm.phase == .introduction && journal.data == nil && !vm.canStartOver,
                    "An executed request clears the journal and routes to first-device setup")

        // A window opened after the date asks first: nothing is deleted until Continue.
        (api, provider, manager, journal, vm) = await fixture()
        await vm.beginSetup()
        vm.showStartOver()
        await vm.continueStartOver()
        let due = journal.store.load()!.operationId
        vm.cancelFlow()
        await api.resetStatus(due, "pending", executeAfter: Date().addingTimeInterval(-1))
        let late = KeyLayerViewModel(manager: manager, beginEnrollment: {}, resetJournal: journal.store, startOverOffered: true,
                                     reauthenticate: { .signedIn }, cancelReauthentication: {})
        await late.beginSetup()
        let untouched = await api.resets[due]?.status
        try require(late.phase == .resetReady && untouched == "pending" && journal.data != nil,
                    "A request found past its date waits for Continue")
        await late.continueReadyStartOver()
        try require(late.phase == .introduction && journal.data == nil, "Continue executes the request")

        // Cancel request fails offline on the waiting page; back online after the date the
        // window asks instead of executing.
        (api, provider, manager, journal, vm) = await fixture()
        await vm.beginSetup()
        vm.showStartOver()
        await vm.continueStartOver()
        let unwanted = journal.store.load()!.operationId
        await api.failResetCancel(URLError(.notConnectedToInternet))
        await vm.cancelResetRequest()
        guard case .waitingForReset = vm.phase else { throw NSError(domain: "A failed cancel stays on the waiting page", code: 1) }
        await api.failResetCancel(nil)
        await api.resetStatus(unwanted, "pending", executeAfter: Date().addingTimeInterval(-1))
        await vm.pollResetOnce()
        let kept2 = await api.resets[unwanted]?.status
        try require(vm.phase == .resetReady && kept2 == "pending" && journal.data != nil,
                    "A request the user tried to cancel is not executed at its date")
        // A window opened later, before the date and left open, does not execute it either.
        vm.cancelFlow()
        await api.resetStatus(unwanted, "pending", executeAfter: Date().addingTimeInterval(3600))
        let afterCancel = KeyLayerViewModel(manager: manager, beginEnrollment: {}, resetJournal: journal.store, startOverOffered: true,
                                         reauthenticate: { .signedIn }, cancelReauthentication: {})
        await afterCancel.beginSetup()
        guard case .waitingForReset = afterCancel.phase else { throw NSError(domain: "The afterCancel window waits", code: 1) }
        await api.resetStatus(unwanted, "pending", executeAfter: Date().addingTimeInterval(-1))
        await afterCancel.pollResetOnce()
        let kept3 = await api.resets[unwanted]?.status
        try require(afterCancel.phase == .resetReady && kept3 == "pending",
                    "A later window asks at the date too")
        await afterCancel.cancelResetRequest()
        try require(afterCancel.phase == .chooseJoinMethod && journal.data == nil, "Cancel request from the ready page withdraws it")

        // A transport failure keeps the journal; Retry replays the same operation.
        (api, provider, manager, journal, vm) = await fixture()
        await vm.beginSetup()
        await api.failResetPut(URLError(.notConnectedToInternet))
        vm.showStartOver()
        await vm.continueStartOver()
        try require(vm.phase == .resetError(ResetRequestStrings.requestFailed) && journal.store.load() != nil,
                    "A transport failure keeps the journal and offers Retry")
        let kept = journal.store.load()!.operationId
        await api.failResetPut(nil)
        await vm.retryReset()
        guard case .waitingForReset = vm.phase else { throw NSError(domain: "Retry must reach the waiting page", code: 1) }
        try require(journal.store.load()!.operationId == kept, "Retry sends the journaled operation again")
        // Cancel request withdraws it on the server and drops the journal.
        await vm.cancelResetRequest()
        try require(vm.phase == .chooseJoinMethod && journal.data == nil, "Cancel request returns to the join choice")
        let cancelled = await api.resets[kept]?.status
        try require(cancelled == "cancelled", "The server row is cancelled")
        vm.stopPolling()

        // A cancelled sign-in returns to the explanation and sends nothing.
        (api, provider, manager, journal, vm) = await fixture(signIn: .cancelled)
        await vm.beginSetup()
        vm.showStartOver()
        await vm.continueStartOver()
        try require(vm.phase == .resetExplanation && journal.data == nil, "Cancelled sign-in goes back to the explanation")
        let puts = await api.resets.count
        try require(puts == 0, "Nothing is requested without the fresh sign-in")
        _ = provider
        print("PASS reset request: third choice gating, journal before PUT, reopen lands on waiting, approval joins, execution routes to first-device setup, a late window asks before executing, a failed cancel stops the execution in this and later windows, transport retry keeps the operation, cancel, cancelled sign-in")
    }

    /// Answering a request to start over on a Mac that is set up for sync (docs/sync.md): the
    /// requesting Mac B and the enrolled Mac A share one fake server. Yes approves the request's
    /// join row with A's account key and B joins; No denies it and B shows the declined page;
    /// closing the alert decides nothing and never prompts again this launch.
    @MainActor static func resetApprovalCases() async throws {
        final class Presenter: SyncResetApprovalPresenting {
            var choice: SyncResetPromptChoice? = .dismiss
            var prompts: [PendingResetRequestDTO] = []
            var outcomes: [SyncResetAnswerOutcome] = []
            var held: (isCurrent: () -> Bool, answer: (SyncResetPromptChoice) -> Void)?
            func presentPrompt(_ request: PendingResetRequestDTO, canApprove: @escaping @MainActor () -> Bool,
                               isCurrent: @escaping @MainActor () -> Bool,
                               answer: @escaping @MainActor (SyncResetPromptChoice) -> Void) {
                prompts.append(request)
                guard let choice else { held = (isCurrent, answer); return }
                guard isCurrent() else { return }
                answer(choice)
            }
            func presentOutcome(_ outcome: SyncResetAnswerOutcome) { outcomes.append(outcome) }
            /// The code step: `sameCode` is the user's comparison; `beforeConfirm` runs first.
            var sameCode = true
            var codes: [String] = []
            var beforeConfirm: (() -> Void)?
            func presentCodeConfirmation(_ request: PendingResetRequestDTO, code: String,
                                         isCurrent: @escaping @MainActor () -> Bool,
                                         confirm: @escaping @MainActor (Bool) -> Void) {
                codes.append(code)
                beforeConfirm?()
                confirm(isCurrent() && sameCode)
            }
        }
        func waitFor(_ what: String, _ condition: () async -> Bool) async throws {
            for _ in 0..<200 {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            throw NSError(domain: "Timed out waiting for: \(what)", code: 1)
        }
        struct Macs {
            let api: JoinAPI
            let managerA: AccountKeyManager
            let keyA: DeviceKeyStore
            let keyB: DeviceKeyStore
            let managerB: AccountKeyManager
            let vmB: KeyLayerViewModel
            let journal: MemoryJournal
            let center: SyncResetApprovalCenter
            let presenter: Presenter
        }
        func twoMacs() async throws -> Macs {
            let api = JoinAPI()
            let keyA = DeviceKeyStore(); keyA.id = "enrolled-mac"
            let managerA = AccountKeyManager(api: api, deviceKeyProvider: keyA, pendingRegistrations: MemoryRegistration())
            _ = try await managerA.bootstrap()
            let keyB = DeviceKeyStore(); keyB.id = "requesting-mac"
            let journal = MemoryJournal()
            let managerB = AccountKeyManager(api: api, deviceKeyProvider: keyB, pendingRegistrations: MemoryRegistration())
            let vmB = KeyLayerViewModel(manager: managerB, beginEnrollment: {}, resetJournal: journal.store,
                                        startOverOffered: true,
                                        reauthenticate: { .signedIn }, cancelReauthentication: {})
            await vmB.beginSetup()
            vmB.showStartOver()
            await vmB.continueStartOver()
            guard case .waitingForReset = vmB.phase else { throw NSError(domain: "B must be waiting", code: 1) }
            let approvalsA = DeviceApprovalService(api: api, keyManager: managerA, deviceKeyProvider: keyA)
            let center = SyncResetApprovalCenter(approvals: approvalsA, isEnrolled: { managerA.currentARK != nil },
                                                 ledger: SyncResetPromptLedger(), requestsAvailable: true)
            let presenter = Presenter()
            center.presenter = presenter
            return Macs(api: api, managerA: managerA, keyA: keyA, keyB: keyB, managerB: managerB, vmB: vmB,
                        journal: journal, center: center, presenter: presenter)
        }

        // Yes: A seals its account key to B's public key on the request's join row; B joins.
        var macs = try await twoMacs()
        macs.presenter.choice = .approve
        let found = await macs.center.check(.unlock)
        try require(found != nil && macs.presenter.prompts.count == 1, "A pending request prompts once after unlock")
        let prompted = macs.presenter.prompts[0]
        try require(prompted.requestingPublicKey == macs.keyB.key.publicKey.rawRepresentation
                    && prompted.deviceKeyId == "requesting-mac" && prompted.requestingPlatform == "macos"
                    && prompted.executeAfter > prompted.createdAt,
                    "The prompt carries the requester's identity and both dates")
        let presenterYes = macs.presenter
        try await waitFor("the approval outcome") { !presenterYes.outcomes.isEmpty }
        // The code A asked the user to compare is the code B shows on its waiting page.
        try require(macs.vmB.startOverCode != nil && macs.presenter.codes == [macs.vmB.startOverCode!]
                    && macs.vmB.startOverCode == PhiKeyCrypto.verificationCode(forPublicKey: macs.keyB.key.publicKey.rawRepresentation),
                    "A's code step shows the code B shows for its own key")
        try require(macs.presenter.outcomes == [.approved], "Yes reports that nothing was deleted")
        let approvals = await macs.api.approvals
        try require(approvals.count == 1 && approvals[0].id == prompted.joinRequestId
                    && approvals[0].resolvedBy == "enrolled-mac", "Yes approves the request's join row as this Mac")
        let joinRow = try await macs.api.getJoinRequest(id: prompted.joinRequestId)
        let opened = try PhiKeyCrypto.openWithPrivateKey(joinRow.grantedArkEnvelope, privateKey: macs.keyB.key)
        try require(opened == macs.managerA.currentARK!.withUnsafeBytes { Data($0) },
                    "The envelope opens to A's account key with B's private key")
        let resetStatus = await macs.api.resets.values.first?.status
        try require(resetStatus == "approved", "The server marks the reset approved with the join")
        await macs.vmB.pollResetOnce()
        try require(macs.vmB.phase == .readyToPair && macs.managerB.currentARK != nil && macs.journal.data == nil,
                    "B continues through the approved join; nothing was deleted")
        macs.vmB.stopPolling()
        try require(await macs.center.check(.settings) == nil && macs.presenter.prompts.count == 1,
                    "A resolved request is no longer pending and prompts nothing")

        // No: A declines with its own key id; B shows the declined page; A keeps its key.
        macs = try await twoMacs()
        macs.presenter.choice = .decline
        await macs.center.check(.accountEvent)
        let presenterNo = macs.presenter
        try await waitFor("the decline outcome") { !presenterNo.outcomes.isEmpty }
        try require(macs.presenter.outcomes == [.declined], "No shows the compromise warning")
        let denials = await macs.api.resetDenials
        try require(denials.count == 1 && denials[0].deviceKeyId == "enrolled-mac", "No denies as this Mac")
        let noApprovals = await macs.api.approvals
        try require(noApprovals.isEmpty && macs.managerA.currentARK != nil, "No approves nothing and keeps A's key")
        await macs.vmB.pollResetOnce()
        try require(macs.vmB.phase == .resetRefused(.denied) && macs.journal.data == nil,
                    "B shows that another Mac declined")
        macs.vmB.stopPolling()

        // Closing decides nothing, never prompts again this launch, and the banner still answers.
        macs = try await twoMacs()
        macs.presenter.choice = .dismiss
        await macs.center.check(.unlock)
        await macs.center.check(.accountEvent)
        await macs.center.check(.fallbackPoll)
        try require(macs.presenter.prompts.count == 1 && macs.presenter.outcomes.isEmpty,
                    "A closed alert is not shown again and reports nothing")
        let stillPending = await macs.api.resets.values.first?.status
        try require(stillPending == "pending" && macs.center.pending != nil, "Closing leaves the request pending")
        // Cancel in the code step (the codes differ) sends nothing and keeps the request pending.
        macs.presenter.sameCode = false
        let differing = await macs.center.answer(.approve, to: macs.center.pending!)
        let afterCancel = await macs.api.resets.values.first?.status
        let codeCancelSent = await macs.api.approvals.isEmpty
        try require(differing == nil && codeCancelSent && afterCancel == "pending" && macs.center.pending != nil,
                    "Cancel in the code step decides nothing")
        macs.presenter.sameCode = true
        // A failed answer keeps it pending.
        await macs.api.failApprovals(true)
        let failed = await macs.center.answer(.approve, to: macs.center.pending!)
        try require(failed == .failed(ResetApprovalStrings.requestFailedError) && macs.center.pending != nil,
                    "A failed approval shows the error copy and keeps the request")
        await macs.api.failApprovals(false)
        let banner = await macs.center.answer(.approve, to: macs.center.pending!)
        try require(banner == .approved && macs.center.pending == nil, "The banner's Approve resolves it")

        // A request answered elsewhere before the alert comes up is not shown.
        macs = try await twoMacs()
        macs.presenter.choice = nil
        await macs.center.check(.accountEvent)
        try require(macs.presenter.held != nil, "The prompt was scheduled")
        await macs.vmB.cancelResetRequest()
        try require(await macs.center.check(.accountEvent) == nil, "The withdrawn request is no longer pending")
        try require(macs.presenter.held?.isCurrent() == false, "The scheduled alert sees the request is gone")
        macs.vmB.stopPolling()

        // A Mac without the account key never asks; a request carrying this Mac's own key id is ignored.
        macs = try await twoMacs()
        let gets = await macs.api.pendingResetGets
        let locked = SyncResetApprovalCenter(
            approvals: DeviceApprovalService(api: macs.api, keyManager: macs.managerB, deviceKeyProvider: macs.keyB),
            isEnrolled: { macs.managerB.currentARK != nil }, ledger: SyncResetPromptLedger(), requestsAvailable: true)
        locked.presenter = macs.presenter
        try require(await locked.check(.unlock) == nil, "No account key, no request")
        try require(await macs.api.pendingResetGets == gets, "A Mac without the account key sends no GET")
        let sameId = DeviceKeyStore(); sameId.id = "requesting-mac"
        let own = SyncResetApprovalCenter(
            approvals: DeviceApprovalService(api: macs.api, keyManager: macs.managerA, deviceKeyProvider: sameId),
            isEnrolled: { true }, ledger: SyncResetPromptLedger(), requestsAvailable: true)
        own.presenter = macs.presenter
        try require(await own.check(.unlock) == nil && macs.presenter.prompts.isEmpty, "Its own request is never answered")
        macs.vmB.stopPolling()
        print("PASS reset approval: B shows the code A compares; Yes seals the account key to the requester on its join row and B joins; No denies as this Mac and B shows the decline; close and a cancelled code step decide nothing; failures keep the request; withdrawn requests are not shown; no key, no GET")
    }
}
