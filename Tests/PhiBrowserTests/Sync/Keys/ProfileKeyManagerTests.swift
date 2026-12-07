import XCTest
import CryptoKit
@testable import Phi

final class ProfileKeyManagerTests: XCTestCase {
    typealias FakeAPI = AccountKeyManagerTests.FakeAPI
    typealias FakeDeviceKeyProvider = AccountKeyManagerTests.FakeDeviceKeyProvider

    final class MemoryMappingStore: ProfileSyncMappingStore {
        var map: [String: String] = [:]
        func globalUuid(forProfileId id: String) -> String? { map[id] }
        /// Persistence is outside these cases; satisfy the signature with true and no failure control.
        func setGlobalUuid(_ uuid: String, forProfileId id: String) -> Bool {
            map[id] = uuid
            return true
        }
        func allMappings() -> [String: String] { map }
        func removeMapping(forProfileId id: String) { map.removeValue(forKey: id) }
        func removeAllMappings() { map = [:] }
    }

    private func unlockedStack() async throws -> (FakeAPI, AccountKeyManager, ProfileKeyManager, MemoryMappingStore) {
        let api = FakeAPI()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: FakeDeviceKeyProvider())
        _ = try await mgr.bootstrap()
        let store = MemoryMappingStore()
        return (api, mgr, ProfileKeyManager(api: api, keyManager: mgr, mappingStore: store), store)
    }

    func testRegisterWhenLockedThrows() async throws {
        let api = FakeAPI()
        let locked = AccountKeyManager(api: api, deviceKeyProvider: FakeDeviceKeyProvider()) // currentARK nil
        let pkm = ProfileKeyManager(api: api, keyManager: locked, mappingStore: MemoryMappingStore())
        do { _ = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Default", isDefault: true); XCTFail() }
        catch ProfileKeyManagerError.notUnlocked {}
    }

    func testRegisterRoundTrip() async throws {
        let (api, mgr, pkm, store) = try await unlockedStack()
        let rec = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
        XCTAssertEqual(rec.passphrase.count, 64)
        XCTAssertEqual(store.map["Default"], rec.uuid)
        // Envelope round-trips through the ARK and carries the display name.
        let env = api.profileEnvelopes[rec.uuid]!
        let opened = try PhiKeyCrypto.openWithSymmetric(env, key: mgr.currentARK!)
        let json = try JSONSerialization.jsonObject(with: opened) as! [String: Any]
        XCTAssertEqual(json["v"] as? Int, 1)
        XCTAssertEqual(json["name"] as? String, "Work")
        let keyBytes = Data(base64Encoded: json["key"] as! String)!
        XCTAssertEqual(ProfileKeyManager.passphrase(fromKey: keyBytes), rec.passphrase)
    }

    func testRegisterConflictAdoptsWinner() async throws {
        let (api, mgr, pkm, _) = try await unlockedStack()
        // Pre-seed the winner's envelope under the uuid the loser will try.
        let winnerKey = Data((0..<32).map { UInt8($0) })
        let payload = try JSONSerialization.data(withJSONObject: ["v": 1, "key": winnerKey.base64EncodedString(), "name": "W"])
        let uuid = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        api.profileEnvelopes[uuid] = try PhiKeyCrypto.sealWithSymmetric(payload, key: mgr.currentARK!)
        let rec = try await pkm.adoptRemoteProfile(uuid: uuid, forLocalProfile: "Default", isDefault: true)
        XCTAssertEqual(rec.passphrase, ProfileKeyManager.passphrase(fromKey: winnerKey))
        XCTAssertEqual(rec.name, "W")
    }

    func testResolvedRecordUsesMapping() async throws {
        let (_, _, pkm, store) = try await unlockedStack()
        let rec = try await pkm.registerLocalProfile(profileId: "Profile 1", displayName: "Home", isDefault: false)
        XCTAssertEqual(store.map["Profile 1"], rec.uuid)
        let resolved = try await pkm.resolvedRecord(forLocalProfile: "Profile 1")
        XCTAssertEqual(resolved, rec)
        let unmapped = try await pkm.resolvedRecord(forLocalProfile: "Profile 2")
        XCTAssertNil(unmapped)
    }

    /// C-1 defence in depth: whatever a caller believes about the mapping
    /// state, minting a second global UUID for an already-mapped local profile
    /// is refused outright — that is the step that would orphan the account's
    /// real envelope and diverge the devices for good.
    func testRegisterOnAlreadyMappedProfileThrows() async throws {
        let (api, _, pkm, store) = try await unlockedStack()
        let first = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
        XCTAssertEqual(api.profileEnvelopes.count, 1)
        do {
            _ = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
            XCTFail("expected alreadyMapped")
        } catch ProfileKeyManagerError.alreadyMapped {}
        XCTAssertEqual(store.map["Default"], first.uuid, "mapping must survive the refusal")
        XCTAssertEqual(api.profileEnvelopes.count, 1, "no second envelope may be minted")
    }

    func testAccountProfilesDecryptsNames() async throws {
        let (_, _, pkm, _) = try await unlockedStack()
        _ = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
        let remotes = try await pkm.accountProfiles()
        XCTAssertEqual(remotes.count, 1)
        XCTAssertEqual(remotes[0].name, "Work")
    }

    func testReverseLookupFindsTheLocalProfileForAGlobalUuid() async throws {
        let (_, _, pkm, store) = try await unlockedStack()
        store.map = ["Default": "uuid-a", "Profile 1": "uuid-b"]
        XCTAssertEqual(pkm.localProfileId(forGlobalUuid: "uuid-b"), "Profile 1")
        XCTAssertNil(pkm.localProfileId(forGlobalUuid: "uuid-z"))
    }

    /// Two locals on one uuid is a state M2 does not intend to produce, but the
    /// resolution has to be identical on every device or two machines land the
    /// same Space on different profiles.
    func testReverseLookupBreaksDuplicateMappingsDeterministically() async throws {
        let (_, _, pkm, store) = try await unlockedStack()
        store.map = ["Profile 9": "uuid-a", "Profile 2": "uuid-a"]
        XCTAssertEqual(pkm.localProfileId(forGlobalUuid: "uuid-a"), "Profile 2")
    }

    func testAccountProfileUuidsSendsOneListAndNoEnvelopeFetches() async throws {
        let (api, _, pkm, _) = try await unlockedStack()
        _ = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
        _ = try await pkm.registerLocalProfile(profileId: "Profile 1", displayName: "Home", isDefault: false)
        let before = api.getProfileKeyCalls
        let uuids = try await pkm.accountProfileUuids()
        XCTAssertEqual(uuids.count, 2)
        XCTAssertEqual(api.getProfileKeyCalls, before, "accountProfileUuids must not pay 1+N")
    }

    func testAccountProfileUuidsThrowsWhenLockedWithoutAnyNetworkCall() async throws {
        let api = FakeAPI()
        let locked = AccountKeyManager(api: api, deviceKeyProvider: FakeDeviceKeyProvider())
        let pkm = ProfileKeyManager(api: api, keyManager: locked, mappingStore: MemoryMappingStore())
        do {
            _ = try await pkm.accountProfileUuids()
            XCTFail("expected notUnlocked")
        } catch ProfileKeyManagerError.notUnlocked {
            XCTAssertEqual(api.listProfilesCalls, 0, "the ARK guard must precede the request")
        }
    }

    func testRemoteProfileDecryptsTheRegisteredNameAndReportsUndecryptable() async throws {
        let (api, _, pkm, _) = try await unlockedStack()
        let rec = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Work", isDefault: true)
        let mine = try await pkm.remoteProfile(uuid: rec.uuid)
        XCTAssertEqual(mine.name, "Work")

        api.profileEnvelopes["garbage-uuid"] = Data([0x00, 0x01, 0x02])
        let broken = try await pkm.remoteProfile(uuid: "garbage-uuid")
        XCTAssertEqual(broken.uuid, "garbage-uuid")
        XCTAssertNil(broken.name)
    }

    func testRemoveMappingDropsOnlyThatEntry() async throws {
        let (_, _, _, store) = try await unlockedStack()
        store.map = ["Default": "uuid-a", "Profile 1": "uuid-b"]
        store.removeMapping(forProfileId: "Default")
        XCTAssertEqual(store.map, ["Profile 1": "uuid-b"])
        store.removeAllMappings()
        XCTAssertTrue(store.map.isEmpty)
    }

    // MARK: - Default-profile flag

    /// The flag is tri-state on the wire: true, false, or absent. Absent is an
    /// envelope sealed before the flag existed and must read back as UNKNOWN,
    /// never as false -- false would bar every legacy profile from a Default.
    func testTheEnvelopeRoundTripsTheDefaultFlagAndReadsAnAbsentOneAsUnknown() throws {
        let ark = SymmetricKey(size: .bits256)
        let key = Data(repeating: 0x22, count: 32)
        let flags: [Bool?] = [true, false, nil]
        for flag in flags {
            let envelope = try ProfileKeyManager.sealProfilePayload(key: key, name: "Work", isDefault: flag, ark: ark)
            let opened = try ProfileKeyManager.openProfilePayload(envelope, ark: ark)
            XCTAssertEqual(opened.key, key)
            XCTAssertEqual(opened.name, "Work")
            XCTAssertEqual(opened.isDefault, flag)
            let json = try JSONSerialization.jsonObject(with: PhiKeyCrypto.openWithSymmetric(envelope, key: ark)) as! [String: Any]
            XCTAssertEqual(json["default"] == nil, flag == nil, "only an unknown flag omits the key")
        }
    }

    /// Every registration states its side of the rule, so another device can
    /// tell this Mac's Default from its other profiles.
    func testRegistrationWritesTheDefaultFlagForBothSides() async throws {
        let (_, _, pkm, _) = try await unlockedStack()
        let mine = try await pkm.registerLocalProfile(profileId: "Default", displayName: "Your Phi", isDefault: true)
        let other = try await pkm.registerLocalProfile(profileId: "Profile 1", displayName: "Work", isDefault: false)
        XCTAssertEqual(mine.isDefault, true)
        XCTAssertEqual(other.isDefault, false)
        let remotes = try await pkm.accountProfiles()
        XCTAssertEqual(remotes.first { $0.uuid == mine.uuid }?.isDefault, true)
        XCTAssertEqual(remotes.first { $0.uuid == other.uuid }?.isDefault, false)
        let resolved = try await pkm.resolvedRecord(forLocalProfile: "Profile 1")
        XCTAssertEqual(resolved, other)
    }

    /// The write boundary: whatever the UI or the auto-mapping offered, a known
    /// non-default never lands on the local Default. An account default may land
    /// on another local -- an extra default is demoted to an ordinary profile,
    /// and which one is authoritative only the callers know -- and a legacy
    /// profile lands on either.
    func testAdoptRefusesAKnownNonDefaultForTheLocalDefaultAndWritesNoMapping() async throws {
        let (api, mgr, pkm, store) = try await unlockedStack()
        let ark = mgr.currentARK!
        let seeds: [(String, Bool?)] = [("uuid-default", true), ("uuid-other", false), ("uuid-legacy", nil)]
        for (uuid, flag) in seeds {
            api.profileEnvelopes[uuid] = try ProfileKeyManager.sealProfilePayload(
                key: Data(repeating: 0x33, count: 32), name: uuid, isDefault: flag, ark: ark)
        }

        do {
            _ = try await pkm.adoptRemoteProfile(uuid: "uuid-other", forLocalProfile: "Default", isDefault: true)
            XCTFail("expected defaultMismatch")
        } catch ProfileKeyManagerError.defaultMismatch {}
        XCTAssertTrue(store.map.isEmpty, "a refused adopt must not write a mapping")

        _ = try await pkm.adoptRemoteProfile(uuid: "uuid-legacy", forLocalProfile: "Default", isDefault: true)
        _ = try await pkm.adoptRemoteProfile(uuid: "uuid-default", forLocalProfile: "Default", isDefault: true)
        _ = try await pkm.adoptRemoteProfile(uuid: "uuid-other", forLocalProfile: "Profile 1", isDefault: false)
        _ = try await pkm.adoptRemoteProfile(uuid: "uuid-legacy", forLocalProfile: "Profile 2", isDefault: false)
        let demoted = try await pkm.adoptRemoteProfile(uuid: "uuid-default", forLocalProfile: "Profile 3", isDefault: false)
        XCTAssertEqual(demoted.isDefault, true)
        XCTAssertEqual(store.map, ["Default": "uuid-default", "Profile 1": "uuid-other",
                                   "Profile 2": "uuid-legacy", "Profile 3": "uuid-default"])
    }

    // MARK: - Concurrent envelope fetches (task 20)

    /// A `KeyEnvelopeAPI` whose PROFILE endpoints are safe to drive from several
    /// tasks at once. `accountProfiles()` fetches its envelopes concurrently
    /// now, and `FakeAPI` synchronises nothing — its `getProfileKeyCalls += 1`
    /// and its `profileEnvelopes` lookup would be a genuine data race under a
    /// task group. The account/device/join endpoints keep forwarding to a plain
    /// `FakeAPI`: they are only ever driven serially, by `bootstrap()`, before
    /// any of this concurrency starts.
    final class ConcurrentProfileAPI: KeyEnvelopeAPI {
    func listDevices() async throws -> [AccountDeviceDTO] { [] }
        let inner = FakeAPI()

        private let lock = NSLock()
        private var envelopes: [String: Data] = [:]
        private var failingUuids: Set<String> = []
        private var _getProfileKeyCalls = 0

        /// Registers an envelope under `uuid`; the listing is its sorted key set.
        func seed(uuid: String, envelope: Data) {
            withLock { $0.envelopes[uuid] = envelope }
        }

        /// Makes this uuid's envelope GET fail on the wire (not a decode failure).
        func failEnvelope(uuid: String) {
            withLock { _ = $0.failingUuids.insert(uuid) }
        }

        var getProfileKeyCalls: Int { withLock { $0._getProfileKeyCalls } }

        /// Every critical section goes through here, and every caller of it is
        /// SYNCHRONOUS: `NSLock.lock()` is unavailable from an async context, so
        /// the async endpoints below take their snapshot in one of these first.
        private func withLock<T>(_ body: (ConcurrentProfileAPI) -> T) -> T {
            lock.lock(); defer { lock.unlock() }; return body(self)
        }

        private func listedUuids() -> [String] { withLock { $0.envelopes.keys.sorted() } }

        private func envelopeLookup(uuid: String) -> (shouldFail: Bool, envelope: Data?) {
            withLock {
                $0._getProfileKeyCalls += 1
                return ($0.failingUuids.contains(uuid), $0.envelopes[uuid])
            }
        }

        private func storeEnvelope(uuid: String, envelope: Data) -> Bool {
            withLock {
                if $0.envelopes[uuid] != nil { return false }
                $0.envelopes[uuid] = envelope
                return true
            }
        }

        func listProfiles() async throws -> [ProfileSummaryDTO] {
            listedUuids().map {
                ProfileSummaryDTO(profileUuid: $0, hasEnvelope: true, createdAt: FakeAPI.profileCreatedAt)
            }
        }

        func getProfileKey(uuid: String) async throws -> ProfileKeyDTO? {
            let (shouldFail, envelope) = envelopeLookup(uuid: uuid)
            if shouldFail { throw KeyAPIError.http(503, "") }
            guard let envelope else { return nil }
            return ProfileKeyDTO(profileUuid: uuid, profileKeyEnvelope: envelope,
                                 createdAt: FakeAPI.profileCreatedAt)
        }

        func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool {
            throw URLError(.unsupportedURL)
        }
        func putProfileKey(uuid: String, envelope: Data) async throws -> Bool {
            storeEnvelope(uuid: uuid, envelope: envelope)
        }

        // Serial-only endpoints: straight through to the shared fake.
        func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> AccountCreation {
            try await inner.putAccount(salt: salt, kdfVersion: kdfVersion,
                                       kdfParams: kdfParams, recoveryEnvelope: recoveryEnvelope)
        }
        func getAccount() async throws -> AccountKeyStateDTO? { try await inner.getAccount() }
        func postDevice(deviceKeyId: String, publicKey: Data, name: String, platform: String, arkEnvelope: Data?,
                        keyStateId: String?) async throws {
            try await inner.postDevice(deviceKeyId: deviceKeyId, publicKey: publicKey,
                                       name: name, platform: platform, arkEnvelope: arkEnvelope, keyStateId: keyStateId)
        }
        func getDeviceEnvelope(deviceKeyId: String) async throws -> DeviceEnvelopeDTO? {
            try await inner.getDeviceEnvelope(deviceKeyId: deviceKeyId)
        }
        func putDeviceEnvelope(deviceKeyId: String, arkEnvelope: Data, keyStateId: String?) async throws {
            try await inner.putDeviceEnvelope(deviceKeyId: deviceKeyId, arkEnvelope: arkEnvelope, keyStateId: keyStateId)
        }
        func revokeDevice(deviceKeyId: String) async throws {
            try await inner.revokeDevice(deviceKeyId: deviceKeyId)
        }
        func resetAccount(operationId: UUID, deviceKeyId: String) async throws {
            try await inner.resetAccount(operationId: operationId, deviceKeyId: deviceKeyId)
        }
        func postJoinRequest(publicKey: Data, name: String, platform: String) async throws -> String {
            try await inner.postJoinRequest(publicKey: publicKey, name: name, platform: platform)
        }
        func listPendingJoinRequests() async throws -> [JoinRequestSummaryDTO] {
            try await inner.listPendingJoinRequests()
        }
        func getJoinRequest(id: String) async throws -> JoinRequestDTO {
            try await inner.getJoinRequest(id: id)
        }
        func approveJoinRequest(id: String, grantedArkEnvelope: Data, resolvedByDeviceKeyId: String,
                                keyStateId: String?) async throws {
            try await inner.approveJoinRequest(id: id, grantedArkEnvelope: grantedArkEnvelope,
                                               resolvedByDeviceKeyId: resolvedByDeviceKeyId, keyStateId: keyStateId)
        }
        func denyJoinRequest(id: String) async throws { try await inner.denyJoinRequest(id: id) }
        func getDomainKey(domain: String) async throws -> DomainKeyDTO? { try await inner.getDomainKey(domain: domain) }
        func putDomainKey(domain: String, envelope: Data) async throws -> Bool {
            try await inner.putDomainKey(domain: domain, envelope: envelope)
        }
        func putBoundDomainKey(keyStateId: String, domain: String, envelope: Data) async throws -> BoundDomainKeyWrite {
            try await inner.putBoundDomainKey(keyStateId: keyStateId, domain: domain, envelope: envelope)
        }
        func putResetRequest(operationId: UUID, deviceKeyId: String, publicKey: Data,
                             name: String, platform: String) async throws -> ResetRequestDTO {
            try await inner.putResetRequest(operationId: operationId, deviceKeyId: deviceKeyId,
                                            publicKey: publicKey, name: name, platform: platform)
        }
        func getResetRequest(operationId: UUID) async throws -> ResetRequestDTO {
            try await inner.getResetRequest(operationId: operationId)
        }
        func cancelResetRequest(operationId: UUID, deviceKeyId: String) async throws {
            try await inner.cancelResetRequest(operationId: operationId, deviceKeyId: deviceKeyId)
        }
        func executeResetRequest(operationId: UUID, deviceKeyId: String) async throws {
            try await inner.executeResetRequest(operationId: operationId, deviceKeyId: deviceKeyId)
        }
        func getPendingResetRequest() async throws -> PendingResetRequestDTO? {
            try await inner.getPendingResetRequest()
        }
        func denyResetRequest(operationId: UUID, deviceKeyId: String) async throws {
            try await inner.denyResetRequest(operationId: operationId, deviceKeyId: deviceKeyId)
        }
    }

    private func concurrentStack() async throws -> (ConcurrentProfileAPI, AccountKeyManager, ProfileKeyManager) {
        let api = ConcurrentProfileAPI()
        let mgr = AccountKeyManager(api: api, deviceKeyProvider: FakeDeviceKeyProvider())
        _ = try await mgr.bootstrap()
        return (api, mgr, ProfileKeyManager(api: api, keyManager: mgr, mappingStore: MemoryMappingStore()))
    }

    /// The envelope GETs run concurrently now — five strictly serial round trips
    /// on a session with a 60 s timeout was minutes of spinner in front of a
    /// freshly joined device — so the order of the returned array can no longer
    /// come from the order the answers happen to arrive in. It must still be the
    /// listing's order, and an envelope that will not open must still occupy its
    /// row with `name == nil` rather than throwing or being dropped.
    func testAccountProfilesKeepsTheListingOrderWhenFetchedConcurrently() async throws {
        let (api, mgr, pkm) = try await concurrentStack()
        let ark = mgr.currentARK!
        for (uuid, name) in [("uuid-a", "A"), ("uuid-b", "B"), ("uuid-c", "C"), ("uuid-d", "D")] {
            api.seed(uuid: uuid, envelope: try ProfileKeyManager.sealProfilePayload(
                key: Data(repeating: 0x11, count: 32), name: name, ark: ark))
        }
        api.seed(uuid: "uuid-e", envelope: Data([0x00, 0x01, 0x02]))   // opens under no ARK

        let remotes = try await pkm.accountProfiles()
        XCTAssertEqual(remotes.map(\.uuid), ["uuid-a", "uuid-b", "uuid-c", "uuid-d", "uuid-e"])
        XCTAssertEqual(remotes.map(\.name), ["A", "B", "C", "D", nil])
        XCTAssertEqual(api.getProfileKeyCalls, 5, "one envelope GET per listed profile, no more")
    }

    /// A transport failure on ONE envelope still fails the whole call, exactly as
    /// the serial loop did. Nothing here asserts on how many requests a mid-list
    /// failure produces: that is the one thing concurrency really changes (the
    /// group has already issued them all), and no shipped behaviour depends on it.
    func testAccountProfilesStillThrowsWhenOneEnvelopeFetchFails() async throws {
        let (api, mgr, pkm) = try await concurrentStack()
        let ark = mgr.currentARK!
        api.seed(uuid: "uuid-a", envelope: try ProfileKeyManager.sealProfilePayload(
            key: Data(repeating: 0x11, count: 32), name: "A", ark: ark))
        api.seed(uuid: "uuid-b", envelope: Data([0x00]))
        api.failEnvelope(uuid: "uuid-b")

        do {
            _ = try await pkm.accountProfiles()
            XCTFail("a transport failure on one envelope must still fail the whole call")
        } catch {
            // The specific error is the transport's; only "it throws" is the contract.
        }
    }
}
