// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The move of a guest's data into the account at a sign-in from Guest Mode
/// (`DataCoreGuestTransfer`), against the real core on temporary stores.
final class GuestTransferTests: XCTestCase {
    private let account = "auth0|synthetic"
    private var root: URL!
    private var closed = 0
    private var moved: [URL] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guest-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: guestDirectory, withIntermediateDirectories: true)
        closed = 0
        moved = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private var guestDirectory: URL { directory("default-account-id") }
    private var records: DataCoreGuestTransferRecords { DataCoreGuestTransferRecords(dataDirectory: root) }
    private var journals: DataCoreLegacyGuestJournals { DataCoreLegacyGuestJournals(dataDirectory: root) }

    private func directory(_ id: String) -> URL {
        root.appendingPathComponent("users/\(id)", isDirectory: true)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Mounts the store of the guest or an account, with its first rows.
    private func open(_ id: String, rows: Bool = true) async throws -> AccountSession {
        try FileManager.default.createDirectory(at: directory(id), withIntermediateDirectories: true)
        let owner = DataCoreMountOwner(accountID: id, accountBackend: "staging")
        let session = try await AccountSession.open(
            try DataCoreAdmission.request(owner: owner, accountDirectory: directory(id)))
        if rows { _ = try await syntheticFirstRows.write(to: session) }
        return session
    }

    private func transfer(to id: String? = nil) -> DataCoreGuestTransfer {
        DataCoreGuestTransfer(
            accountID: id ?? account, guestDirectory: guestDirectory, records: records, journals: journals,
            owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId),
            closeGuest: { self.closed += 1 },
            moveFiles: { self.moved.append($0) })
    }

    @discardableResult
    private func bookmark(_ title: String, in session: AccountSession, space: String? = nil) async throws -> String {
        let outcome = try await session.execute(operation: UUID()) {
            $0.createBookmark.url.serialized = "https://\(title.lowercased()).test/"
            $0.createBookmark.title = title
            $0.createBookmark.emptyTitle = .preserve
            $0.createBookmark.destination.owner.profile = "Default"
            if let space {
                $0.createBookmark.destination.owner.space.space = space
            } else {
                $0.createBookmark.destination.owner.space.defaultSpace = Phi_Host_V1_Empty()
            }
            $0.createBookmark.destination.useRoot = Phi_Host_V1_Empty()
        }
        guard case .created(let created)? = outcome.kind else {
            XCTFail("\(outcome)")
            return ""
        }
        return created.ids.first ?? ""
    }

    private func titles(_ session: AccountSession) async throws -> [String] {
        try await session.refresh(.bookmarks).bookmarks.bookmarks.map(\.title)
    }

    /// A guest with a Space "Work" and one bookmark in each Space, closed.
    private func fillGuest() async throws -> (space: String, inDefault: String, inWork: String) {
        let guest = try await open("default-account-id")
        let outcome = try await guest.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = outcome.kind else { throw XCTSkip("\(outcome)") }
        let first = try await bookmark("First", in: guest)
        let second = try await bookmark("Second", in: guest, space: work.id)
        _ = try await guest.close()
        return (work.id, first, second)
    }

    // MARK: The sign-in

    func testASignInMovesTheGuestsRowsAndDeletesItsDirectory() async throws {
        let guest = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        let work = transfer()
        guard case .moved(let mappings) = await work.move(into: session, folderTitle: "Imported from Guest") else {
            return XCTFail("not moved")
        }
        XCTAssertEqual(records.read()?.phase, .sent)
        XCTAssertTrue(exists(guestDirectory), "the guest stays until the app rebound its references")

        let rows = try await session.refresh(.bookmarks).bookmarks.bookmarks
        for (from, title) in [(guest.inDefault, "First"), (guest.inWork, "Second")] {
            let to = try XCTUnwrap(mappings.bookmarkIDs[from])
            XCTAssertEqual(rows.first { $0.id == to }?.title, title)
            XCTAssertEqual(mappings.target(of: from, at: PinPlace(profileId: "Default", spaceId: "any")), .bookmark(to))
        }
        XCTAssertTrue(rows.contains { $0.title == "Imported from Guest" && $0.folder })
        // The default Space is the account's own.
        XCTAssertEqual(mappings.spaceIDs[LocalStore.defaultSpaceId], LocalStore.defaultSpaceId)
        let spaces = try await session.refresh(.spaces).spaces.spaces
        XCTAssertEqual(spaces.first { $0.id == mappings.spaceIDs[guest.space] }?.name, "Work")
        XCTAssertEqual(mappings.profileIDs["Default"], "Default")

        let end = await work.finish(in: session)
        XCTAssertEqual(end, .retired)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("users").path),
                       [account])
        XCTAssertNil(records.read())
        XCTAssertEqual(moved, [guestDirectory])
        XCTAssertEqual(closed, 1)
        // The next guest starts empty.
        let next = try await open("default-account-id")
        let nextTitles = try await titles(next)
        XCTAssertFalse(nextTitles.contains("First"))
        _ = try await next.close()
        _ = try await session.close()
    }

    func testAGuestWithoutDataLeavesNothingBehind() async throws {
        _ = try await open("default-account-id").close()
        let session = try await open(account)
        let before = try await titles(session)
        try records.remember(accountID: account)
        let step = await transfer().move(into: session, folderTitle: "Imported from Guest")
        guard case .moved = step else { return XCTFail("\(step)") }
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .retired)
        let after = try await titles(session)
        XCTAssertEqual(after, before)
        XCTAssertFalse(exists(guestDirectory))
        _ = try await session.close()
    }

    /// A guest that never opened its store (the sign-in came first).
    func testAGuestWithoutAStoreIsOpenedOnceAndMovesNothing() async throws {
        let session = try await open(account)
        try records.remember(accountID: account)
        let step = await transfer().move(into: session, folderTitle: "Imported from Guest")
        guard case .moved(let mappings) = step else { return XCTFail("\(step)") }
        XCTAssertTrue(mappings.bookmarkIDs.isEmpty)
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .retired)
        _ = try await session.close()
    }

    func testAnAccountThatIsOwedNothingMovesNothing() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        var step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        try records.remember(accountID: "auth0|another")
        step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .nothingMoved)
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertEqual(records.read()?.accountID, "auth0|another")
        let titles = try await titles(session)
        XCTAssertFalse(titles.contains("First"))
        _ = try await session.close()
    }

    // MARK: Later

    func testAMountedGuestAndAnAccountWithoutFirstRowsAreTriedAgainUnderTheSameID() async throws {
        _ = try await fillGuest()
        let session = try await open(account, rows: false)
        try records.remember(accountID: account)
        let id = try XCTUnwrap(records.read()?.transfer)
        var step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("no first rows: \(step)") }
        XCTAssertEqual(records.read(), DataCoreGuestTransferRecord(transfer: id, accountID: account, phase: .owed))

        _ = try await syntheticFirstRows.write(to: session)
        let guest = try await open("default-account-id")
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("a mounted guest: \(step)") }
        XCTAssertEqual(records.read()?.phase, .owed)
        _ = try await guest.close()

        step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
        XCTAssertEqual(records.read()?.transfer, id)
        _ = try await session.close()
    }

    /// A quit between the core's commit and the app's finish: the next run
    /// reads the status, gets the same mappings and moves nothing twice.
    func testAnInterruptedTransferGoesOnFromTheCoresRecord() async throws {
        let guest = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        let first = await transfer().move(into: session, folderTitle: "Imported from Guest")
        _ = try await session.close()

        session = try await open(account)
        let second = await transfer().move(into: session, folderTitle: "Imported from Guest")
        XCTAssertEqual(first, second)
        guard case .moved(let mappings) = second else { return XCTFail("\(second)") }
        XCTAssertNotNil(mappings.bookmarkIDs[guest.inWork])
        let all = try await titles(session)
        XCTAssertEqual(all.filter { $0 == "First" }.count, 1)

        // Interrupted again, after the core's finish and before the app
        // removed anything.
        let id = try XCTUnwrap(records.read()?.transfer)
        let finished = try await session.finishGuestTransfer(transfer: id)
        XCTAssertEqual(finished.outcome, .retired)
        let third = await transfer().move(into: session, folderTitle: "Imported from Guest")
        XCTAssertEqual(third, .moved(.empty))
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .retired)
        XCTAssertFalse(exists(guestDirectory))
        _ = try await session.close()
    }

    /// A quit after the guest's directory went aside: what is at its place
    /// now belongs to a newer guest and stays.
    func testAStagedDirectoryEndsTheTransferAndKeepsANewerGuest() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        let id = try XCTUnwrap(records.read()?.transfer)
        _ = try await session.finishGuestTransfer(transfer: id)
        try FileManager.default.moveItem(at: guestDirectory,
                                         to: DataCoreGuestDirectory.tombstone(of: guestDirectory, transfer: id))
        let newer = try await open("default-account-id")
        try await bookmark("Newer", in: newer)
        _ = try await newer.close()

        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertNil(records.read())
        XCTAssertFalse(exists(DataCoreGuestDirectory.tombstone(of: guestDirectory, transfer: id)))
        let kept = try await open("default-account-id")
        let titles = try await titles(kept)
        XCTAssertTrue(titles.contains("Newer"))
        _ = try await kept.close()
        _ = try await session.close()
    }

    // MARK: Kept

    func testAGuestThatWasUsedAfterItsDataMovedKeepsWhatItHolds() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        let guest = try await open("default-account-id")
        try await bookmark("Later", in: guest)
        _ = try await guest.close()
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .kept(.changedAfterTransfer))
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertNil(records.read())
        XCTAssertEqual(moved, [], "its files stay with it")

        // The next sign-in cannot move it either, and says so.
        try records.remember(accountID: account)
        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .kept(.changedAfterTransfer))
        XCTAssertNil(records.read())
        _ = try await session.close()
    }

    func testAnUnreadableGuestIsKept() async throws {
        _ = try await fillGuest()
        let store = guestDirectory.appendingPathComponent("core/store", isDirectory: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: store.path) where name.contains("sqlite") {
            try Data("no database at all, but long enough to be read as one".utf8)
                .write(to: store.appendingPathComponent(name))
        }
        let session = try await open(account)
        try records.remember(accountID: account)
        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .kept(.unreadable))
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertNil(records.read())
        _ = try await session.close()
    }

    func testEveryAnswerOfTheCoreHasItsMeaning() {
        for refusal in [Phi_Host_V1_GuestTransferRefusal.guestBusy, .targetNotReady, .targetScopeChangePending] {
            guard case .later = DataCoreGuestAnswer.of(refusal) else { return XCTFail("\(refusal)") }
        }
        XCTAssertEqual(DataCoreGuestAnswer.of(.guestRetired), .retired)
        XCTAssertEqual(DataCoreGuestAnswer.of(.guestUnreadable), .openGuestOnce)
        XCTAssertEqual(DataCoreGuestAnswer.of(.guestNewer), .keep(.newer))
        XCTAssertEqual(DataCoreGuestAnswer.of(.tooLarge), .keep(.tooLarge))
        XCTAssertEqual(DataCoreGuestAnswer.of(.sourceChangedAfterTransfer), .keep(.changedAfterTransfer))
        for refusal in [Phi_Host_V1_GuestTransferRefusal.targetIsGuest, .guestIsTarget, .migrationSession,
                        .unspecified, .UNRECOGNIZED(99)] {
            guard case .keep(.defect) = DataCoreGuestAnswer.of(refusal) else { return XCTFail("\(refusal)") }
        }
        var rejected = Phi_Host_V1_StoreError()
        rejected.code = .guestTransferRejected
        XCTAssertEqual(DataCoreGuestAnswer.of(AccountSessionError.failed(rejected)), .keep(.rejected))
        for code in [Phi_Host_V1_StoreErrorCode.verificationIncomplete, .commitOutcomeUnknown, .operationIDConflict] {
            var failure = Phi_Host_V1_StoreError()
            failure.code = code
            guard case .later = DataCoreGuestAnswer.of(AccountSessionError.failed(failure)) else {
                return XCTFail("\(code)")
            }
        }
        guard case .later = DataCoreGuestAnswer.of(AccountSessionError.closed) else { return XCTFail("closed") }
        var answer = Phi_Host_V1_GuestTransferred()
        answer.report.moved = true
        for outcome in [Phi_Host_V1_GuestTransferOutcome.committed, .alreadyTransferred, .nothingToTransfer] {
            answer.outcome = outcome
            XCTAssertEqual(DataCoreGuestAnswer.of(answer), .goOn(answer.report))
        }
        answer.outcome = .refused
        answer.refusal = .guestNewer
        XCTAssertEqual(DataCoreGuestAnswer.of(answer), .keep(.newer))
    }

    // MARK: The record

    func testTheRecordNamesTheAccountOfTheLastSignIn() throws {
        XCTAssertNil(records.read())
        XCTAssertNil(records.guestReturns())
        try records.remember(accountID: "a")
        let first = try XCTUnwrap(records.read())
        XCTAssertEqual(first.phase, .owed)
        try records.remember(accountID: "a")
        XCTAssertEqual(records.read(), first, "an unfinished transfer to the account goes on")
        try records.remember(accountID: "b")
        let second = try XCTUnwrap(records.read())
        XCTAssertEqual(second.accountID, "b")
        XCTAssertNotEqual(second.transfer, first.transfer)

        // Guest Mode begins again: what was never asked for is given up.
        XCTAssertNil(records.guestReturns())
        XCTAssertNil(records.read())
        let sent = DataCoreGuestTransferRecord(transfer: UUID(), accountID: "a", phase: .sent)
        try records.write(sent)
        XCTAssertEqual(records.guestReturns(), sent)
        XCTAssertEqual(records.read(), sent)
        try Data("{".utf8).write(to: records.fileURL)
        XCTAssertNil(records.read())
    }

    // MARK: Guest Mode again

    func testGuestModeDoesNotShowDataThatIsInTheAccount() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.close()

        // The account's store cannot be opened: the guest is left as it is.
        await transfer().settleBeforeGuest(account: nil)
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertEqual(records.read()?.phase, .sent)

        session = try await open(account)
        await transfer().settleBeforeGuest(account: session)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertNil(records.read())
        XCTAssertEqual(moved, [guestDirectory])
        _ = try await session.close()
    }

    func testGuestModeKeepsDataThatNeverReachedTheAccount() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.write(DataCoreGuestTransferRecord(transfer: UUID(), accountID: account, phase: .sent))
        await transfer().settleBeforeGuest(account: session)
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertNil(records.read())
        _ = try await session.close()
    }

    func testARetiredGuestIsRemovedWithoutTheAccountsStore() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.finishGuestTransfer(transfer: try XCTUnwrap(records.read()?.transfer))
        _ = try await session.close()
        await transfer().settleBeforeGuest(account: nil)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertNil(records.read())
    }

    // MARK: The mappings

    func testPinMappingsAreResolvedByTheOwnerAtThePlace() {
        func pin(_ from: String, _ to: String, panes: [String] = [],
                 _ owner: (inout Phi_Host_V1_PinOwner) -> Void) -> Phi_Host_V1_GuestTransferMapping {
            var mapping = Phi_Host_V1_GuestTransferMapping()
            mapping.pin.from = from
            mapping.pin.to = to
            mapping.pin.panes = panes
            owner(&mapping.pin.owner)
            return mapping
        }
        let mappings = DataCoreGuestMappings([
            pin("wide", "wide-1") { $0.profile = "Default" },
            pin("wide", "wide-2") { $0.profile = "Profile 1" },
            pin("two", "two-a", panes: ["two-a", "two-b"]) { $0.profile = "Default" },
            pin("three", "three-b", panes: ["three-a", "three-b", "three-c"]) { $0.profile = "Default" },
        ], owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId))

        func target(_ id: String, _ profile: String) -> DataCoreGuestMappings.Pin? {
            guard case .pin(let pin) = mappings.target(of: id, at: PinPlace(profileId: profile, spaceId: "s")) else {
                return nil
            }
            return pin
        }
        XCTAssertEqual(target("wide", "Default")?.id, "wide-1")
        XCTAssertEqual(target("wide", "Profile 1")?.id, "wide-2")
        XCTAssertEqual(mappings.target(of: "wide", at: PinPlace(profileId: "Profile 2", spaceId: "s")), .ambiguous)
        // One target is taken wherever the tab is.
        XCTAssertEqual(target("two", "Profile 2")?.id, "two-a")
        XCTAssertEqual(target("two", "Default")?.splitPartnerId, "two-b")
        XCTAssertEqual(target("two", "Default")?.splitPaneIds, [])
        XCTAssertNil(target("three", "Default")?.splitPartnerId)
        XCTAssertEqual(target("three", "Default")?.splitPaneIds, ["three-a", "three-b", "three-c"])
        XCTAssertEqual(mappings.target(of: "unknown", at: PinPlace(profileId: "Default", spaceId: "s")), .none)
    }

    // MARK: An unfinished guest import of the earlier version

    /// A journal as the earlier version encoded it, with fields that this
    /// version does not read.
    private func writeJournal(phase: String, bookmarks: [String: String], target: String? = nil,
                              operation: UUID = UUID()) throws -> UUID {
        let json: [String: Any] = [
            "operationID": operation.uuidString, "sourceUserID": "default-account-id",
            "targetUserID": target ?? account, "phase": phase,
            "snapshot": ["snapshotID": UUID().uuidString, "capturedAt": 780_000_000.5],
            "mappings": [
                "profileIDs": ["Default": "Default"], "spaceIDs": ["default-space": "default-space"],
                "bookmarkGUIDs": bookmarks,
                "pinnedTargets": [["sourceGUID": "p", "targetGUID": "kept-pin", "targetIndex": 0,
                                   "shouldInsert": false, "isDormant": false] as [String: Any]],
                "pinLineageIDs": [String: String](), "urlRuleTargets": [Any](), "skippedURLRules": [Any](),
                "targetPinnedTabScopeRawValue": "profile", "targetSpaceProfileIDs": [String: String](),
                "insertedProfileIDs": [String](), "insertedSpaceIDs": ["default-space"],
            ] as [String: Any],
        ]
        try FileManager.default.createDirectory(at: journals.fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: journals.fileURL)
        return operation
    }

    /// The rows of the import are in the account: whatever the phase says,
    /// the guest's directory goes and nothing moves again.
    func testAnImportThatReachedTheAccountIsFinishedAndNotRepeated() async throws {
        for phase in ["prepared", "targetImported"] {
            let guest = try await fillGuest()
            let session = try await open(account)
            let imported = try await bookmark("Imported", in: session)
            _ = try writeJournal(phase: phase, bookmarks: [guest.inDefault: imported])
            XCTAssertEqual(try journals.guestAccess(guestDirectory: guestDirectory),
                           .requiresTargetRecovery(targetUserID: account))
            try records.remember(accountID: account)
            let step = await transfer().move(into: session, folderTitle: "x")
            XCTAssertEqual(step, .nothingOwed, phase)
            XCTAssertFalse(exists(guestDirectory), phase)
            XCTAssertFalse(exists(journals.fileURL), phase)
            XCTAssertNil(records.read(), phase)
            XCTAssertEqual(moved.last, guestDirectory, "the screenshots move with it")
            let titles = try await titles(session)
            XCTAssertFalse(titles.contains("First"), phase)
            _ = try await session.close()
            try FileManager.default.createDirectory(at: guestDirectory, withIntermediateDirectories: true)
        }
    }

    /// Nothing of the import is in the account: the guest's data moves the
    /// ordinary way.
    func testAnImportThatNeverReachedTheAccountIsMovedByTheCore() async throws {
        let guest = try await fillGuest()
        let session = try await open(account)
        _ = try writeJournal(phase: "prepared", bookmarks: [guest.inDefault: "never-written"])
        let step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved(let mappings) = step else { return XCTFail("\(step)") }
        XCTAssertNotNil(mappings.bookmarkIDs[guest.inDefault])
        XCTAssertFalse(exists(journals.fileURL))
        _ = try await session.close()
    }

    /// The imported directory was staged and a later guest used a new one:
    /// the staged one goes, and the later guest is moved only by a sign-in
    /// of its own.
    func testALaterGuestBesideAStagedDirectoryStays() async throws {
        let operation = UUID()
        let staged = DataCoreLegacyGuestJournals.stagedDirectory(of: guestDirectory, operationID: operation)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        _ = try await fillGuest()
        let session = try await open(account)
        let imported = try await bookmark("Imported", in: session)
        _ = try writeJournal(phase: "targetImported", bookmarks: ["g": imported], operation: operation)
        XCTAssertEqual(try journals.guestAccess(guestDirectory: guestDirectory),
                       .deferredCleanup(targetUserID: account))
        var step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertFalse(exists(staged))
        XCTAssertFalse(exists(journals.fileURL))
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertEqual(moved, [staged])

        try records.remember(accountID: account)
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
        _ = try await session.close()
    }

    func testAJournalOfAnotherAccountOrOneThatCannotBeReadMovesNothing() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        let operation = try writeJournal(phase: "targetImported", bookmarks: ["g": "t"], target: "auth0|another")
        try records.remember(accountID: account)
        var step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("\(step)") }
        XCTAssertTrue(exists(journals.fileURL) && exists(guestDirectory))

        // With the other account's directory staged, the guest at the ordinary
        // place is a later one, and this account takes it.
        let staged = DataCoreLegacyGuestJournals.stagedDirectory(of: guestDirectory, operationID: operation)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
        XCTAssertTrue(exists(journals.fileURL) && exists(staged), "the other account's cleanup stays due")

        try Data("{".utf8).write(to: journals.fileURL)
        XCTAssertThrowsError(try journals.guestAccess(guestDirectory: guestDirectory))
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("\(step)") }
        XCTAssertTrue(exists(journals.fileURL) && exists(guestDirectory))
        _ = try await session.close()
    }
}

/// The first rows of a synthetic device: one Profile and the captured values
/// of its settings.
private let syntheticFirstRows: DataCoreFirstRows = {
    func captured(_ key: Phi_Host_V1_SettingKey,
                  _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
        var setting = Phi_Host_V1_EditSetting()
        setting.key = key
        fill(&setting)
        return setting
    }
    return DataCoreFirstRows(
        owner: "Default", profiles: [DataCoreNativeProfile(id: "Default", name: "Person 1")], rootTitle: "Bookmarks",
        preferences: [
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
        ])
}()
