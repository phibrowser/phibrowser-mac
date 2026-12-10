import CryptoKit
import Foundation

// The production mapping pass, auto-create, repair pass and key delivery of
// SyncKeyController, with the real ProfileKeyManager, envelope crypto and pause
// predicate. Only the transport, the bridge and logging are replaced.
/* PRODUCTION_NOTIFICATIONS */
/* PRODUCTION_PROFILE_CREATING */
/* PRODUCTION_REFRESH_OUTCOME */
/* PRODUCTION_KEY_API_ERROR */
struct ProfileKeyDTO { let profileKeyEnvelope: Data }
struct ProfileSummaryDTO { let profileUuid: String }
protocol KeyEnvelopeAPI {
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO?
    func listProfiles() async throws -> [ProfileSummaryDTO]
    func revokeDevice(deviceKeyId: String) async throws
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws
}
enum AccountKeyError: Error { case randomGenerationFailed(Int32) }
final class AccountKeyManager { var currentARK: SymmetricKey? = SymmetricKey(size: .bits256) }
enum LocalStore { static let defaultProfileId = "Default" }
enum PhiSyncLog { static func describe(_ error: Error) -> String { String(describing: error) } }
func AppLogInfo(_ message: String) {}
func AppLogWarn(_ message: String) {}

final class PassAPI: KeyEnvelopeAPI {
    var envelopes: [String: Data] = [:]
    var replaceError: Error?
    var beforeReplace: ((String) -> Void)?
    var replacements = 0
    var putError: Error?
    var puts: [String] = []
    var onGet: ((String) async -> Void)?
    var getErrors: [String: Error] = [:]
    var listError: Error?
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool {
        if let replaceError { throw replaceError }
        beforeReplace?(uuid)
        guard envelopes[uuid] == expected else { return false }
        envelopes[uuid] = envelope
        replacements += 1
        return true
    }
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool {
        if let putError { throw putError }
        puts.append(uuid)
        envelopes[uuid] = envelope
        return true
    }
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO? {
        await onGet?(uuid)
        if let error = getErrors[uuid] { throw error }
        return envelopes[uuid].map { ProfileKeyDTO(profileKeyEnvelope: $0) }
    }
    func listProfiles() async throws -> [ProfileSummaryDTO] {
        if let listError { throw listError }
        return envelopes.keys.sorted().map { ProfileSummaryDTO(profileUuid: $0) } }
    func revokeDevice(deviceKeyId: String) async throws {}
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws {}
}
final class PassMappingStore: ProfileSyncMappingStore {
    var map: [String: String] = [:]
    func globalUuid(forProfileId id: String) -> String? { map[id] }
    func setGlobalUuid(_ uuid: String, forProfileId id: String) -> Bool { map[id] = uuid; return true }
    func allMappings() -> [String: String] { map }
    func removeMapping(forProfileId id: String) { map.removeValue(forKey: id) }
    func removeAllMappings() { map = [:] }
}
final class PassProfileCreator: LocalProfileCreating {
    var profiles: [(profileId: String, displayName: String)] = []
    var createResults: [String?] = []
    var onCreate: (() -> Void)?
    private(set) var createCalls: [String] = []
    var userAssignableProfileIds: [(profileId: String, displayName: String)] { profiles }
    func displayNameExists(_ name: String) -> Bool {
        profiles.contains { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
    }
    func createProfile(displayName: String) async -> String? {
        createCalls.append(displayName)
        await Task.yield()
        onCreate?()
        let result = createResults.isEmpty ? "Created \(createCalls.count)" : createResults.removeFirst()
        if let result { profiles.append((profileId: result, displayName: displayName)) }
        return result
    }
}

struct AccountProfileEntityView: Equatable {
    var liveNames: [String: String]
    var deletedUuids: Set<String>
    var liveUuids: Set<String> { Set(liveNames.keys) }
}
@MainActor
final class SyncKeyController {
    let manager: AccountKeyManager
    let profileKeys: ProfileKeyManager
    private let localProfilesProvider: () -> [(profileId: String, displayName: String)]
    private let notifyChromium: () -> Void
    private let profileCreator: any LocalProfileCreating
    private let isPairingComplete: @MainActor () -> Bool
    init(manager: AccountKeyManager, profileKeys: ProfileKeyManager, creator: PassProfileCreator,
         paired: @escaping @MainActor () -> Bool = { true }) {
        self.manager = manager
        self.profileKeys = profileKeys
        localProfilesProvider = { creator.userAssignableProfileIds }
        notifyChromium = {}
        profileCreator = creator
        isPairingComplete = paired
    }
    /// The drained account's Profile entities; nil keeps the pre-#181 behaviour (every
    /// registry row claimable), which is what these passes exercise.
    private let profileEntityView: (@MainActor () -> AccountProfileEntityView?)? = nil
    /// `ProfileManager.isProfileListEnumerated` (AM-1).
    func isCurrentAccount() -> Bool { !isRetired }
    var profileListEnumerated = true
    func isProfileListEnumerated() -> Bool { profileListEnumerated }
    /// `retire()` also retires the start-over approval center; the passes need nothing else of it.
    final class ResetApprovals { func retire() {} }
    let resetApprovals = ResetApprovals()
    /* PRODUCTION_PASS_STATE */
    /* PRODUCTION_KEY_DELIVERY */
    /* PRODUCTION_PASSES */
}

@main
struct MappingPassTests {
    @MainActor final class Stack {
        let api = PassAPI()
        let manager = AccountKeyManager()
        let store = PassMappingStore()
        let creator = PassProfileCreator()
        let controller: SyncKeyController
        var outcomes: [String] = []
        var events: [String] = []
        private var tokens: [NSObjectProtocol] = []
        init() {
            controller = SyncKeyController(
                manager: manager, profileKeys: ProfileKeyManager(api: api, keyManager: manager, mappingStore: store), creator: creator)
            tokens.append(NotificationCenter.default.addObserver(
                forName: .phiProfileMappingsDidResolve, object: nil, queue: nil) { [unowned self] note in
                    MainActor.assumeIsolated {
                        outcomes.append(note.userInfo?[SyncKeyController.mappingsOutcomeKey] as? String ?? "none")
                        events.append("resolve")
                    }
                })
            tokens.append(NotificationCenter.default.addObserver(
                forName: .phiProfileAutoCreateDidRun, object: nil, queue: nil) { [unowned self] _ in
                    MainActor.assumeIsolated { events.append("autocreate") }
                })
        }
        func close() { for token in tokens { NotificationCenter.default.removeObserver(token) } }
        /// An account Profile registered by another device, unmapped here.
        func seedRemote(_ uuid: String, name: String) throws {
            api.envelopes[uuid] = try ProfileKeyManager.sealProfilePayload(
                key: Data(repeating: 7, count: 32), name: name, ark: manager.currentARK!)
        }
        /// A local Profile already mapped to its own account Profile.
        func seedMappedLocal(_ id: String, uuid: String) throws {
            creator.profiles.append((profileId: id, displayName: id))
            try seedRemote(uuid, name: id)
            store.map[id] = uuid
        }
        func pause() -> SyncProfileMappingPause {
            SyncProfileMappingPause.evaluate(
                syncableProfileIds: creator.profiles.map(\.profileId), persistedMappings: store.map,
                knownUnmappedProfileIds: controller.knownUnmappedProfileIds,
                profileIdsBeingCreated: controller.profileIdsBeingCreated,
                lastPassResult: controller.lastMappingsPassResult)
        }
    }

    @MainActor static func main() async throws {
        try await defaultFlagBackfill()
        try await defaultFlagBackfillConflict()
        try await defaultFlagBackfillFailureAndRetirement()
        try await defaultFlagBackfillRetriedByRefreshRounds()
        try await flaggedDefaultClaimsTheLocalDefaultFirst()
        try await unreadFlaggedDefaultKeepsTheLocalDefaultFree()
        try await mappedDefaultStreamsUnderTheCap()
        try await freeDefaultScanIsBoundedByItsDeadline()
        try await noCountBasedAdopt()
        try await twinAdopted()
        try await transientRegisterFailureHolds()
        try await definitiveRegisterFailure()
        try await undecryptableRemoteDoesNotBlock()
        try await deletedLocalMappingDoesNotBlock()
        try await repairOrder()
        try await keyWithdrawal()
        try await creationIsTracked()
        try await autoCreateIsSingleFlight()
        try await capCountsAttempts()
        try await goneEnvelopeEvidenceSurvives()
        try await retirementStopsAutoCreateAtLookup()
        try await retirementDuringCreateLeavesProfileUnmapped()
        try await retiredRepairPassDoesNothing()
        try await failureCategory()
        try await unenumeratedListKeepsEvidence()
        try await resetDeletedProfileIsNeverRegistered()
        print("PASS mapping pass: no count-based adopt, twin adopt, transient held, definitive class, undecryptable and deleted-local remotes do not block, repair order, key withdrawal, creation tracking, single-flight auto-create, attempt cap, gone-envelope evidence, retirement fences auto-create and create-and-adopt, status-only failure category, no evidence pruning before the list is enumerated, a Profile the pairing reset deleted is never registered")
    }

    /// SYNC-P22 (2026-10-20): a pass read the list, the pairing reset deleted "Profile 1" and
    /// enrollment opened the gate while the pass waited on the network. The pass must not register
    /// the deleted Profile, nor may a later pass while a republished list still names it; the
    /// exclusion ends once a list drops it.
    @MainActor static func resetDeletedProfileIsNeverRegistered() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 1", displayName: "Scratch2"))
        var paired = false
        let c = SyncKeyController(manager: s.manager,
                                  profileKeys: ProfileKeyManager(api: s.api, keyManager: s.manager, mappingStore: s.store),
                                  creator: s.creator, paired: { paired })
        s.api.onGet = { _ in
            s.api.onGet = nil
            await MainActor.run {
                c.excludeFromRegistration(profileId: "Profile 1")
                s.creator.profiles.removeAll { $0.profileId == "Profile 1" }
                paired = true
            }
        }
        await c.resolveMappings()
        precondition(s.api.puts.isEmpty && s.store.map["Profile 1"] == nil, "the deleted Profile was registered")
        precondition(!c.needsPairing && !c.knownUnmappedProfileIds.contains("Profile 1"))

        s.creator.profiles.append((profileId: "Profile 1", displayName: "Scratch2"))
        await c.resolveMappings()
        precondition(s.api.puts.isEmpty, "a republished list registered the deleted Profile")
        precondition(c.registrationExcludedProfileIds == ["Profile 1"])

        s.creator.profiles.removeAll { $0.profileId == "Profile 1" }
        await c.resolveMappings()
        precondition(c.registrationExcludedProfileIds.isEmpty && s.api.puts.isEmpty)
    }

    /// One mapping pass, then the best-effort backfill it started.
    @MainActor static func passAndBackfill(_ s: Stack) async {
        await s.controller.resolveMappings()
        await s.controller.defaultFlagBackfillTask?.value
    }

    @MainActor static func defaultFlagBackfill() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "default")
        try s.seedMappedLocal("Work", uuid: "work")
        try s.seedRemote("unmapped", name: "Unknown")
        let key = Data(repeating: 8, count: 32)
        let payload: [String: Any] = ["v": 1, "key": key.base64EncodedString(), "name": "Original",
                                     "future": ["values": [1, 2, 3]]]
        s.api.envelopes["default"] = try PhiKeyCrypto.sealWithSymmetric(
            JSONSerialization.data(withJSONObject: payload), key: s.manager.currentARK!)
        let unknownBefore = s.api.envelopes["unmapped"]
        await passAndBackfill(s)
        precondition(s.api.replacements == 2)
        let plain = try PhiKeyCrypto.openWithSymmetric(s.api.envelopes["default"]!, key: s.manager.currentARK!)
        let upgraded = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
        precondition(upgraded["default"] as? Bool == true && upgraded["name"] as? String == "Original")
        precondition(upgraded["key"] as? String == key.base64EncodedString())
        precondition((upgraded["future"] as? [String: [Int]])?["values"] == [1, 2, 3])
        let ordinary = try ProfileKeyManager.openProfilePayload(s.api.envelopes["work"]!, ark: s.manager.currentARK!)
        precondition(ordinary.isDefault == false && s.api.envelopes["unmapped"] == unknownBefore)

        // Confirmed uuids are not fetched again: a later pass pays only its own lookups.
        var gets: [String] = []
        s.api.onGet = { gets.append($0) }
        await passAndBackfill(s)
        precondition(gets.sorted() == ["default", "work"] && s.api.replacements == 2 && s.api.puts.isEmpty,
                     "a confirmed flag must not be re-read every pass")

        // A changed mapping re-checks that local.
        try s.seedRemote("replacement", name: "Replacement")
        s.store.map["Default"] = "replacement"
        await passAndBackfill(s)
        let replaced = try ProfileKeyManager.openProfilePayload(s.api.envelopes["replacement"]!, ark: s.manager.currentARK!)
        precondition(replaced.isDefault == true && s.api.replacements == 3)
        print("PASS default backfill: flags, unchanged keys and unknown fields, unmapped remotes, confirmed uuids not re-fetched, changed mapping re-checked")
    }

    @MainActor static func defaultFlagBackfillConflict() async throws {
        for localIsDefault in [true, false] {
            let s = Stack(); defer { s.close() }
            let id = localIsDefault ? "Default" : "Work"
            try s.seedMappedLocal(id, uuid: "shared")
            let competitor = try ProfileKeyManager.sealProfilePayload(
                key: Data(repeating: 7, count: 32), name: "shared",
                isDefault: !localIsDefault, ark: s.manager.currentARK!)
            s.api.beforeReplace = { uuid in
                s.api.beforeReplace = nil
                s.api.envelopes[uuid] = competitor
            }
            await passAndBackfill(s)
            let value = try ProfileKeyManager.openProfilePayload(s.api.envelopes["shared"]!, ark: s.manager.currentARK!)
            precondition(value.isDefault == true, "true wins both write orders; false never demotes")
            precondition(value.key == Data(repeating: 7, count: 32))
        }
        print("PASS default backfill: concurrent false then true and true then false converge to true")
    }

    @MainActor static func defaultFlagBackfillFailureAndRetirement() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "shared")
        s.api.replaceError = URLError(.notConnectedToInternet)
        await passAndBackfill(s)
        precondition(s.api.replacements == 0)
        precondition(s.controller.profileSyncInfo(forProfileId: "Default") != nil, "a failed backfill must not withhold keys")
        precondition(s.controller.lastMappingsPassResult == .measured && s.outcomes.last == "measured",
                     "a failed backfill must not hold the pass")
        s.api.replaceError = nil
        await passAndBackfill(s)
        precondition(s.api.replacements == 1, "the next pass retries")

        // Retirement while the backfill's GET is in flight writes nothing. The
        // pass's own lookup is the first GET of the round, the backfill's the second.
        let retired = Stack(); defer { retired.close() }
        try retired.seedMappedLocal("Default", uuid: "shared")
        var gets = 0
        retired.api.onGet = { _ in
            gets += 1
            if gets == 2 { retired.controller.retire() }
        }
        await passAndBackfill(retired)
        precondition(gets == 2 && retired.api.replacements == 0)
        print("PASS default backfill: failed writes keep keys and the pass, a later pass retries, retirement during GET prevents writes")
    }

    /// The periodic round calls only the auto-create refresh; with nothing
    /// missing it still retries a backfill an earlier pass failed.
    @MainActor static func defaultFlagBackfillRetriedByRefreshRounds() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "shared")
        s.api.replaceError = URLError(.notConnectedToInternet)
        await passAndBackfill(s)
        precondition(s.api.replacements == 0)
        s.api.replaceError = nil
        s.events = []
        let outcome = await s.controller.ensureLocalProfilesForAccount()
        await s.controller.defaultFlagBackfillTask?.value
        precondition(outcome == .unchanged && !s.events.contains("resolve"), "only a refresh round ran: \(s.events)")
        let flagged = try ProfileKeyManager.openProfilePayload(s.api.envelopes["shared"]!, ark: s.manager.currentARK!)
        precondition(s.api.replacements == 1 && flagged.isDefault == true)
        print("PASS default backfill: a failed backfill is retried by refresh rounds alone")
    }

    /// A legacy profile named like the free local Default sorts before the
    /// flagged account default; the flagged one still takes the Default and the
    /// legacy one becomes an ordinary local.
    @MainActor static func flaggedDefaultClaimsTheLocalDefaultFirst() async throws {
        let s = Stack(); defer { s.close() }
        s.creator.profiles = [(profileId: "Default", displayName: "Your Phi")]
        try s.seedRemote("uuid-a-legacy", name: "Your Phi")
        s.api.envelopes["uuid-b-default"] = try ProfileKeyManager.sealProfilePayload(
            key: Data(repeating: 9, count: 32), name: "Personal", isDefault: true, ark: s.manager.currentARK!)
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.store.map["Default"] == "uuid-b-default", "the legacy name match beat the account default")
        precondition(s.creator.createCalls == ["Your Phi (2)"], "\(s.creator.createCalls)")
        let created = s.creator.profiles.first { $0.displayName == "Your Phi (2)" }!.profileId
        precondition(s.store.map[created] == "uuid-a-legacy")
        print("PASS auto-create: a flagged account default claims the free local Default before a same-named legacy profile")
    }

    /// The flagged account default answers 503 while a legacy profile named like
    /// the free local Default reads fine. The scan is incomplete, so the legacy
    /// one may not take the Default: it is created as an ordinary local and the
    /// Default stays free until the account default can be read.
    @MainActor static func unreadFlaggedDefaultKeepsTheLocalDefaultFree() async throws {
        let s = Stack(); defer { s.close() }
        s.creator.profiles = [(profileId: "Default", displayName: "Your Phi")]
        try s.seedRemote("uuid-a-legacy", name: "Your Phi")
        s.api.envelopes["uuid-b-default"] = try ProfileKeyManager.sealProfilePayload(
            key: Data(repeating: 9, count: 32), name: "Personal", isDefault: true, ark: s.manager.currentARK!)
        s.api.getErrors["uuid-b-default"] = KeyAPIError.http(503, "")
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.store.map["Default"] == nil, "an unread account default must keep the local Default free")
        precondition(s.creator.createCalls == ["Your Phi (2)"], "\(s.creator.createCalls)")
        let created = s.creator.profiles.first { $0.displayName == "Your Phi (2)" }!.profileId
        precondition(s.store.map[created] == "uuid-a-legacy")

        s.api.getErrors = [:]
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.store.map["Default"] == "uuid-b-default", "the recovered account default takes the Default")
        print("PASS auto-create: an unreadable account default keeps the local Default free; the next round claims it")
    }

    final class GetLog: @unchecked Sendable { var uuids: [String] = [] }

    /// With the local Default mapped, the round streams as it always did: the
    /// cap is checked before each read, so the 4th envelope is never requested
    /// and a request that would hang cannot stall the round.
    @MainActor static func mappedDefaultStreamsUnderTheCap() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        for index in 1...4 { try s.seedRemote("uuid-\(index)", name: "P\(index)") }
        let log = GetLog()
        s.api.onGet = { uuid in
            guard uuid == "uuid-4" else { return }
            log.uuids.append(uuid)
            try? await Task.sleep(for: .seconds(30))
        }
        let clock = ContinuousClock()
        let started = clock.now
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(clock.now - started < .seconds(5), "the round waited on a read past the cap")
        precondition(log.uuids.isEmpty && s.creator.createCalls == ["P1", "P2", "P3"], "\(s.creator.createCalls)")
        print("PASS auto-create: a mapped local Default keeps the streaming read with the cap before each GET")
    }

    /// With the local Default free, a read that hangs past the scan deadline
    /// ends the scan within its budget. The scan is incomplete, so the same-named
    /// legacy profile does not take the Default; the others are claimed under
    /// the cap.
    @MainActor static func freeDefaultScanIsBoundedByItsDeadline() async throws {
        let s = Stack(); defer { s.close() }
        s.creator.profiles = [(profileId: "Default", displayName: "Personal")]
        try s.seedRemote("uuid-1", name: "P1")
        try s.seedRemote("uuid-2", name: "P2")
        try s.seedRemote("uuid-3", name: "Personal")
        try s.seedRemote("uuid-4", name: "P4")
        s.controller.candidateScanDeadline = .milliseconds(300)
        s.api.onGet = { uuid in
            guard uuid == "uuid-2" else { return }
            try? await Task.sleep(for: .seconds(30))
        }
        let clock = ContinuousClock()
        let started = clock.now
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(clock.now - started < .seconds(5), "the scan outlived its deadline")
        precondition(s.store.map["Default"] == nil, "an incomplete scan must keep the local Default free")
        precondition(s.creator.createCalls == ["P1", "Personal (2)", "P4"], "\(s.creator.createCalls)")
        print("PASS auto-create: a free local Default's scan is bounded by its deadline and stays closed to unflagged remotes")
    }

    /// D20: one new local beside one new account Profile is not a match. Neither
    /// the pass nor the repair merges them; the repair creates a local for the
    /// account Profile and then registers the new local as its own account Profile.
    @MainActor static func noCountBasedAdopt() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        try s.seedRemote("uuid-work", name: "Work")
        await s.controller.resolveMappings()
        precondition(s.store.map["Profile 2"] == nil, "A lone new local was merged by count")
        precondition(s.api.puts.isEmpty, "A claimable account Profile must hold registration until auto-create had its turn")
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 2"])
        precondition(s.controller.lastMappingsPassResult == .measured)
        precondition(s.pause().reason == .registering && s.pause().unmappedProfileIds == ["Profile 2"])

        await s.controller.runMappingRepairPass()
        let created = s.creator.profiles.first { $0.displayName == "Work" }
        precondition(created != nil && s.store.map[created!.profileId] == "uuid-work")
        let registered = s.store.map["Profile 2"]
        precondition(registered != nil && registered != "uuid-work" && s.api.puts == [registered!],
                     "The new local must be registered as a new account Profile (R4)")
        precondition(s.controller.knownUnmappedProfileIds == [] && s.controller.lastMappingsPassResult == .measured)
        precondition(!s.pause().isPaused)
        precondition(s.controller.profileSyncInfo(forProfileId: "Profile 2")?.uuid == registered)
    }

    /// D20 keeps the same-name twin search: the repair adopts rather than registers.
    @MainActor static func twinAdopted() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        try s.seedRemote("uuid-home", name: "home")
        await s.controller.runMappingRepairPass()
        precondition(s.store.map["Profile 2"] == "uuid-home", "A same-named unmapped local must be adopted")
        precondition(s.creator.createCalls.isEmpty && s.api.puts.isEmpty)
        precondition(!s.pause().isPaused)
    }

    @MainActor static func transientRegisterFailureHolds() async throws {
        for error in [KeyAPIError.http(503, ""), KeyAPIError.http(401, ""),
                      KeyAPIError.transport(URLError(.notConnectedToInternet))] as [Error] {
            let s = Stack(); defer { s.close() }
            try s.seedMappedLocal("Default", uuid: "uuid-default")
            await s.controller.resolveMappings()
            precondition(s.controller.knownUnmappedProfileIds == [])
            s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
            s.api.putError = error
            await s.controller.resolveMappings()
            precondition(s.outcomes.last == "held", "A transient registration failure must not measure")
            precondition(s.controller.lastMappingsPassResult == .heldTransient)
            precondition(s.controller.knownUnmappedProfileIds == [], "A held pass adds only what it proved")
            precondition(s.controller.profileSyncInfo(forProfileId: "Default") != nil, "Mapped Profiles keep their keys")
            precondition(s.pause().reason == .retrying && s.pause().unmappedProfileIds == ["Profile 2"])
            s.api.putError = nil
            await s.controller.resolveMappings()
            precondition(s.outcomes.last == "measured" && s.store.map["Profile 2"] != nil && !s.pause().isPaused)
        }
    }

    @MainActor static func definitiveRegisterFailure() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        s.api.putError = KeyAPIError.http(400, "")
        await s.controller.resolveMappings()
        precondition(s.outcomes.last == "measured")
        precondition(s.controller.lastMappingsPassResult == .definitiveFailure)
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 2"])
        precondition(s.pause().reason == .needsAttention)
        precondition(SyncKeyController.mappingFailureResult(for: ProfileKeyManagerError.badEnvelope) == .definitiveFailure)
        precondition(SyncKeyController.mappingFailureResult(for: PhiKeyCryptoError.decryptFailed) == .definitiveFailure)
        precondition(SyncKeyController.mappingFailureResult(for: ProfileKeyManagerError.notUnlocked) == .heldTransient)
        precondition(SyncKeyController.mappingFailureResult(for: KeyAPIError.http(403, "")) == .heldTransient)
        precondition(SyncKeyController.mappingFailureResult(for: KeyAPIError.http(404, "")) == .definitiveFailure)
    }

    /// A4: an account Profile whose envelope does not open cannot be claimed by the
    /// twin search, so once auto-create has recorded it, it no longer holds
    /// registration of a new local.
    @MainActor static func undecryptableRemoteDoesNotBlock() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        s.api.envelopes["uuid-broken"] = Data([0x01, 0x02, 0x03])
        await s.controller.runMappingRepairPass()
        precondition(s.controller.undecryptableRemoteUuids == ["uuid-broken"])
        precondition(s.creator.createCalls.isEmpty)
        let registered = s.store.map["Profile 2"]
        precondition(registered != nil && registered != "uuid-broken" && s.api.puts == [registered!])
        precondition(!s.pause().isPaused)
    }

    /// A uuid the persisted mapping gives to a
    /// deleted local is never grown back, so it must not hold registration either.
    @MainActor static func deletedLocalMappingDoesNotBlock() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedRemote("uuid-deleted", name: "Old")
        s.store.map["Profile 9"] = "uuid-deleted"
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        await s.controller.runMappingRepairPass()
        precondition(s.creator.createCalls.isEmpty, "A deleted local's account Profile grew back")
        precondition(s.store.map["Profile 2"] != nil && s.store.map["Profile 2"] != "uuid-deleted")
    }

    /// Auto-create runs before the mapping pass, and a dead mapping heals onto its
    /// own uuid through the twin search instead of forking a new account Profile.
    @MainActor static func repairOrder() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.events = []
        await s.controller.runMappingRepairPass()
        precondition(s.events == ["autocreate", "resolve"], "Repair must run auto-create first: \(s.events)")

        s.store.map["Default"] = nil   // §6.2 A0 dropped the mapping; the account Profile is still there
        await s.controller.runMappingRepairPass()
        precondition(s.store.map["Default"] == "uuid-default" && s.api.puts.isEmpty,
                     "A dropped mapping must heal onto its own uuid, not fork")

        // Locked: both halves decline, nothing is written.
        s.store.map["Default"] = nil
        s.manager.currentARK = nil
        await s.controller.runMappingRepairPass()
        precondition(s.store.map["Default"] == nil && s.controller.lastMappingsPassResult == .heldTransient)

        // Enrollment incomplete: auto-create is skipped, the pass registers nothing.
        let gated = Stack(); defer { gated.close() }
        let controller = SyncKeyController(
            manager: gated.manager, profileKeys: ProfileKeyManager(api: gated.api, keyManager: gated.manager, mappingStore: gated.store),
            creator: gated.creator, paired: { false })
        gated.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        try gated.seedRemote("uuid-work", name: "Work")
        await controller.runMappingRepairPass()
        precondition(gated.creator.createCalls.isEmpty && gated.api.puts.isEmpty)
    }

    @MainActor static func keyWithdrawal() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedMappedLocal("Profile 1", uuid: "uuid-one")
        await s.controller.resolveMappings()
        let before = ["Default", "Profile 1"].map { s.controller.profileSyncInfo(forProfileId: $0) }
        precondition(before.allSatisfy { $0 != nil })
        s.controller.chromiumKeysWithdrawn = true
        precondition(["Default", "Profile 1"].allSatisfy { s.controller.profileSyncInfo(forProfileId: $0) == nil })
        await s.controller.resolveMappings()
        precondition(s.controller.profileSyncInfo(forProfileId: "Default") == nil, "A pass must not undo the withdrawal")
        s.controller.chromiumKeysWithdrawn = false
        let after = ["Default", "Profile 1"].map { s.controller.profileSyncInfo(forProfileId: $0) }
        precondition(zip(before, after).allSatisfy { $0?.uuid == $1?.uuid && $0?.passphrase == $1?.passphrase })
    }

    /// A Profile the key layer creates is in `profileIdsBeingCreated` while its adopt
    /// runs, leaves it afterwards, and after a failed adopt counts as unmapped at once.
    @MainActor static func creationIsTracked() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedRemote("uuid-work", name: "Work")
        final class Seen: @unchecked Sendable {
            var creating: Set<String> = []
            var pause: SyncProfileMappingPause?
        }
        let seen = Seen()
        // The adopt's GET is the second one for this uuid (after auto-create's name
        // lookup); fail exactly that one, and look at the pause while it runs.
        s.api.onGet = { uuid in
            guard uuid == "uuid-work" else { return }
            await MainActor.run {
                guard !s.controller.profileIdsBeingCreated.isEmpty else { return }
                seen.creating = s.controller.profileIdsBeingCreated
                seen.pause = s.pause()
                s.api.getErrors["uuid-work"] = KeyAPIError.http(503, "")
            }
        }
        _ = await s.controller.ensureLocalProfilesForAccount()
        let created = s.creator.profiles.first { $0.displayName == "Work" }!.profileId
        precondition(seen.creating == [created] && seen.pause?.isPaused == false,
                     "The pause must ignore a Profile while its adopt runs")
        precondition(s.controller.profileIdsBeingCreated.isEmpty)
        precondition(s.outcomes.last == "held", "A failed adopt must announce")
        precondition(s.pause().unmappedProfileIds == [created], "A failed adopt counts at once")
        await s.controller.resolveMappings()
        precondition(s.controller.lastMappingsPassResult == .heldTransient,
                     "The auto-create failure explains the waiting registration")

        s.api.onGet = nil
        s.api.getErrors = [:]
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.store.map[created] == "uuid-work" && s.creator.createCalls.count == 1,
                     "The retry re-adopts the Profile it already created")
        precondition(!s.pause().isPaused && s.controller.lastMappingsPassResult == .measured)
    }

    @MainActor static func autoCreateIsSingleFlight() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedRemote("uuid-work", name: "Work")
        async let first = s.controller.ensureLocalProfilesForAccount()
        async let second: Void = s.controller.runMappingRepairPass()
        _ = await (first, second)
        precondition(s.creator.createCalls == ["Work"], "Two rounds created a Profile each: \(s.creator.createCalls)")
    }

    /// BH-16: failing creates still stop at the cap.
    @MainActor static func capCountsAttempts() async throws {
        let s = Stack(); defer { s.close() }
        for index in 1...5 { try s.seedRemote("uuid-\(index)", name: "P\(index)") }
        s.creator.createResults = [nil, nil, nil, nil, nil]
        _ = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.creator.createCalls.count == SyncKeyController.maxAutoCreatesPerRound)
        precondition(s.controller.lastMappingsPassResult == nil)
    }

    /// P2b A: a 404 on a mapped Profile's envelope is evidence that outlives a
    /// held pass and a cache clear, so the pause holds although the persisted
    /// mapping still exists.
    @MainActor static func goneEnvelopeEvidenceSurvives() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedMappedLocal("Profile 1", uuid: "uuid-one")
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == [] && !s.pause().isPaused)

        // The envelope is gone; the replacement registration fails transiently.
        s.api.envelopes["uuid-one"] = nil
        s.api.putError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await s.controller.resolveMappings()
        precondition(s.outcomes.last == "held" && s.store.map["Profile 1"] == "uuid-one")
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"], "A held pass dropped the 404 evidence")
        precondition(s.pause().isPaused && s.pause().unmappedProfileIds == ["Profile 1"] && s.pause().reason == .retrying)

        // A pass that holds at the listing proves nothing and erases nothing.
        s.api.listError = KeyAPIError.http(503, "")
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"] && s.pause().isPaused)
        s.api.listError = nil

        // A cache clear with the account key still available keeps it.
        s.controller.clearResolved()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"] && s.pause().isPaused,
                     "clearResolved() erased the evidence while the key was available")

        // A successful registration resolves it.
        s.api.putError = nil
        await s.controller.resolveMappings()
        precondition(s.store.map["Profile 1"] != "uuid-one" && s.controller.knownUnmappedProfileIds == [])
        precondition(!s.pause().isPaused)

        // Deleting the local Profile removes it.
        s.api.envelopes[s.store.map["Profile 1"]!] = nil
        s.api.putError = KeyAPIError.http(503, "")
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"])
        s.creator.profiles.removeAll { $0.profileId == "Profile 1" }
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == [], "A deleted local stayed in the evidence")

        // The key gone, or the controller retired, empties it.
        s.creator.profiles.append((profileId: "Profile 1", displayName: "Profile 1"))
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"])
        let ark = s.manager.currentARK
        s.manager.currentARK = nil
        s.controller.clearResolved()
        precondition(s.controller.knownUnmappedProfileIds == [])
        s.manager.currentARK = ark
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"])
        s.controller.retire()
        precondition(s.controller.knownUnmappedProfileIds == [])
    }

    /// AM-1: a Profile list that has never been enumerated is empty because nothing
    /// has been read; a pass over it must not drop the evidence of a gone mapping.
    @MainActor static func unenumeratedListKeepsEvidence() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 1", displayName: "Profile 1"))
        s.store.map["Profile 1"] = "uuid-one"
        s.api.putError = KeyAPIError.http(503, "")
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"])
        let listed = s.creator.profiles
        s.creator.profiles = []
        s.controller.profileListEnumerated = false
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == ["Profile 1"],
                     "A list that was never enumerated pruned the evidence")
        s.controller.profileListEnumerated = true
        await s.controller.resolveMappings()
        precondition(s.controller.knownUnmappedProfileIds == [], "An enumerated list prunes as before")
        s.creator.profiles = listed
    }

    /// P2b B: an account switch while auto-create awaits its name lookup stops the
    /// round before any Profile is created in the next account's session.
    @MainActor static func retirementStopsAutoCreateAtLookup() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedRemote("uuid-work", name: "Work")
        s.api.onGet = { uuid in
            guard uuid == "uuid-work" else { return }
            await MainActor.run { s.controller.retire() }
        }
        s.events = []
        let outcome = await s.controller.ensureLocalProfilesForAccount()
        precondition(s.creator.createCalls.isEmpty, "A retired round created a Profile")
        // The one announcement is `retire()`'s own `.cleared`.
        precondition(outcome == .failed && s.events == ["resolve"] && s.outcomes.last == "cleared",
                     "A retired round announced: \(s.events)")
        precondition(s.store.map.count == 1 && s.controller.undecryptableRemoteUuids.isEmpty)
    }

    /// P2b B: the bridge's create completes after retirement. The Profile exists
    /// locally; the retired controller neither adopts nor maps it, and it does not
    /// stay in `profileIdsBeingCreated`.
    @MainActor static func retirementDuringCreateLeavesProfileUnmapped() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        try s.seedRemote("uuid-work", name: "Work")
        var gets = 0
        s.api.onGet = { uuid in if uuid == "uuid-work" { await MainActor.run { gets += 1 } } }
        s.creator.onCreate = { s.controller.retire() }
        s.events = []
        _ = await s.controller.ensureLocalProfilesForAccount()
        let created = s.creator.profiles.first { $0.displayName == "Work" }
        precondition(created != nil, "The bridge made the Profile")
        precondition(s.store.map[created!.profileId] == nil && gets == 1, "A retired controller adopted the Profile")
        precondition(s.controller.profileIdsBeingCreated.isEmpty)
        precondition(s.events == ["resolve"] && s.outcomes.last == "cleared",
                     "A retired controller announced: \(s.events)")

        // The wizard's path through the same call throws once retired.
        do {
            _ = try await s.controller.createLocalProfileAndAdopt(uuid: "uuid-work", displayName: "Work")
            preconditionFailure("A retired controller created and adopted")
        } catch is CancellationError {}
        precondition(s.creator.createCalls.count == 1)
    }

    @MainActor static func retiredRepairPassDoesNothing() async throws {
        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        try s.seedRemote("uuid-work", name: "Work")
        s.controller.retire()
        s.events = []
        await s.controller.runMappingRepairPass()
        await s.controller.resolveMappings()
        precondition(s.creator.createCalls.isEmpty && s.api.puts.isEmpty && s.store.map.count == 1)
        precondition(s.events == [] && s.controller.lastMappingsPassResult == nil)

        // Retired inside the repair pass's auto-create half: neither half writes.
        let m = Stack(); defer { m.close() }
        try m.seedMappedLocal("Default", uuid: "uuid-default")
        m.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        try m.seedRemote("uuid-work", name: "Work")
        m.api.onGet = { uuid in
            guard uuid == "uuid-work" else { return }
            await MainActor.run { m.controller.retire() }
        }
        await m.controller.runMappingRepairPass()
        precondition(m.creator.createCalls.isEmpty && m.api.puts.isEmpty && m.store.map.count == 1,
                     "A repair pass kept writing after retirement")
    }

    /// P2b C: the status-only category beside the pass result.
    @MainActor static func failureCategory() async throws {
        let cases: [(Error, SyncProfileMappingFailureCategory)] = [
            (KeyAPIError.transport(URLError(.notConnectedToInternet)), .offline),
            (KeyAPIError.transport(URLError(.networkConnectionLost)), .offline),
            (KeyAPIError.transport(URLError(.userAuthenticationRequired)), .signInExpired),
            (KeyAPIError.http(401, ""), .signInExpired),
            (KeyAPIError.http(403, ""), .signInExpired),
            (KeyAPIError.http(503, ""), .serverError),
            (KeyAPIError.http(429, ""), .serverError),
            (KeyAPIError.http(408, ""), .serverError),
            (KeyAPIError.http(400, ""), .other),
            (KeyAPIError.transport(URLError(.badServerResponse)), .other),
            (ProfileKeyManagerError.notUnlocked, .other),
            (ProfileKeyManagerError.badEnvelope, .other),
        ]
        for (error, expected) in cases {
            let category = SyncKeyController.mappingFailureCategory(for: error)
            precondition(category == expected, "\(error) -> \(category), expected \(expected)")
        }

        let s = Stack(); defer { s.close() }
        try s.seedMappedLocal("Default", uuid: "uuid-default")
        await s.controller.resolveMappings()
        precondition(s.controller.lastMappingsFailureCategory == nil)
        s.creator.profiles.append((profileId: "Profile 2", displayName: "Home"))
        for (error, expected) in [(KeyAPIError.transport(URLError(.notConnectedToInternet)), .offline),
                                  (KeyAPIError.http(401, ""), .signInExpired),
                                  (KeyAPIError.http(502, ""), .serverError),
                                  (KeyAPIError.http(400, ""), .other)] as [(Error, SyncProfileMappingFailureCategory)] {
            s.api.putError = error
            await s.controller.resolveMappings()
            precondition(s.controller.lastMappingsFailureCategory == expected)
        }
        let before = s.pause()
        precondition(before.reason == .needsAttention && s.controller.lastMappingsPassResult == .definitiveFailure,
                     "The category must not change the result or the reason")
        s.api.listError = KeyAPIError.transport(URLError(.notConnectedToInternet))
        await s.controller.resolveMappings()
        precondition(s.controller.lastMappingsFailureCategory == .offline && s.pause().reason == .retrying)
        s.api.listError = nil
        s.api.putError = nil
        await s.controller.resolveMappings()
        precondition(s.controller.lastMappingsPassResult == .measured && s.controller.lastMappingsFailureCategory == nil,
                     "A pass that succeeds clears the category")
    }
}
