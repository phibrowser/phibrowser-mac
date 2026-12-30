// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Answers the session's questions about the device's Profiles from `device`.
func answerProfiles(of device: FakeProfiles, in session: AccountSession, record: URL) {
    let effects = DataCoreEffects(
        answers: session, endpoint: endpoint(),
        transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
        deviceKeys: MemoryDeviceKeys(key: nil),
        streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
        profiles: DataCoreProfiles(record: DataCoreProfileRecord(fileURL: record), bridge: device,
                                   store: session.mounted.store))
    session.onEffect { effects.handle($0) }
}

/// A synthetic set of native Profiles: each Profile is a real directory in a
/// temporary directory, so that its identity is a real file identity. A
/// call can stop for good before or after it acts, as a process that ends
/// there does.
final class FakeProfiles: DataCoreProfileBridge, @unchecked Sendable {
    enum Stop: Equatable {
        case before(String)
        case after(String)
    }

    let root: URL
    private let lock = NSLock()
    private var listed: [DataCoreNativeProfile] = []
    private var next = 1
    /// Every basename that a Profile had, as Chromium's counter remembers.
    private var used: Set<String> = []
    private var stopsAt: [Stop] = []
    private var _halted: [Stop] = []
    private var stopped: [CheckedContinuation<Void, Never>] = []
    private var _calls: [String] = []
    var readable = true
    /// The account of the mount is the one whose data the app uses.
    var current = true
    var importingProfiles: Set<String> = []
    /// Chromium's creation fails: no Profile is made.
    var createFails = false
    /// The list cannot be read once the next creation made its Profile.
    var unreadableAfterCreate = false
    /// A rename to a name that another Profile has is refused, as
    /// `ProfileManager.renameProfile` does.
    var refusesTakenNames = false
    /// A deletion leaves the Profile's directory, as Chromium removes it
    /// later (and never, when the mark in `Local State` was lost).
    var deleteKeepsDirectory = false
    /// Chromium does not delete: the Profile stays and the call answers false.
    var deleteFails = false
    /// Before the n-th read of a basename's identity from now on, a Profile is
    /// made anew under that basename (a new directory, a new identity).
    private var renewAt: [String: Int] = [:]
    func renew(_ id: String, beforeIdentityRead count: Int) { lock.withLock { renewAt[id] = count } }

    init(names: [(String, String)]) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-profiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (id, name) in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(id), withIntermediateDirectories: true)
            listed.append(DataCoreNativeProfile(id: id, name: name))
            used.insert(id)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var calls: [String] { lock.withLock { _calls } }
    /// The points where a call stopped.
    var halted: [Stop] { lock.withLock { _halted } }
    var names: [String: String] {
        lock.withLock { Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0.name) }) }
    }

    /// The next call of this kind (`create`, `rename`, `delete`) stops
    /// there.
    func stops(_ point: Stop) { lock.withLock { stopsAt.append(point) } }

    /// A Profile made outside the executors under a basename.
    func make(_ id: String, _ name: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(id), withIntermediateDirectories: true)
        lock.withLock { listed.append(DataCoreNativeProfile(id: id, name: name)) }
    }

    /// Chromium lists a Profile again under the directory that it has, as
    /// after a deletion whose mark in `Local State` was lost.
    func relist(_ id: String, _ name: String) {
        lock.withLock { listed.append(DataCoreNativeProfile(id: id, name: name)) }
    }

    /// A Profile removed outside the executors.
    func remove(_ id: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(id))
        lock.withLock { listed.removeAll { $0.id == id } }
    }

    private func checkpoint(_ point: Stop) async {
        let halt = lock.withLock { () -> Bool in
            guard let index = stopsAt.firstIndex(of: point) else { return false }
            stopsAt.remove(at: index)
            return true
        }
        guard halt else { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                stopped.append(continuation)
                _halted.append(point)
            }
        }
    }

    /// Lets every stopped call go on, after the test no longer looks.
    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { stopped = [] }
            return stopped
        }
        waiting.forEach { $0.resume() }
    }

    /// The Profiles that the app's rule keeps on this device only: the
    /// bridge lists them with the device-only mark, as the app's bridge does
    /// (`DataCoreChromiumProfiles.native`).
    var deviceOnlyProfiles: Set<String> = []

    func profiles() async -> [DataCoreNativeProfile]? {
        lock.withLock { () -> [DataCoreNativeProfile]? in
            guard readable else { return nil }
            return listed.map {
                DataCoreNativeProfile(id: $0.id, name: $0.name, deviceOnly: deviceOnlyProfiles.contains($0.id))
            }
        }
    }

    func identity(of basename: String) async -> DataCoreDirectoryIdentity? {
        let renew = lock.withLock { () -> Bool in
            guard let left = renewAt[basename] else { return false }
            if left <= 1 {
                renewAt[basename] = nil
                return true
            }
            renewAt[basename] = left - 1
            return false
        }
        if renew {
            let directory = root.appendingPathComponent(basename, isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try? await Task.sleep(for: .milliseconds(5))
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return DataCoreDirectoryIdentity.read(root.appendingPathComponent(basename, isDirectory: true))
    }

    /// Profiles in which an agent works.
    var agentProfiles: Set<String> = []

    func isCurrent() async -> Bool { lock.withLock { current } }

    func agent(_ basename: String) async -> Bool? {
        lock.withLock { agentProfiles.contains(basename) }
    }

    func importing(_ basename: String) async -> Bool? {
        lock.withLock { importingProfiles.contains(basename) }
    }

    func create(name: String) async -> String? {
        lock.withLock { _calls.append("create") }
        await checkpoint(.before("create"))
        if lock.withLock({ createFails }) { return nil }
        defer {
            lock.withLock {
                if unreadableAfterCreate {
                    unreadableAfterCreate = false
                    readable = false
                }
            }
        }
        // As Chromium's counter: the next number that names no Profile.
        let id = lock.withLock { () -> String in
            while used.contains("Profile \(next)") { next += 1 }
            used.insert("Profile \(next)")
            defer { next += 1 }
            return "Profile \(next)"
        }
        try? FileManager.default.createDirectory(at: root.appendingPathComponent(id), withIntermediateDirectories: true)
        lock.withLock { listed.append(DataCoreNativeProfile(id: id, name: name)) }
        await checkpoint(.after("create"))
        return id
    }

    func rename(_ basename: String, to name: String) async -> Bool {
        lock.withLock { _calls.append("rename") }
        await checkpoint(.before("rename"))
        let found = lock.withLock { () -> Bool in
            guard let index = listed.firstIndex(where: { $0.id == basename }) else { return false }
            if refusesTakenNames, DataCoreProfileNames.taken(name, in: listed, excluding: basename) { return false }
            listed[index] = DataCoreNativeProfile(id: basename, name: name)
            return true
        }
        await checkpoint(.after("rename"))
        return found
    }

    func delete(_ basename: String) async -> Bool {
        lock.withLock { _calls.append("delete") }
        await checkpoint(.before("delete"))
        if lock.withLock({ deleteFails }) { return false }
        if !lock.withLock({ deleteKeepsDirectory }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(basename))
        }
        lock.withLock { listed.removeAll { $0.id == basename } }
        await checkpoint(.after("delete"))
        return true
    }
}

let storeA = Data(repeating: 0xA1, count: 16)
let storeB = Data(repeating: 0xB2, count: 16)

func operation(_ byte: UInt8) -> Data { Data(repeating: byte, count: 16) }

/// One process run of the app: a record object on the file, with its run.
func profilesRun(_ fake: FakeProfiles, file: URL, store: Data = storeA,
                 log: @escaping @Sendable (String) -> Void = { _ in }) -> DataCoreProfiles {
    DataCoreProfiles(record: DataCoreProfileRecord(fileURL: file, log: log), bridge: fake, store: store)
}

func effect(_ fill: (inout Phi_Host_V1_Effect) -> Void) -> Phi_Host_V1_Effect {
    var effect = Phi_Host_V1_Effect()
    effect.token = token(serial: 40)
    fill(&effect)
    return effect
}

func observeEffect(_ profile: String) -> Phi_Host_V1_Effect {
    effect { $0.observeProfile.profile = profile }
}

func create(_ op: UInt8, _ name: String, lookup: Bool = false) -> Phi_Host_V1_Effect {
    effect {
        $0.createProfile.creation = operation(op)
        $0.createProfile.name = name
        $0.createProfile.lookup = lookup
    }
}

func rename(_ op: UInt8, _ profile: String, _ name: String, lookup: Bool = false,
            incarnation: Data = Data()) -> Phi_Host_V1_Effect {
    effect {
        $0.renameProfile.operation = operation(op)
        $0.renameProfile.profile = profile
        $0.renameProfile.name = name
        $0.renameProfile.lookup = lookup
        $0.renameProfile.incarnation = incarnation
    }
}

func delete(_ op: UInt8, _ profile: String, incarnation: Data, lookup: Bool = false) -> Phi_Host_V1_Effect {
    effect {
        $0.deleteProfile.operation = operation(op)
        $0.deleteProfile.profile = profile
        $0.deleteProfile.incarnation = incarnation
        $0.deleteProfile.lookup = lookup
    }
}

/// The incarnation of a present Profile.
func incarnation(_ completion: Phi_Host_V1_EffectCompletion, file: StaticString = #filePath,
                 line: UInt = #line) -> Data {
    guard case .present(let present)? = completion.profileObserved.kind else {
        XCTFail("not present: \(completion)", file: file, line: line)
        return Data()
    }
    return present.incarnation
}

final class ProfileTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent(DataCoreProfileRecord.fileName) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-record-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testTheListAndTheNameRules() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let run = profilesRun(fake, file: file)
        var listed = await run.answer(effect { $0.observeProfiles = Phi_Host_V1_Empty() })
        XCTAssertEqual(listed.profiles.observed.profiles.map(\.id), ["Default", "Profile 1"])
        XCTAssertEqual(listed.profiles.observed.profiles.map(\.name), ["Person 1", "Work"])
        // A creation refuses an empty name, a name that another Profile has
        // (trimmed, in any case) and a reserved name; the rename of a
        // Profile does not count its own name.
        var checked = await run.answer(effect {
            $0.checkProfileNames.candidates = ["  ", " work ", "Play", "Desk", "Person 1"]
            $0.checkProfileNames.reserved = ["desk"]
        })
        XCTAssertEqual(checked.profileNames.checked.refused, ["  ", " work ", "Desk", "Person 1"])
        checked = await run.answer(effect {
            $0.checkProfileNames.candidates = ["WORK", "Person 1"]
            $0.checkProfileNames.excluding = "Profile 1"
        })
        XCTAssertEqual(checked.profileNames.checked.refused, ["Person 1"])
        let compared = await run.answer(effect {
            $0.compareProfileNames.name = "work"
            $0.compareProfileNames.names = ["Work", " WORK ", "Play"]
        })
        XCTAssertEqual(compared.profileNamesCompared.compared.same, ["Work", " WORK "])
        // A list that cannot be read is no list.
        fake.readable = false
        listed = await run.answer(effect { $0.observeProfiles = Phi_Host_V1_Empty() })
        XCTAssertEqual(listed.profiles.kind, .unavailable(Phi_Host_V1_Empty()))
        checked = await run.answer(effect { $0.checkProfileNames.candidates = ["Play"] })
        XCTAssertEqual(checked.profileNames.kind, .unavailable(Phi_Host_V1_Empty()))
    }

    /// The device-only mark (core ABI 1.63): the app's rule never marks
    /// `Default` and asks the app's agent rule for every other Profile, and
    /// every list that the executors answer carries each Profile's mark as
    /// the bridge gives it, at each answer anew.
    func testEveryListCarriesTheDeviceOnlyMarkAndDefaultIsNeverMarked() async throws {
        var asked: [String] = []
        XCTAssertFalse(DataCoreNativeProfile.isDeviceOnly(id: "Default", name: "Helper") { _, _ in true })
        XCTAssertTrue(DataCoreNativeProfile.isDeviceOnly(id: "Profile 2", name: "Helper") { id, name in
            asked.append("\(id)|\(name)")
            return true
        })
        XCTAssertFalse(DataCoreNativeProfile.isDeviceOnly(id: "Profile 1", name: "Work") { _, _ in false })
        XCTAssertEqual(asked, ["Profile 2|Helper"])
        let entry = DataCoreNativeProfile(id: "Profile 2", name: "Helper", deviceOnly: true).message
        XCTAssertEqual([entry.id, entry.name], ["Profile 2", "Helper"])
        XCTAssertTrue(entry.deviceOnly)
        XCTAssertFalse(DataCoreNativeProfile(id: "Profile 1", name: "Work").message.deviceOnly)

        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work"), ("Profile 2", "Helper")])
        fake.deviceOnlyProfiles = ["Profile 2"]
        let run = profilesRun(fake, file: file)
        func marks(_ list: [Phi_Host_V1_NativeProfile]) -> [String: Bool] {
            Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.deviceOnly) })
        }
        let marked = ["Default": false, "Profile 1": false, "Profile 2": true]
        let observe = effect { $0.observeProfiles = Phi_Host_V1_Empty() }
        let observed = await run.answer(observe)
        XCTAssertEqual(observed.token, observe.token)
        XCTAssertEqual(observed.profiles.observed.profiles.map(\.id), ["Default", "Profile 1", "Profile 2"])
        XCTAssertEqual(observed.profiles.observed.profiles.map(\.name), ["Person 1", "Work", "Helper"])
        XCTAssertEqual(marks(observed.profiles.observed.profiles), marked)
        // The name checks: the marks, and a device-only Profile's name is
        // still taken on this device.
        let checked = await run.answer(effect { $0.checkProfileNames.candidates = ["helper", "Play"] })
        XCTAssertEqual(marks(checked.profileNames.checked.profiles), marked)
        XCTAssertEqual(checked.profileNames.checked.refused, ["helper"])
        let compared = await run.answer(effect {
            $0.compareProfileNames.name = "work"
            $0.compareProfileNames.names = ["Work", "Helper"]
        })
        XCTAssertEqual(marks(compared.profileNamesCompared.compared.profiles), marked)
        XCTAssertEqual(compared.profileNamesCompared.compared.same, ["Work"])
        // The rule's answer is read at each list: a Profile that it no longer
        // marks is listed as an ordinary one.
        fake.deviceOnlyProfiles = []
        let again = await run.answer(observe)
        XCTAssertEqual(marks(again.profiles.observed.profiles),
                       ["Default": false, "Profile 1": false, "Profile 2": false])
    }

    func testACreationIsKeptAndAnsweredAfterARestart() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let run = profilesRun(fake, file: file)
        let made = await run.answer(create(1, " Work "))
        guard case .created(let created)? = made.profileCreation.kind else { return XCTFail("\(made)") }
        XCTAssertEqual(created.profile, "Profile 1")
        XCTAssertEqual(created.incarnation.count, 32)
        XCTAssertEqual(fake.names["Profile 1"], "Work")
        // The same creation again, and its lookup, answer from the record
        // and make nothing.
        let again = await run.answer(create(1, "Work"))
        XCTAssertEqual(again.profileCreation.created, created)
        XCTAssertEqual(fake.calls, ["create"])
        // A lookup of a creation that never ran keeps that it never will.
        let answer1 = await run.answer(create(2, "Play", lookup: true)).profileCreation.kind
        XCTAssertEqual(answer1, .notCreated(Phi_Host_V1_Empty()))
        let answer2 = await run.answer(create(2, "Play")).profileCreation.kind
        XCTAssertEqual(answer2, .notCreated(Phi_Host_V1_Empty()))
        // A name that another Profile has makes nothing.
        let answer3 = await run.answer(create(3, "work")).profileCreation.kind
        XCTAssertEqual(answer3, .notCreated(Phi_Host_V1_Empty()))
        XCTAssertEqual(fake.calls, ["create"])
        // A new process run reads the record and answers the same.
        let restarted = profilesRun(fake, file: file)
        let answer4 = await restarted.answer(create(1, "Work", lookup: true)).profileCreation.created
        XCTAssertEqual(answer4, created)
        // The Profile goes; the record proves it.
        try fake.remove("Profile 1")
        let gone = await restarted.answer(create(1, "Work", lookup: true))
        XCTAssertEqual(gone.profileCreation.gone, created)
    }

    func testRenamesBoundAndUnboundAndTheirLookups() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Play")])
        let run = profilesRun(fake, file: file)
        let own = incarnation(await run.answer(observeEffect("Default")))
        // The user's rename, bound to the physical Profile.
        let bound = await run.answer(rename(1, "Default", "Home", incarnation: own))
        XCTAssertEqual(bound.profileRenamed.renamed.profile, "Default")
        XCTAssertEqual(bound.profileRenamed.renamed.name, "Home")
        // A round's rename to a name that another Profile has: a suffix.
        let unbound = await run.answer(rename(2, "Profile 1", "home"))
        XCTAssertEqual(unbound.profileRenamed.renamed.name, "home (2)")
        XCTAssertEqual(fake.names, ["Default": "Home", "Profile 1": "home (2)"])
        // Lookups answer from the record and rename nothing.
        let answer5 = await run.answer(rename(1, "Default", "Home", lookup: true)).profileRenamed.renamed.name
        XCTAssertEqual(answer5, "Home")
        let answer6 = await run.answer(rename(2, "Profile 1", "home")).profileRenamed.renamed.name
        XCTAssertEqual(answer6, "home (2)")
        // A lookup of a rename that never ran keeps that it never will.
        let answer7 = await run.answer(rename(3, "Default", "Desk", lookup: true)).profileRenamed.kind
        XCTAssertEqual(answer7, .notRenamed(Phi_Host_V1_Empty()))
        let answer8 = await run.answer(rename(3, "Default", "Desk")).profileRenamed.kind
        XCTAssertEqual(answer8, .notRenamed(Phi_Host_V1_Empty()))
        // An incarnation of another length is malformed: nothing is renamed.
        let answer9 = await run.answer(rename(4, "Default", "Desk", incarnation: Data([1, 2]))).profileRenamed.kind
        XCTAssertEqual(answer9, .notRenamed(Phi_Host_V1_Empty()))
        XCTAssertEqual(fake.calls, ["rename", "rename"])
    }

    func testAProfileMadeAgainUnderItsBasenameIsAnotherPhysicalProfile() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let run = profilesRun(fake, file: file)
        let old = incarnation(await run.answer(observeEffect("Profile 1")))
        try fake.remove("Profile 1")
        try fake.make("Profile 1", "Work")
        let new = incarnation(await run.answer(observeEffect("Profile 1")))
        XCTAssertNotEqual(new, old)
        // The bound rename and the deletion of the old physical Profile run
        // on nothing.
        let answer10 = await run.answer(rename(1, "Profile 1", "Desk", incarnation: old)).profileRenamed.kind
        XCTAssertEqual(answer10, .notRenamed(Phi_Host_V1_Empty()))
        let answer11 = await run.answer(delete(2, "Profile 1", incarnation: old)).profileDeleted.outcome
        XCTAssertEqual(answer11, .notDeleted)
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(fake.names["Profile 1"], "Work")
        // The new one is renamed under its own incarnation.
        let answer12 = await run.answer(rename(3, "Profile 1", "Desk", incarnation: new)).profileRenamed.renamed.name
        XCTAssertEqual(answer12,
                       "Desk")
    }

    func testAbsentOnlyWithTheRecordsProofAndImportingIsTold() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        fake.importingProfiles = ["Profile 1"]
        let run = profilesRun(fake, file: file)
        // A Profile that the record never knew is not "absent".
        let answer13 = await run.answer(observeEffect("Profile 9")).profileObserved.kind
        XCTAssertEqual(answer13, .unavailable(Phi_Host_V1_Empty()))
        let seen = await run.answer(observeEffect("Profile 1"))
        XCTAssertTrue(seen.profileObserved.present.importing)
        let kept = incarnation(seen)
        try fake.remove("Profile 1")
        let absent = await run.answer(observeEffect("Profile 1"))
        XCTAssertEqual(absent.profileObserved.absent.profile, "Profile 1")
        XCTAssertEqual(absent.profileObserved.absent.incarnation, kept)
        // A new process run keeps the proof.
        let restarted = profilesRun(fake, file: file)
        let answer14 = await restarted.answer(observeEffect("Profile 1")).profileObserved.absent.incarnation
        XCTAssertEqual(answer14, kept)
        fake.readable = false
        let answer15 = await restarted.answer(observeEffect("Default")).profileObserved.kind
        XCTAssertEqual(answer15, .unavailable(Phi_Host_V1_Empty()))
    }

    /// An effect that a mount queued acts on no native Profile once the app
    /// uses another account's data: nothing is made, renamed or deleted and
    /// no intent is kept, so the lookup of each says that it never ran; what
    /// the record already holds is still answered.
    func testAnEffectOfAMountThatIsNoLongerCurrentActsOnNoNativeProfile() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let run = profilesRun(fake, file: file)
        let work = incarnation(await run.answer(observeEffect("Profile 1")))
        let before = await run.answer(create(1, "Desk")).profileCreation.created
        XCTAssertEqual(before.profile, "Profile 2")
        fake.current = false
        let made = await run.answer(create(2, "Play")).profileCreation.kind
        XCTAssertEqual(made, .unresolved(Phi_Host_V1_Empty()))
        let renamed = await run.answer(rename(3, "Profile 1", "Home", incarnation: work)).profileRenamed.kind
        XCTAssertEqual(renamed, .unresolved(Phi_Host_V1_Empty()))
        let deleted = await run.answer(delete(4, "Profile 1", incarnation: work)).profileDeleted.outcome
        XCTAssertEqual(deleted, .unknown)
        XCTAssertEqual(fake.calls, ["create"])
        XCTAssertEqual(fake.names, ["Default": "Person 1", "Profile 1": "Work", "Profile 2": "Desk"])
        // A creation that the record holds is answered as before.
        let known = await run.answer(create(1, "Desk")).profileCreation.created
        XCTAssertEqual(known, before)
        // None of the three left an intent: each lookup says that it never ran.
        let lookup1 = await run.answer(create(2, "Play", lookup: true)).profileCreation.kind
        XCTAssertEqual(lookup1, .notCreated(Phi_Host_V1_Empty()))
        let lookup2 = await run.answer(rename(3, "Profile 1", "Home", lookup: true, incarnation: work)).profileRenamed.kind
        XCTAssertEqual(lookup2, .notRenamed(Phi_Host_V1_Empty()))
        let lookup3 = await run.answer(delete(4, "Profile 1", incarnation: work, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(lookup3, .notDeleted)
        XCTAssertEqual(fake.calls, ["create"])
    }

    func testADeletionAskedTwiceDeletesOnceAndTheDefaultProfileIsNeverDeleted() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let run = profilesRun(fake, file: file)
        let profile = incarnation(await run.answer(observeEffect("Profile 1")))
        let answer16 = await run.answer(delete(1, "Profile 1", incarnation: profile)).profileDeleted.outcome
        XCTAssertEqual(answer16, .deleted)
        let answer17 = await run.answer(delete(1, "Profile 1", incarnation: profile)).profileDeleted.outcome
        XCTAssertEqual(answer17, .deleted)
        let answer18 = await run.answer(delete(1, "Profile 1", incarnation: profile, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(answer18,
                       .deleted)
        XCTAssertEqual(fake.calls, ["delete"])
        let answer19 = await run.answer(observeEffect("Profile 1")).profileObserved.absent.incarnation
        XCTAssertEqual(answer19, profile)
        let own = incarnation(await run.answer(observeEffect("Default")))
        let answer20 = await run.answer(delete(2, "Default", incarnation: own)).profileDeleted.outcome
        XCTAssertEqual(answer20, .notDeleted)
        XCTAssertEqual(fake.calls, ["delete"])
        XCTAssertEqual(fake.names["Default"], "Person 1")
        // A lookup of a deletion that never ran keeps that it never will.
        let answer21 = await run.answer(delete(3, "Default", incarnation: own, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(answer21,
                       .notDeleted)
    }

    func testARunThatEndsBetweenTheIntentAndTheCallSettlesNothingRan() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work"), ("Profile 2", "Desk")])
        let run = profilesRun(fake, file: file)
        let work = incarnation(await run.answer(observeEffect("Profile 1")))
        let desk = incarnation(await run.answer(observeEffect("Profile 2")))
        for (point, effect) in [("rename", rename(1, "Profile 1", "Play", incarnation: work)),
                                ("delete", delete(2, "Profile 2", incarnation: desk)),
                                ("create", create(3, "New"))] {
            fake.stops(.before(point))
            _ = Task { await run.answer(effect) }
            await eventually { fake.halted.contains(.before(point)) }
        }
        let answer22 = await run.answer(rename(1, "Profile 1", "Play", lookup: true)).profileRenamed.kind
        XCTAssertEqual(answer22, .unresolved(Phi_Host_V1_Empty()))
        let answer23 = await run.answer(delete(2, "Profile 2", incarnation: desk, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(answer23,
                       .unknown)
        let answer24 = await run.answer(create(3, "New", lookup: true)).profileCreation.kind
        XCTAssertEqual(answer24, .unresolved(Phi_Host_V1_Empty()))
        // While the calls have not returned, this run cannot say (above).
        // The process ends there; the next one settles what can be seen.
        let next = profilesRun(fake, file: file)
        let answer25 = await next.answer(rename(1, "Profile 1", "Play", lookup: true)).profileRenamed.kind
        XCTAssertEqual(answer25, .notRenamed(Phi_Host_V1_Empty()))
        let answer26 = await next.answer(delete(2, "Profile 2", incarnation: desk, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(answer26,
                       .notDeleted)
        // Chromium would choose the basename of a creation: nothing ties one.
        let answer27 = await next.answer(create(3, "New", lookup: true)).profileCreation.kind
        XCTAssertEqual(answer27, .unresolved(Phi_Host_V1_Empty()))
        // The settlements are kept: a third run answers them from the record.
        let third = profilesRun(fake, file: file)
        let answer28 = await third.answer(rename(1, "Profile 1", "Play")).profileRenamed.kind
        XCTAssertEqual(answer28, .notRenamed(Phi_Host_V1_Empty()))
        let answer29 = await third.answer(delete(2, "Profile 2", incarnation: desk)).profileDeleted.outcome
        XCTAssertEqual(answer29, .notDeleted)
        XCTAssertEqual(fake.names["Profile 1"], "Work")
        fake.release()
    }

    func testARunThatEndsBetweenTheCallAndTheOutcomeSettlesWhatRan() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work"), ("Profile 2", "Desk")])
        let run = profilesRun(fake, file: file)
        let work = incarnation(await run.answer(observeEffect("Profile 1")))
        let desk = incarnation(await run.answer(observeEffect("Profile 2")))
        for (point, effect) in [("rename", rename(1, "Profile 1", "Play", incarnation: work)),
                                ("delete", delete(2, "Profile 2", incarnation: desk)),
                                ("create", create(3, "New"))] {
            fake.stops(.after(point))
            _ = Task { await run.answer(effect) }
            await eventually { fake.halted.contains(.after(point)) }
        }
        XCTAssertNotNil(fake.names["Profile 3"])
        let next = profilesRun(fake, file: file)
        let renamed = await next.answer(rename(1, "Profile 1", "Play", lookup: true))
        XCTAssertEqual(renamed.profileRenamed.renamed.name, "Play")
        let answer30 = await next.answer(delete(2, "Profile 2", incarnation: desk, lookup: true)).profileDeleted.outcome
        XCTAssertEqual(answer30,
                       .deleted)
        // The creation made "Profile 3", and nothing recorded it.
        let answer31 = await next.answer(create(3, "New", lookup: true)).profileCreation.kind
        XCTAssertEqual(answer31, .unresolved(Phi_Host_V1_Empty()))
        let third = profilesRun(fake, file: file)
        let answer32 = await third.answer(rename(1, "Profile 1", "Play")).profileRenamed.renamed.name
        XCTAssertEqual(answer32, "Play")
        let answer33 = await third.answer(delete(2, "Profile 2", incarnation: desk)).profileDeleted.outcome
        XCTAssertEqual(answer33, .deleted)
        XCTAssertEqual(fake.calls, ["rename", "delete", "create"])
        fake.release()
    }

    func testAnUnreadableRecordIsLeftAsItIsAndEveryAnswerCannotTell() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let garbage = Data("not a record".utf8)
        try garbage.write(to: file)
        let logged = LockedLines()
        let run = profilesRun(fake, file: file, log: { logged.append($0) })
        let answer34 = await run.answer(observeEffect("Default")).profileObserved.kind
        XCTAssertEqual(answer34, .unavailable(Phi_Host_V1_Empty()))
        let answer35 = await run.answer(create(1, "New")).profileCreation.kind
        XCTAssertEqual(answer35, .unresolved(Phi_Host_V1_Empty()))
        let answer36 = await run.answer(rename(2, "Profile 1", "Play")).profileRenamed.kind
        XCTAssertEqual(answer36, .unresolved(Phi_Host_V1_Empty()))
        let answer37 = await run.answer(delete(3, "Profile 1", incarnation: Data(repeating: 1, count: 32)))
            .profileDeleted.outcome
        XCTAssertEqual(answer37, .unknown)
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(try Data(contentsOf: file), garbage)
        XCTAssertEqual(logged.lines.count, 1)
        XCTAssertFalse(logged.lines.joined().contains("not a record"))
        // A record of another format is not read either.
        try Data(#"{"version":2,"profiles":[],"works":[]}"#.utf8).write(to: file)
        let other = profilesRun(fake, file: file)
        let answer38 = await other.answer(observeEffect("Default")).profileObserved.kind
        XCTAssertEqual(answer38, .unavailable(Phi_Host_V1_Empty()))
    }

    func testTwoAccountsShareTheRecordWithoutColliding() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let record = DataCoreProfileRecord(fileURL: file)
        let first = DataCoreProfiles(record: record, bridge: fake, store: storeA)
        let second = DataCoreProfiles(record: record, bridge: fake, store: storeB)
        // One physical Profile has one incarnation for both.
        let seenFirst = incarnation(await first.answer(observeEffect("Profile 1")))
        let seenSecond = incarnation(await second.answer(observeEffect("Profile 1")))
        XCTAssertEqual(seenFirst, seenSecond)
        // One operation of each store names its own work.
        let answer39 = await first.answer(rename(7, "Profile 1", "Desk")).profileRenamed.renamed.name
        XCTAssertEqual(answer39, "Desk")
        let answer40 = await second.answer(rename(7, "Profile 1", "Desk", lookup: true)).profileRenamed.kind
        XCTAssertEqual(answer40, .notRenamed(Phi_Host_V1_Empty()))
        let answer41 = await first.answer(rename(7, "Profile 1", "Desk", lookup: true)).profileRenamed.renamed.name
        XCTAssertEqual(answer41, "Desk")
    }

    func testTheEffectsRouteTheProfileEffects() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let answers = FakeAnswers()
        let effects = DataCoreEffects(answers: answers, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      profiles: profilesRun(fake, file: file))
        effects.handle(observeEffect("Default"))
        await eventually { answers.completions.count == 1 }
        XCTAssertEqual(answers.completions.first?.profileObserved.present.profile, "Default")
        // The Space effects stay declined.
        var space = Phi_Host_V1_Effect()
        space.token = token()
        space.observeSpace.space = "s"
        effects.handle(space)
        await eventually { answers.completions.count == 2 }
        XCTAssertEqual(answers.completions.last, space.declined())
        effects.closeStreams()
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func append(_ line: String) { lock.withLock { _lines.append(line) } }
    func removeAll() { lock.withLock { _lines.removeAll() } }
}

/// A real session of the core on a temporary store makes and renames a
/// Profile through the executors and the fake Profiles.
final class ProfileSessionTests: XCTestCase {
    /// The host's capture of the ordinary settings for the first rows.
    private static func capturedPreferences() -> [Phi_Host_V1_EditSetting] {
        func captured(_ key: Phi_Host_V1_SettingKey,
                      _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
            var setting = Phi_Host_V1_EditSetting()
            setting.key = key
            fill(&setting)
            return setting
        }
        return [
            captured(.openNewTabPageOnCmdT) { $0.boolean = true },
            captured(.alwaysShowURLPath) { $0.boolean = false },
            captured(.alwaysShowBookmarkBar) { $0.boolean = false },
            captured(.showBookmarkBarOnNewTabPage) { $0.boolean = true },
            captured(.suppressCloseIncognitoSpaceWarning) { $0.boolean = false },
            captured(.layoutMode) { $0.text = "balanced" },
            captured(.autoPictureInPictureMode) { $0.text = "normal" },
            captured(.appearance) { $0.integer = 0 },
            captured(.theme) { $0.text = "default" },
            captured(.selectionTint) { $0.boolean = true },
            captured(.newTabsAtTop) { $0.boolean = false },
        ]
    }

    /// A real session on a temporary store whose effects the executors
    /// answer over `fake`; the directory is removed by the caller.
    private func openSession(_ directory: URL, _ fake: FakeProfiles) async throws
        -> (session: AccountSession, effects: DataCoreEffects, profiles: DataCoreProfiles) {
        let storeDirectory = directory.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        var request = Phi_Host_V1_OpenRequest()
        request.controlDirectory = try CoreClient.resolvedPath(storeDirectory)
        request.backendIdentity = "staging"
        request.accountStorageID = "synthetic-account"
        request.dataFile = "data.sqlite"
        request.noLegacySource = true
        let session = try await AccountSession.open(request)
        let profiles = DataCoreProfiles(
            record: DataCoreProfileRecord(fileURL: directory.appendingPathComponent(DataCoreProfileRecord.fileName)),
            bridge: fake, store: session.mounted.store)
        let effects = DataCoreEffects(answers: session, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      profiles: profiles)
        session.onEffect { effects.handle($0) }
        return (session, effects, profiles)
    }

    func testARealSessionMakesAndRenamesAProfileThroughTheExecutors() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-profile-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let (session, effects, _) = try await openSession(directory, fake)
        let rows = try await session.execute(operation: UUID()) {
            var native = Phi_Host_V1_NativeProfile()
            native.id = "Default"
            native.name = "Person 1"
            $0.initializeAccount.profiles = [native]
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = Self.capturedPreferences()
        }
        guard case .changed? = rows.kind else { return XCTFail("\(rows)") }
        let added = try await session.addProfile(operation: UUID(), name: "Work")
        XCTAssertEqual(added.outcome, .added)
        XCTAssertEqual(added.profile, "Profile 1")
        XCTAssertEqual(fake.names["Profile 1"], "Work")
        let renamed = try await session.renameLocalProfile(operation: UUID(), profile: "Profile 1", name: "Desk")
        XCTAssertEqual(renamed.outcome, .renamed)
        XCTAssertEqual(renamed.name, "Desk")
        XCTAssertEqual(fake.names["Profile 1"], "Desk")
        XCTAssertEqual(fake.calls, ["create", "rename"])
        effects.closeStreams()
        _ = try await session.close()
    }

    /// The device-only mark on a real session (core ABI 1.63): the first
    /// rows take the marked list as the app builds it, the store follows the
    /// executors' list with its marks (a newly listed Profile is taken in
    /// device-only, a Profile whose mark the rule no longer gives becomes
    /// ordinary), and the Profiles snapshot shows the marks. `Default` is
    /// never marked.
    func testARealStoreKeepsTheProfilesThatTheAppMarksOnTheDevice() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-profile-device-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work"), ("Profile 2", "Helper")])
        fake.deviceOnlyProfiles = ["Profile 2"]
        let (session, effects, _) = try await openSession(directory, fake)
        let natives = await fake.profiles() ?? []
        let rows = try await session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = natives.map(\.message)
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = Self.capturedPreferences()
        }
        guard case .changed? = rows.kind else { return XCTFail("\(rows)") }
        func marks() async throws -> [String: Bool] {
            let snapshot = try await session.refresh(.profiles)
            return Dictionary(uniqueKeysWithValues: snapshot.profiles.profiles.map { ($0.id, $0.deviceOnly) })
        }
        var expected = ["Default": false, "Profile 1": false, "Profile 2": true]
        var shown = try await marks()
        XCTAssertEqual(shown, expected)

        // A Profile that Chromium lists later and the rule marks.
        try fake.make("Profile 3", "Helper 2")
        fake.deviceOnlyProfiles = ["Profile 2", "Profile 3"]
        let taken = try await session.followNativeProfiles()
        XCTAssertEqual(taken.outcome, .changed, "\(taken)")
        XCTAssertEqual(taken.takenIn, ["Profile 3"])
        expected["Profile 3"] = true
        shown = try await marks()
        XCTAssertEqual(shown, expected)

        // The rule no longer marks Profile 2: it becomes an ordinary
        // Profile of the store, which then enters the account by the
        // existing rules.
        fake.deviceOnlyProfiles = ["Profile 3"]
        _ = try await session.followNativeProfiles()
        expected["Profile 2"] = false
        shown = try await marks()
        XCTAssertEqual(shown, expected)
        effects.closeStreams()
        _ = try await session.close()
    }

    /// The conversion to an agent Profile on a real store (core ABI 1.71):
    /// a Profile that is not in the account is marked device-only at once
    /// (`MARKED`), the app's mark follows under the mount's list lock, the
    /// next follow keeps it, and the core refuses `Default` and a Profile it
    /// does not have. A second conversion answers `ALREADY`.
    func testARealStoreMakesAnUnmappedProfileDeviceOnlyOnTheConversion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-profile-conversion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let (session, effects, profiles) = try await openSession(directory, fake)
        let natives = await fake.profiles() ?? []
        let rows = try await session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = natives.map(\.message)
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = Self.capturedPreferences()
        }
        guard case .changed? = rows.kind else { return XCTFail("\(rows)") }
        func row(_ id: String) async throws -> Phi_Host_V1_ProfileRow? {
            try await session.refresh(.profiles).profiles.profiles.first { $0.id == id }
        }
        let before = try await row("Profile 1")
        XCTAssertEqual(before?.deviceOnly, false)
        XCTAssertEqual(before?.inAccount, false)

        let converted = await DataCoreProfileConversion.makeDeviceOnly(
            profile: "Profile 1", removeFromAccount: false, works: session, gate: profiles.listGate) {
                fake.deviceOnlyProfiles = ["Profile 1"]
            }
        XCTAssertEqual(converted, .converted(.marked))
        let followed = try await session.followNativeProfiles()
        XCTAssertNotEqual(followed.outcome, .unavailable, "\(followed)")
        let after = try await row("Profile 1")
        XCTAssertEqual(after?.deviceOnly, true)
        XCTAssertEqual(after?.inAccount, false)
        XCTAssertEqual(after?.leavingAccount, false)

        let again = try await session.makeProfileDeviceOnly(profile: "Profile 1", removeFromAccount: false)
        XCTAssertEqual(again.outcome, .already)
        let defaultProfile = try await session.makeProfileDeviceOnly(profile: "Default", removeFromAccount: true)
        XCTAssertEqual(DataCoreProfileConversion.result(of: defaultProfile), .refused(.defaultProfile))
        let missing = try await session.makeProfileDeviceOnly(profile: "Profile 9", removeFromAccount: false)
        XCTAssertEqual(DataCoreProfileConversion.result(of: missing), .refused(.unknownProfile))
        effects.closeStreams()
        _ = try await session.close()
    }
}
