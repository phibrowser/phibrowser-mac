// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The app's windows, imports and agent tasks for the host duties of the
/// replace, in memory.
final class FakeReplaceHost: DataCoreReplaceHost, @unchecked Sendable {
    let defaultSpace = "default-space"
    private let lock = NSLock()
    var current = true
    var importingNow: Bool? = false
    var agentRuns: Bool? = false
    var list: [DataCoreReplaceSpace]?
    /// Spaces whose windows cannot be taken off.
    var stuck: Set<String> = []
    private var showing: Set<String>
    private var _takenOff: [String] = []
    private var _askedAgents: (spaces: Set<String>, profiles: Set<String>)?

    init(_ spaces: [DataCoreReplaceSpace]) {
        list = spaces
        showing = Set(spaces.map(\.id))
    }

    var takenOff: [String] { lock.withLock { _takenOff } }
    var askedAgents: (spaces: Set<String>, profiles: Set<String>)? { lock.withLock { _askedAgents } }

    func isCurrent() async -> Bool { current }
    func importing() async -> Bool? { importingNow }
    func spaces() async -> [DataCoreReplaceSpace]? { list }

    func agentTaskRuns(spaces: Set<String>, profiles: Set<String>) async -> Bool? {
        lock.withLock { _askedAgents = (spaces, profiles) }
        return agentRuns
    }

    func takeWindowsOff(_ space: String, retreatingTo target: String) async -> Bool {
        lock.withLock {
            _takenOff.append(space)
            guard !stuck.contains(space), target == defaultSpace else { return false }
            showing.remove(space)
            return true
        }
    }

    func showsSpace(_ space: String) async -> Bool? { lock.withLock { showing.contains(space) } }
}

private func until(seconds: Double, _ condition: () async -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while await !condition(), Date() < end {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

private func temporaryRecord() -> DataCoreReplaceRecord {
    DataCoreReplaceRecord(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("data-core-replace-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("core/\(DataCoreReplaceRecord.fileName)"))
}

/// The Spaces of the scripted Mac: the default Space, a Space of the default
/// Profile, a Space of the Profile that goes, and an agent Space of each.
private let scriptedSpaces = [
    DataCoreReplaceSpace(id: "default-space", profile: "Default", agent: false),
    DataCoreReplaceSpace(id: "space-1", profile: "Default", agent: false),
    DataCoreReplaceSpace(id: "space-5", profile: "Profile 5", agent: false),
    DataCoreReplaceSpace(id: "agent-default", profile: "Default", agent: true),
    DataCoreReplaceSpace(id: "agent-5", profile: "Profile 5", agent: true),
]

/// "Use your account's data" over scripted answers: the offer, the duties,
/// the record and every answer of the work.
@MainActor
final class ReplaceFlowTests: XCTestCase {
    private func works() -> ScriptedSetupWorks {
        let works = ScriptedSetupWorks()
        works.stage = .joined
        var after = ScriptedSetupWorks.view
        after.profiles.removeAll { $0.id == "Profile 5" }
        after.spaces = []
        works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view),
                         ScriptedSetupWorks.review(.choicesRequired, view: after)]
        works.preview = ScriptedSetupWorks.preview(.replaceable)
        return works
    }

    private func flow(_ works: ScriptedSetupWorks, host: FakeReplaceHost? = FakeReplaceHost(scriptedSpaces),
                      record: DataCoreReplaceRecord = temporaryRecord()) -> DataCoreSetupFlow {
        DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac",
                          replace: host.map { DataCoreReplaceContext(host: $0, record: record) })
    }

    func testTheOfferShowsOnlyWhereTheCoreAdmitsItAndThisMacHoldsData() async {
        // Admitted and holding data: the method page with the core's plan and
        // the removed Profile by its name.
        let admitted = works()
        let shown = flow(admitted)
        await shown.start()
        guard case .method(let offer) = shown.page else { return XCTFail("\(shown.page)") }
        XCTAssertEqual(offer.plan.removedProfiles, ["Profile 5"])
        XCTAssertEqual(offer.removedNames, ["Work"])
        XCTAssertTrue(offer.replaceable)
        XCTAssertEqual(admitted.calls, ["inspect", "register macos", "review", "preview"])
        // Merge: the pairing pages of the same review.
        await shown.chooseMerge()
        XCTAssertEqual(shown.page, .pairing(.profiles, note: nil))

        // An account that holds nothing, a Mac that holds nothing, no context:
        // the pairing pages at once.
        for (admission, holdsData, host) in [(Phi_Host_V1_ReplaceAdmission.accountEmpty, true, FakeReplaceHost(scriptedSpaces)),
                                             (.replaceable, false, FakeReplaceHost(scriptedSpaces)),
                                             (.replaceable, true, nil)] {
            let works = works()
            works.preview = ScriptedSetupWorks.preview(admission, holdsData: holdsData)
            let flow = flow(works, host: host)
            await flow.start()
            XCTAssertEqual(flow.page, .pairing(.profiles, note: nil), "\(admission) \(holdsData)")
        }

        // No readable default Profile in the account: offered, and the
        // confirmation cannot start it.
        let unavailable = works()
        unavailable.preview = ScriptedSetupWorks.preview(.defaultUnavailable)
        let refused = flow(unavailable)
        await refused.start()
        refused.chooseAccountData()
        guard case .confirmReplace(let shownOffer, false) = refused.page else { return XCTFail("\(refused.page)") }
        XCTAssertFalse(shownOffer.replaceable)
        await refused.confirmReplace()
        XCTAssertFalse(unavailable.calls.contains("replace"))
        // Back returns to the method page.
        await refused.backToMethod()
        guard case .method = refused.page else { return XCTFail("\(refused.page)") }
    }

    func testTheDutiesComeFirstAndTheRecordIsWrittenBeforeTheWork() async throws {
        // Each unmet duty: its page, no work, no record.
        let cases: [(DataCoreReplaceRefusal, (FakeReplaceHost) -> Void)] = [
            (.notCurrent, { $0.current = false }),
            (.importing, { $0.importingNow = true }),
            (.unknown, { $0.importingNow = nil }),
            (.agentRunning, { $0.agentRuns = true }),
            (.unknown, { $0.list = nil }),
            (.defaultSpace, { $0.list = scriptedSpaces.filter { $0.id != "default-space" } }),
            (.defaultSpace, { $0.list = [DataCoreReplaceSpace(id: "default-space", profile: "Profile 5", agent: false)] }),
            (.windowsStayed, { $0.stuck = ["space-5"] }),
        ]
        for (refusal, arrange) in cases {
            let works = works()
            let host = FakeReplaceHost(scriptedSpaces)
            arrange(host)
            let record = temporaryRecord()
            let flow = flow(works, host: host, record: record)
            await flow.start()
            flow.chooseAccountData()
            await flow.confirmReplace()
            XCTAssertEqual(flow.page, .replaceRefused(refusal))
            XCTAssertFalse(works.calls.contains("replace"), "\(refusal)")
            XCTAssertNil(try record.read(), "\(refusal)")
            await flow.backToMethod()
            guard case .method = flow.page else { return XCTFail("\(flow.page)") }
        }

        // Every duty met: the windows of every Space that goes are taken off
        // (the agent Space of the Profile that goes included), not those of
        // the default Space and of the agent Space of a Profile that stays;
        // the agents are asked for exactly those Spaces and the removed
        // Profile; the record holds the work before the core is asked.
        let works = works()
        let host = FakeReplaceHost(scriptedSpaces)
        let record = temporaryRecord()
        var kept: DataCoreReplaceRecord.Contents?
        works.duringReplace = { kept = try? record.read() }
        let flow = flow(works, host: host, record: record)
        await flow.start()
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(host.takenOff, ["space-1", "space-5", "agent-5"])
        XCTAssertEqual(host.askedAgents?.spaces, ["default-space", "space-1", "space-5", "agent-5"])
        XCTAssertEqual(host.askedAgents?.profiles, ["Profile 5"])
        let sent = try XCTUnwrap(works.replaceWorks.first)
        XCTAssertEqual(kept, DataCoreReplaceRecord.Contents(operation: sent.operation, profiles: ["Profile 5"],
                                                            replaced: false))
        XCTAssertEqual(sent.profiles, ["Profile 5"])
        // After REPLACED: reviewed again and paired with the replace's
        // choices, the record gone.
        XCTAssertEqual(flow.page, .done)
        XCTAssertNil(try record.read())
    }

    func testAfterTheReplaceThePairingTakesTheReplacesChoices() async throws {
        let works = works()
        let flow = flow(works)
        await flow.start()
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(flow.page, .done)
        // No pairing page: the default Profile keeps its account Profile and
        // the account Profile that can be made here is made.
        let choices = try XCTUnwrap(works.confirmedChoices.last ?? nil)
        XCTAssertEqual(choices.profiles.map(\.profile), ["Default"])
        XCTAssertEqual(choices.profiles.first?.accountProfile, "acct-default")
        XCTAssertEqual(choices.create, ["acct-play"])
        XCTAssertEqual(works.calls.filter { $0 == "replace" }.count, 1)
        XCTAssertEqual(works.calls.filter { $0 == "preview" }.count, 1)
    }

    func testProfilesThatRemainShowARetryThatSendsTheSameWork() async throws {
        let works = works()
        works.replacements = [.profilesRemain, .profilesRemain, .replaced]
        let record = temporaryRecord()
        let flow = flow(works, record: record)
        await flow.start()
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(flow.page, .replaceRetry)
        let first = try XCTUnwrap(try record.read())
        XCTAssertFalse(first.replaced)
        await flow.retryReplace()
        XCTAssertEqual(flow.page, .replaceRetry)
        await flow.retryReplace()
        XCTAssertEqual(flow.page, .done)
        // Three works, one operation and one set of Profiles, no new duties.
        XCTAssertEqual(works.replaceWorks.map(\.operation), Array(repeating: first.operation, count: 3))
        XCTAssertEqual(Set(works.replaceWorks.map(\.profiles)), [["Profile 5"]])
        XCTAssertNil(try record.read())
    }

    func testARelaunchResumesTheSameWorkAtTheMountAndInTheFlow() async throws {
        let operation = UUID()
        let record = temporaryRecord()
        try record.write(.init(operation: operation, profiles: ["Profile 5"], replaced: false))
        // At the mount: the same work; PROFILES_REMAIN keeps the record.
        let mount = works()
        mount.replacements = [.profilesRemain, .replaced]
        let remaining = await DataCoreReplaceWork.resume(works: mount, record: record)
        XCTAssertEqual(remaining, .profilesRemain)
        XCTAssertEqual(try record.read()?.replaced, false)
        let ended = await DataCoreReplaceWork.resume(works: mount, record: record)
        XCTAssertEqual(ended, .replaced)
        XCTAssertEqual(try record.read(), .init(operation: operation, profiles: ["Profile 5"], replaced: true))
        // Nothing more at a later mount.
        let nothing = await DataCoreReplaceWork.resume(works: mount, record: record)
        XCTAssertNil(nothing)
        XCTAssertEqual(mount.replaceWorks.map(\.operation), [operation, operation])

        // In the flow, an unfinished record is sent again before anything
        // else, with no method page and no duties.
        try record.write(.init(operation: operation, profiles: ["Profile 5"], replaced: false))
        let relaunched = works()
        let host = FakeReplaceHost(scriptedSpaces)
        let resumed = flow(relaunched, host: host, record: record)
        await resumed.start()
        XCTAssertEqual(resumed.page, .done)
        XCTAssertEqual(relaunched.replaceWorks.map(\.operation), [operation])
        XCTAssertTrue(host.takenOff.isEmpty)
        XCTAssertFalse(relaunched.calls.contains("preview"))
        XCTAssertNil(try record.read())

        // A replaced record: the pairing takes the replace's choices without
        // sending the work again.
        try record.write(.init(operation: operation, profiles: ["Profile 5"], replaced: true))
        let replaced = works()
        let after = flow(replaced, record: record)
        await after.start()
        XCTAssertEqual(after.page, .done)
        XCTAssertTrue(replaced.replaceWorks.isEmpty)
        XCTAssertEqual((replaced.confirmedChoices.last ?? nil)?.create, ["acct-play"])
    }

    func testEachAnswerOfTheReplaceHasItsPageAndKeepsTheRecordTruthful() async throws {
        let cases: [(Phi_Host_V1_LocalReplacementOutcome, DataCoreSetupPage?, Bool)] = [
            (.history, .replaceRefused(.history), false),
            (.pendingWork, .replaceRefused(.pendingWork), false),
            (.importedData, .replaceRefused(.importedData), false),
            (.profileNotDeletable, .replaceRefused(.profileNotDeletable), false),
            (.operationReused, .problem(.failed), false),
            (.busy, .problem(.busy), true),
            (.unspecified, .problem(.failed), true),
            (.paired, .done, false),
            (.profilesRemain, .replaceRetry, true),
            // Nothing changed: where the setup stands, and the offer again.
            (.nothingReviewed, nil, false),
            (.accountEmpty, nil, false),
            (.defaultUnavailable, nil, false),
        ]
        for (outcome, expected, keeps) in cases {
            let works = works()
            works.replacements = [outcome]
            let record = temporaryRecord()
            let flow = flow(works, record: record)
            await flow.start()
            flow.chooseAccountData()
            await flow.confirmReplace()
            if let expected {
                XCTAssertEqual(flow.page, expected, "\(outcome)")
            } else {
                guard case .method = flow.page else { return XCTFail("\(outcome): \(flow.page)") }
            }
            XCTAssertEqual(try record.read() != nil, keeps, "\(outcome)")
        }
        // A plan that changed: the confirmation again with the new plan and a
        // note; nothing is kept.
        let works = works()
        works.replacements = [.planChanged]
        let record = temporaryRecord()
        let flow = flow(works, record: record)
        await flow.start()
        flow.chooseAccountData()
        works.preview = ScriptedSetupWorks.preview(.replaceable, removing: [])
        await flow.confirmReplace()
        guard case .confirmReplace(let offer, true) = flow.page else { return XCTFail("\(flow.page)") }
        XCTAssertEqual(offer.plan.removedProfiles, [])
        XCTAssertNil(try record.read())
        // The Cancel of the sheet is not offered while the work runs (the
        // view hides it on `.replacing`); the page's log name carries no
        // Profile name.
        XCTAssertEqual(DataCoreSetupPage.method(offer).logName, "method")
    }
}

/// "Use your account's data" on real sessions against the synthetic service:
/// the core's offer, the work to its end with the native deletions through
/// the app's executor, the store after it, `PROFILES_REMAIN` and its resume
/// after a relaunch, and a Profile made anew under a purged ID.
final class ReplaceSessionTests: XCTestCase {
    /// A first device makes the account with two Profiles; answers its code.
    @MainActor
    private func account() async throws -> String {
        FakeKeyService.reset()
        let first = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 1", "Work")],
                                         key: Curve25519.KeyAgreement.PrivateKey())
        let made = DataCoreSetupFlow(works: first.session, deviceName: "First Mac")
        await made.start()
        await made.begin()
        guard case .recoveryCode(let code) = made.page else { throw CocoaError(.featureUnsupported) }
        made.codeSaved()
        await made.confirm(code)
        await first.close()
        return code
    }

    /// The second device: the default Profile, "Scratch" that the account
    /// does not have, a Space of each, an agent Space of each, and a default
    /// Space that the user renamed.
    private func secondDevice(key: Curve25519.KeyAgreement.PrivateKey) async throws -> SyncDevice {
        let device = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 5", "Scratch")], key: key)
        for (profile, name, agent) in [("Default", "Reading", false), ("Profile 5", "Scratch work", false),
                                       ("Default", "R1", true), ("Profile 5", "R2", true)] {
            let outcome = try await device.session.execute(operation: UUID()) {
                $0.createSpace.profile = profile
                $0.createSpace.name = name
                $0.createSpace.colorHex = agent ? "#5856D6" : "#3A6FF8"
                $0.createSpace.iconName = agent ? "emoji:1F916" : "phi:phi-icon-view-grid-add"
                $0.createSpace.rootTitle = "Bookmarks"
            }
            guard case .spaceCreated? = outcome.kind else { throw CocoaError(.featureUnsupported) }
        }
        let renamed = try await device.session.execute(operation: UUID()) {
            $0.editSpace.space = "default-space"
            $0.editSpace.name = "Old name"
            $0.editSpace.colorHex = "#123456"
        }
        guard case .changed? = renamed.kind else { throw CocoaError(.featureUnsupported) }
        return device
    }

    private func host(_ session: AccountSession) async throws -> FakeReplaceHost {
        let rows = try await session.refresh(.spaces).spaces.spaces
        return FakeReplaceHost(rows.map { DataCoreReplaceSpace(id: $0.id, profile: $0.profile,
                                                               agent: $0.iconName == "emoji:1F916") })
    }

    /// Joins with the account's code up to the method page.
    @MainActor
    private func methodPage(_ flow: DataCoreSetupFlow, code: String) async throws -> DataCoreReplaceOffer {
        await flow.start()
        await flow.begin()
        flow.noticeAccepted()
        flow.chooseRecoveryCode()
        await flow.join(code)
        guard case .method(let offer) = flow.page else {
            throw NSError(domain: "replace", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(flow.page)"])
        }
        return offer
    }

    @MainActor
    func testTheReplaceRunsToItsEndAndTheCoreDeletesTheProfileThroughTheExecutor() async throws {
        let code = try await account()
        let accountProfiles = FakeKeyService.profileIDs
        let key = Curve25519.KeyAgreement.PrivateKey()
        let device = try await secondDevice(key: key)
        let host = try await host(device.session)
        let record = DataCoreReplaceRecord(fileURL: device.directory.appendingPathComponent("core/pairing-replace.json"))
        let flow = DataCoreSetupFlow(works: device.session, deviceName: "Second Mac",
                                     replace: DataCoreReplaceContext(host: host, record: record))
        let offer = try await methodPage(flow, code: code)
        XCTAssertEqual(offer.plan.admission, .replaceable)
        XCTAssertEqual(offer.plan.removedProfiles, ["Profile 5"])
        XCTAssertEqual(offer.removedNames, ["Scratch"])
        XCTAssertTrue(offer.plan.device.holdsData)
        XCTAssertEqual(offer.plan.account.profiles, 2)
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(flow.page, .done, "\(FakeKeyService.requests)")
        // The core deleted the native Profile through the executor; the app's
        // flow has no deletion of its own.
        XCTAssertEqual(device.fake.calls.filter { $0 == "delete" }.count, 1)
        XCTAssertNil(device.fake.names["Profile 5"])
        // The windows of the Spaces that went were taken off; the default
        // Space's and the kept agent Space's were not.
        let going = (host.list ?? []).filter { $0.id != "default-space" && (!$0.agent || $0.profile == "Profile 5") }
        XCTAssertEqual(going.count, 3)
        XCTAssertEqual(Set(host.takenOff), Set(going.map(\.id)))
        // The store: one fresh default Space with the defaults, the agent
        // Space of the Profile that stays, nothing of the old Spaces.
        let spaces = try await device.session.refresh(.spaces).spaces
        let byName = Dictionary(uniqueKeysWithValues: spaces.spaces.map { ($0.name, $0) })
        XCTAssertEqual(Set(spaces.spaces.map(\.name)), ["Default", "R1"], "\(spaces.spaces)")
        XCTAssertEqual(byName["Default"]?.id, "default-space")
        XCTAssertEqual(byName["Default"]?.colorHex, "#3A6FF8")
        XCTAssertEqual(byName["Default"]?.profile, "Default")
        XCTAssertEqual(byName["R1"]?.profile, "Default")
        let profiles = try await device.session.refresh(.profiles).profiles.profiles
        XCTAssertFalse(profiles.contains { $0.id == "Profile 5" })
        // The pairing after it: the account's "Work" made here, nothing
        // registered anew at the service, the record gone.
        XCTAssertTrue(device.fake.names.values.contains("Work"), "\(device.fake.names)")
        XCTAssertEqual(FakeKeyService.profileIDs, accountProfiles)
        XCTAssertNil(try record.read())
        await device.close()
    }

    @MainActor
    func testADeclinedDeletionLeavesProfilesThatRemainAndARelaunchResumesTheSameWork() async throws {
        let code = try await account()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let device = try await secondDevice(key: key)
        let host = try await host(device.session)
        let recordURL = device.directory.appendingPathComponent("core/pairing-replace.json")
        let record = DataCoreReplaceRecord(fileURL: recordURL)
        let flow = DataCoreSetupFlow(works: device.session, deviceName: "Second Mac",
                                     replace: DataCoreReplaceContext(host: host, record: record))
        _ = try await methodPage(flow, code: code)
        device.fake.deleteFails = true
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(flow.page, .replaceRetry)
        let kept = try XCTUnwrap(try record.read())
        XCTAssertFalse(kept.replaced)
        // The data is replaced; the native Profile stays and the store does
        // not take it in.
        XCTAssertNotNil(device.fake.names["Profile 5"])
        let held = try await device.session.refresh(.profiles).profiles.profiles
        XCTAssertFalse(held.contains { $0.id == "Profile 5" }, "\(held)")
        let spaces = try await device.session.refresh(.spaces).spaces.spaces
        XCTAssertEqual(Set(spaces.map(\.name)), ["Default", "R1"], "\(spaces)")
        // The user's Try again while Chromium still declines: the same page.
        await flow.retryReplace()
        XCTAssertEqual(flow.page, .replaceRetry)
        XCTAssertEqual(try record.read(), kept)

        // A relaunch: the same store and records, a new mount. The mount
        // sends the same work again; the deletion goes through now.
        await device.close(keepingFiles: true)
        device.fake.deleteFails = false
        let again = try await SyncDevice(names: [], key: key, reopening: device)
        let relaunched = DataCoreReplaceRecord(fileURL: recordURL)
        let profilesBefore = try await again.session.refresh(.profiles).profiles.profiles
        XCTAssertFalse(profilesBefore.contains { $0.id == "Profile 5" }, "a remount took it in: \(profilesBefore)")
        let resumed = await DataCoreReplaceWork.resume(works: again.session, record: relaunched)
        XCTAssertEqual(resumed, .replaced)
        XCTAssertEqual(try relaunched.read(), .init(operation: kept.operation, profiles: kept.profiles, replaced: true))
        XCTAssertNil(again.fake.names["Profile 5"])
        // The flow of the new mount pairs with the replace's choices.
        let setup = DataCoreSetupFlow(works: again.session, deviceName: "Second Mac",
                                      replace: DataCoreReplaceContext(host: host, record: relaunched))
        await setup.start()
        XCTAssertEqual(setup.page, .done, "\(FakeKeyService.requests)")
        XCTAssertNil(try relaunched.read())
        await again.close()
    }

    @MainActor
    func testAProfileMadeAnewUnderTheIDIsNotDeleted() async throws {
        let code = try await account()
        let device = try await secondDevice(key: Curve25519.KeyAgreement.PrivateKey())
        let host = try await host(device.session)
        let record = DataCoreReplaceRecord(fileURL: device.directory.appendingPathComponent("core/pairing-replace.json"))
        let flow = DataCoreSetupFlow(works: device.session, deviceName: "Second Mac",
                                     replace: DataCoreReplaceContext(host: host, record: record))
        _ = try await methodPage(flow, code: code)
        // Between the core's observation and its deletion another physical
        // Profile takes the ID.
        device.fake.renew("Profile 5", beforeIdentityRead: 2)
        flow.chooseAccountData()
        await flow.confirmReplace()
        XCTAssertEqual(flow.page, .replaceRetry)
        XCTAssertFalse(device.fake.calls.contains("delete"))
        // The next work observes the other Profile and ends without deleting it.
        let ended = await DataCoreReplaceWork.resume(works: device.session, record: record)
        XCTAssertEqual(ended, .replaced)
        XCTAssertFalse(device.fake.calls.contains("delete"))
        XCTAssertNotNil(device.fake.names["Profile 5"])
        let profiles = try await device.session.refresh(.profiles).profiles.profiles
        XCTAssertFalse(profiles.contains { $0.id == "Profile 5" }, "\(profiles)")
        await device.close()
    }
}
