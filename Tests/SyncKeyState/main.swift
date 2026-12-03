import CryptoKit
import Foundation

// Real AccountKeyManager, DeviceApprovalService, PhiDomainKeyManager and crypto against an
// in-memory key service that models account key states (`key_state_id`); no Keychain,
// UserDefaults, app host or network.
final class DeviceKeyStore {
    var key = Curve25519.KeyAgreement.PrivateKey()
    var rotations = 0
    let name: String
    init(_ name: String = "device-a") { self.name = name }
    func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey { key }
    func deviceKeyId() throws -> String { "\(name)-\(rotations)" }
    func rotateForCurrentAccount() throws { key = .init(); rotations += 1 }
}
final class MemoryRegistrations: PendingDeviceRegistrationStoring {
    var entries: [String: PendingDeviceRegistration] = [:]
    func load(deviceKeyId: String) -> PendingDeviceRegistration? { entries[deviceKeyId] }
    func save(_ registration: PendingDeviceRegistration, deviceKeyId: String) { entries[deviceKeyId] = registration }
    func clear(deviceKeyId: String) { entries.removeValue(forKey: deviceKeyId) }
}
enum PhiSyncLog { static func describe(_ error: Error) -> String { String(describing: error) } }
func AppLogInfo(_ value: String) {}
func AppLogWarn(_ value: String) {}
func AppLogError(_ value: String) {}

/// The key service. `currentKeyState` nil models an instance that predates key states: it
/// reports no ids and ignores the ones it is sent.
actor KeyService: KeyEnvelopeAPI {
    var currentKeyState: String? = "ks-1"
    var account: AccountKeyStateDTO?
    var envelopes: [String: (envelope: Data, keyStateId: String?)] = [:]
    var requests: [String: JoinRequestDTO] = [:]
    var domainKeys: [String: Data] = [:]
    var postDeviceCalls: [(deviceKeyId: String, keyStateId: String?)] = []
    var putEnvelopeCalls: [(deviceKeyId: String, keyStateId: String?)] = []
    var approveCalls: [String?] = []
    var postDeviceErrors: [Error] = []
    var putEnvelopeErrors: [Error] = []
    var getAccountError: Error?
    var accountOverride: AccountKeyStateDTO?
    var resetBeforePostDevice = false
    var beforePutDomainKey: Data?
    var holdPutEnvelope = false
    var putEnvelopeContinuation: CheckedContinuation<Void, Never>?

    func set(_ body: (isolated KeyService) -> Void) { body(self) }
    func postNames() -> [String?] { postDeviceCalls.map(\.keyStateId) }
    func envelope(_ id: String) -> (envelope: Data, keyStateId: String?)? { envelopes[id] }
    func setEnvelope(_ id: String, _ envelope: Data, _ keyStateId: String?) { envelopes[id] = (envelope, keyStateId) }
    func setDomainKey(_ domain: String, _ envelope: Data) { domainKeys[domain] = envelope }
    /// An account reset: everything is purged and the next setup gets a new key state.
    func reset(next: String?) {
        account = nil; envelopes = [:]; domainKeys = [:]
        currentKeyState = next
    }
    func releasePutEnvelope() { holdPutEnvelope = false; putEnvelopeContinuation?.resume(); putEnvelopeContinuation = nil }
    private func stale(_ named: String?) -> Bool {
        guard let named, let currentKeyState else { return false }
        return named != currentKeyState
    }

    func listDevices() async throws -> [AccountDeviceDTO] { [] }
    func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> Bool {
        if account != nil { return false }
        account = AccountKeyStateDTO(recoverySalt: salt, kdfVersion: kdfVersion, kdfParams: kdfParams,
                                     recoveryArkEnvelope: recoveryEnvelope, arkGeneration: 1, keyStateId: currentKeyState)
        return true
    }
    func getAccount() async throws -> AccountKeyStateDTO? {
        if let getAccountError { throw getAccountError }
        return accountOverride ?? account
    }
    func postDevice(deviceKeyId: String, publicKey: Data, name: String, platform: String, arkEnvelope: Data?,
                    keyStateId: String?) async throws {
        postDeviceCalls.append((deviceKeyId, keyStateId))
        if resetBeforePostDevice { resetBeforePostDevice = false; reset(next: "ks-2") }
        if !postDeviceErrors.isEmpty { throw postDeviceErrors.removeFirst() }
        if stale(keyStateId) { throw KeyAPIError.keyStateChanged }
        if let arkEnvelope { envelopes[deviceKeyId] = (arkEnvelope, currentKeyState == nil ? nil : keyStateId) }
    }
    func getDeviceEnvelope(deviceKeyId: String) async throws -> DeviceEnvelopeDTO? {
        envelopes[deviceKeyId].map { DeviceEnvelopeDTO(arkEnvelope: $0.envelope, keyStateId: $0.keyStateId) }
    }
    func putDeviceEnvelope(deviceKeyId: String, arkEnvelope: Data, keyStateId: String?) async throws {
        putEnvelopeCalls.append((deviceKeyId, keyStateId))
        if holdPutEnvelope { await withCheckedContinuation { putEnvelopeContinuation = $0 } }
        if !putEnvelopeErrors.isEmpty { throw putEnvelopeErrors.removeFirst() }
        if stale(keyStateId) { throw KeyAPIError.keyStateChanged }
        envelopes[deviceKeyId] = (arkEnvelope, currentKeyState == nil ? nil : keyStateId)
    }
    func revokeDevice(deviceKeyId: String) async throws {}
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws {}
    func postJoinRequest(publicKey: Data, name: String, platform: String) async throws -> String {
        let id = "join-\(requests.count + 1)"
        requests[id] = JoinRequestDTO(requestId: id, requestingPublicKey: publicKey, name: name, platform: platform,
            status: "pending", grantedArkEnvelope: Data(), createdAt: Date(), resolvedByDeviceKeyId: nil)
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
        return dto
    }
    func approveJoinRequest(id: String, grantedArkEnvelope: Data, resolvedByDeviceKeyId: String,
                            keyStateId: String?) async throws {
        approveCalls.append(keyStateId)
        guard let old = requests[id] else { throw JoinRequestError.notFound }
        if stale(keyStateId) { throw KeyAPIError.keyStateChanged }
        requests[id] = JoinRequestDTO(requestId: id, requestingPublicKey: old.requestingPublicKey, name: old.name,
            platform: old.platform, status: "approved", grantedArkEnvelope: grantedArkEnvelope,
            createdAt: old.createdAt, resolvedByDeviceKeyId: resolvedByDeviceKeyId,
            grantedKeyStateId: currentKeyState == nil ? nil : keyStateId)
    }
    func denyJoinRequest(id: String) async throws {}
    func listProfiles() async throws -> [ProfileSummaryDTO] { [] }
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO? { nil }
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool { true }
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool { true }
    func getDomainKey(domain: String) async throws -> DomainKeyDTO? {
        domainKeys[domain].map { DomainKeyDTO(domainKeyEnvelope: $0, keyStateId: currentKeyState) }
    }
    func putDomainKey(domain: String, envelope: Data) async throws -> Bool {
        if let other = beforePutDomainKey { beforePutDomainKey = nil; domainKeys[domain] = other }
        if domainKeys[domain] != nil { return false }
        domainKeys[domain] = envelope
        return true
    }
}

@main struct KeyStateTests {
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
    /// Lets any naming task that was (wrongly) scheduled run before a negative check.
    static func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }
    static func manager(_ api: KeyService, _ device: DeviceKeyStore = DeviceKeyStore(),
                        _ pending: MemoryRegistrations = MemoryRegistrations()) -> AccountKeyManager {
        AccountKeyManager(api: api, deviceKeyProvider: device, pendingRegistrations: pending)
    }
    static func bytes(_ key: SymmetricKey?) -> Data? { key.map { $0.withUnsafeBytes { Data($0) } } }
    static func phiEnvelope(ark: SymmetricKey) throws -> Data {
        try ProfileKeyManager.sealProfilePayload(key: Data(repeating: 7, count: 32), name: "phi", ark: ark)
    }

    @MainActor static func main() async throws {
        try await bootstrap()
        try await parked()
        try await recoveryAndJoin()
        try await rotation()
        try await unlock()
        try await naming()
        try defaultsStore()
    }

    /// The production store, on a throwaway suite (never the app's domain).
    static func defaultsStore() throws {
        let suite = "phi-sync-key-state-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DefaultsPendingDeviceRegistrationStore(defaults: defaults)
        defaults.set(Data([1, 2]), forKey: DefaultsPendingDeviceRegistrationStore.keyPrefix + "d")
        try require(store.load(deviceKeyId: "d") == PendingDeviceRegistration(envelope: Data([1, 2]), keyStateId: nil),
                    "an entry written by an older build loads unnamed")
        store.save(PendingDeviceRegistration(envelope: Data([3]), keyStateId: "ks-1"), deviceKeyId: "d")
        try require(store.load(deviceKeyId: "d")?.keyStateId == "ks-1"
                    && defaults.data(forKey: DefaultsPendingDeviceRegistrationStore.keyPrefix + "d") == Data([3]),
                    "the envelope stays where older builds read it; the name sits beside it")
        store.save(PendingDeviceRegistration(envelope: Data([4]), keyStateId: nil), deviceKeyId: "d")
        try require(store.load(deviceKeyId: "d") == PendingDeviceRegistration(envelope: Data([4]), keyStateId: nil),
                    "an unnamed save drops a previous name")
        store.save(PendingDeviceRegistration(envelope: Data([5]), keyStateId: "ks-1"), deviceKeyId: "d")
        store.clear(deviceKeyId: "d")
        try require(store.load(deviceKeyId: "d") == nil
                    && defaults.object(forKey: DefaultsPendingDeviceRegistrationStore.keyStateKeyPrefix + "d") == nil,
                    "clear removes both")
        print("PASS parked store: older entries load unnamed; envelope key unchanged; name beside it; clear removes both")
    }

    @MainActor static func bootstrap() async throws {
        // Named when the account read returns this bootstrap's recovery envelope.
        var api = KeyService()
        var m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == ["ks-1"] && m.currentKeyStateId == "ks-1",
                    "bootstrap must register under the key state its account read proved")

        // Unnamed when the read fails, returns another envelope, or has no id; never fails.
        api = KeyService()
        await api.set { $0.getAccountError = URLError(.timedOut) }
        m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == [nil] && m.currentARK != nil && m.currentKeyStateId == nil,
                    "a failed account read must leave the registration unnamed and the bootstrap successful")
        api = KeyService()
        await api.set { $0.accountOverride = AccountKeyStateDTO(recoverySalt: Data(count: 16), kdfVersion: "v",
            kdfParams: Data("{}".utf8), recoveryArkEnvelope: Data(repeating: 1, count: 60), arkGeneration: 1, keyStateId: "ks-other") }
        m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == [nil] && m.currentKeyStateId == nil,
                    "another setup's recovery envelope proves nothing about this ARK")
        api = KeyService()
        await api.set { $0.currentKeyState = nil }
        m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == [nil] && m.currentKeyStateId == nil && m.currentARK != nil,
                    "an old service (no id) must bootstrap exactly as before")

        // Refused with key_state_changed: nothing parked, ARK dropped, typed error, no rotation.
        api = KeyService()
        await api.set { $0.resetBeforePostDevice = true }
        let pending = MemoryRegistrations(), device = DeviceKeyStore()
        m = manager(api, device, pending)
        do { _ = try await m.bootstrap(); try require(false, "bootstrap after a reset must throw") }
        catch AccountKeyError.keyStateChanged {}
        let posts = await api.postNames().count
        try require(pending.entries.isEmpty && m.currentARK == nil && m.currentKeyStateId == nil && device.rotations == 0
                    && posts == 1,
                    "a stale bootstrap must park nothing, keep no ARK, and not rotate or retry")
        print("PASS bootstrap: named from its own account row; unnamed on read failure, foreign envelope, old service; key_state_changed parks nothing and drops the ARK")
    }

    @MainActor static func parked() async throws {
        // A failed named registration parks with its name; the retry names it again.
        let api = KeyService(), device = DeviceKeyStore(), pending = MemoryRegistrations()
        await api.set { $0.postDeviceErrors = [URLError(.notConnectedToInternet)] }
        let first = manager(api, device, pending)
        _ = try await first.bootstrap()
        try require(pending.entries.values.first?.keyStateId == "ks-1" && first.currentKeyStateId == "ks-1",
                    "the parked entry and the session keep the bootstrap's key state")
        let relaunch = manager(api, device, pending)
        try require(try await relaunch.unlockAtStartup() == .unlocked, "parked retry unlocks")
        try require(await api.postNames() == ["ks-1", "ks-1"] && pending.entries.isEmpty
                    && relaunch.currentKeyStateId == "ks-1", "the retry must register under the parked name")

        // Still failing: unlocks on the parked ARK with its name, entry kept (as today).
        let api2 = KeyService(), pending2 = MemoryRegistrations()
        await api2.set { $0.postDeviceErrors = [URLError(.timedOut), URLError(.timedOut)] }
        _ = try await manager(api2, device, pending2).bootstrap()
        let again = manager(api2, device, pending2)
        try require(try await again.unlockAtStartup() == .unlocked && pending2.entries.count == 1
                    && again.currentKeyStateId == "ks-1", "a transient failure keeps the entry and unlocks")

        // Stale named entry after a reset: cleared, no unlock, needs join.
        let api3 = KeyService(), pending3 = MemoryRegistrations()
        await api3.set { $0.postDeviceErrors = [URLError(.timedOut)] }
        _ = try await manager(api3, device, pending3).bootstrap()
        await api3.reset(next: "ks-2")
        let stale = manager(api3, device, pending3)
        try require(try await stale.unlockAtStartup() == .needsJoin, "a stale parked ARK needs a join")
        try require(pending3.entries.isEmpty && stale.currentARK == nil && device.rotations == 0,
                    "the stale entry is cleared and nothing unlocks")

        // Entry from an older build (no id): registers unnamed, even across a reset, as today.
        let api4 = KeyService(), pending4 = MemoryRegistrations()
        let ark = SymmetricKey(size: .bits256)
        let sealed = try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: device.key.publicKey)
        pending4.entries[try device.deviceKeyId()] = PendingDeviceRegistration(envelope: sealed, keyStateId: nil)
        await api4.reset(next: "ks-9")
        let old = manager(api4, device, pending4)
        let oldResult = try await old.unlockAtStartup()
        let oldNames = await api4.postNames()
        try require(oldResult == .unlocked && pending4.entries.isEmpty
                    && bytes(old.currentARK) == bytes(ark) && old.currentKeyStateId == nil
                    && oldNames == [nil],
                    "an unnamed parked entry behaves as before")
        print("PASS parked registration: keeps its name, transient failure unchanged, stale named entry cleared to needsJoin, older unnamed entry as before")
    }

    @MainActor static func recoveryAndJoin() async throws {
        let api = KeyService()
        let owner = manager(api)
        let code = try await owner.bootstrap()

        // Recovery code: the id comes with the recovery envelope.
        let recovered = manager(api, DeviceKeyStore("device-b"))
        try await recovered.joinWithRecoveryCode(code)
        try require(await api.postNames().last == "ks-1" && recovered.currentKeyStateId == "ks-1",
                    "recovery registers under the account answer's key state")
        await api.set { $0.resetBeforePostDevice = true }
        let late = manager(api, DeviceKeyStore("device-c"))
        do { try await late.joinWithRecoveryCode(code); try require(false, "must throw") }
        catch AccountKeyError.keyStateChanged {}
        try require(late.currentARK == nil, "a refused recovery keeps no ARK")

        // Join by approval: approver sends its id, joiner registers with the granted one.
        let api2 = KeyService()
        let approverDevice = DeviceKeyStore("approver")
        let approver = manager(api2, approverDevice)
        _ = try await approver.bootstrap()
        let approvals = DeviceApprovalService(api: api2, keyManager: approver, deviceKeyProvider: approverDevice)
        let joinerDevice = DeviceKeyStore("joiner")
        let joiner = manager(api2, joinerDevice)
        let ticket = try await joiner.requestJoinApproval()
        try await approvals.approve(try await approvals.listPendingApprovals().first!)
        try require(await api2.approveCalls == ["ks-1"], "approver names its key state")
        let joined = try await joiner.pollJoin(requestId: ticket.requestId)
        let joinedName = await api2.postNames().last
        try require(joined == .approved && joinedName == "ks-1" && joiner.currentKeyStateId == "ks-1",
                    "joiner registers under the granted key state")

        // Grant from before a reset: not unlocked, answered as expired.
        let joiner2 = manager(api2, DeviceKeyStore("joiner-2"))
        let ticket2 = try await joiner2.requestJoinApproval()
        try await approvals.approve(try await approvals.listPendingApprovals().first { $0.id == ticket2.requestId }!)
        await api2.set { $0.resetBeforePostDevice = true }
        try require(try await joiner2.pollJoin(requestId: ticket2.requestId) == .expired && joiner2.currentARK == nil,
                    "a stale grant must not unlock and asks for a new request")

        // Approver from before a reset: refused, the request stays pending.
        let joiner3 = manager(api2, DeviceKeyStore("joiner-3"))
        let ticket3 = try await joiner3.requestJoinApproval()
        do { try await approvals.approve(try await approvals.listPendingApprovals().first { $0.id == ticket3.requestId }!)
             try require(false, "stale approve must throw") }
        catch KeyAPIError.keyStateChanged {}
        try require(await api2.requests[ticket3.requestId]?.status == "pending", "a refused grant leaves the request pending")

        // Approver with no key state (enrolled through an old service): approves unnamed.
        let api3 = KeyService()
        await api3.set { $0.currentKeyState = nil }
        let oldApproverDevice = DeviceKeyStore("old")
        let oldApprover = manager(api3, oldApproverDevice)
        _ = try await oldApprover.bootstrap()
        let oldApprovals = DeviceApprovalService(api: api3, keyManager: oldApprover, deviceKeyProvider: oldApproverDevice)
        let joiner4 = manager(api3, DeviceKeyStore("joiner-4"))
        let ticket4 = try await joiner4.requestJoinApproval()
        try await oldApprovals.approve(try await oldApprovals.listPendingApprovals().first!)
        try require(await api3.approveCalls == [nil], "an approver without a key state sends none")
        let joined4 = try await joiner4.pollJoin(requestId: ticket4.requestId)
        let joined4Name = await api3.postNames().last
        try require(joined4 == .approved && joined4Name == .some(nil) && joiner4.currentKeyStateId == nil,
                    "an unnamed grant registers unnamed")
        print("PASS recovery and join: ids from the envelope's own answer; key_state_changed on recovery, join (expired) and approve (stays pending); unnamed approver")
    }

    @MainActor static func rotation() async throws {
        let api = KeyService()
        let code = try await manager(api).bootstrap()
        // device_revoked still rotates once and retries.
        let revoked = DeviceKeyStore("revoked")
        await api.set { $0.postDeviceErrors = [KeyAPIError.http(409, #"{"code":"device_revoked"}"#)] }
        try await manager(api, revoked).joinWithRecoveryCode(code)
        let revokedNames = Array(await api.postNames().suffix(2))
        try require(revoked.rotations == 1 && revokedNames == ["ks-1", "ks-1"],
                    "device_revoked rotates once and retries with the same name")
        // key_state_changed does not.
        let stale = DeviceKeyStore("stale")
        let before = await api.postNames().count
        await api.set { $0.postDeviceErrors = [KeyAPIError.keyStateChanged] }
        do { try await manager(api, stale).joinWithRecoveryCode(code); try require(false, "must throw") }
        catch AccountKeyError.keyStateChanged {}
        let after = await api.postNames().count
        try require(stale.rotations == 0 && after == before + 1,
                    "key_state_changed neither rotates nor retries")
        print("PASS rotation: key_state_changed does not rotate or retry; device_revoked rotates once")
    }

    @MainActor static func unlock() async throws {
        let api = KeyService(), device = DeviceKeyStore()
        let first = manager(api, device)
        _ = try await first.bootstrap()
        let relaunch = manager(api, device)
        try require(try await relaunch.unlockAtStartup() == .unlocked && relaunch.currentKeyStateId == "ks-1"
                    && bytes(relaunch.currentARK) == bytes(first.currentARK), "unlock keeps the envelope's name")
        // Old service: no field.
        let oldAPI = KeyService()
        await oldAPI.set { $0.currentKeyState = nil }
        let oldFirst = manager(oldAPI, device)
        _ = try await oldFirst.bootstrap()
        let oldRelaunch = manager(oldAPI, device)
        try require(try await oldRelaunch.unlockAtStartup() == .unlocked && oldRelaunch.currentKeyStateId == nil
                    && bytes(oldRelaunch.currentARK) == bytes(oldFirst.currentARK), "an old answer unlocks as before")
        print("PASS unlock: keeps the envelope's key state; an answer without the field unlocks unnamed")
    }

    /// A device enrolled unnamed (released build) in key state ks-1, with the account's `phi`
    /// key written by another device under the same ARK.
    @MainActor static func unnamedDevice(phiExists: Bool = true) async throws
        -> (KeyService, AccountKeyManager, DeviceKeyStore, SymmetricKey) {
        let api = KeyService(), device = DeviceKeyStore()
        let ark = SymmetricKey(size: .bits256)
        let sealed = try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: device.key.publicKey)
        let phi = try phiEnvelope(ark: ark)
        let deviceKeyId = try device.deviceKeyId()
        await api.setEnvelope(deviceKeyId, sealed, nil)
        if phiExists { await api.setDomainKey("phi", phi) }
        let m = manager(api, device)
        try require(try await m.unlockAtStartup() == .unlocked && m.currentKeyStateId == nil, "unnamed unlock")
        return (api, m, device, ark)
    }

    @MainActor static func naming() async throws {
        // Names after an existing `phi` key opened; once.
        var (api, m, device, ark) = try await unnamedDevice()
        var domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await eventually("naming must record the key state") { m.currentKeyStateId == "ks-1" }
        let deviceKeyId = try device.deviceKeyId()
        let serverEnvelope = await api.envelope(deviceKeyId)
        try require(await api.putEnvelopeCalls.map(\.keyStateId) == ["ks-1"]
                    && serverEnvelope?.keyStateId == "ks-1", "the envelope is named on the server")
        let stored = serverEnvelope!.envelope
        try require(bytes(SymmetricKey(data: try PhiKeyCrypto.openWithPrivateKey(stored, privateKey: device.key))) == bytes(ark),
                    "the named envelope still opens to the same ARK")
        domain.clear()
        _ = try await domain.domainKey()
        try await settle()
        try require(await api.putEnvelopeCalls.count == 1, "an already named manager does not name again")

        // The winner of a lost create race is an existing key too.
        (api, m, device, ark) = try await unnamedDevice(phiExists: false)
        let winner = try phiEnvelope(ark: ark)
        await api.set { $0.beforePutDomainKey = winner }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await eventually("winner read must name") { m.currentKeyStateId == "ks-1" }

        // Not after creating the key.
        (api, m, device, ark) = try await unnamedDevice(phiExists: false)
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await settle()
        try require(await api.putEnvelopeCalls.isEmpty && m.currentKeyStateId == nil, "a key this call created proves nothing")

        // Not when the answer has no id (old service).
        (api, m, device, ark) = try await unnamedDevice()
        await api.set { $0.currentKeyState = nil }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await settle()
        try require(await api.putEnvelopeCalls.isEmpty && m.currentKeyStateId == nil, "no id, nothing to name")

        // Not when the manager already has a key state.
        let namedAPI = KeyService(), namedDevice = DeviceKeyStore()
        let named = manager(namedAPI, namedDevice)
        _ = try await named.bootstrap()
        domain = PhiDomainKeyManager(api: namedAPI, keyManager: named)
        _ = try await domain.domainKey()                       // creates
        domain.clear()
        _ = try await domain.domainKey()                       // reads the existing key
        try await settle()
        try require(await namedAPI.putEnvelopeCalls.isEmpty, "a named manager never names again")

        // A failed naming changes nothing and is retried at the next unlock.
        (api, m, device, ark) = try await unnamedDevice()
        await api.set { $0.putEnvelopeErrors = [KeyAPIError.keyStateChanged] }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        let key = try await domain.domainKey()
        try await eventually("the failed attempt must run") { await api.putEnvelopeCalls.count == 1 }
        try await settle()
        let failedDeviceId = try device.deviceKeyId()
        let unchanged = await api.envelope(failedDeviceId)
        let reloaded = try await domain.domainKey()
        try require(m.currentKeyStateId == nil && bytes(m.currentARK) == bytes(ark)
                    && unchanged != nil && unchanged?.keyStateId == nil
                    && bytes(reloaded) == bytes(key), "a failed naming changes nothing")
        let next = manager(api, device)
        try require(try await next.unlockAtStartup() == .unlocked, "next unlock")
        _ = try await PhiDomainKeyManager(api: api, keyManager: next).domainKey()
        try await eventually("the next unlock names") { next.currentKeyStateId == "ks-1" }

        // The id is not recorded when the ARK changed meanwhile.
        (api, m, device, ark) = try await unnamedDevice()
        await api.set { $0.holdPutEnvelope = true }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await eventually("PUT must suspend") { await api.putEnvelopeContinuation != nil }
        let other = SymmetricKey(size: .bits256)
        let otherSealed = try PhiKeyCrypto.sealToPublicKey(bytes(other)!, recipient: device.key.publicKey)
        let heldDeviceId = try device.deviceKeyId()
        await api.setEnvelope(heldDeviceId, otherSealed, nil)
        try require(try await m.unlockAtStartup() == .unlocked && bytes(m.currentARK) == bytes(other), "ARK replaced")
        await api.releasePutEnvelope()
        try await settle()
        try require(m.currentKeyStateId == nil && bytes(m.currentARK) == bytes(other),
                    "a name proven for another ARK is not recorded")
        print("PASS naming: after an existing or winning phi key opened; not after create, without an id, or when named; failure changes nothing and retries next unlock; not recorded for a replaced ARK")
    }
}
