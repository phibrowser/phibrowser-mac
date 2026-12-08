// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// R4's pure rules (docs/phi-data-core.md, "Profiles"): what the app hides
/// of the core's availability, and where it lands (Q6).
final class AvailabilityRuleTests: XCTestCase {
    private func space(_ id: String, _ profile: String, available: Bool = true,
                       agent: Bool = false) -> DataCoreSpaceValue {
        DataCoreSpaceValue(id: id, profile: profile, name: agent ? "Agent" : "Space \(id)", colorHex: "#3A6FF8",
                           iconName: "", sortOrder: 0, profileAvailable: available, appearance: nil)
    }

    private func strip(_ spaces: [DataCoreSpaceValue], holder: String = "default-space") -> DataCoreSpaceStrip {
        DataCoreSpaceStrip(revision: 4, spaces: spaces, defaultSpace: holder)
    }

    private func profiles(_ rows: [(String, Bool)]) -> DataCoreProfileList {
        DataCoreProfileList(revision: 4, profiles: rows.map {
            DataCoreProfileValue(id: $0.0, displayName: nil, available: $0.1)
        })
    }

    private let notAgent: (DataCoreSpaceValue) -> Bool = { $0.name != "Agent" }

    func testTheUnavailableProfilesAndSpacesOfTheRows() {
        XCTAssertEqual(DataCoreAvailability.unavailableProfiles(nil), [])
        XCTAssertEqual(DataCoreAvailability.unavailableSpaces(nil), [])
        let list = profiles([("Default", true), ("Profile 1", false), ("Profile 2", true), ("Profile 3", false)])
        XCTAssertEqual(DataCoreAvailability.unavailableProfiles(list), ["Profile 1", "Profile 3"])
        let rows = strip([space("default-space", "Default"), space("a", "Profile 1", available: false),
                          space("b", "Profile 2"), space("c", "Profile 3", available: false)])
        XCTAssertEqual(DataCoreAvailability.unavailableSpaces(rows), ["a", "c"])
    }

    func testAnAvailableHolderStaysAndOtherwiseTheFirstAvailableSpaceIsTheDefault() {
        let list = profiles([("Default", true), ("Profile 1", false)])
        // The holder is available: the role stands.
        var rows = strip([space("a", "Profile 1", available: false), space("default-space", "Default")])
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent),
                       .holder("default-space"))
        // The holder's Profile is absent: the first available user Space in
        // the strip's order, not an agent's and not an unavailable one.
        rows = strip([space("default-space", "Profile 1", available: false), space("x", "Default", agent: true),
                      space("b", "Profile 1", available: false), space("c", "Default"), space("d", "Default")])
        let decided = DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent)
        XCTAssertEqual(decided, .firstAvailable("c"))
        XCTAssertEqual(decided.defaultSpace, "c")
        // A holder that the strip does not hold keeps the role as it is.
        rows = strip([space("c", "Default")], holder: "gone")
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent), .holder("gone"))
    }

    func testWithNoAvailableSpaceLeftASpaceIsCreatedForDefault() {
        let rows = strip([space("default-space", "Profile 1", available: false),
                          space("b", "Profile 2", available: false), space("x", "Profile 3", agent: true)])
        // `Default` first, wherever it stands in the core's order.
        var list = profiles([("Profile 3", true), ("Profile 1", false), ("Default", true), ("Profile 2", false)])
        var decided = DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent)
        XCTAssertEqual(decided, .create(profile: "Default"))
        XCTAssertNil(decided.defaultSpace)
        // A device without an available `Default`: the first available
        // Profile in the core's order that is not excluded.
        list = profiles([("Profile 3", true), ("Default", false), ("Profile 4", true)])
        decided = DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent,
                                               excludedProfiles: ["Profile 3"])
        XCTAssertEqual(decided, .create(profile: "Profile 4"))
        // No Profile to create one for, or the Profiles not loaded: nothing.
        list = profiles([("Profile 3", true), ("Default", false)])
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent,
                                                    excludedProfiles: ["Profile 3"]), DataCoreSpaceFallback.none)
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: nil, isUserSpace: notAgent),
                       DataCoreSpaceFallback.none)
    }

    /// A Profile that the store keeps on this device only (core ABI 1.63)
    /// never takes the new Space, as the agent's fallback Profile does not,
    /// even when the app's own rule does not exclude it.
    func testANewSpaceNeverTakesADeviceOnlyProfile() {
        let rows = strip([space("default-space", "Profile 1", available: false)])
        var list = DataCoreProfileList(revision: 4, profiles: [
            DataCoreProfileValue(id: "Profile 3", displayName: nil, available: true, deviceOnly: true),
            DataCoreProfileValue(id: "Default", displayName: nil, available: false),
            DataCoreProfileValue(id: "Profile 4", displayName: nil, available: true),
        ])
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent),
                       .create(profile: "Profile 4"))
        list = DataCoreProfileList(revision: 4, profiles: [
            DataCoreProfileValue(id: "Profile 3", displayName: nil, available: true, deviceOnly: true),
            DataCoreProfileValue(id: "Default", displayName: nil, available: false),
        ])
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: rows, profiles: list, isUserSpace: notAgent),
                       DataCoreSpaceFallback.none)
    }

    func testNothingIsDecidedBeforeTheFirstRowsOrWithoutAStrip() {
        let list = profiles([("Default", true)])
        // Before the first rows the strip is loaded and empty, and the role
        // already names the default Space that the first rows make: no Space
        // is created beside them.
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: strip([]), profiles: list, isUserSpace: notAgent),
                       DataCoreSpaceFallback.none)
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: nil, profiles: list, isUserSpace: notAgent),
                       DataCoreSpaceFallback.none)
        // Agent Spaces alone are no user Spaces.
        XCTAssertEqual(DataCoreSpaceFallback.decide(strip: strip([space("x", "Default", agent: true)]),
                                                    profiles: list, isUserSpace: notAgent),
                       DataCoreSpaceFallback.none)
    }

    func testTheRecordProvesADeletionOnlyForThePhysicalProfileThatItDeleted() {
        let deleted = DataCoreDirectoryIdentity(fileNumber: 41, birthNanoseconds: 1_000)
        let remade = DataCoreDirectoryIdentity(fileNumber: 42, birthNanoseconds: 2_000)
        let incarnation = Data(repeating: 7, count: 32)
        var contents = DataCoreProfileContents()
        contents.profiles = [.init(basename: "Profile 1", identity: deleted, incarnation: incarnation, gone: true)]
        var work = DataCoreProfileContents.Work(store: storeA, operation: operation(1), kind: .deletion,
                                                basename: "Profile 1", incarnation: incarnation, name: nil,
                                                run: "run", outcome: .deleted)
        contents.works = [work]
        XCTAssertEqual(contents.deletedBasenames, ["Profile 1"])
        XCTAssertTrue(contents.deletedHere("Profile 1", identity: deleted))
        // Another directory under the basename, another basename.
        XCTAssertFalse(contents.deletedHere("Profile 1", identity: remade))
        XCTAssertFalse(contents.deletedHere("Profile 2", identity: deleted))
        // A deletion that did not run, or whose outcome is not known.
        for outcome: DataCoreProfileContents.Outcome? in [.notDeleted, nil] {
            work.outcome = outcome
            contents.works = [work]
            XCTAssertFalse(contents.deletedHere("Profile 1", identity: deleted))
            XCTAssertEqual(contents.deletedBasenames, [])
        }
        // Another kind of work under the basename proves nothing.
        work.outcome = .renamed
        work.kind = .rename
        contents.works = [work]
        XCTAssertFalse(contents.deletedHere("Profile 1", identity: deleted))
    }
}

/// The executors leave out a native Profile that the record proves this host
/// deleted (open point 44, window (b)).
final class ProfileRecordExclusionTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent(DataCoreProfileRecord.fileName) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-exclusion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func listed(_ run: DataCoreProfiles) async -> [String] {
        await run.answer(effect { $0.observeProfiles = Phi_Host_V1_Empty() }).profiles.observed.profiles.map(\.id)
    }

    /// Deletes `Profile 1` through the executors while Chromium keeps its
    /// directory, and returns its incarnation.
    private func deleteKeepingTheDirectory(_ fake: FakeProfiles, _ run: DataCoreProfiles) async -> Data {
        fake.deleteKeepsDirectory = true
        let kept = incarnation(await run.answer(observeEffect("Profile 1")))
        let deleted = await run.answer(delete(1, "Profile 1", incarnation: kept)).profileDeleted.outcome
        XCTAssertEqual(deleted, .deleted)
        return kept
    }

    func testAProfileThisHostDeletedIsLeftOutWhileChromiumListsItsDirectoryAgain() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let run = profilesRun(fake, file: file)
        let kept = await deleteKeepingTheDirectory(fake, run)
        // The mark in `Local State` was lost: Chromium lists the Profile
        // again, under the same directory.
        fake.relist("Profile 1", "Work")
        let restarted = profilesRun(fake, file: file)
        for run in [run, restarted] {
            let observed = await listed(run)
            XCTAssertEqual(observed, ["Default"])
            // The name checks answer the same list, and still refuse the name
            // that Chromium lists, as the app's creation refuses it.
            let checked = await run.answer(effect { $0.checkProfileNames.candidates = ["Work", "Play"] })
            XCTAssertEqual(checked.profileNames.checked.refused, ["Work"])
            XCTAssertEqual(checked.profileNames.checked.profiles.map(\.id), ["Default"])
            let compared = await run.answer(effect {
                $0.compareProfileNames.name = "Work"
                $0.compareProfileNames.names = ["Work"]
            })
            XCTAssertEqual(compared.profileNamesCompared.compared.profiles.map(\.id), ["Default"])
            // The core sees it absent under the incarnation it deleted, and
            // nothing renames or deletes it again.
            let absent = await run.answer(observeEffect("Profile 1")).profileObserved.absent.incarnation
            XCTAssertEqual(absent, kept)
        }
        let notRenamed = await restarted.answer(rename(2, "Profile 1", "Desk")).profileRenamed.kind
        XCTAssertEqual(notRenamed, .notRenamed(Phi_Host_V1_Empty()))
        let notDeleted = await restarted.answer(delete(3, "Profile 1", incarnation: kept)).profileDeleted.outcome
        XCTAssertEqual(notDeleted, .notDeleted)
        XCTAssertEqual(fake.calls, ["delete"])
    }

    func testAProfileMadeAgainUnderTheDeletedBasenameIsListed() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work"), ("Profile 2", "Play")])
        let run = profilesRun(fake, file: file)
        let kept = await deleteKeepingTheDirectory(fake, run)
        // Chromium removed the directory, and a Profile is made again under
        // the basename: another directory, another physical Profile.
        try fake.remove("Profile 1")
        try fake.make("Profile 1", "Work")
        let observed = await listed(run)
        XCTAssertEqual(observed, ["Default", "Profile 2", "Profile 1"])
        let now = incarnation(await run.answer(observeEffect("Profile 1")))
        XCTAssertNotEqual(now, kept)
        // A Profile that a deletion outside the record removed and that came
        // back is listed too: nothing proves that this host deleted it.
        try fake.remove("Profile 2")
        try FileManager.default.createDirectory(at: fake.root.appendingPathComponent("Profile 2"),
                                                withIntermediateDirectories: true)
        fake.relist("Profile 2", "Play")
        let again = await listed(run)
        XCTAssertEqual(again, ["Default", "Profile 1", "Profile 2"])
    }

    func testAnUnreadableRecordLeavesOutNothing() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        try Data("not a record".utf8).write(to: file)
        let run = profilesRun(fake, file: file)
        let observed = await listed(run)
        XCTAssertEqual(observed, ["Default", "Profile 1"])
    }
}

/// R4 over the rows of a real session: the read model's Profiles and Spaces
/// after the store followed the device, and the fallback Q6.
@MainActor
final class AvailabilitySessionTests: ProfileMountTestCase {
    private let isUserSpace: (DataCoreSpaceValue) -> Bool = { !$0.name.hasPrefix("Agent") }

    private func decide(_ model: DataCoreReadModel) -> DataCoreSpaceFallback {
        DataCoreSpaceFallback.decide(strip: model.spaces, profiles: model.profiles, isUserSpace: isUserSpace)
    }

    func testTheRowsOfAnAbsentProfileAreHiddenAndTheAppLandsOnAnAvailableSpace() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        // The default Space belongs to `Profile 1`, as a guest's does when
        // its first window was of that Profile.
        let mount = try await mountWithFirstRows(fake, owner: "Profile 1")
        let model = DataCoreReadModel(session: mount.session)
        model.start()
        await eventually { model.isLoaded(.spaces) && model.isLoaded(.profiles) }
        let holder = try XCTUnwrap(model.spaces?.defaultSpace)
        XCTAssertEqual(decide(model), .holder(holder))
        let workMade = try await mount.createdSpace(of: "Profile 1")
        let work = try XCTUnwrap(workMade)
        // The device loses `Profile 1`; a new Profile's check follows it.
        try fake.remove("Profile 1")
        let play = await mount.writer.add(name: "Play")
        XCTAssertEqual(play, .added(profile: "Profile 2", name: "Play"))
        await eventually {
            DataCoreAvailability.unavailableSpaces(model.spaces) == [holder, work]
                && DataCoreAvailability.unavailableProfiles(model.profiles) == ["Profile 1"]
        }
        // No available Space is left: one for `Default`.
        XCTAssertEqual(decide(model), .create(profile: "Default"))
        let landingMade = try await mount.createdSpace(of: "Default")
        let landing = try XCTUnwrap(landingMade)
        await eventually { model.spaces?.spaces.contains { $0.id == landing } == true }
        // The holder keeps the role in the core; the app's default is the new
        // Space while the holder's Profile is absent.
        XCTAssertEqual(model.spaces?.defaultSpace, holder)
        XCTAssertEqual(decide(model), .firstAvailable(landing))
        // The Profile comes back under its basename: the same Profile with its
        // Spaces (Q4 (a)), and the holder is the default again.
        try fake.make("Profile 1", "Work")
        let desk = await mount.writer.add(name: "Desk")
        XCTAssertEqual(desk, .added(profile: "Profile 3", name: "Desk"))
        await eventually {
            DataCoreAvailability.unavailableSpaces(model.spaces).isEmpty
                && DataCoreAvailability.unavailableProfiles(model.profiles).isEmpty
        }
        XCTAssertEqual(decide(model), .holder(holder))
        assertNoSync(mount)
        model.end()
        await mount.close()
    }

    func testTheAvailabilityUpdatesFollowTheModelAndAreEmptyWithoutOne() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1"), ("Profile 1", "Work")])
        let mount = try await mountWithFirstRows(fake)
        let model = DataCoreReadModel(session: mount.session)
        model.start()
        await eventually { model.isLoaded(.profiles) }
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(model)
        let seen = LockedLines()
        let subscription = DataCoreAvailability.profileUpdates(models: models.eraseToAnyPublisher())
            .sink { seen.append($0.sorted().joined(separator: ",")) }
        try fake.remove("Profile 1")
        _ = await mount.writer.add(name: "Play")
        await eventually { seen.lines.last == "Profile 1" }
        models.send(nil)
        XCTAssertEqual(seen.lines.first, "")
        XCTAssertEqual(seen.lines.last, "")
        subscription.cancel()
        model.end()
        await mount.close()
    }
}
