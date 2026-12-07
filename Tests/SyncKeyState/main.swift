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
/// reports no ids, ignores the ones it is sent and has no conditional domain route. A domain
/// key carries its own binding: the key state a named writer created it under or vouched for,
/// nil for a key written on the unconditional route.
actor KeyService: KeyEnvelopeAPI {
    var currentKeyState: String? = "ks-1"
    var account: AccountKeyStateDTO?
    var envelopes: [String: (envelope: Data, keyStateId: String?)] = [:]
    var requests: [String: JoinRequestDTO] = [:]
    var domainKeys: [String: (envelope: Data, binding: String?)] = [:]
    var answersCreatedKeyState = true
    var accountMissing = false
    /// A domain key read reports the account's current key state (`account_key_state_id`),
    /// unless the instance predates that field (absent) or the account has a recorded reset
    /// (`""`); `accountFieldOverride` replaces what it reports.
    var reportsAccountKeyState = true
    var resetRecorded = false
    var accountFieldOverride: String?
    var getAccountCalls = 0
    var boundCalls: [String] = []
    var boundErrors: [Error] = []
    var boundRouteMissing = false
    var putDomainKeyCalls = 0
    var postDeviceCalls: [(deviceKeyId: String, keyStateId: String?)] = []
    var putEnvelopeCalls: [(deviceKeyId: String, keyStateId: String?)] = []
    var approveCalls: [String?] = []
    var postDeviceErrors: [Error] = []
    var putEnvelopeErrors: [Error] = []
    var getAccountError: Error?
    var accountOverride: AccountKeyStateDTO?
    var resetBeforePostDevice = false
    var beforePutDomainKey: (envelope: Data, binding: String?)?
    var holdPutEnvelope = false
    var holdGetDomainKey = false
    var getDomainKeyContinuation: CheckedContinuation<Void, Never>?
    func releaseGetDomainKey() { holdGetDomainKey = false; getDomainKeyContinuation?.resume(); getDomainKeyContinuation = nil }
    func domainReadHeld() -> Bool { getDomainKeyContinuation != nil }
    var putEnvelopeContinuation: CheckedContinuation<Void, Never>?

    func set(_ body: (isolated KeyService) -> Void) { body(self) }
    func postNames() -> [String?] { postDeviceCalls.map(\.keyStateId) }
    func envelope(_ id: String) -> (envelope: Data, keyStateId: String?)? { envelopes[id] }
    func setEnvelope(_ id: String, _ envelope: Data, _ keyStateId: String?) { envelopes[id] = (envelope, keyStateId) }
    func setDomainKey(_ domain: String, _ envelope: Data, binding: String?) { domainKeys[domain] = (envelope, binding) }
    func domainKey(_ domain: String) -> (envelope: Data, binding: String?)? { domainKeys[domain] }
    struct Snapshot { let bound: [String]; let unconditional: Int; let namings: Int; let phi: (envelope: Data, binding: String?)? }
    func snapshot() -> Snapshot {
        Snapshot(bound: boundCalls, unconditional: putDomainKeyCalls, namings: putEnvelopeCalls.count, phi: domainKeys["phi"])
    }
    /// An account reset: everything is purged and the next setup gets a new key state.
    /// `recorded` false models a reset from before the service kept a record of resets.
    func reset(next: String?, recorded: Bool = true) {
        account = nil; envelopes = [:]; domainKeys = [:]
        currentKeyState = next
        if recorded { resetRecorded = true }
    }
    func releasePutEnvelope() { holdPutEnvelope = false; putEnvelopeContinuation?.resume(); putEnvelopeContinuation = nil }
    private func stale(_ named: String?) -> Bool {
        guard let named, let currentKeyState else { return false }
        return named != currentKeyState
    }

    func listDevices() async throws -> [AccountDeviceDTO] { [] }
    func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> AccountCreation {
        if account != nil { return .alreadyInitialized }
        account = AccountKeyStateDTO(recoverySalt: salt, kdfVersion: kdfVersion, kdfParams: kdfParams,
                                     recoveryArkEnvelope: recoveryEnvelope, arkGeneration: 1, keyStateId: currentKeyState)
        return .created(keyStateId: answersCreatedKeyState ? currentKeyState : nil)
    }
    func getAccount() async throws -> AccountKeyStateDTO? {
        getAccountCalls += 1
        if let getAccountError { throw getAccountError }
        if accountMissing { return nil }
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
        if holdGetDomainKey { await withCheckedContinuation { getDomainKeyContinuation = $0 } }
        let accountField = reportsAccountKeyState ? (resetRecorded ? "" : (accountFieldOverride ?? currentKeyState)) : nil
        return domainKeys[domain].map {
            DomainKeyDTO(domainKeyEnvelope: $0.envelope, keyStateId: $0.binding, accountKeyStateId: accountField)
        }
    }
    func putDomainKey(domain: String, envelope: Data) async throws -> Bool {
        putDomainKeyCalls += 1
        if let other = beforePutDomainKey { beforePutDomainKey = nil; domainKeys[domain] = other }
        if domainKeys[domain] != nil { return false }
        domainKeys[domain] = (envelope, nil)
        return true
    }
    // Reset requests carry no ARK and are not exercised here.
    func putResetRequest(operationId: UUID, deviceKeyId: String, publicKey: Data,
                         name: String, platform: String) async throws -> ResetRequestDTO { throw ResetRequestError.notFound }
    func getResetRequest(operationId: UUID) async throws -> ResetRequestDTO { throw ResetRequestError.notFound }
    func cancelResetRequest(operationId: UUID, deviceKeyId: String) async throws {}
    func executeResetRequest(operationId: UUID, deviceKeyId: String) async throws {}
    func getPendingResetRequest() async throws -> PendingResetRequestDTO? { nil }
    func denyResetRequest(operationId: UUID, deviceKeyId: String) async throws {}
    func putBoundDomainKey(keyStateId: String, domain: String, envelope: Data) async throws -> BoundDomainKeyWrite {
        boundCalls.append(keyStateId)
        if currentKeyState == nil || boundRouteMissing { return .routeMissing }
        if !boundErrors.isEmpty { throw boundErrors.removeFirst() }
        if stale(keyStateId) { throw KeyAPIError.keyStateChanged }
        if let other = beforePutDomainKey { beforePutDomainKey = nil; domainKeys[domain] = other }
        if let existing = domainKeys[domain] {
            guard existing.envelope == envelope else { return .conflict }
            if existing.binding == nil { domainKeys[domain] = (envelope, keyStateId) }   // vouching
            return .written
        }
        domainKeys[domain] = (envelope, keyStateId)
        return .written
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

    /// Counts `onKeyStateNamed` calls, which arrive on whichever thread finished the write.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    @MainActor static func main() async throws {
        try await bootstrap()
        try await parked()
        try await recoveryAndJoin()
        try await rotation()
        try await unlock()
        try await naming()
        try defaultsStore()
        try await parkedLeftover()
        try await phiCreate()
        try await vouching()
        try await owedRetries()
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
        let sibling = DefaultsPendingDeviceRegistrationStore.keyStateKeyPrefix + "d"
        try require(store.load(deviceKeyId: "d") == nil && defaults.object(forKey: sibling) == nil,
                    "clear removes both")
        // An older build replaced the envelope but left the id: the id belongs to another
        // envelope, so the entry is unnamed and the leftover goes.
        store.save(PendingDeviceRegistration(envelope: Data([6]), keyStateId: "ks-1"), deviceKeyId: "d")
        defaults.set(Data([7]), forKey: DefaultsPendingDeviceRegistrationStore.keyPrefix + "d")
        try require(store.load(deviceKeyId: "d") == PendingDeviceRegistration(envelope: Data([7]), keyStateId: nil)
                    && defaults.object(forKey: sibling) == nil, "a leftover id never names another envelope")
        // An older build removed the envelope: nothing loads and the leftover goes.
        store.save(PendingDeviceRegistration(envelope: Data([8]), keyStateId: "ks-1"), deviceKeyId: "d")
        defaults.removeObject(forKey: DefaultsPendingDeviceRegistrationStore.keyPrefix + "d")
        try require(store.load(deviceKeyId: "d") == nil && defaults.object(forKey: sibling) == nil,
                    "a leftover id without an envelope is dropped")
        print("PASS parked store: older entries load unnamed; name bound to its envelope's digest; leftovers never name another envelope; clear removes both")
    }

    /// A leftover id from before a downgrade, after a reset: the parked ARK registers unnamed
    /// instead of being refused and dropped.
    @MainActor static func parkedLeftover() async throws {
        let suite = "phi-sync-key-state-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DefaultsPendingDeviceRegistrationStore(defaults: defaults)
        let device = DeviceKeyStore(), deviceKeyId = try device.deviceKeyId()
        let ark = SymmetricKey(size: .bits256)
        let sealed = try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: device.key.publicKey)
        store.save(PendingDeviceRegistration(envelope: Data([9]), keyStateId: "ks-1"), deviceKeyId: deviceKeyId)
        defaults.set(sealed, forKey: DefaultsPendingDeviceRegistrationStore.keyPrefix + deviceKeyId)
        let api = KeyService()
        await api.reset(next: "ks-2")
        let m = AccountKeyManager(api: api, deviceKeyProvider: device, pendingRegistrations: store)
        let result = try await m.unlockAtStartup()
        let names = await api.postNames()
        try require(result == .unlocked && names == [nil] && bytes(m.currentARK) == bytes(ark),
                    "a leftover id is not sent, so the parked ARK is not refused and kept")
        print("PASS parked leftover: an id paired with another envelope is ignored, the parked ARK registers unnamed")
    }

    @MainActor static func bootstrap() async throws {
        // 200 with an id: used directly, no second read.
        var api = KeyService()
        var m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == ["ks-1"] && m.currentKeyStateId == "ks-1",
                    "bootstrap must register under the key state its account write created")
        try require(await api.getAccountCalls == 0, "an answered id needs no read")

        // 204, then the read shows this setup's envelope: its id.
        api = KeyService()
        await api.set { $0.answersCreatedKeyState = false }
        m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == ["ks-1"] && m.currentKeyStateId == "ks-1",
                    "a 204 setup names the key state its own account row shows")

        // 204, then the read fails: unnamed, setup goes on.
        api = KeyService()
        await api.set { $0.answersCreatedKeyState = false; $0.getAccountError = URLError(.timedOut) }
        m = manager(api)
        _ = try await m.bootstrap()
        try require(await api.postNames() == [nil] && m.currentARK != nil && m.currentKeyStateId == nil,
                    "a failed account read must leave the registration unnamed and the bootstrap successful")

        // 204, then another setup's envelope or no account: this setup is void.
        for (label, configure) in [
            ("another envelope", { (s: isolated KeyService) in
                s.accountOverride = AccountKeyStateDTO(recoverySalt: Data(count: 16), kdfVersion: "v",
                    kdfParams: Data("{}".utf8), recoveryArkEnvelope: Data(repeating: 1, count: 60), arkGeneration: 1,
                    keyStateId: "ks-other") }),
            ("no account", { (s: isolated KeyService) in s.accountMissing = true }),
        ] as [(String, (isolated KeyService) -> Void)] {
            api = KeyService()
            await api.set { $0.answersCreatedKeyState = false }
            await api.set(configure)
            let pending = MemoryRegistrations()
            m = manager(api, DeviceKeyStore(), pending)
            do { _ = try await m.bootstrap(); try require(false, "\(label): bootstrap must throw") }
            catch AccountKeyError.keyStateChanged {}
            try require(await api.postNames().isEmpty && pending.entries.isEmpty && m.currentARK == nil,
                        "\(label): nothing registered, parked or cached")
        }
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
        print("PASS bootstrap: 200 id used directly; 204 then own row named, read failure unnamed, another envelope or no account void; old service unnamed; key_state_changed parks nothing and drops the ARK")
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

    enum Phi { case none, bound(String), unbound }

    /// A device enrolled in key state ks-1 (`named` nil: by a released build, so its envelope
    /// is unnamed), with the account's `phi` key sealed under the same ARK.
    @MainActor static func enrolledDevice(named: String? = nil, phi: Phi = .bound("ks-1")) async throws
        -> (KeyService, AccountKeyManager, DeviceKeyStore, SymmetricKey) {
        let api = KeyService(), device = DeviceKeyStore()
        let ark = SymmetricKey(size: .bits256)
        let sealed = try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: device.key.publicKey)
        let deviceKeyId = try device.deviceKeyId()
        await api.setEnvelope(deviceKeyId, sealed, named)
        switch phi {
        case .none: break
        case .bound(let k): await api.setDomainKey("phi", try phiEnvelope(ark: ark), binding: k)
        case .unbound: await api.setDomainKey("phi", try phiEnvelope(ark: ark), binding: nil)
        }
        let m = manager(api, device)
        try require(try await m.unlockAtStartup() == .unlocked && m.currentKeyStateId == named, "unlock")
        return (api, m, device, ark)
    }

    @MainActor static func naming() async throws {
        // Names after a `phi` key bound to ks-1 opened; once.
        var (api, m, device, ark) = try await enrolledDevice()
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

        // The bound winner of a lost create race is evidence too.
        (api, m, device, ark) = try await enrolledDevice(phi: .none)
        let winner = try phiEnvelope(ark: ark)
        await api.set { $0.beforePutDomainKey = (winner, "ks-1") }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await eventually("winner read must name") { m.currentKeyStateId == "ks-1" }

        // Not after creating the key (unnamed: unconditional, unbound).
        (api, m, device, ark) = try await enrolledDevice(phi: .none)
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await settle()
        var snap = await api.snapshot()
        try require(snap.namings == 0 && m.currentKeyStateId == nil, "a key this call created proves nothing")
        try require(snap.bound.isEmpty && snap.phi != nil && snap.phi?.binding == nil,
                    "an unnamed manager creates on the unconditional route")

        // An unbound key read with the account's key state (rule 3): the unnamed device is named
        // with it and then binds the key; a second unnamed device then names itself from the
        // binding (rule 1), here with an instance that no longer sends the account field.
        (api, m, device, ark) = try await enrolledDevice(phi: .unbound)
        let signals = Counter()
        m.onKeyStateNamed = { signals.bump() }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        _ = try await domain.domainKey()
        try await eventually("named and bound") { await api.snapshot().phi?.binding == "ks-1" }
        snap = await api.snapshot()
        let firstEnvelope = await api.envelope(try device.deviceKeyId())
        try require(m.currentKeyStateId == "ks-1" && firstEnvelope?.keyStateId == "ks-1"
                    && snap.namings == 1 && snap.bound == ["ks-1"], "named from the account field, then vouched")
        try await settle()
        try require(signals.value == 1, "one change signal after the naming")
        let peer = DeviceKeyStore("peer")
        await api.setEnvelope(try peer.deviceKeyId(), try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: peer.key.publicKey), nil)
        await api.set { $0.reportsAccountKeyState = false }
        let peerManager = manager(api, peer)
        try require(try await peerManager.unlockAtStartup() == .unlocked, "peer unlock")
        _ = try await PhiDomainKeyManager(api: api, keyManager: peerManager).domainKey()
        try await eventually("the peer names itself from the binding") { peerManager.currentKeyStateId == "ks-1" }
        try require(await api.snapshot().bound == ["ks-1"], "the peer does not vouch again")

        // The account field is never used for a bound key: the binding wins.
        (api, m, device, ark) = try await enrolledDevice(phi: .bound("ks-1"))
        await api.set { $0.accountFieldOverride = "ks-other" }
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        try await eventually("named") { m.currentKeyStateId != nil }
        let boundNames = await api.putEnvelopeCalls.map(\.keyStateId)
        try require(m.currentKeyStateId == "ks-1" && boundNames == ["ks-1"], "a bound key names with its binding")

        // No account field: absent (an older instance) or `""` (an account with a recorded
        // reset). One path: an unbound key names nothing, as before.
        for (reason, configure) in [
            ("older instance", { (s: isolated KeyService) in s.reportsAccountKeyState = false }),
            ("recorded reset", { (s: isolated KeyService) in s.resetRecorded = true }),
        ] as [(String, (isolated KeyService) -> Void)] {
            (api, m, device, ark) = try await enrolledDevice(phi: .unbound)
            await api.set(configure)
            _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
            try await settle()
            snap = await api.snapshot()
            try require(snap.namings == 0 && snap.bound.isEmpty && m.currentKeyStateId == nil,
                        "no account field (\(reason)): nothing named")
        }

        // The ARK does not open the key: the load fails and nothing is named.
        (api, m, device, ark) = try await enrolledDevice(phi: .none)
        await api.setDomainKey("phi", try phiEnvelope(ark: SymmetricKey(size: .bits256)), binding: nil)
        var opened = true
        do { _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey() } catch { opened = false }
        try require(!opened, "a key sealed under another ARK does not open")
        try await settle()
        snap = await api.snapshot()
        try require(snap.namings == 0 && snap.bound.isEmpty && m.currentKeyStateId == nil, "an unopened key names nothing")

        // Naming refused (the account was reset between the read and the write): nothing
        // recorded, no vouch, no signal.
        (api, m, device, ark) = try await enrolledDevice(phi: .unbound)
        let refusedSignals = Counter()
        m.onKeyStateNamed = { refusedSignals.bump() }
        await api.set { $0.putEnvelopeErrors = [KeyAPIError.keyStateChanged] }
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        try await eventually("the naming attempt runs") { await api.snapshot().namings == 1 }
        try await settle()
        snap = await api.snapshot()
        try require(m.currentKeyStateId == nil && snap.bound.isEmpty && snap.phi?.binding == nil
                    && refusedSignals.value == 0, "a refused naming records, vouches and signals nothing")

        // The ARK dropped before the write: nothing is sent. The naming task runs only after this
        // main-actor code next suspends, so the drop lands first.
        (api, m, device, ark) = try await enrolledDevice(phi: .unbound)
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        m.discardARK()
        try await settle()
        snap = await api.snapshot()
        try require(snap.namings == 0 && snap.bound.isEmpty, "a dropped ARK sends nothing")

        // After a reset and a new setup, a device from before the reset that names nothing
        // registers late and is the first to write `phi` (unconditionally, unbound, with its old
        // ARK); the rebuilt account's real device cannot open that key either way.
        // (a) The rule (product owner, 2026-12-07): the service has recorded the reset, so it
        //     answers no account field and the stale device is NOT named.
        // (b) The remaining historical case: a reset from before the service kept a record. The
        //     stale device IS named and binds the key. Accepted: for a key state that exists
        //     today, the time in which a stale device could have been first to write `phi` is
        //     long past, and Phi sync of such an account is already broken.
        for recorded in [true, false] {
            let staleAPI = KeyService(), staleDevice = DeviceKeyStore(), stalePending = MemoryRegistrations()
            let oldARK = SymmetricKey(size: .bits256)
            stalePending.entries[try staleDevice.deviceKeyId()] = PendingDeviceRegistration(
                envelope: try PhiKeyCrypto.sealToPublicKey(bytes(oldARK)!, recipient: staleDevice.key.publicKey), keyStateId: nil)
            await staleAPI.reset(next: "ks-2", recorded: recorded)
            let stale = manager(staleAPI, staleDevice, stalePending)
            try require(try await stale.unlockAtStartup() == .unlocked, "stale device registers unnamed")
            _ = try await PhiDomainKeyManager(api: staleAPI, keyManager: stale).domainKey()   // creates phi, unbound
            try await settle()
            try require(await staleAPI.snapshot().namings == 0, "no naming from the key this call created")
            let relaunched = manager(staleAPI, staleDevice)
            try require(try await relaunched.unlockAtStartup() == .unlocked, "relaunch")
            _ = try await PhiDomainKeyManager(api: staleAPI, keyManager: relaunched).domainKey()
            if recorded {
                try await settle()
                let after = await staleAPI.snapshot()
                try require(relaunched.currentKeyStateId == nil && after.namings == 0 && after.phi?.binding == nil,
                            "(a) recorded reset: the stale device is not named")
            } else {
                try await eventually("(b) unrecorded reset: the stale device is named") { relaunched.currentKeyStateId == "ks-2" }
                try await eventually("(b) and binds the key") { await staleAPI.snapshot().phi?.binding == "ks-2" }
            }
            let realDevice = DeviceKeyStore("real"), realARK = SymmetricKey(size: .bits256)
            await staleAPI.setEnvelope(try realDevice.deviceKeyId(),
                                       try PhiKeyCrypto.sealToPublicKey(bytes(realARK)!, recipient: realDevice.key.publicKey), "ks-2")
            let real = manager(staleAPI, realDevice)
            try require(try await real.unlockAtStartup() == .unlocked, "real device")
            var realOpened = true
            do { _ = try await PhiDomainKeyManager(api: staleAPI, keyManager: real).domainKey() } catch { realOpened = false }
            try require(!realOpened, "the rebuilt account's real device cannot open that key")
        }

        // Not when the manager already has a key state.
        let namedAPI = KeyService(), namedDevice = DeviceKeyStore()
        let named = manager(namedAPI, namedDevice)
        _ = try await named.bootstrap()
        domain = PhiDomainKeyManager(api: namedAPI, keyManager: named)
        _ = try await domain.domainKey()                       // creates, bound
        domain.clear()
        _ = try await domain.domainKey()                       // reads the existing key
        try await settle()
        try require(await namedAPI.putEnvelopeCalls.isEmpty, "a named manager never names again")

        // A failed naming changes nothing and is retried at the next unlock.
        (api, m, device, ark) = try await enrolledDevice()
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
        (api, m, device, ark) = try await enrolledDevice()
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
        print("PASS naming: from a bound phi key (first or winning read), or from an unbound one with the account's key state then vouching; one signal on success; not after create, without the field, unopened, refused, dropped ARK, or when named; failure retries next unlock; not recorded for a replaced ARK; stale first writer named only after an unrecorded reset")
    }

    @MainActor static func phiCreate() async throws {
        // Named manager: conditional route, bound key, no unconditional write.
        var (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .none)
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        var snap = await api.snapshot()
        try require(snap.bound == ["ks-1"] && snap.unconditional == 0 && snap.phi?.binding == "ks-1",
                    "a named manager creates bound")

        // An instance without the conditional route (404): a known key state never falls back.
        // Nothing is written, the load throws, and a later attempt on an instance with the route
        // creates the key bound.
        (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .none)
        await api.set { $0.boundRouteMissing = true }
        var domain = PhiDomainKeyManager(api: api, keyManager: m)
        do { _ = try await domain.domainKey(); try require(false, "404 must throw") }
        catch KeyAPIError.http(404, _) {}
        snap = await api.snapshot()
        try require(snap.unconditional == 0 && snap.phi == nil, "404 writes nothing")
        await api.set { $0.boundRouteMissing = false }
        _ = try await domain.domainKey()
        snap = await api.snapshot()
        try require(snap.unconditional == 0 && snap.phi?.binding == "ks-1", "the retry creates the key bound")

        // Review scenario: the account was rebuilt and has no `phi` key; an old instance answers
        // 404 to a device named under the previous key state. It writes nothing, and the
        // rebuilt account's own (unnamed) device then creates `phi` with its ARK.
        (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .none)
        await api.reset(next: "ks-2")
        await api.set { $0.boundRouteMissing = true }
        do { _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey(); try require(false, "must throw") }
        catch KeyAPIError.http(404, _) {}
        snap = await api.snapshot()
        try require(snap.phi == nil && snap.unconditional == 0, "the previous ARK writes no phi key")
        let rebuiltDevice = DeviceKeyStore("rebuilt"), rebuiltARK = SymmetricKey(size: .bits256)
        await api.setEnvelope(try rebuiltDevice.deviceKeyId(),
                              try PhiKeyCrypto.sealToPublicKey(bytes(rebuiltARK)!, recipient: rebuiltDevice.key.publicKey), nil)
        let rebuilt = manager(api, rebuiltDevice)
        try require(try await rebuilt.unlockAtStartup() == .unlocked && rebuilt.currentKeyStateId == nil, "rebuilt device")
        let rebuiltKey = try await PhiDomainKeyManager(api: api, keyManager: rebuilt).domainKey()
        snap = await api.snapshot()
        try require(snap.unconditional == 1 && snap.phi != nil
                    && bytes(SymmetricKey(data: try ProfileKeyManager.openProfilePayload(snap.phi!.envelope, ark: rebuiltARK).key))
                        == bytes(rebuiltKey), "the rebuilt account's device creates phi with its own ARK")

        // The ARK dropped while the first read is in flight: nothing is written, named or not.
        for named in ["ks-1", nil] as [String?] {
            (api, m, _, _) = try await enrolledDevice(named: named, phi: .none)
            await api.set { $0.holdGetDomainKey = true }
            domain = PhiDomainKeyManager(api: api, keyManager: m)
            let load = Task { try await domain.domainKey() }
            try await eventually("read must suspend") { await api.domainReadHeld() }
            m.discardARK()
            await api.releaseGetDomainKey()
            do { _ = try await load.value; try require(false, "must throw") }
            catch ProfileKeyManagerError.notUnlocked {}
            snap = await api.snapshot()
            try require(snap.phi == nil && snap.unconditional == 0 && snap.bound.isEmpty,
                        "a dropped ARK writes nothing (\(named ?? "unnamed"))")
        }

        // A key state learned while the read is in flight: the conditional route.
        var learnedARK: SymmetricKey
        (api, m, _, learnedARK) = try await enrolledDevice(named: nil, phi: .none)
        await api.set { $0.holdGetDomainKey = true }
        domain = PhiDomainKeyManager(api: api, keyManager: m)
        let load = Task { try await domain.domainKey() }
        try await eventually("read must suspend") { await api.domainReadHeld() }
        await m.nameKeyState("ks-1", provenFor: learnedARK)
        try require(m.currentKeyStateId == "ks-1", "named meanwhile")
        await api.releaseGetDomainKey()
        _ = try await load.value
        snap = await api.snapshot()
        try require(snap.bound == ["ks-1"] && snap.unconditional == 0 && snap.phi?.binding == "ks-1",
                    "an id learned during the read is used")

        // Another key exists (409): the winner is adopted, as before.
        var ark: SymmetricKey
        (api, m, _, ark) = try await enrolledDevice(named: "ks-1", phi: .none)
        let winner = try phiEnvelope(ark: ark)
        await api.set { $0.beforePutDomainKey = (winner, nil) }
        let adopted = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        snap = await api.snapshot()
        try require(bytes(adopted) == Data(repeating: 7, count: 32) && snap.unconditional == 0,
                    "a lost conditional create adopts the winner without an unconditional write")

        // A stale key state: refused, nothing written, no fallback.
        (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .none)
        await api.set { $0.currentKeyState = "ks-2" }
        do { _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey(); try require(false, "must throw") }
        catch KeyAPIError.keyStateChanged {}
        snap = await api.snapshot()
        try require(snap.phi == nil && snap.unconditional == 0, "a stale ARK writes no phi key")

        // Any other failure does not fall back either.
        (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .none)
        await api.set { $0.boundErrors = [KeyAPIError.http(500, "")] }
        do { _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey(); try require(false, "must throw") }
        catch KeyAPIError.http(500, _) {}
        snap = await api.snapshot()
        try require(snap.unconditional == 0, "only 404 falls back")
        print("PASS phi create: named on the conditional route; 404 writes nothing and a later attempt succeeds; rebuilt-account scenario; dropped ARK writes nothing; id learned mid-read used; 409 adopts the winner; key_state_changed and other errors throw without fallback")
    }

    @MainActor static func vouching() async throws {
        // A named device vouches for an unbound key it opened; an unnamed device with the same
        // ARK then names itself.
        let (api, m, _, ark) = try await enrolledDevice(named: "ks-1", phi: .unbound)
        let before = await api.domainKey("phi")!.envelope
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        try await eventually("vouching must bind the key") { await api.domainKey("phi")?.binding == "ks-1" }
        let vouched = await api.snapshot()
        try require(vouched.bound == ["ks-1"] && vouched.phi?.envelope == before,
                    "the same envelope bytes are submitted under the device's key state")
        let other = DeviceKeyStore("device-b")
        let otherId = try other.deviceKeyId()
        await api.setEnvelope(otherId, try PhiKeyCrypto.sealToPublicKey(bytes(ark)!, recipient: other.key.publicKey), nil)
        let unnamed = manager(api, other)
        try require(try await unnamed.unlockAtStartup() == .unlocked && unnamed.currentKeyStateId == nil, "unnamed peer")
        _ = try await PhiDomainKeyManager(api: api, keyManager: unnamed).domainKey()
        try await eventually("the peer names itself") { unnamed.currentKeyStateId == "ks-1" }

        // A bound key is not vouched for again.
        let calls = await api.boundCalls.count
        _ = try await PhiDomainKeyManager(api: api, keyManager: m).domainKey()
        try await settle()
        try require(await api.boundCalls.count == calls, "no vouching for a bound key")

        // The ARK dropped before the vouch is sent: nothing is sent. The vouch task runs only
        // after this main-actor code next suspends, so the drop lands first.
        let (dropped, dm, _, _) = try await enrolledDevice(named: "ks-1", phi: .unbound)
        _ = try await PhiDomainKeyManager(api: dropped, keyManager: dm).domainKey()
        dm.discardARK()
        try await settle()
        let droppedSnap = await dropped.snapshot()
        try require(droppedSnap.bound.isEmpty && droppedSnap.phi?.binding == nil, "no vouch with a dropped ARK")

        // Failures are ignored: the key still loads, nothing changes.
        for configure in [{ (s: isolated KeyService) in s.boundErrors = [KeyAPIError.keyStateChanged] },
                          { (s: isolated KeyService) in s.boundRouteMissing = true }] as [(isolated KeyService) -> Void] {
            let (failing, fm, _, _) = try await enrolledDevice(named: "ks-1", phi: .unbound)
            await failing.set(configure)
            let key = try await PhiDomainKeyManager(api: failing, keyManager: fm).domainKey()
            try await eventually("the attempt must run") { await failing.boundCalls.count == 1 }
            try await settle()
            let failed = await failing.snapshot()
            try require(bytes(key) == Data(repeating: 7, count: 32) && failed.phi?.binding == nil
                        && fm.currentKeyStateId == "ks-1", "a failed vouch changes nothing")
        }
        print("PASS vouching: a named device binds an unbound phi key it opened and peers then name themselves; not for a bound key; failures ignored")
    }

    /// The owed-work clock: advanced by hand, so nothing sleeps through a backoff.
    final class TestClock { var t = Date(timeIntervalSince1970: 1_800_000_000) }

    /// A cached load: the key is served from memory; only the owed-work check runs.
    @MainActor static func cachedLoads(_ domain: PhiDomainKeyManager, _ count: Int = 3) async throws {
        for _ in 0..<count { _ = try await domain.domainKey() }
        try await settle()
    }

    @MainActor static func owedRetries() async throws {
        let delays = (1...7).map { PhiDomainKeyManager.owedRetryDelay(afterFailures: $0) }
        try require(delays == [30, 60, 120, 240, 480, 900, 900], "backoff 30 s doubling, capped at 15 min: \(delays)")

        // The reviewer's case: the first naming meets a 503; cached loads before the backoff do
        // not retry, one after it does, and the device is named, the key bound, one signal.
        var (api, m, _, _) = try await enrolledDevice(phi: .unbound)
        var clock = TestClock()
        let signals = Counter()
        m.onKeyStateNamed = { signals.bump() }
        await api.set { $0.putEnvelopeErrors = [KeyAPIError.http(503, "")] }
        var domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("first attempt") { await api.snapshot().namings == 1 }
        try await settle()
        clock.t += 29
        try await cachedLoads(domain)
        try require(await api.snapshot().namings == 1 && m.currentKeyStateId == nil, "no retry before the backoff")
        clock.t += 2
        try await cachedLoads(domain)
        try await eventually("retried, named and bound") { await api.snapshot().phi?.binding == "ks-1" }
        var snap = await api.snapshot()
        try require(snap.namings == 2 && m.currentKeyStateId == "ks-1" && snap.bound == ["ks-1"] && signals.value == 1,
                    "one retry, named, bound, one signal")
        clock.t += 3600
        try await cachedLoads(domain)
        snap = await api.snapshot()
        try require(snap.namings == 2 && snap.bound == ["ks-1"] && signals.value == 1, "nothing owed after success")

        // The vouch alone owed: the naming succeeded, the vouch failed and is retried later.
        (api, m, _, _) = try await enrolledDevice(phi: .unbound)
        clock = TestClock()
        let vouchSignals = Counter()
        m.onKeyStateNamed = { vouchSignals.bump() }
        await api.set { $0.boundErrors = [KeyAPIError.http(502, "")] }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("named, vouch failed") { await api.snapshot().bound.count == 1 }
        try await settle()
        snap = await api.snapshot()
        try require(m.currentKeyStateId == "ks-1" && snap.phi?.binding == nil && vouchSignals.value == 1, "vouch owed")
        clock.t += 31
        try await cachedLoads(domain)
        try await eventually("vouch retried") { await api.snapshot().phi?.binding == "ks-1" }
        snap = await api.snapshot()
        try require(snap.namings == 1 && snap.bound.count == 2 && vouchSignals.value == 1, "only the vouch was retried")

        // key_state_changed is final for the evidence: dropped for good.
        (api, m, _, _) = try await enrolledDevice(phi: .unbound)
        clock = TestClock()
        await api.set { $0.putEnvelopeErrors = [KeyAPIError.keyStateChanged] }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("refused") { await api.snapshot().namings == 1 }
        for _ in 0..<5 { clock.t += 3600; try await cachedLoads(domain, 1) }
        snap = await api.snapshot()
        try require(snap.namings == 1 && snap.bound.isEmpty && m.currentKeyStateId == nil, "refused work is never retried")

        // The ARK changed: nothing is ever sent again with the old one.
        var device: DeviceKeyStore
        (api, m, device, _) = try await enrolledDevice(phi: .unbound)
        clock = TestClock()
        await api.set { $0.putEnvelopeErrors = [KeyAPIError.http(503, "")] }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("first attempt") { await api.snapshot().namings == 1 }
        let other = SymmetricKey(size: .bits256)
        await api.setEnvelope(try device.deviceKeyId(), try PhiKeyCrypto.sealToPublicKey(bytes(other)!, recipient: device.key.publicKey), nil)
        try require(try await m.unlockAtStartup() == .unlocked && bytes(m.currentARK) == bytes(other), "ARK replaced")
        clock.t += 3600
        _ = try? await domain.domainKey()   // a server read: the new ARK does not open the key
        try await settle()
        try require(await api.snapshot().namings == 1, "owed work for the old ARK is dropped")

        // Repeated failures back off (30, 60, 120 s) and never overlap.
        (api, m, _, _) = try await enrolledDevice(phi: .unbound)
        clock = TestClock()
        await api.set { $0.putEnvelopeErrors = Array(repeating: KeyAPIError.http(503, ""), count: 10) }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("attempt 1") { await api.snapshot().namings == 1 }
        try await settle()
        var expected = 1
        for wait in [30.0, 60, 120] {
            clock.t += wait - 1
            try await cachedLoads(domain)
            try require(await api.snapshot().namings == expected, "no attempt before \(wait) s")
            clock.t += 1
            try await cachedLoads(domain)
            expected += 1
            try require(await api.snapshot().namings == expected, "an attempt at \(wait) s")
        }
        await api.set { $0.holdPutEnvelope = true }
        clock.t += 240
        try await cachedLoads(domain)
        try await eventually("held attempt") { await api.putEnvelopeContinuation != nil }
        clock.t += 3600
        try await cachedLoads(domain, 5)
        try require(await api.snapshot().namings == expected + 1, "no concurrent attempts")
        await api.releasePutEnvelope()
        try await settle()

        // Older instance, no account field: nothing owed. Named device on an instance without the
        // conditional route (404): the vouch stays owed and is retried.
        (api, m, _, _) = try await enrolledDevice(phi: .unbound)
        clock = TestClock()
        await api.set { $0.reportsAccountKeyState = false }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        clock.t += 3600
        try await cachedLoads(domain)
        snap = await api.snapshot()
        try require(snap.namings == 0 && snap.bound.isEmpty, "nothing owed without the field")
        (api, m, _, _) = try await enrolledDevice(named: "ks-1", phi: .unbound)
        clock = TestClock()
        await api.set { $0.boundRouteMissing = true }
        domain = PhiDomainKeyManager(api: api, keyManager: m, now: { clock.t })
        _ = try await domain.domainKey()
        try await eventually("vouch attempt") { await api.snapshot().bound.count == 1 }
        clock.t += 31
        try await cachedLoads(domain)
        try require(await api.snapshot().bound.count == 2, "a 404 vouch is retried")
        await api.set { $0.boundRouteMissing = false }
        clock.t += 61
        try await cachedLoads(domain)
        try await eventually("bound once the route answers") { await api.snapshot().phi?.binding == "ks-1" }
        print("PASS owed retries: retried on cached loads after 30 s doubling to 15 min; vouch alone; key_state_changed and an ARK change drop it; no overlap; nothing owed without the field; 404 vouch retried")
    }
}
