// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// A mirror over a fake Keychain and an in-memory key storage. The generated
/// keys are made in the test and belong to nobody.
@MainActor
private final class MirrorHarness {
    let fake = FakeKeychain()
    let keys: MemoryKeyStore
    var epochData: Data?
    var signedIn = true
    var posted = 0
    var nowMs: Int64 = 1_764_576_000_000
    let store: SharedDeviceItemStore
    private(set) var mirror: DataCoreSharedDevice!
    private let log = SharedDeviceFailureLog(sink: { _ in })

    init(keys: MemoryKeyStore = MemoryKeyStore(active: Curve25519.KeyAgreement.PrivateKey())) {
        self.keys = keys
        var post: () -> Void = {}
        store = SharedDeviceItemStore(accountId: "synthetic-account", keychain: fake.keychain,
                                      postChange: { _ in post() }, failureLog: log)
        post = { [unowned self] in self.posted += 1 }
        relaunch()
    }

    func relaunch() {
        mirror = DataCoreSharedDevice(store: store, keys: keys,
                                      readEpoch: { [unowned self] in self.epochData },
                                      writeEpoch: { [unowned self] in self.epochData = $0; return true },
                                      isCurrentAccount: { [unowned self] in self.signedIn },
                                      now: { [unowned self] in Date(timeIntervalSince1970: Double(self.nowMs) / 1000) },
                                      failureLog: log)
    }

    var item: SharedDeviceItem? { try? store.read() }
    var savedEpoch: Int64? {
        epochData.flatMap { try? JSONDecoder().decode(SharedDeviceEpochRecord.self, from: $0) }?.epoch
    }
    /// Set up, unlocked and shown so.
    func ready() -> SharedDeviceItem? {
        mirror.take(.started)
        mirror.take(DataCoreSyncState.ready)
        return item
    }
}

private func report(setupRequired: Bool) -> Phi_Host_V1_SyncReport {
    var report = Phi_Host_V1_SyncReport()
    report.setupRequired = setupRequired
    return report
}

/// What the shared device item says for each state of the data core
/// (docs/sync.md, "Shared device item").
@MainActor
final class DataCoreSharedDeviceTests: XCTestCase {
    private func state(_ changes: (inout DataCoreSharedDeviceState) -> Void) -> SharedDeviceSetup? {
        var state = DataCoreSharedDeviceState()
        changes(&state)
        return state.setup
    }
    private let no = SharedDeviceSetup(enrolled: false, completion: .incomplete)
    private let kept = SharedDeviceSetup(enrolled: true, completion: .incomplete)
    private let unsure = SharedDeviceSetup(enrolled: true, completion: .unconfirmed)
    private let yes = SharedDeviceSetup(enrolled: true, completion: .confirmed)

    func testEachStateOfTheCore() {
        XCTAssertNil(state { _ in }, "before the core's first word")
        XCTAssertNil(state { $0.take(DataCoreSyncState.notStarted) })
        XCTAssertNil(state { $0.take(Phi_Host_V1_SyncUnlockStart.unspecified) })
        XCTAssertEqual(state { $0.take(.notEnrolled) }, no)
        XCTAssertEqual(state { $0.take(.started) }, unsure)
        for status in [DataCoreSyncState.unlocking, .resolving, .waiting, .notSignedIn, .deviceKeyUnavailable] {
            XCTAssertEqual(state { $0.take(.started); $0.take(status) }, unsure, "\(status)")
            XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.take(status) }, unsure, "\(status)")
        }
        XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready) }, yes)
        for status in [DataCoreSyncState.needsJoin, .stopped, .deviceKeyMissing] {
            XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.take(status) }, no, "\(status)")
        }
        // The report asks for a new setup, before and after the unlock answered.
        XCTAssertEqual(state { $0.take(report(setupRequired: true)) }, no)
        XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.take(report(setupRequired: true)) }, kept)
        XCTAssertEqual(state {
            $0.take(.started); $0.take(DataCoreSyncState.ready)
            $0.take(report(setupRequired: true)); $0.take(report(setupRequired: false))
        }, yes)
        // A store that cannot be used, and one that works again.
        XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.storeCannotBeUsed() }, no)
        XCTAssertEqual(state { $0.storeCannotBeUsed(); $0.take(.started) }, unsure)
    }

    func testEachOutcomeOfACleanup() {
        func after(_ outcome: Phi_Host_V1_SyncCleanupOutcome) -> SharedDeviceSetup? {
            state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.cleanupBegan(); $0.take(outcome) }
        }
        for outcome in [Phi_Host_V1_SyncCleanupOutcome.deviceRemoved, .accountSyncDataDeleted, .reconfigured] {
            XCTAssertEqual(after(outcome), no, "\(outcome)")
        }
        for outcome in [Phi_Host_V1_SyncCleanupOutcome.pending, .otherPending, .busy, .notSignedIn, .lastActiveDevice,
                        .notLastDevice, .deviceNotFound, .operationConflict, .notRegistered, .unspecified] {
            XCTAssertEqual(after(outcome), kept, "\(outcome): until the core unlocks again")
        }
        // A cleanup that never reached a journaled step takes nothing back.
        XCTAssertEqual(state { $0.take(.started); $0.take(DataCoreSyncState.ready); $0.take(.lastActiveDevice) }, yes)
        // The refused one: the core unlocks again.
        XCTAssertEqual(state {
            $0.take(.started); $0.take(DataCoreSyncState.ready); $0.cleanupBegan(); $0.take(DataCoreSyncState.stopped)
            $0.take(.lastActiveDevice); $0.take(DataCoreSyncState.unlocking)
        }, unsure)
    }

    func testTheItemHoldsTheKeyAndTheIDOfTheHostsStorage() throws {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data((0..<32).map { UInt8($0) }))
        let h = MirrorHarness(keys: MemoryKeyStore(active: key))
        let item = try XCTUnwrap(h.ready())
        XCTAssertEqual(item.account, "synthetic-account")
        XCTAssertEqual(Data(base64Encoded: item.x25519PrivateKey), key.rawRepresentation)
        XCTAssertTrue(item.enrolled && item.setupComplete)
        // SHA-256 of the public key, its first 16 bytes in base64url without padding.
        XCTAssertEqual(item.deviceKeyId.count, 22)
        let padded = item.deviceKeyId.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
        XCTAssertEqual(Data(base64Encoded: padded), Data(SHA256.hash(data: key.publicKey.rawRepresentation).prefix(16)))
    }

    func testADeviceWithoutAKeyGetsNoItemAndNoKey() {
        let h = MirrorHarness(keys: MemoryKeyStore(active: nil))
        h.mirror.take(.notEnrolled)
        XCTAssertNil(h.item)
        XCTAssertNil(h.keys.activeKey, "the item never makes a key")
    }

    /// A launch, a lost connection, a sign-out and a quit keep the item and
    /// its epoch: a reader drops its sync state on a new epoch.
    func testALaunchWithoutAConnectionLeavesAReadyItemAlone() throws {
        let h = MirrorHarness()
        let ready = try XCTUnwrap(h.ready())
        let posted = h.posted
        h.mirror.take(DataCoreSyncState.waiting)
        h.mirror.mountEnded()
        XCTAssertNil(h.mirror.state.setup)
        h.relaunch()
        h.nowMs += 60_000
        h.mirror.take(DataCoreSyncState.unlocking)
        h.mirror.take(.started)
        h.mirror.take(report(setupRequired: false))
        h.mirror.take(DataCoreSyncState.waiting)
        h.mirror.take(DataCoreSyncState.notSignedIn)
        h.mirror.take(DataCoreSyncState.ready)
        XCTAssertEqual(h.item, ready)
        XCTAssertEqual(h.posted, posted, "no write and no signal")
    }

    func testAResetThatAnotherDeviceMadeIsShownWhenItStartsAndWhenItEnds() throws {
        let h = MirrorHarness()
        let ready = try XCTUnwrap(h.ready())
        h.mirror.take(report(setupRequired: true))
        let reset = try XCTUnwrap(h.item)
        XCTAssertFalse(reset.setupComplete)
        XCTAssertGreaterThan(reset.epoch, ready.epoch)
        // A relaunch before the new setup.
        h.mirror.mountEnded()
        h.relaunch()
        h.mirror.take(.notEnrolled)
        XCTAssertEqual(h.item?.enrolled, false)
        // The new setup.
        h.mirror.take(report(setupRequired: false))
        h.mirror.take(.started)
        XCTAssertEqual(h.item?.setupComplete, false, "not before the unlock confirmed the key")
        h.mirror.take(DataCoreSyncState.ready)
        let again = try XCTUnwrap(h.item)
        XCTAssertTrue(again.enrolled && again.setupComplete)
        XCTAssertGreaterThan(again.epoch, ready.epoch)
    }

    /// A report comes with each round; only a change is looked at.
    func testAReportThatChangesNothingReadsNoKeychain() {
        let h = MirrorHarness()
        _ = h.ready()
        h.fake.calls = []
        for _ in 0..<5 { h.mirror.take(report(setupRequired: false)) }
        XCTAssertEqual(h.fake.calls, [])
    }

    func testTheEpochIsRaisedBeforeTheStepGoesOn() throws {
        let h = MirrorHarness()
        let ready = try XCTUnwrap(h.ready())
        h.mirror.take(DataCoreCleanupStep.begins)
        let begun = try XCTUnwrap(h.item)
        XCTAssertFalse(begun.setupComplete)
        XCTAssertGreaterThan(begun.epoch, ready.epoch)
        h.mirror.take(DataCoreCleanupStep.retiresEnrollment)
        let retired = try XCTUnwrap(h.item)
        XCTAssertGreaterThan(retired.epoch, begun.epoch)
        XCTAssertEqual(h.savedEpoch, retired.epoch)
        try h.keys.stage(reference: "r", raw: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        try h.keys.activate(reference: "r")
        h.mirror.take(DataCoreCleanupStep.keyReplaced)
        let replaced = try XCTUnwrap(h.item)
        XCTAssertNotEqual(replaced.deviceKeyId, ready.deviceKeyId)
        XCTAssertGreaterThan(replaced.epoch, retired.epoch)
        XCTAssertFalse(replaced.setupComplete)
    }

    /// Signed out, or another account signed in: neither the item nor the
    /// epoch changes, and the raise that was missed is made up for.
    func testAnotherAccountOrNoneWritesNothing() throws {
        let h = MirrorHarness()
        let ready = try XCTUnwrap(h.ready())
        let epoch = h.epochData
        h.signedIn = false
        h.fake.calls = []
        h.mirror.take(DataCoreSyncState.needsJoin)
        h.mirror.take(report(setupRequired: true))
        h.mirror.take(DataCoreSyncState.stopped)
        h.mirror.storeCannotBeUsed()
        XCTAssertEqual(h.fake.calls, [])
        XCTAssertEqual(h.epochData, epoch)
        h.signedIn = true
        h.mirror.mountEnded()
        h.mirror.take(.notEnrolled)
        XCTAssertGreaterThan(try XCTUnwrap(h.item).epoch, ready.epoch)
        XCTAssertEqual(h.item?.setupComplete, false)
    }

    func testADeletedAccountsItemDoesNotComeBack() {
        let h = MirrorHarness()
        _ = h.ready()
        h.mirror.retire()
        XCTAssertNil(h.item)
        h.mirror.take(DataCoreSyncState.stopped)
        h.mirror.take(DataCoreSyncState.ready)
        XCTAssertNil(h.item)
    }

    func testAStoreThatCannotBeUsedTakesTheItemBack() throws {
        let h = MirrorHarness()
        let ready = try XCTUnwrap(h.ready())
        h.mirror.mountEnded()
        h.mirror.storeCannotBeUsed()
        let item = try XCTUnwrap(h.item)
        XCTAssertFalse(item.enrolled || item.setupComplete)
        XCTAssertGreaterThan(item.epoch, ready.epoch)
    }

    func testWhichEffectsAreStepsOfACleanup() {
        var effect = Phi_Host_V1_Effect()
        effect.http.method = .put
        effect.http.path = "/keys/v1/revoke-operations/7b0c"
        XCTAssertEqual(DataCoreCleanupStep(beginning: effect), .begins)
        effect.http.path = "/keys/v1/account"
        XCTAssertNil(DataCoreCleanupStep(beginning: effect))
        effect.quiesceSync = .init()
        XCTAssertEqual(DataCoreCleanupStep(beginning: effect), .retiresEnrollment)
        effect.deviceKeyRotation.step = .activate
        effect.deviceKeyRotation.candidate = Data([2])
        XCTAssertEqual(DataCoreCleanupStep(beginning: effect), .begins)
        var completion = Phi_Host_V1_EffectCompletion()
        completion.deviceKeyRotation.hasCurrent_p = true
        completion.deviceKeyRotation.current = Data([2])
        XCTAssertEqual(DataCoreCleanupStep(ending: effect, with: completion), .keyReplaced)
        completion.deviceKeyRotation.current = Data([1])
        XCTAssertNil(DataCoreCleanupStep(ending: effect, with: completion), "the old key is still the active one")
        completion.deviceKeyRotation.current = Data([2])
        effect.deviceKeyRotation.step = .stage
        XCTAssertNil(DataCoreCleanupStep(ending: effect, with: completion))
    }
}

/// The mirror fed as the app feeds it, on real sessions of the core against
/// the synthetic key service.
@MainActor
final class DataCoreSharedDeviceSessionTests: XCTestCase {
    /// What the item said at each step, and how many requests had gone out.
    @MainActor
    private final class Seen {
        var steps: [(step: DataCoreCleanupStep, item: SharedDeviceItem?, saved: Int64?, revoked: Bool)] = []
        var harness: MirrorHarness?
    }

    private func readyDevice() async throws -> (SyncDevice, MirrorHarness, Seen) {
        let seen = Seen()
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey(),
                                          cleanupStep: { step in
            await MainActor.run {
                guard let harness = seen.harness else { return }
                harness.mirror.take(step)
                seen.steps.append((step, harness.item, harness.savedEpoch, !FakeKeyService.revokedIDs.isEmpty))
            }
        })
        let harness = MirrorHarness(keys: device.keys)
        seen.harness = harness
        device.session.onSyncStatus { status in
            DispatchQueue.main.async { MainActor.assumeIsolated { harness.mirror.take(DataCoreSyncState(status)) } }
        }
        device.session.onSyncReport { report in
            DispatchQueue.main.async { MainActor.assumeIsolated { harness.mirror.take(report) } }
        }
        harness.mirror.take(try await device.session.unlockSync())
        XCTAssertEqual(harness.item?.enrolled, false)
        XCTAssertEqual(harness.item?.setupComplete, false)
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        guard case .recoveryCode(let code) = setup.page else { throw CocoaError(.featureUnsupported) }
        setup.codeSaved()
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(harness.item?.setupComplete, false, "not before the setup's unlock")
        harness.mirror.take(try await device.session.unlockSync())
        await eventually { harness.item?.setupComplete == true }
        XCTAssertEqual(harness.item?.enrolled, true)
        XCTAssertEqual(harness.item?.setupComplete, true)
        return (device, harness, seen)
    }

    private func eventually(_ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(15)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testARemovalTakesTheItemBackBeforeItsRequestAndEndsWithTheNewKey() async throws {
        FakeKeyService.reset()
        let (device, h, seen) = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let ready = try XCTUnwrap(h.item)
        let answer = try await device.session.removeThisDevice()
        XCTAssertEqual(answer.outcome, .deviceRemoved, "\(device.notes.all)")
        h.mirror.take(answer.outcome)
        let first = try XCTUnwrap(seen.steps.first)
        XCTAssertFalse(first.revoked, "before the service revoked the device")
        XCTAssertEqual(first.item?.setupComplete, false)
        XCTAssertGreaterThan(try XCTUnwrap(first.saved), ready.epoch)
        XCTAssertTrue(seen.steps.allSatisfy { $0.item?.setupComplete == false })
        let replaced = try XCTUnwrap(seen.steps.first { $0.step == .keyReplaced })
        XCTAssertNotEqual(replaced.item?.deviceKeyId, ready.deviceKeyId)
        await eventually { h.mirror.state.setup == SharedDeviceSetup(enrolled: false, completion: .incomplete) }
        let item = try XCTUnwrap(h.item)
        XCTAssertFalse(item.enrolled || item.setupComplete)
        XCTAssertEqual(Data(base64Encoded: item.x25519PrivateKey), device.keys.activeKey?.rawRepresentation)
        XCTAssertGreaterThan(item.epoch, ready.epoch)
        await device.close()
    }

    func testAReconfigurationKeepsTheKeyAndRaisesTheEpoch() async throws {
        FakeKeyService.reset()
        let (device, h, seen) = try await readyDevice()
        let ready = try XCTUnwrap(h.item)
        let answer = try await device.session.reconfigureSync()
        XCTAssertEqual(answer.outcome, .reconfigured, "\(device.notes.all)")
        h.mirror.take(answer.outcome)
        XCTAssertTrue(seen.steps.contains { $0.step == .retiresEnrollment })
        XCTAssertFalse(seen.steps.contains { $0.step == .keyReplaced })
        await eventually { h.mirror.state.setup == SharedDeviceSetup(enrolled: false, completion: .incomplete) }
        let item = try XCTUnwrap(h.item)
        XCTAssertFalse(item.enrolled || item.setupComplete)
        XCTAssertEqual(item.deviceKeyId, ready.deviceKeyId)
        XCTAssertGreaterThan(item.epoch, ready.epoch)
        await device.close()
    }

    func testAResetTakesTheItemBack() async throws {
        FakeKeyService.reset()
        let (device, h, _) = try await readyDevice()
        let ready = try XCTUnwrap(h.item)
        let answer = try await device.session.resetAccountSyncData()
        XCTAssertEqual(answer.outcome, .accountSyncDataDeleted, "\(device.notes.all)")
        h.mirror.take(answer.outcome)
        let item = try XCTUnwrap(h.item)
        XCTAssertFalse(item.enrolled || item.setupComplete)
        XCTAssertGreaterThan(item.epoch, ready.epoch)
        await device.close()
    }

    /// The service refuses the reset while another Mac is active: sync goes
    /// on, and so does the item, ready again when the core unlocked again.
    func testARefusedResetEndsWithAReadyItem() async throws {
        FakeKeyService.reset()
        let (device, h, _) = try await readyDevice()
        FakeKeyService.addOtherDevice()
        let ready = try XCTUnwrap(h.item)
        let answer = try await device.session.resetAccountSyncData()
        XCTAssertEqual(answer.outcome, .notLastDevice)
        h.mirror.take(answer.outcome)
        await eventually { h.item?.setupComplete == true }
        let item = try XCTUnwrap(h.item)
        XCTAssertTrue(item.enrolled && item.setupComplete)
        XCTAssertEqual(item.deviceKeyId, ready.deviceKeyId)
        await device.close()
    }
}
