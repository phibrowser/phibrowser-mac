// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Scripted answers of `chromiumPassphrase`, by Profile.
private final class ScriptedPassphrases: DataCorePassphraseSource, @unchecked Sendable {
    private let lock = NSLock()
    var answers: [String: Phi_Host_V1_ChromiumPassphraseOutcome] = [:]
    var failing: Set<String> = []
    /// Called before an answer is given, to interleave a drop.
    var before: ((String) -> Void)?
    private(set) var asked: [String] = []

    static func secret(_ profile: String) -> String {
        String(repeating: "ab", count: 30) + String(format: "%04x", abs(profile.hashValue) % 0xFFFF)
    }

    func chromiumPassphrase(profile: String, use: (UnsafeRawBufferPointer) throws -> Void) async throws
        -> Phi_Host_V1_ChromiumPassphrase {
        lock.withLock { asked.append(profile) }
        before?(profile)
        if failing.contains(profile) { throw CocoaError(.featureUnsupported) }
        var answer = Phi_Host_V1_ChromiumPassphrase()
        answer.outcome = lock.withLock { answers[profile] } ?? .unmapped
        if answer.outcome == .ready {
            answer.accountProfile = "acct-\(profile)"
            var bytes = Array(Self.secret(profile).utf8)
            try bytes.withUnsafeBytes { try use($0) }
            for index in bytes.indices { bytes[index] = 0 }
        }
        return answer
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private var lines: [String] = []
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// Step A6: the passphrases that the app holds for Chromium follow every
/// answer of the core.
final class ChromiumKeysTests: XCTestCase {
    func testTheCacheFollowsEveryAnswerAndTellsChromiumOfEachChange() async {
        let source = ScriptedPassphrases()
        source.answers = ["Default": .ready, "Profile 1": .ready, "Profile 2": .unmapped]
        let notified = Counter()
        let keys = DataCoreChromiumKeys(notify: { notified.bump() }, note: { notified.add($0) })
        await keys.refresh(source) { ["Default", "Profile 1", "Profile 2"] }.value
        XCTAssertEqual(keys.info(for: "Default"),
                       .init(accountProfile: "acct-Default", passphrase: ScriptedPassphrases.secret("Default")))
        XCTAssertEqual(keys.heldProfiles, ["Default", "Profile 1"])
        XCTAssertEqual(notified.count, 2)
        // The same answers change nothing and tell nothing.
        await keys.refresh(source) { ["Default", "Profile 1", "Profile 2"] }.value
        XCTAssertEqual(notified.count, 2)
        // Each refusal removes what was held.
        for refusal in [Phi_Host_V1_ChromiumPassphraseOutcome.locked, .withdrawn, .unmapped, .notEligible] {
            source.answers = ["Default": .ready, "Profile 1": refusal]
            await keys.refresh(source) { ["Default", "Profile 1"] }.value
            XCTAssertNil(keys.info(for: "Profile 1"), "\(refusal)")
            XCTAssertNotNil(keys.info(for: "Default"))
            source.answers["Profile 1"] = .ready
            await keys.refresh(source) { ["Default", "Profile 1"] }.value
            XCTAssertNotNil(keys.info(for: "Profile 1"))
        }
        // A failed ask removes it too.
        source.failing = ["Profile 1"]
        await keys.refresh(source) { ["Default", "Profile 1"] }.value
        XCTAssertNil(keys.info(for: "Profile 1"))
        // A Profile held but no longer listed is asked again and dropped.
        source.failing = []
        source.answers = ["Default": .unmapped]
        await keys.refresh(source) { [] }.value
        XCTAssertTrue(keys.heldProfiles.isEmpty)
        // No note carries a passphrase.
        for profile in ["Default", "Profile 1"] {
            XCTAssertFalse(notified.all.contains { $0.contains(ScriptedPassphrases.secret(profile)) })
        }
        XCTAssertFalse(notified.all.isEmpty)
    }

    func testNothingSurvivesADropAndALateAnswerCountsForNothing() async {
        let source = ScriptedPassphrases()
        source.answers = ["A": .ready, "B": .ready]
        let notified = Counter()
        let keys = DataCoreChromiumKeys(notify: { notified.bump() })
        await keys.refresh(source) { ["A"] }.value
        XCTAssertEqual(keys.heldProfiles, ["A"])
        keys.dropAll()
        XCTAssertTrue(keys.heldProfiles.isEmpty)
        XCTAssertEqual(notified.count, 2)
        // A close (or an account change) while a refresh waits for its
        // answer: the answer that comes after it is not kept.
        source.before = { profile in if profile == "B" { keys.dropAll() } }
        await keys.refresh(source) { ["A", "B"] }.value
        XCTAssertNil(keys.info(for: "B"))
        // A drop with nothing held tells nothing.
        let told = notified.count
        source.before = nil
        keys.dropAll()
        XCTAssertEqual(notified.count, told)
    }

    /// On a real session against the synthetic service: a new account set up
    /// and unlocked to ready hands the default Profile's passphrase out once,
    /// with the Profile of the account that the service holds; a Profile
    /// without a Profile of the account is `unmapped`; nothing of the
    /// passphrase reaches a note; the close drops it.
    @MainActor
    func testAReadyMountHandsOutThePassphraseOfAMappedProfileOnly() async throws {
        FakeKeyService.reset()
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey())
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        guard case .recoveryCode(let code) = setup.page else { return XCTFail("\(setup.page)") }
        setup.codeSaved()
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done)
        let before = Counter()
        let early = DataCoreChromiumKeys(notify: {}, note: { before.add($0) })
        await early.refresh(device.session) { ["Default"] }.value
        XCTAssertNil(early.info(for: "Default"), "\(before.all)")
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        device.session.onSyncStatus { feed.take($0, mount: 1) }
        let changed = Counter()
        device.session.onChromiumKeysChanged { changed.bump() }
        _ = try await device.session.unlockSync()
        await waitFor(seconds: 15) { feed.state == .ready }
        XCTAssertEqual(feed.state, .ready)
        let notes = Counter()
        let keys = DataCoreChromiumKeys(notify: {}, note: { notes.add($0) })
        await keys.refresh(device.session) { ["Default", "Profile 9"] }.value
        let info = try XCTUnwrap(keys.info(for: "Default"), "\(notes.all)")
        XCTAssertEqual(info.passphrase.count, 64)
        XCTAssertTrue(info.passphrase.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertTrue(FakeKeyService.profileIDs.contains(info.accountProfile), "\(FakeKeyService.profileIDs)")
        XCTAssertNil(keys.info(for: "Profile 9"))
        XCTAssertFalse(notes.all.contains { $0.contains(info.passphrase) })
        for body in FakeKeyService.bodies { XCTAssertNil(body.range(of: Data(info.passphrase.utf8))) }
        print("Chromium keys changed \(changed.count) time(s) on the way to ready")
        keys.dropAll()
        XCTAssertTrue(keys.heldProfiles.isEmpty)
        await device.close()
    }
}

private func waitFor(seconds: Double, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
}
