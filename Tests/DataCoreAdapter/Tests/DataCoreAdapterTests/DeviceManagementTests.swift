// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// An in-memory device key storage with the rotation (step A7b): no test
/// touches the Keychain.
final class MemoryKeyStore: DataCoreDeviceKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var active: Curve25519.KeyAgreement.PrivateKey?
    private var candidates: [String: Curve25519.KeyAgreement.PrivateKey] = [:]
    private var olds: [String: Curve25519.KeyAgreement.PrivateKey] = [:]
    /// The next activation fails once (an interrupted rotation).
    var failNextActivation = false
    private(set) var stagedRaw: [Data] = []

    init(active: Curve25519.KeyAgreement.PrivateKey?) { self.active = active }

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        lock.withLock {
            if active == nil, create { active = Curve25519.KeyAgreement.PrivateKey() }
            return active
        }
    }

    func candidate(reference: String) throws -> Curve25519.KeyAgreement.PrivateKey? {
        lock.withLock { candidates[reference] }
    }

    func stage(reference: String, raw: Data) throws {
        try lock.withLock {
            stagedRaw.append(raw)
            guard candidates[reference] == nil else { return }
            candidates[reference] = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        }
    }

    func activate(reference: String) throws {
        try lock.withLock {
            if failNextActivation {
                failNextActivation = false
                throw CocoaError(.fileWriteUnknown)
            }
            guard let candidate = candidates[reference] else { throw CocoaError(.fileNoSuchFile) }
            if let active, active.rawRepresentation != candidate.rawRepresentation, olds[reference] == nil {
                olds[reference] = active
            }
            active = candidate
        }
    }

    func hasOld(reference: String) throws -> Bool { lock.withLock { olds[reference] != nil } }

    func retire(reference: String) throws { lock.withLock { _ = olds.removeValue(forKey: reference) } }

    func removeRotationItems() throws -> Int {
        lock.withLock {
            let count = candidates.count + olds.count
            candidates.removeAll()
            olds.removeAll()
            return count
        }
    }

    /// The next lookup of the account's items fails once (a key storage that
    /// cannot be read now).
    var failNextAccountItems = false

    func accountItems(references: [String]) throws -> (accountItemAbsent: Bool, absentReferences: [String]) {
        try lock.withLock {
            if failNextAccountItems {
                failNextAccountItems = false
                throw CocoaError(.fileReadNoPermission)
            }
            return (active == nil, references.filter { candidates[$0] == nil })
        }
    }

    func removeAccountItems(references: [String]) throws {
        lock.withLock {
            active = nil
            for reference in references { candidates[reference] = nil }
        }
    }

    var candidateCount: Int { lock.withLock { candidates.count } }

    var activeKey: Curve25519.KeyAgreement.PrivateKey? { lock.withLock { active } }
    var oldCount: Int { lock.withLock { olds.count } }
}

final class CleanupNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Step A7b on real sessions against the synthetic key service.
final class DeviceManagementTests: XCTestCase {
    /// A device whose new account is set up and unlocked to ready.
    @MainActor
    private func readyDevice() async throws -> SyncDevice { try await readyDeviceWithCode().device }

    @MainActor
    private func readyDeviceWithCode() async throws -> (device: SyncDevice, code: String) {
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey())
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        guard case .recoveryCode(let code) = setup.page else { throw CocoaError(.featureUnsupported) }
        setup.codeSaved()
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done)
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        device.session.onSyncStatus { feed.take($0, mount: 1) }
        _ = try await device.session.unlockSync()
        await eventually(15) { feed.state == .ready }
        XCTAssertEqual(feed.state, .ready)
        return (device, code)
    }

    private func eventually(_ seconds: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @MainActor
    func testTheListMarksThisMacAmongTheAccountsDevices() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let devices = try await device.session.listDevices()
        XCTAssertEqual(devices.outcome, .listed)
        XCTAssertEqual(devices.devices.count, 2)
        XCTAssertEqual(devices.devices.filter(\.thisDevice).map(\.id), [FakeKeyService.thisDeviceID])
        XCTAssertEqual(devices.devices.first { $0.thisDevice }?.name, "Synthetic Mac")
        await device.close()
    }

    /// A removal to its end: the service revoked exactly this device, the key
    /// taken is the active key now, the old one is retired, the barrier holds
    /// and the passphrases are gone, the report asks for a setup, and the key
    /// is in no note and no request body.
    @MainActor
    func testARemovalEndsWithTheTakenKeyActiveAndTheOldOneRetired() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let old = try XCTUnwrap(device.keys.activeKey)
        let thisID = try XCTUnwrap(FakeKeyService.thisDeviceID)
        let answer = try await device.session.removeThisDevice()
        XCTAssertEqual(answer.outcome, .deviceRemoved, "\(device.notes.all)")
        XCTAssertEqual(FakeKeyService.revokedIDs, [thisID])
        let new = try XCTUnwrap(device.keys.activeKey)
        XCTAssertNotEqual(new.rawRepresentation, old.rawRepresentation)
        XCTAssertEqual(device.keys.stagedRaw.first, new.rawRepresentation)
        XCTAssertEqual(device.keys.oldCount, 0)
        XCTAssertNotNil(try device.record.read().barrier)
        XCTAssertTrue(device.chromiumKeys.heldProfiles.isEmpty)
        await eventually(5) { device.session.syncReport?.setupRequired == true }
        XCTAssertEqual(device.session.syncReport?.setupRequired, true)
        let secret = hex(new.rawRepresentation)
        XCTAssertFalse(device.notes.all.contains { $0.contains(secret) })
        for body in FakeKeyService.bodies {
            XCTAssertNil(body.range(of: new.rawRepresentation))
            XCTAssertNil(body.range(of: Data(secret.utf8)))
        }
        await device.close()
    }

    /// The activation fails once after the stage: the work answers pending,
    /// the same work resumes, and the first staged key stays the one that
    /// becomes active.
    @MainActor
    func testARemovalInterruptedAfterTheStageResumesWithTheSameWork() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        device.keys.failNextActivation = true
        let first = try await device.session.removeThisDevice()
        XCTAssertEqual(first.outcome, .pending)
        let staged = try XCTUnwrap(device.keys.stagedRaw.first)
        let second = try await device.session.removeThisDevice()
        XCTAssertEqual(second.outcome, .deviceRemoved, "\(device.notes.all)")
        XCTAssertEqual(device.keys.activeKey?.rawRepresentation, staged)
        XCTAssertEqual(device.keys.oldCount, 0)
        await device.close()
    }

    /// The barrier cannot be recorded: the work ends pending and nothing of
    /// the device's key changed; once the record can be written the same work
    /// resumes to its end.
    @MainActor
    func testAnUnavailableBarrierEndsPendingAndTheSameWorkResumes() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let old = try XCTUnwrap(device.keys.activeKey)
        // A file where the record's directory must be: the barrier cannot be written.
        let blocker = device.record.fileURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: blocker)
        try Data().write(to: blocker)
        let first = try await device.session.removeThisDevice()
        XCTAssertEqual(first.outcome, .pending)
        XCTAssertEqual(device.keys.activeKey?.rawRepresentation, old.rawRepresentation)
        try FileManager.default.removeItem(at: blocker)
        let second = try await device.session.removeThisDevice()
        XCTAssertEqual(second.outcome, .deviceRemoved, "\(device.notes.all)")
        await device.close()
    }

    @MainActor
    func testTheLastActiveDeviceIsNotRemovedAndTheResetIsRefusedWhileAnotherIsActive() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        let old = try XCTUnwrap(device.keys.activeKey)
        let alone = try await device.session.removeThisDevice()
        XCTAssertEqual(alone.outcome, .lastActiveDevice)
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
        FakeKeyService.addOtherDevice()
        let reset = try await device.session.resetAccountSyncData()
        XCTAssertEqual(reset.outcome, .notLastDevice)
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
        XCTAssertFalse(FakeKeyService.profileIDs.isEmpty, "nothing deleted")
        XCTAssertEqual(device.keys.activeKey?.rawRepresentation, old.rawRepresentation)
        await device.close()
    }

    @MainActor
    func testTheResetOfTheLastDeviceDeletesTheAccountsSyncData() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        let reset = try await device.session.resetAccountSyncData()
        XCTAssertEqual(reset.outcome, .accountSyncDataDeleted, "\(device.notes.all)")
        XCTAssertTrue(FakeKeyService.profileIDs.isEmpty)
        XCTAssertEqual(device.keys.oldCount, 0)
        await device.close()
    }

    /// A reconfiguration asks the service nothing: the device stays active
    /// and keeps its key.
    @MainActor
    func testAReconfigurationKeepsTheDeviceAndItsKey() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        let old = try XCTUnwrap(device.keys.activeKey)
        let before = FakeKeyService.requests.count
        let answer = try await device.session.reconfigureSync()
        XCTAssertEqual(answer.outcome, .reconfigured, "\(device.notes.all)")
        XCTAssertFalse(FakeKeyService.requests.dropFirst(before).contains { $0.hasPrefix("PUT ") })
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
        XCTAssertEqual(device.keys.activeKey?.rawRepresentation, old.rawRepresentation)
        await device.close()
    }

    /// Unlocks the device and waits until the unlock reaches `state`.
    @MainActor
    private func unlocks(_ device: SyncDevice, until state: DataCoreSyncState) async throws {
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        device.session.onSyncStatus { feed.take($0, mount: 1) }
        _ = try await device.session.unlockSync()
        await eventually(15) { feed.state == state }
        XCTAssertEqual(feed.state, state, "\(FakeKeyService.requests)")
    }

    /// The key service's requests since `count`.
    private func keyRequests(since count: Int) -> [String] {
        FakeKeyService.requests.dropFirst(count).filter { $0.contains("/keys/") }
    }

    /// The pages that the flow logged, by name.
    private func pages(_ notes: CleanupNotes) -> [String] {
        notes.all.compactMap { line in line.range(of: "[DataCoreSetup] page ").map { String(line[$0.upperBound...]) } }
    }

    /// Core open point 63, the device run of 2026-12-02: this Mac removed
    /// itself, then another device reset the account. The setup's code
    /// appears only after the core admitted the keys, nothing is created at
    /// the service before the code, and the setup ends set up and syncing.
    @MainActor
    func testARemovedMacSetsUpTheAccountThatAnotherDeviceReset() async throws {
        FakeKeyService.reset()
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let removal = try await device.session.removeThisDevice()
        XCTAssertEqual(removal.outcome, .deviceRemoved, "\(device.notes.all)")
        FakeKeyService.resetElsewhere()
        let notes = CleanupNotes()
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac", note: { notes.add($0) })
        await setup.start()
        XCTAssertEqual(setup.page, .introduction)
        let before = FakeKeyService.requests.count
        await setup.begin()
        guard case .recoveryCode(let code) = setup.page else { return XCTFail("\(setup.page) \(notes.all)") }
        XCTAssertEqual(keyRequests(since: before), ["GET /keys/v1/account"])
        XCTAssertFalse(FakeKeyService.holdsAccountKeys)
        setup.codeSaved()
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done, "\(notes.all)")
        XCTAssertTrue(FakeKeyService.holdsAccountKeys)
        XCTAssertFalse(pages(notes).contains { $0.hasPrefix("problem") }, "\(pages(notes))")
        try await unlocks(device, until: .ready)
        await device.close()
    }

    /// A Mac that the account lost (another device revoked it), reopened
    /// and told so at its unlock (stage revoked).
    @MainActor
    private func revokedDevice() async throws -> SyncDevice {
        let device = try await readyDevice()
        FakeKeyService.addOtherDevice()
        FakeKeyService.revokeThisDevice()
        let key = try XCTUnwrap(device.keys.activeKey)
        await device.close(keepingFiles: true)
        let reopened = try await SyncDevice(names: [("Default", "Person 1")], key: key, reopening: device)
        try await unlocks(reopened, until: .needsJoin)
        return reopened
    }

    /// Ruling R5 with the account then reset: the setup asks the core's keys
    /// first, the core reconfigures (no request but the read of the account)
    /// and hands out the code; no join page and no problem page on the way, and
    /// the setup ends set up and syncing with the same key.
    @MainActor
    func testARevokedMacOverAnAccountWithoutKeysGoesStraightToTheCode() async throws {
        FakeKeyService.reset()
        let device = try await revokedDevice()
        let key = try XCTUnwrap(device.keys.activeKey)
        FakeKeyService.resetElsewhere()
        let notes = CleanupNotes()
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac", note: { notes.add($0) })
        let before = FakeKeyService.requests.count
        await setup.start()
        guard case .recoveryCode(let code) = setup.page else { return XCTFail("\(setup.page) \(notes.all)") }
        XCTAssertEqual(keyRequests(since: before), ["GET /keys/v1/account"])
        XCTAssertEqual(pages(notes), ["checking", "working", "recoveryCode"])
        setup.codeSaved()
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done, "\(notes.all)")
        XCTAssertEqual(device.keys.activeKey?.rawRepresentation, key.rawRepresentation)
        XCTAssertFalse(pages(notes).contains { $0.hasPrefix("problem") || $0 == "joinMethod" }, "\(pages(notes))")
        try await unlocks(device, until: .ready)
        await device.close()
    }

    /// Ruling R5 with an account that has keys: the join choice, after the read of
    /// the account alone; no code and no problem page flash first, nothing is
    /// created or cleaned up, and the account's keys stay.
    @MainActor
    func testARevokedMacOverAnAccountWithKeysGetsTheJoinChoiceWithoutADetour() async throws {
        FakeKeyService.reset()
        let device = try await revokedDevice()
        let notes = CleanupNotes()
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac", note: { notes.add($0) })
        let before = FakeKeyService.requests.count
        await setup.start()
        XCTAssertEqual(setup.page, .joinMethod, "\(notes.all)")
        XCTAssertEqual(keyRequests(since: before), ["GET /keys/v1/account"])
        XCTAssertEqual(pages(notes), ["checking", "working", "joinMethod"])
        XCTAssertTrue(FakeKeyService.holdsAccountKeys)
        let state = try await device.session.inspectSetup()
        XCTAssertEqual(state.stage, .revoked)
        await device.close()
    }

    /// Why an import refuses a store that is bound to another key
    /// (`DataCoreRestoreDevices`): it never unlocks with a key of this Mac's
    /// own or without one, and the core admits no join over it, not even
    /// after a reconfiguration. With its own key it goes on syncing. Should
    /// the core admit the join one day, the import need not refuse it.
    @MainActor
    func testAStoreOfAnotherDeviceNeverSyncsAndIsNotSetUpAgain() async throws {
        let cases: [(hasKey: Bool, state: DataCoreSyncState)] = [(true, .waiting), (false, .deviceKeyMissing)]
        for item in cases {
            FakeKeyService.reset()
            let (other, code) = try await readyDeviceWithCode()
            let otherKey = try XCTUnwrap(other.keys.activeKey)
            XCTAssertEqual(DataCoreOwnDevice(other.keys), .known(try XCTUnwrap(FakeKeyService.thisDeviceID)))
            await other.close(keepingFiles: true)
            let same = try await SyncDevice(names: [("Default", "Person 1")], key: otherKey, reopening: other)
            try await unlocks(same, until: .ready)
            await same.close(keepingFiles: true)

            let here = try await SyncDevice(names: [("Default", "Person 1")],
                                            key: item.hasKey ? Curve25519.KeyAgreement.PrivateKey() : nil, reopening: same)
            try await unlocks(here, until: item.state)
            if item.state == .waiting {
                await eventually(5) { here.session.syncReport?.problem == .unnamedFailure }
                let report = try XCTUnwrap(here.session.syncReport)
                XCTAssertEqual(report.failedRounds, 0)
                XCTAssertNil(DataCoreSyncReportLines.make(report) { _ in "" }.problem)
            }
            let cleared = try await here.session.reconfigureSync()
            XCTAssertEqual(cleared.outcome, .reconfigured, "\(here.notes.all)")
            let setup = DataCoreSetupFlow(works: here.session, deviceName: "Another Mac")
            await setup.start()
            if setup.page == .introduction { await setup.begin() }
            XCTAssertEqual(setup.page, .joinMethod)
            setup.chooseRecoveryCode()
            await setup.join(code)
            XCTAssertEqual(setup.page, .problem(.notJoinable))
            XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
            await here.close()
        }
    }

    /// The barrier is recorded before anything is stopped, and then the
    /// passphrases go; a removal of the artifacts without the barrier of the
    /// same reference is refused and removes nothing.
    func testTheBarrierStopsThePassphrasesAndTheRemovalNeedsIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-barrier-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = DataCoreCleanupRecord(fileURL: directory.appendingPathComponent("core/sync-cleanup.json"))
        let keys = DataCoreChromiumKeys(notify: {})
        await keys.refresh(OneReadyPassphrase()) { ["Default"] }.value
        XCTAssertEqual(keys.heldProfiles, ["Default"])
        let barrierBeforeStop = CleanupNotes()
        let effects = DataCoreCleanupEffects(record: record, artifacts: DataCoreBranchSyncArtifacts(keys: keys),
                                             keys: MemoryKeyStore(active: nil), handover: nil,
                                             quiesce: {
                                                 barrierBeforeStop.add(record.barrierHeld ? "held" : "not held")
                                                 keys.dropAll()
                                             })
        var remove = Phi_Host_V1_Effect()
        remove.syncArtifacts.step = .remove
        remove.syncArtifacts.reference = "op-1"
        remove.syncArtifacts.enrollmentEpoch = 2
        var entry = Phi_Host_V1_SyncArtifactEntry()
        entry.artifact = .resolvedKeys
        remove.syncArtifacts.artifacts = [entry]
        // Without the barrier: refused, the passphrase stays.
        XCTAssertFalse(effects.answer(remove).syncArtifacts.available)
        XCTAssertEqual(keys.heldProfiles, ["Default"])
        var quiesce = Phi_Host_V1_Effect()
        quiesce.quiesceSync.reference = "op-1"
        quiesce.quiesceSync.enrollmentEpoch = 2
        XCTAssertTrue(effects.answer(quiesce).syncQuiesced.quiesced)
        XCTAssertEqual(barrierBeforeStop.all, ["held"])
        XCTAssertTrue(keys.heldProfiles.isEmpty)
        XCTAssertEqual(try record.read().barrier, .init(reference: "op-1", epoch: 2))
        let removed = effects.answer(remove).syncArtifacts
        XCTAssertTrue(removed.available)
        XCTAssertTrue(removed.barrierIntact)
        XCTAssertTrue(removed.receipt)
    }

    /// The host's ACTIVATE (core `phi_host.proto`, `DeviceKeyRotation`, the
    /// coordinator's ruling B1 of 2026-12-03): the staged candidate replaces
    /// the expected old key, which is kept until RETIRE; it takes the place
    /// of a key that is gone, with nothing to keep, so the old key is
    /// reported retired at once; and it never replaces another key, which
    /// stays active with the candidate still staged.
    func testTheActivationReplacesTheExpectedOrAMissingKeyAndNeverAnotherOne() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-activate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = DataCoreCleanupRecord(fileURL: directory.appendingPathComponent("core/sync-cleanup.json"))
        let old = Curve25519.KeyAgreement.PrivateKey()
        let candidate = Curve25519.KeyAgreement.PrivateKey()
        func ask(_ step: Phi_Host_V1_DeviceKeyRotationStep) -> Phi_Host_V1_Effect {
            var effect = Phi_Host_V1_Effect()
            effect.deviceKeyRotation.step = step
            effect.deviceKeyRotation.reference = "op-1"
            effect.deviceKeyRotation.expectedOld = old.publicKey.rawRepresentation
            effect.deviceKeyRotation.candidate = candidate.publicKey.rawRepresentation
            return effect
        }
        func effects(_ store: MemoryKeyStore) -> DataCoreCleanupEffects {
            DataCoreCleanupEffects(record: record, artifacts: DataCoreBranchSyncArtifacts(keys: DataCoreChromiumKeys(notify: {})),
                                   keys: store, handover: nil, quiesce: {})
        }
        let pub = candidate.publicKey.rawRepresentation

        // The expected old key: replaced, kept until RETIRE.
        let expected = MemoryKeyStore(active: old)
        try expected.stage(reference: "op-1", raw: candidate.rawRepresentation)
        var state = effects(expected).answer(ask(.activate)).deviceKeyRotation
        XCTAssertEqual(state.result, .present)
        XCTAssertEqual(state.current, pub)
        XCTAssertFalse(state.oldRetired)
        XCTAssertEqual(expected.oldCount, 1)
        state = effects(expected).answer(ask(.retire)).deviceKeyRotation
        XCTAssertTrue(state.oldRetired)
        XCTAssertEqual(expected.oldCount, 0)

        // No active key: the candidate becomes active, nothing is kept, and
        // the old key is answered retired at once; a repeat and RETIRE change
        // nothing.
        let missing = MemoryKeyStore(active: nil)
        try missing.stage(reference: "op-1", raw: candidate.rawRepresentation)
        state = effects(missing).answer(ask(.activate)).deviceKeyRotation
        XCTAssertEqual(state.result, .present)
        XCTAssertTrue(state.hasCurrent_p)
        XCTAssertEqual(state.current, pub)
        XCTAssertTrue(state.oldRetired)
        XCTAssertEqual(missing.activeKey?.rawRepresentation, candidate.rawRepresentation)
        XCTAssertEqual(missing.oldCount, 0)
        XCTAssertEqual(effects(missing).answer(ask(.activate)).deviceKeyRotation, state)
        XCTAssertTrue(effects(missing).answer(ask(.retire)).deviceKeyRotation.oldRetired)
        XCTAssertEqual(missing.activeKey?.rawRepresentation, candidate.rawRepresentation)

        // Another key: refused, the key stays active and the candidate staged.
        let another = Curve25519.KeyAgreement.PrivateKey()
        let foreign = MemoryKeyStore(active: another)
        try foreign.stage(reference: "op-1", raw: candidate.rawRepresentation)
        XCTAssertEqual(effects(foreign).answer(ask(.activate)).deviceKeyRotation.result, .unavailable)
        XCTAssertEqual(foreign.activeKey?.rawRepresentation, another.rawRepresentation)
        XCTAssertEqual(foreign.candidateCount, 1)
        XCTAssertEqual(foreign.oldCount, 0)
    }

    /// The account deletion's removal of what an interrupted rotation left:
    /// every candidate and replaced key goes, the active key stays to the
    /// deletion's own removal.
    func testTheRotationItemsOfAnInterruptedRotationAreRemoved() throws {
        let active = Curve25519.KeyAgreement.PrivateKey()
        let store = MemoryKeyStore(active: active)
        try store.stage(reference: "op-1", raw: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        try store.activate(reference: "op-1")
        try store.stage(reference: "op-2", raw: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        XCTAssertEqual(store.oldCount, 1)
        XCTAssertEqual(store.candidateCount, 2)
        XCTAssertEqual(try store.removeRotationItems(), 3)
        XCTAssertEqual(store.oldCount, 0)
        XCTAssertEqual(store.candidateCount, 0)
        XCTAssertNotNil(store.activeKey)
    }

    /// The first run of this branch's build (2026-11-24): the store's refusal
    /// for now is told apart from a work that could not be sent.
    func testAStoreThatRefusesTheCleanupForNowIsNamed() {
        var refusal = Phi_Host_V1_StoreError()
        refusal.code = .cleanupPending
        XCTAssertEqual(DataCoreCleanupFailure(AccountSessionError.failed(refusal)), .blocked)
        var other = Phi_Host_V1_StoreError()
        other.code = .recoveryRequired
        XCTAssertEqual(DataCoreCleanupFailure(AccountSessionError.failed(other)), .unavailable)
        XCTAssertEqual(DataCoreCleanupFailure(AccountSessionError.closed), .unavailable)
        XCTAssertNotEqual(DataCoreCleanupText.message(.blocked), DataCoreCleanupText.message(.unavailable))
    }

    func testTheRecordAndTheArtifactsOfThisBranch() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanup-record-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = DataCoreCleanupRecord(fileURL: directory.appendingPathComponent("core/sync-cleanup.json"))
        XCTAssertFalse(record.barrierHeld)
        try record.update { $0.barrier = .init(reference: "r", epoch: 3) }
        XCTAssertTrue(record.barrierHeld)
        // An unreadable record holds the barrier too.
        try Data("not json".utf8).write(to: record.fileURL)
        XCTAssertTrue(record.barrierHeld)
        let keys = DataCoreChromiumKeys(notify: {})
        let artifacts = DataCoreBranchSyncArtifacts(keys: keys)
        let all: [Phi_Host_V1_SyncArtifact] = [.enrollment, .resolvedKeys, .registrationEnvelopes, .mappings,
                                               .ownedCursors, .engineState, .settingSidecars, .defaultSpaceMirror,
                                               .spaceState, .profileDeletionIntents, .legacyMarker]
        for artifact in all { XCTAssertFalse(try artifacts.isPresent(artifact), "\(artifact)") }
        XCTAssertThrowsError(try artifacts.isPresent(.unspecified))
        var bytes = Array("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".utf8)
        let decoded = bytes.withUnsafeBytes { DataCoreCleanupEffects.decodeHex($0) }
        XCTAssertEqual(decoded?.count, 32)
        XCTAssertEqual(decoded?.first, 0x01)
        bytes[0] = UInt8(ascii: "G")
        XCTAssertNil(bytes.withUnsafeBytes { DataCoreCleanupEffects.decodeHex($0) })
    }
}

/// A mount as the core runs the key-service work of the Sync pane: one work
/// at a time; another that arrives meanwhile is answered `busy` and does
/// nothing. Each work takes `delay`. `busyFromElsewhere` answers the next
/// works `busy` as if work outside the pane ran (the setup's, or the app's).
private actor OneWorkAtATime: DataCoreDevicePaneSource {
    private let delay: Duration
    private var running = 0
    private(set) var mostAtOnce = 0
    private(set) var busyAnswers = 0
    private(set) var requestReads = 0
    private(set) var deviceReads = 0
    private var busyFromElsewhere = 0
    private var names = ["Studio Mac", "Laptop"]

    init(delay: Duration) { self.delay = delay }

    func answerBusy(_ count: Int) { busyFromElsewhere = count }
    func rename(_ names: [String]) { self.names = names }

    private func enter() -> Bool {
        if busyFromElsewhere > 0 || running > 0 {
            busyFromElsewhere = max(0, busyFromElsewhere - 1)
            busyAnswers += 1
            return false
        }
        running += 1
        mostAtOnce = max(mostAtOnce, running)
        return true
    }

    func listDevices() async -> Phi_Host_V1_AccountDevices? {
        deviceReads += 1
        var answer = Phi_Host_V1_AccountDevices()
        guard enter() else {
            answer.outcome = .busy
            return answer
        }
        try? await Task.sleep(for: delay)
        running -= 1
        answer.outcome = .listed
        answer.devices = names.enumerated().map { index, name in
            var device = Phi_Host_V1_AccountDevice()
            device.id = "device-\(index)"
            device.name = name
            device.platform = "macOS"
            device.status = .active
            device.thisDevice = index == 0
            return device
        }
        return answer
    }

    func listJoinRequests() async -> Phi_Host_V1_JoinRequests? {
        requestReads += 1
        var answer = Phi_Host_V1_JoinRequests()
        guard enter() else {
            answer.outcome = .busy
            return answer
        }
        try? await Task.sleep(for: delay)
        running -= 1
        answer.outcome = .listed
        var request = Phi_Host_V1_PendingJoinRequest()
        request.requestID = "request-1"
        request.name = "New Mac"
        request.platform = "macOS"
        request.verificationCode = "K7QP-3M2A"
        answer.requests = [request]
        return answer
    }

    func decide() async -> Phi_Host_V1_JoinRequestDecisionOutcome? {
        guard enter() else { return .busy }
        try? await Task.sleep(for: delay)
        running -= 1
        return .approved
    }
}

/// The Sync pane's work with the key service (`DataCoreDevicePaneWork`):
/// finding 1 of the device run of 2026-12-07, where the list read at the
/// pane's opening met the first request poll, the core answered `busy`, and
/// the Devices card showed only "Setup is still busy…" for as long as the
/// pane stayed open.
final class DevicePaneWorkTests: XCTestCase {
    private func listedNames(_ listing: DataCoreDeviceListing) -> [String]? {
        if case .listed(let devices) = listing { return devices.map(\.name) }
        return nil
    }

    @MainActor
    func testTheListReadWhileAPollRunsWaitsForItAndShowsTheList() async {
        let core = OneWorkAtATime(delay: .milliseconds(150))
        let work = DataCoreDevicePaneWork()
        // The pane opens: the poll's first request read is in flight when the
        // list is asked for.
        let poll = Task { @MainActor in await work.poll(core, mayApprove: true) }
        var turns = 0
        while await core.requestReads == 0, turns < 1000 {
            turns += 1
            await Task.yield()
        }
        let requestReads = await core.requestReads
        XCTAssertEqual(requestReads, 1)
        // An Approve pressed meanwhile waits too.
        let decision = Task { @MainActor in await work.run { await core.decide() } }
        await work.refreshDevices(core)
        await poll.value
        let decided = await decision.value
        XCTAssertEqual(listedNames(work.devices), ["Studio Mac", "Laptop"])
        XCTAssertFalse(work.devicesOwed)
        XCTAssertEqual(work.requests.map(\.requestID), ["request-1"])
        XCTAssertEqual(decided, .approved)
        let busyAnswers = await core.busyAnswers
        let mostAtOnce = await core.mostAtOnce
        XCTAssertEqual(busyAnswers, 0)
        XCTAssertEqual(mostAtOnce, 1)
    }

    @MainActor
    func testABusyListReadShowsNothingNewAndTheNextPollReadsAgain() async {
        let core = OneWorkAtATime(delay: .milliseconds(5))
        let work = DataCoreDevicePaneWork()
        var changes = 0
        work.willChange = { changes += 1 }
        // Work outside the pane holds the mount at the first read: the card
        // keeps loading, never shows an error, and the read is owed.
        await core.answerBusy(1)
        await work.refreshDevices(core)
        XCTAssertEqual(work.devices, .loading)
        XCTAssertTrue(work.devicesOwed)
        XCTAssertEqual(changes, 0)
        // This Mac's sync is not ready: the poll still reads the owed list.
        await work.poll(core, mayApprove: false)
        XCTAssertEqual(listedNames(work.devices), ["Studio Mac", "Laptop"])
        XCTAssertFalse(work.devicesOwed)
        XCTAssertTrue(work.requests.isEmpty)
        // A later read that meets other work keeps the list shown.
        await core.rename(["Studio Mac", "Laptop", "New Mac"])
        await core.answerBusy(1)
        await work.refreshDevices(core)
        XCTAssertEqual(listedNames(work.devices), ["Studio Mac", "Laptop"])
        XCTAssertTrue(work.devicesOwed)
        await work.poll(core, mayApprove: true)
        XCTAssertEqual(listedNames(work.devices), ["Studio Mac", "Laptop", "New Mac"])
        XCTAssertEqual(work.requests.map(\.requestID), ["request-1"])
        // Nothing owed: a poll reads only the requests.
        let deviceReads = await core.deviceReads
        await work.poll(core, mayApprove: true)
        let deviceReadsAfter = await core.deviceReads
        XCTAssertEqual(deviceReadsAfter, deviceReads)
        // A busy request read keeps the rows.
        await core.answerBusy(1)
        await work.refreshRequests(core, mayApprove: true)
        XCTAssertEqual(work.requests.map(\.requestID), ["request-1"])
        // Not ready any more: no rows.
        await work.refreshRequests(core, mayApprove: false)
        XCTAssertTrue(work.requests.isEmpty)
    }

    @MainActor
    func testAnAnswerForAnAccountNoLongerBoundIsDropped() async {
        let core = OneWorkAtATime(delay: .milliseconds(100))
        let work = DataCoreDevicePaneWork()
        await work.refreshDevices(core)
        XCTAssertNotNil(listedNames(work.devices))
        // Another account is bound while a read of the first one runs.
        let read = Task { @MainActor in await work.refreshDevices(core) }
        var turns = 0
        while await core.deviceReads < 2, turns < 1000 {
            turns += 1
            await Task.yield()
        }
        work.reset()
        await read.value
        XCTAssertEqual(work.devices, .loading)
        XCTAssertFalse(work.devicesOwed)
    }
}

/// A passphrase source that answers `ready` for every Profile.
private final class OneReadyPassphrase: DataCorePassphraseSource, @unchecked Sendable {
    func chromiumPassphrase(profile: String, use: (UnsafeRawBufferPointer) throws -> Void) async throws
        -> Phi_Host_V1_ChromiumPassphrase {
        var answer = Phi_Host_V1_ChromiumPassphrase()
        answer.outcome = .ready
        answer.accountProfile = "acct-\(profile)"
        var bytes = Array(String(repeating: "cd", count: 32).utf8)
        try bytes.withUnsafeBytes { try use($0) }
        for index in bytes.indices { bytes[index] = 0 }
        return answer
    }
}

/// A pane source whose request list carries another device's request to
/// start sync over (core ABI 1.61), or answers as scripted.
private final class StartOverListing: DataCoreDevicePaneSource, @unchecked Sendable {
    var outcome: Phi_Host_V1_JoinRequestsOutcome = .listed
    var startOver: Phi_Host_V1_StartOverRequest?

    func listDevices() async -> Phi_Host_V1_AccountDevices? { nil }

    func listJoinRequests() async -> Phi_Host_V1_JoinRequests? {
        var answer = Phi_Host_V1_JoinRequests()
        answer.outcome = outcome
        if let startOver { answer.startOver = startOver }
        return answer
    }
}

/// Answering another device's request to start sync over (PHI-2002, core
/// ABI 1.61 to 1.64): the mount offers it only where the build says so, the
/// pane keeps the request apart from the requests to join, and each answer
/// has its message.
final class StartOverAnsweringTests: XCTestCase {
    func testOnlyAnAccountsMountOfABuildThatOffersItSetsTheFlag() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-start-over-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = root.appendingPathComponent("acct-1", isDirectory: true)
        let guest = root.appendingPathComponent("default-account-id", isDirectory: true)
        for directory in [account, guest] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let owner = DataCoreMountOwner.account(id: "acct-1", backend: "staging")
        XCTAssertTrue(try DataCoreAdmission.request(owner: owner, accountDirectory: account,
                                                    startOverRequests: true).startOverRequests)
        XCTAssertFalse(try DataCoreAdmission.request(owner: owner, accountDirectory: account,
                                                     startOverRequests: false).startOverRequests)
        XCTAssertFalse(try DataCoreAdmission.request(owner: owner, accountDirectory: account).startOverRequests)
        // The guest's store never syncs and never offers it.
        XCTAssertFalse(try DataCoreAdmission.request(owner: .guest, accountDirectory: guest,
                                                     startOverRequests: true).startOverRequests)
    }

    /// The pane keeps no such request itself: every answer of its list goes
    /// to the center that the alert reads too, and none of a read whose
    /// account is no longer bound.
    @MainActor
    func testThePaneHandsTheRequestOnAndKeepsItApart() async {
        var request = Phi_Host_V1_StartOverRequest()
        request.joinRequestID = "join-9"
        let source = StartOverListing()
        source.startOver = request
        let work = DataCoreDevicePaneWork()
        var handed: [Phi_Host_V1_JoinRequests] = []
        work.listed = { handed.append($0) }
        await work.refreshRequests(source, mayApprove: true)
        XCTAssertEqual(handed.map(\.startOver), [request])
        XCTAssertTrue(work.requests.isEmpty)
        await work.refreshRequests(source, mayApprove: false)
        XCTAssertEqual(handed.count, 1)
        let read = Task { @MainActor in await work.refreshRequests(source, mayApprove: true) }
        await Task.yield()
        work.reset()
        await read.value
        XCTAssertEqual(handed.count, 1)
    }

    /// The center and the pane send through the same works of the mount.
    @MainActor
    func testThePaneRunsItsWorksAfterThoseOfTheMount() async {
        let works = DataCoreKeyServiceWorks()
        let work = DataCoreDevicePaneWork()
        work.works = works
        var order: [String] = []
        let first = Task { @MainActor in
            await works.run {
                try? await Task.sleep(for: .milliseconds(30))
                order.append("center")
            }
        }
        await Task.yield()
        await work.run { order.append("pane") }
        await first.value
        XCTAssertEqual(order, ["center", "pane"])
    }

    func testEachAnswerHasItsMessage() {
        XCTAssertEqual(DataCoreStartOverAnswer.of(.approved), .approved)
        // The decline of the request's own route warns; so does a decline
        // that the core answered as an ordinary denial.
        XCTAssertEqual(DataCoreStartOverAnswer.of(.declinedStartOver), .declined)
        XCTAssertEqual(DataCoreStartOverAnswer.of(.denied), .declined)
        // A request that no longer waits reads as expired.
        XCTAssertEqual(DataCoreStartOverAnswer.of(.alreadyResolved), .failed(.expired))
        XCTAssertEqual(DataCoreStartOverAnswer.of(.expired), .failed(.expired))
        for outcome in [Phi_Host_V1_JoinRequestDecisionOutcome.changed, .notReady, .notEnrolled, .notSignedIn,
                        .unavailable, .busy] {
            XCTAssertEqual(DataCoreStartOverAnswer.of(outcome), .failed(outcome))
        }
        XCTAssertEqual(DataCoreStartOverAnswer.of(nil), .failed(nil))
    }
}
