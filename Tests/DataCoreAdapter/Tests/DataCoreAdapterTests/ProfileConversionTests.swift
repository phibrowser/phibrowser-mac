// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The core's `MakeProfileDeviceOnly` as a test scripts it. The command can
/// run an action before it answers, as a round of the core can raise an
/// effect while the command is in flight.
final class FakeConversionWorks: DataCoreProfileConversionWorks, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(profile: String, remove: Bool)] = []
    var answer = Phi_Host_V1_ProfileDeviceOnly()
    var fails = false
    var whileInFlight: (@Sendable () async -> Void)?
    let order: LockedLines

    init(order: LockedLines) {
        self.order = order
    }

    var calls: [(profile: String, remove: Bool)] { lock.withLock { _calls } }

    func makeProfileDeviceOnly(profile: String, removeFromAccount: Bool) async throws
        -> Phi_Host_V1_ProfileDeviceOnly {
        lock.withLock { _calls.append((profile, removeFromAccount)) }
        order.append("command")
        await whileInFlight?()
        order.append("answer")
        if fails { throw AccountSessionError.closed }
        return answer
    }
}

private func outcome(_ outcome: Phi_Host_V1_ProfileDeviceOnlyOutcome,
                     _ refusal: Phi_Host_V1_ProfileDeviceOnlyRefusal = .unspecified) -> Phi_Host_V1_ProfileDeviceOnly {
    var answer = Phi_Host_V1_ProfileDeviceOnly()
    answer.outcome = outcome
    answer.refusal = refusal
    return answer
}

final class ProfileConversionTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-conversion-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
    }

    /// Every outcome and refusal of the core as the dev line's answer
    /// (docs/phi-data-core.md, "Converting a Profile between the user and the
    /// agents").
    func testTheCoresAnswersMapToTheDevLinesAnswers() {
        typealias Conversion = DataCoreProfileConversion
        for converted in [Phi_Host_V1_ProfileDeviceOnlyOutcome.already, .marked, .removed] {
            XCTAssertEqual(Conversion.result(of: outcome(converted)), .converted(converted))
        }
        let expected: [(Phi_Host_V1_ProfileDeviceOnlyRefusal, String)] = [
            (.notFound, "unknown_profile"), (.absent, "unknown_profile"),
            (.defaultProfile, "default_profile"),
            (.inUse, "profile_in_use"), (.deletionOpen, "profile_in_use"),
            (.inAccount, "profile_synced"),
            (.syncPending, "profile_syncing"), (.setupOpen, "profile_syncing"),
            (.cleanupPending, "profile_syncing"), (.renameOpen, "profile_syncing"),
            (.notEnrolled, "profile_syncing"),
            (.unspecified, "sync_record_failed"), (.UNRECOGNIZED(99), "sync_record_failed"),
        ]
        for (refusal, answer) in expected {
            guard case .refused(let mapped) = Conversion.result(of: outcome(.refused, refusal)) else {
                return XCTFail("\(refusal) did not refuse")
            }
            XCTAssertEqual(mapped.rawValue, answer, "\(refusal)")
        }
        XCTAssertEqual(Conversion.result(of: outcome(.unspecified)), .refused(.syncRecordFailed))
        XCTAssertEqual(Conversion.result(of: outcome(.UNRECOGNIZED(9))), .refused(.syncRecordFailed))
    }

    /// The command first, then the app's mark, and a list effect that the
    /// core raises while the command is in flight waits for the mark: its
    /// answer reaches the core after the mark and carries it.
    func testTheMarkFollowsTheCommandAndAListInFlightWaitsForIt() async throws {
        let order = LockedLines()
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let profiles = profilesRun(fake, file: file)
        let answers = FakeAnswers()
        let effects = DataCoreEffects(answers: answers, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      profiles: profiles)
        let works = FakeConversionWorks(order: order)
        works.answer = outcome(.removed)
        works.whileInFlight = {
            effects.handle(effect { $0.observeProfiles = Phi_Host_V1_Empty() })
            // Time for an answer that did not wait to arrive.
            try? await Task.sleep(for: .milliseconds(100))
        }
        let result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: true, works: works, gate: profiles.listGate) {
                XCTAssertTrue(answers.completions.isEmpty, "a list reached the core before the mark")
                fake.deviceOnlyProfiles = ["Profile 1"]
                order.append("mark")
            }
        XCTAssertEqual(result, .converted(.removed))
        XCTAssertEqual(order.lines, ["command", "answer", "mark"])
        XCTAssertEqual(works.calls.map(\.profile), ["Profile 1"])
        XCTAssertEqual(works.calls.map(\.remove), [true])
        await eventually { answers.completions.count == 1 }
        let listed = answers.completions.first?.profiles.observed.profiles ?? []
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0.deviceOnly) }),
                       ["Default": false, "Profile 1": true])
        effects.closeStreams()
    }

    /// A list effect that holds the lock first is answered before the
    /// command is sent; the conversion waits for it.
    func testAConversionWaitsForAListThatHoldsTheLock() async throws {
        let order = LockedLines()
        let gate = DataCoreProfileListGate()
        let listing = Task {
            await gate.run {
                order.append("list read")
                try? await Task.sleep(for: .milliseconds(100))
                order.append("list answered")
            }
        }
        await eventually { order.lines == ["list read"] }
        let works = FakeConversionWorks(order: order)
        works.answer = outcome(.marked)
        let result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: false, works: works, gate: gate) { order.append("mark") }
        await listing.value
        XCTAssertEqual(result, .converted(.marked))
        XCTAssertEqual(order.lines, ["list read", "list answered", "command", "answer", "mark"])
    }

    /// A refusal, a failed call and a missing store mark nothing.
    func testNoMarkWithoutAConversion() async {
        let order = LockedLines()
        let gate = DataCoreProfileListGate()
        let works = FakeConversionWorks(order: order)
        works.answer = outcome(.refused, .inAccount)
        var result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: false, works: works, gate: gate) { order.append("mark") }
        XCTAssertEqual(result, .refused(.profileSynced))
        works.fails = true
        result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: true, works: works, gate: gate) { order.append("mark") }
        XCTAssertEqual(result, .refused(.syncRecordFailed))
        XCTAssertEqual(order.lines, ["command", "answer", "command", "answer"])
        // Without a mounted store nothing is sent.
        result = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: false, works: nil, gate: nil) { order.append("mark") }
        XCTAssertEqual(result, .refused(.profileSyncing))
        XCTAssertEqual(works.calls.count, 2)
        XCTAssertFalse(order.lines.contains("mark"))
        // The lock is free again after a failed call.
        let free = await gate.run { true }
        XCTAssertTrue(free)
    }

    /// The way back to a user's Profile waits while the Profile leaves the
    /// account.
    func testTheWayBackIsRefusedWhileTheProfileLeavesTheAccount() {
        let leaving = DataCoreProfileValue(id: "Profile 1", displayName: "Work", available: true,
                                           deviceOnly: true, inAccount: false, leavingAccount: true)
        XCTAssertEqual(DataCoreProfileConversion.backToUserRefusal(leaving), .profileSyncing)
        let left = DataCoreProfileValue(id: "Profile 1", displayName: "Work", available: true, deviceOnly: true)
        XCTAssertNil(DataCoreProfileConversion.backToUserRefusal(left))
        XCTAssertNil(DataCoreProfileConversion.backToUserRefusal(nil))
    }
}
