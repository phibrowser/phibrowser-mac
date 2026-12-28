// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Scripted answers of the deletion works, for the answers that a session
/// cannot produce on demand.
final class ScriptedDeletionWorks: DataCoreProfileDeletionWorks, @unchecked Sendable {
    var answers: [Phi_Host_V1_LocalProfileDeletion] = []
    var listed: [Phi_Host_V1_OpenProfileDeletion] = []
    private(set) var sent: [(operation: UUID, profile: String, spaces: [String])] = []

    func previewProfileDeletion(profile: String) async throws -> Phi_Host_V1_ProfileDeletionPreview {
        Phi_Host_V1_ProfileDeletionPreview()
    }

    func deleteLocalProfile(operation: UUID, profile: String, spaces: [String]) async throws
        -> Phi_Host_V1_LocalProfileDeletion {
        sent.append((operation, profile, spaces))
        return answers.isEmpty ? Phi_Host_V1_LocalProfileDeletion() : answers.removeFirst()
    }

    func listProfileDeletions() async throws -> [Phi_Host_V1_OpenProfileDeletion] { listed }

    static func answer(_ outcome: Phi_Host_V1_LocalProfileDeletionOutcome,
                       refusal: Phi_Host_V1_ProfileDeletionRefusal = .unspecified,
                       space: String = "") -> Phi_Host_V1_LocalProfileDeletion {
        var answer = Phi_Host_V1_LocalProfileDeletion()
        answer.outcome = outcome
        answer.refusal = refusal
        answer.space = space
        return answer
    }
}

private func deletionRecord(in directory: URL? = nil) -> DataCoreProfileDeletionRecord {
    let base = directory ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("data-core-deletion-\(UUID().uuidString)", isDirectory: true)
    return DataCoreProfileDeletionRecord(fileURL: base.appendingPathComponent("core/\(DataCoreProfileDeletionRecord.fileName)"))
}

private func waitFor(seconds: Double, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
}

/// The record, the answers and the wording over scripted works.
@MainActor
final class ProfileDeletionFlowTests: XCTestCase {
    func testEachAnswerHasItsMessageAndKeepsTheRecordTruthful() async throws {
        let cases: [(Phi_Host_V1_LocalProfileDeletion, DataCoreProfileDeletionAnswer, Bool)] = [
            (ScriptedDeletionWorks.answer(.deleted), .deleted, false),
            (ScriptedDeletionWorks.answer(.refused, refusal: .importing), .refused(.importing, space: nil), false),
            (ScriptedDeletionWorks.answer(.refused, refusal: .spaceNotDeletable, space: "s1"),
             .refused(.spaceNotDeletable, space: "s1"), false),
            (ScriptedDeletionWorks.answer(.notDeleted, space: "s1"), .notDeleted(space: "s1"), false),
            (ScriptedDeletionWorks.answer(.notDeleted), .notDeleted(space: nil), false),
            (ScriptedDeletionWorks.answer(.operationReused), .operationReused, false),
            (ScriptedDeletionWorks.answer(.unresolved), .unresolved, true),
            (ScriptedDeletionWorks.answer(.unavailable), .unavailable, true),
            (ScriptedDeletionWorks.answer(.unspecified), .failed, true),
        ]
        for (raw, expected, keeps) in cases {
            let works = ScriptedDeletionWorks()
            works.answers = [raw]
            let record = deletionRecord()
            var kept: DataCoreProfileDeletionRecord.Entry?
            let deletions = DataCoreProfileDeletions(record: record)
            let answer = await deletions.delete("Profile 5", spaces: ["s1", "s2"], open: nil, works: works)
            XCTAssertEqual(answer, expected, "\(raw.outcome)")
            kept = try record.entry("Profile 5")
            XCTAssertEqual(kept != nil, keeps, "\(raw.outcome)")
            XCTAssertEqual(works.sent.first?.spaces, ["s1", "s2"])
            XCTAssertEqual(deletions.open.contains("Profile 5"), keeps)
            let message = DataCoreProfileDeletionText.message(answer, spaceName: { $0 == "s1" ? "Desk" : $0 })
            XCTAssertEqual(message == nil, expected == .deleted, "\(raw.outcome)")
            if case .notDeleted(space: "s1") = expected { XCTAssertTrue(message?.contains("Desk") == true) }
        }
        // Every refusal has its own message.
        let reasons: [Phi_Host_V1_ProfileDeletionRefusal] = [
            .notFound, .absent, .deletionOpen, .defaultProfile, .lastProfile, .noOtherSpace, .cleanupPending,
            .setupOpen, .renameOpen, .notEnrolled, .spaceNotDeletable, .syncPending, .spacesChanged, .importing,
            .agentRunning,
        ]
        let texts = reasons.map { DataCoreProfileDeletionText.refusal($0, space: "Desk") }
        XCTAssertEqual(Set(texts).count, reasons.count)
        XCTAssertTrue(texts[10].contains("Desk"))
    }

    func testTheOperationIsKeptUntilTheAnswerAndANewAttemptAfterNotDeletedTakesANewOne() async throws {
        let works = ScriptedDeletionWorks()
        works.answers = [ScriptedDeletionWorks.answer(.unresolved), ScriptedDeletionWorks.answer(.notDeleted),
                         ScriptedDeletionWorks.answer(.deleted)]
        let record = deletionRecord()
        let deletions = DataCoreProfileDeletions(record: record)
        let first = await deletions.delete("Profile 5", spaces: ["s1"], open: nil, works: works)
        XCTAssertEqual(first, .unresolved)
        // Try again: the same operation and Spaces.
        let again = await deletions.retry("Profile 5", works: works)
        XCTAssertEqual(again, .notDeleted(space: nil))
        XCTAssertEqual(works.sent[0].operation, works.sent[1].operation)
        XCTAssertNil(try record.entry("Profile 5"))
        // The user's new attempt: a new operation.
        let new = await deletions.delete("Profile 5", spaces: [], open: nil, works: works)
        XCTAssertEqual(new, .deleted)
        XCTAssertNotEqual(works.sent[2].operation, works.sent[0].operation)
    }

    func testTheResumeSendsTheRecordsWorkAndNothingElseThatIsListed() async throws {
        let record = deletionRecord()
        let kept = UUID()
        try record.put(.init(profile: "Profile 5", operation: kept, spaces: ["s1"]))
        try record.put(.init(profile: "Profile 8", operation: UUID(), spaces: []))
        let works = ScriptedDeletionWorks()
        let listedOperation = UUID()
        func listed(_ profile: String, _ stage: Phi_Host_V1_OpenProfileDeletionStage) -> Phi_Host_V1_OpenProfileDeletion {
            var open = Phi_Host_V1_OpenProfileDeletion()
            open.profile = profile
            open.operation = withUnsafeBytes(of: listedOperation.uuid) { Data($0) }
            open.stage = stage
            return open
        }
        // The store's own word is no confirmation: the record has neither.
        let prepared = listed("Profile 6", .prepared)
        let dispatched = listed("Profile 9", .dispatched)
        // A Space phase that the record does not keep: not sent.
        var spaces = Phi_Host_V1_OpenProfileDeletion()
        spaces.profile = "Profile 7"
        spaces.stage = .spaces
        spaces.spacesLeft = 1
        works.listed = [prepared, dispatched, spaces, listed("Profile 8", .prepared)]
        works.answers = [ScriptedDeletionWorks.answer(.deleted), ScriptedDeletionWorks.answer(.deleted)]
        let deletions = DataCoreProfileDeletions(record: record)
        let answers = await deletions.resume(works: works)
        XCTAssertEqual(answers, ["Profile 5": .deleted, "Profile 8": .deleted])
        XCTAssertEqual(works.sent.map(\.operation), [kept, listedOperation])
        XCTAssertEqual(works.sent.first?.spaces, ["s1"])
        // The record's works ended; what the scripted listing still names is
        // shown as being deleted, and the user's Delete continues it.
        XCTAssertEqual(try record.read().entries, [])
        XCTAssertEqual(deletions.open, ["Profile 6", "Profile 7", "Profile 8", "Profile 9"])
        XCTAssertEqual(try DataCoreProfileDeletions.operation(for: "Profile 6", record: record, open: prepared),
                       listedOperation)
    }

    func testTheConfirmationListsEachSpaceWithWhatItHolds() {
        var preview = Phi_Host_V1_ProfileDeletionPreview()
        var desk = Phi_Host_V1_SpaceRemoval()
        desk.space = "s1"
        desk.name = "Desk"
        desk.bookmarks = 2
        desk.folders = 1
        desk.pins = 3
        desk.rules = 1
        var attic = Phi_Host_V1_SpaceRemoval()
        attic.space = "s2"
        attic.name = "Attic"
        preview.spaces = [desk, attic]
        preview.profilePins = 4
        let lines = DataCoreProfileDeletionText.removals(preview)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("Desk") && lines[0].contains("2") && lines[0].contains("3"), lines[0])
        XCTAssertTrue(lines[1].contains("Attic"), lines[1])
        XCTAssertTrue(lines[2].contains("4"), lines[2])
    }
}

/// The deletion on real stores with the app's executors and the fakes.
final class ProfileDeletionSessionTests: XCTestCase {
    /// A device with "Work" (Profile 5) holding the Spaces Desk (two
    /// bookmarks) and Attic (one), and "Play" (Profile 6).
    private func device(reopening: SyncDevice? = nil) async throws -> (SyncDevice, [String: String]) {
        FakeKeyService.reset()
        let device = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 5", "Work"), ("Profile 6", "Play")],
                                          key: Curve25519.KeyAgreement.PrivateKey())
        var ids: [String: String] = [:]
        for (name, bookmarks) in [("Desk", 2), ("Attic", 1)] {
            let made = try await device.session.execute(operation: UUID()) {
                $0.createSpace.profile = "Profile 5"
                $0.createSpace.name = name
                $0.createSpace.colorHex = "#3A6FF8"
                $0.createSpace.iconName = "phi:phi-icon-view-grid-add"
                $0.createSpace.rootTitle = "Bookmarks"
            }
            guard case .spaceCreated(let space)? = made.kind else { throw CocoaError(.featureUnsupported) }
            ids[name] = space.id
            for index in 0..<bookmarks {
                let bookmark = try await device.session.execute(operation: UUID()) {
                    $0.createBookmark.url.serialized = "https://\(name.lowercased())\(index).test/"
                    $0.createBookmark.title = "\(name) \(index)"
                    $0.createBookmark.emptyTitle = .preserve
                    $0.createBookmark.destination.owner.profile = "Profile 5"
                    $0.createBookmark.destination.owner.space.space = space.id
                    $0.createBookmark.destination.useRoot = Phi_Host_V1_Empty()
                }
                guard case .created? = bookmark.kind else { throw CocoaError(.featureUnsupported) }
            }
        }
        return (device, ids)
    }

    private func state(_ session: AccountSession) async throws -> (spaces: [String], profiles: [String]) {
        let spaces = try await session.refresh(.spaces).spaces.spaces.map(\.id).sorted()
        let profiles = try await session.refresh(.profiles).profiles.profiles.filter(\.available).map(\.id).sorted()
        return (spaces, profiles)
    }

    @MainActor
    func testThePreviewNamesWhatIsThenRemovedAndTheDeletionRunsToItsEnd() async throws {
        let (device, ids) = try await device()
        let record = deletionRecord(in: device.directory)
        let deletions = DataCoreProfileDeletions(record: record)
        let preview = try await deletions.preview("Profile 5", works: device.session)
        XCTAssertEqual(preview.refusal, .unspecified)
        XCTAssertEqual(Set(preview.spaces.map(\.space)), Set(ids.values))
        let counts = Dictionary(uniqueKeysWithValues: preview.spaces.map { ($0.name, $0.bookmarks) })
        XCTAssertEqual(counts, ["Desk": 2, "Attic": 1])
        let answer = await deletions.delete("Profile 5", spaces: preview.spaces.map(\.space), open: nil,
                                            works: device.session)
        XCTAssertEqual(answer, .deleted)
        // The core deleted the native Profile through the executor and hid
        // both Spaces through the Space effects.
        XCTAssertEqual(device.fake.calls.filter { $0 == "delete" }.count, 1)
        XCTAssertNil(device.fake.names["Profile 5"])
        XCTAssertEqual(Set(device.windows.hides), Set(ids.values))
        let after = try await state(device.session)
        XCTAssertTrue(Set(after.spaces).isDisjoint(with: ids.values), "\(after.spaces)")
        XCTAssertEqual(after.profiles, ["Default", "Profile 6"])
        XCTAssertNil(try record.entry("Profile 5"))
        XCTAssertTrue(deletions.open.isEmpty)
        let listed = try await device.session.listProfileDeletions()
        XCTAssertTrue(listed.isEmpty)
        await device.close()
    }

    @MainActor
    func testEachRefusalIsShownWithNothingChanged() async throws {
        let (device, ids) = try await device()
        let deletions = DataCoreProfileDeletions(record: deletionRecord(in: device.directory))
        let before = try await state(device.session)
        // Known at the preview: the default Profile.
        let defaultPreview = try await deletions.preview("Default", works: device.session)
        XCTAssertEqual(defaultPreview.refusal, .defaultProfile)
        let unknown = try await deletions.preview("Profile 9", works: device.session)
        XCTAssertEqual(unknown.refusal, .notFound)
        // Known at the start: an import, an agent, a Space not confirmed.
        device.fake.importingProfiles = ["Profile 5"]
        let importing = await deletions.delete("Profile 5", spaces: Array(ids.values), open: nil, works: device.session)
        XCTAssertEqual(importing, .refused(.importing, space: nil))
        device.fake.importingProfiles = []
        device.fake.agentProfiles = ["Profile 5"]
        let agent = await deletions.delete("Profile 5", spaces: Array(ids.values), open: nil, works: device.session)
        XCTAssertEqual(agent, .refused(.agentRunning, space: nil))
        device.fake.agentProfiles = []
        let changed = await deletions.delete("Profile 5", spaces: [ids["Desk"]!], open: nil, works: device.session)
        XCTAssertEqual(changed, .refused(.spacesChanged, space: nil))
        let afterRefusals = try await state(device.session)
        XCTAssertEqual(afterRefusals.spaces, before.spaces)
        XCTAssertEqual(afterRefusals.profiles, before.profiles)
        XCTAssertFalse(device.fake.calls.contains("delete"))
        XCTAssertTrue(device.windows.hides.isEmpty)
        XCTAssertTrue((try deletions.record.read()).entries.isEmpty)
        // The last Profile: with Play deleted, Work is not the last (Default
        // stays), and Default itself is refused as the default Profile; the
        // core's `LAST_PROFILE` needs a store without an available Default,
        // which the message witness covers.
        await device.close()
    }

    @MainActor
    func testADeclinedHideAndADeclinedNativeDeletionHaveTheirMessages() async throws {
        let (device, ids) = try await device()
        let deletions = DataCoreProfileDeletions(record: deletionRecord(in: device.directory))
        // The windows of a Space do not leave. The app's executor answers
        // UNKNOWN, never NOT_HIDDEN ("Effects the app answers"), so the core
        // answers UNRESOLVED, the deletion stays open and the record keeps
        // its work; the NOT_DELETED-with-a-Space message is witnessed on
        // scripted answers.
        device.windows.hide = .fails
        let hide = await deletions.delete("Profile 5", spaces: Array(ids.values), open: nil, works: device.session)
        XCTAssertEqual(hide, .unresolved)
        XCTAssertNotNil(try deletions.record.entry("Profile 5"))
        XCTAssertNotNil(DataCoreProfileDeletionText.message(hide, spaceName: { $0 }))
        XCTAssertNotNil(device.fake.names["Profile 5"])
        // The windows leave; Chromium does not delete the Profile.
        device.windows.hide = .leaves
        device.fake.deleteFails = true
        var native = await deletions.delete("Profile 5", spaces: Array(ids.values), open: nil, works: device.session)
        if native == .unresolved {
            native = await deletions.retry("Profile 5", works: device.session)
        }
        XCTAssertEqual(native, .notDeleted(space: nil))
        XCTAssertNotNil(device.fake.names["Profile 5"])
        // The Spaces are gone, the Profile stays and is listed in its Space
        // phase; the user's new attempt takes a new operation and deletes it.
        let listed = try await device.session.listProfileDeletions()
        XCTAssertEqual(listed.map(\.profile), ["Profile 5"])
        device.fake.deleteFails = false
        let again = await deletions.delete("Profile 5", spaces: [], open: listed.first, works: device.session)
        XCTAssertEqual(again, .deleted)
        XCTAssertNil(device.fake.names["Profile 5"])
        await device.close()
    }

    @MainActor
    func testARelaunchInTheSpacePhaseResumesFromTheRecordAndTheListing() async throws {
        let (device, ids) = try await device()
        let recordURL = device.directory
        // The second hide gets no answer in time: the deletion stays open in
        // its Space phase.
        device.windows.hide = .neverEnds
        let open = await DataCoreProfileDeletions(record: deletionRecord(in: recordURL))
            .delete("Profile 5", spaces: Array(ids.values), open: nil, works: device.session)
        print("A hide without an answer answered: \(open)")
        XCTAssertNotEqual(open, .deleted)
        let kept = try deletionRecord(in: recordURL).entry("Profile 5")
        XCTAssertNotNil(kept)
        await device.close(keepingFiles: true)
        device.windows.hide = .leaves
        let again = try await SyncDevice(names: [], key: Curve25519.KeyAgreement.PrivateKey(), reopening: device)
        let listed = try await again.session.listProfileDeletions()
        print("Listed after the relaunch: \(listed)")
        let deletions = DataCoreProfileDeletions(record: deletionRecord(in: recordURL))
        await deletions.refresh(works: again.session)
        XCTAssertTrue(deletions.open.contains("Profile 5"))
        let resumed = await deletions.resume(works: again.session)
        XCTAssertEqual(resumed["Profile 5"], .deleted)
        XCTAssertNil(again.fake.names["Profile 5"])
        XCTAssertTrue(deletions.open.isEmpty)
        await again.close()
    }

    @MainActor
    func testARelaunchBeforeTheNativeDeletionAnsweredIsLookedUpAndASecondRequestJoins() async throws {
        let (device, ids) = try await device()
        let recordURL = device.directory
        let deletions = DataCoreProfileDeletions(record: deletionRecord(in: recordURL))
        device.fake.stops(.before("delete"))
        let session = device.session
        let spaces = Array(ids.values)
        let first = Task { @MainActor in
            await deletions.delete("Profile 5", spaces: spaces, open: nil, works: session)
        }
        await waitFor(seconds: 20) { device.fake.halted.contains(.before("delete")) }
        XCTAssertEqual(device.fake.halted, [.before("delete")])
        // A second request for the same Profile takes the record's operation
        // and joins; another operation is refused as an open deletion.
        let kept = try XCTUnwrap(try deletions.record.entry("Profile 5"))
        XCTAssertEqual(try DataCoreProfileDeletions.operation(for: "Profile 5", record: deletions.record, open: nil),
                       kept.operation)
        let other = try await session.deleteLocalProfile(operation: UUID(), profile: "Profile 5", spaces: [])
        XCTAssertEqual(other.outcome, .refused)
        XCTAssertEqual(other.refusal, .deletionOpen)
        // The mount closes before the deletion answers; Chromium deletes
        // after it.
        await device.close(keepingFiles: true)
        device.fake.release()
        let answered = await first.value
        print("The deletion without an answer answered: \(answered)")
        XCTAssertNotEqual(answered, .deleted)
        XCTAssertNotNil(try deletions.record.entry("Profile 5"))
        let again = try await SyncDevice(names: [], key: Curve25519.KeyAgreement.PrivateKey(), reopening: device)
        let listed = try await again.session.listProfileDeletions()
        XCTAssertEqual(listed.first?.stage, .dispatched, "\(listed)")
        // A store whose record is not here, as in a crafted backup: neither
        // the app nor the core goes on with the deletion by itself.
        let stranger = DataCoreProfileDeletions(record: deletionRecord())
        let calls = again.fake.calls
        let unasked = await stranger.resume(works: again.session)
        XCTAssertEqual(unasked, [:])
        XCTAssertEqual(stranger.open, ["Profile 5"])
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(again.fake.calls.filter { $0 == "delete" }, calls.filter { $0 == "delete" })
        let resumed = await DataCoreProfileDeletions(record: deletionRecord(in: recordURL)).resume(works: again.session)
        XCTAssertEqual(resumed["Profile 5"], .deleted)
        // One native deletion in all: the resume looked it up.
        XCTAssertEqual(again.fake.calls.filter { $0 == "delete" }.count, 1)
        let remaining = try await again.session.listProfileDeletions()
        XCTAssertTrue(remaining.isEmpty)
        await again.close()
    }
}
