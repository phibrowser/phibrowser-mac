// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import SwiftData
import XCTest
@testable import DataCoreAdapter

/// The move of a guest's data into the account at a sign-in from Guest Mode
/// (`DataCoreGuestTransfer`), against the real core on temporary stores.
final class GuestTransferTests: XCTestCase {
    private let account = "auth0|synthetic"
    private var root: URL!
    private var closed = 0
    private var moved: [URL] = []
    private var device: FakeProfiles!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guest-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: guestDirectory, withIntermediateDirectories: true)
        closed = 0
        moved = []
        device = try FakeProfiles(names: [("Default", "Person 1")])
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

    /// Mounts the store of the guest or an account, with its first rows and
    /// the device's Profiles (`device`).
    private func open(_ id: String, rows: Bool = true) async throws -> AccountSession {
        try FileManager.default.createDirectory(at: directory(id), withIntermediateDirectories: true)
        let owner = DataCoreMountOwner(accountID: id, accountBackend: "staging")
        let session = try await AccountSession.open(
            try DataCoreAdmission.request(owner: owner, accountDirectory: directory(id)))
        answerProfiles(of: device, in: session, record: root.appendingPathComponent("profiles-\(id).json"))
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

    /// A legacy store with one bookmark at the guest's place, as an earlier
    /// version left it.
    private func writeLegacyGuest(bookmark guid: String) throws {
        let directory = guestDirectory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        let date = Date(timeIntervalSinceReferenceDate: 780_000_000)
        let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1")
        profile.createdDate = date
        context.insert(profile)
        context.insert(SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                  colorHex: "#808080", iconName: "default", sortOrder: 0,
                                  createdDate: date, updatedDate: date))
        func row(_ guid: String, _ type: Int, parent: TabDataModel?) -> TabDataModel {
            let tab = TabDataModel(title: guid, guid: guid, index: 0, url: URL(string: "https://example.com/")!,
                                   favicon: nil, createdDate: date, updatedDate: date)
            tab.type = type
            tab.profileId = "Default"
            tab.spaceId = "default-space"
            tab.profile = profile
            tab.parent = parent
            context.insert(tab)
            return tab
        }
        let folder = row("root-\(guid)", 3, parent: nil)
        profile.bookmarkRoot = folder
        _ = row(guid, 2, parent: folder)
        context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "profile"))
        try context.save()
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":15,\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("LocalStoreCompatibility.json"))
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

    /// The core skips the rows of a Profile that the account's store holds as
    /// gone, so the store has to know the device's Profiles first.
    func testNothingMovesWhileTheAccountDoesNotKnowTheDevicesProfiles() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        device.readable = false
        var step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("\(step)") }
        XCTAssertEqual(records.read()?.phase, .owed)
        XCTAssertTrue(exists(guestDirectory))
        let before = try await titles(session)
        XCTAssertFalse(before.contains("First"))

        device.readable = true
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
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
        XCTAssertFalse(records.holdsGuest)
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
        XCTAssertTrue(records.holdsGuest)
        XCTAssertEqual(records.guestReturns(), sent)
        XCTAssertEqual(records.read(), sent)
        // The guest opened again before that was settled.
        let reopened = DataCoreGuestTransferRecord(transfer: sent.transfer, accountID: "a", phase: .reopened)
        try records.write(reopened)
        XCTAssertFalse(records.holdsGuest)
        XCTAssertNil(records.guestReturns())
        XCTAssertEqual(records.read(), reopened)
        try records.remember(accountID: "a")
        XCTAssertEqual(records.read()?.phase, .owed)
        XCTAssertNotEqual(records.read()?.transfer, sent.transfer)
        try Data("{".utf8).write(to: records.fileURL)
        XCTAssertNil(records.read())
    }

    // MARK: Guest Mode again

    func testGuestModeStartsEmptyWhenItsDataIsInTheAccount() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.close()

        session = try await open(account)
        let mayOpen = await transfer().settleBeforeGuest(account: session)
        XCTAssertTrue(mayOpen)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertNil(records.read())
        XCTAssertEqual(moved, [guestDirectory])
        // The account has the data, and Guest Mode shows none of it.
        let inAccount = try await titles(session)
        XCTAssertTrue(Set(["First", "Second"]).isSubset(of: inAccount))
        _ = try await session.close()
        let guest = try await open("default-account-id")
        let inGuest = try await titles(guest)
        XCTAssertTrue(Set(["First", "Second"]).isDisjoint(with: inGuest), "\(inGuest)")
        let spaces = try await guest.refresh(.spaces).spaces.spaces
        XCTAssertEqual(spaces.map(\.id), [LocalStore.defaultSpaceId])
        _ = try await guest.close()
    }

    /// The account's store cannot be opened: the guest opens with its data,
    /// and the record says so before.
    func testGuestModeOpensWithItsDataWhenTheTransferCannotBeSettled() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.close()
        let id = try XCTUnwrap(records.read()?.transfer)
        let mayOpen = await transfer().settleBeforeGuest(account: nil)
        XCTAssertTrue(mayOpen)
        XCTAssertEqual(records.read(), DataCoreGuestTransferRecord(transfer: id, accountID: account, phase: .reopened))
        XCTAssertEqual(moved, [])
        let guest = try await open("default-account-id")
        let titles = try await titles(guest)
        XCTAssertTrue(Set(["First", "Second"]).isSubset(of: titles))
        _ = try await guest.close()
    }

    /// The accepted double: the guest of an unsettled transfer to one account
    /// signs in to another.
    func testAGuestThatOpenedAgainMovesIntoAnotherAccountItSignsInTo() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.close()
        _ = await transfer().settleBeforeGuest(account: nil)

        let other = "auth0|another"
        session = try await open(other)
        try records.remember(accountID: other)
        let step = await transfer(to: other).move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
        let end = await transfer(to: other).finish(in: session)
        XCTAssertEqual(end, .retired)
        let inOther = try await titles(session)
        XCTAssertTrue(Set(["First", "Second"]).isSubset(of: inOther))
        _ = try await session.close()
        session = try await open(account)
        let inFirst = try await titles(session)
        XCTAssertTrue(Set(["First", "Second"]).isSubset(of: inFirst))
        _ = try await session.close()
    }

    /// The core retired the guest and its screenshots cannot be moved: Guest
    /// Mode stays closed, and the next try completes.
    func testARetiredGuestWhoseFilesCannotMoveKeepsGuestModeClosed() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        var work = transfer()
        work.moveFiles = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        var mayOpen = await work.settleBeforeGuest(account: session)
        XCTAssertFalse(mayOpen)
        XCTAssertEqual(records.read()?.phase, .sent)
        XCTAssertTrue(exists(guestDirectory))
        mayOpen = await transfer().settleBeforeGuest(account: session)
        XCTAssertTrue(mayOpen)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertNil(records.read())
        _ = try await session.close()
    }

    // MARK: The guest's last writes

    /// A close refuses what the app's queues hold; the sign-in waits for them.
    @MainActor
    func testTheGuestsQueuedWritesAreInItsStoreBeforeItCloses() async throws {
        for waits in [false, true] {
            let session = try await open("default-account-id")
            let model = DataCoreReadModel(session: session)
            let models = CurrentValueSubject<DataCoreReadModel?, Never>(model)
            let bookmarks = DataCoreBookmarkStore(
                models: models.eraseToAnyPublisher(),
                configuration: .init(owners: DataCoreBookmarkOwners(defaultSpace: LocalStore.defaultSpaceId),
                                     importedFolders: DataCoreImportedFolders(arcTitle: "Arc", diaTitle: "Dia"),
                                     canonicalURL: { $0 }, note: { _ in }))
            model.start()
            await eventually { bookmarks.isLoaded && model.spaces != nil }
            let root = BookmarkDestination(
                owner: BookmarkOwner(profileId: "Default", spaceId: LocalStore.defaultSpaceId), parent: .root)
            let tickets = (0..<20).map { index in
                bookmarks.submit(.createBookmark(
                    BookmarkContent(url: "https://\(index).test/", title: "queued \(waits) \(index)", favicon: nil),
                    at: root, index: nil))
            }
            let writer = DataCoreSpaceWriter(model: model, session: session)
            var edited: Phi_Host_V1_Outcome?
            var editHasAnswer = false
            Task {
                edited = try? await writer.edit(space: LocalStore.defaultSpaceId, name: "Edited \(waits)")
                editHasAnswer = true
            }
            if waits {
                let isQuiet = await DataCoreWriteQuiet.wait(stall: .seconds(20)) {
                    model.writesUnderWay + bookmarks.pendingWrites
                }
                XCTAssertTrue(isQuiet)
                XCTAssertTrue(editHasAnswer, "the wait ended before a Space's edit did")
            }
            // The close of the mount (`AccountDataCore.close`).
            model.end()
            models.send(nil)
            _ = try await session.close()
            var taken = 0
            for ticket in tickets where await ticket.answer().isTaken { taken += 1 }
            let guest = try await open("default-account-id")
            let stored = try await titles(guest).filter { $0.hasPrefix("queued \(waits)") }.count
            let name = try await guest.refresh(.spaces).spaces.spaces.first?.name
            XCTAssertEqual(stored, taken)
            if waits {
                XCTAssertEqual(stored, 20)
                // Beside other writes the edit can be refused as stale.
                let isTaken = if case .changed? = edited?.kind { true } else { false }
                XCTAssertEqual(name == "Edited true", isTaken, "\(String(describing: edited))")
            } else {
                XCTAssertLessThan(stored, 20, "without the wait the close loses writes")
            }
            _ = try await guest.close()
        }
    }

    @MainActor
    func testTheWaitGoesOnWhileWritesEndAndStopsWhenNoneDoes() async {
        let start = ContinuousClock.now
        var isQuiet = await DataCoreWriteQuiet.wait(stall: .milliseconds(200)) {
            max(0, 10 - Int((ContinuousClock.now - start) / .milliseconds(100)))
        }
        XCTAssertTrue(isQuiet, "a slow queue that makes progress is waited for")
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(900))

        isQuiet = await DataCoreWriteQuiet.wait(stall: .milliseconds(60)) { 1 }
        XCTAssertFalse(isQuiet)
    }

    /// The transfer could not be settled and the guest opened again: what it
    /// does from then on is its own, whether it changed a row or not.
    func testAGuestThatOpenedAgainIsNotFinishedByALaterMountOfTheAccount() async throws {
        for changes in [false, true] {
            _ = try await fillGuest()
            var session = try await open(account)
            try records.remember(accountID: account)
            _ = await transfer().move(into: session, folderTitle: "x")
            let first = try XCTUnwrap(records.read()?.transfer)
            _ = try await session.close()
            _ = await transfer().settleBeforeGuest(account: nil)
            let guest = try await open("default-account-id")
            if changes { try await bookmark("Later", in: guest) }
            _ = try await guest.close()

            session = try await open(account)
            var step = await transfer().move(into: session, folderTitle: "x")
            XCTAssertEqual(step, .nothingOwed)
            let end = await transfer().finish(in: session)
            XCTAssertEqual(end, .nothingMoved)
            XCTAssertNil(records.read())
            XCTAssertTrue(exists(guestDirectory))
            XCTAssertEqual(moved, [])

            // A new sign-in from Guest Mode is what asks again.
            try records.remember(accountID: account)
            XCTAssertNotEqual(records.read()?.transfer, first)
            step = await transfer().move(into: session, folderTitle: "x")
            let all = try await titles(session)
            XCTAssertEqual(all.filter { $0 == "First" }.count, 1)
            if changes {
                XCTAssertEqual(step, .kept(.changedAfterTransfer))
                XCTAssertTrue(exists(guestDirectory))
            } else {
                guard case .moved = step else { return XCTFail("\(step)") }
                let end = await transfer().finish(in: session)
                XCTAssertEqual(end, .retired)
                XCTAssertFalse(exists(guestDirectory))
                XCTAssertEqual(moved, [guestDirectory])
                moved = []
                _ = try await session.close()
                try FileManager.default.removeItem(at: directory(account))
            }
            if changes { _ = try await session.close() }
        }
    }

    func testGuestModeKeepsDataThatNeverReachedTheAccount() async throws {
        _ = try await fillGuest()
        let session = try await open(account)
        try records.write(DataCoreGuestTransferRecord(transfer: UUID(), accountID: account, phase: .sent))
        let mayOpen = await transfer().settleBeforeGuest(account: session)
        XCTAssertTrue(mayOpen)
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
        let mayOpen = await transfer().settleBeforeGuest(account: nil)
        XCTAssertTrue(mayOpen)
        XCTAssertFalse(exists(guestDirectory))
        XCTAssertNil(records.read())
    }

    // MARK: A backup and a restore of the data folder

    /// A transfer is unfinished work of the data folder until it ended or the
    /// guest is the user's own again (`DataCoreResumableWork`).
    func testATransferKeepsTheDataFolderFromABackupUntilItIsSettled() throws {
        func busy() -> DataCoreFolderRest.Busy? { DataCoreFolderRest.recorded(dataRoot: root) }
        XCTAssertNil(busy())
        for (phase, expected) in [(DataCoreGuestTransferRecord.Phase.owed, DataCoreFolderRest.Busy.unfinished),
                                  (.sent, .unfinished), (.reopened, nil)] {
            try records.write(DataCoreGuestTransferRecord(transfer: UUID(), accountID: account, phase: phase))
            XCTAssertEqual(busy(), expected, "\(phase)")
        }
        // One that is no record counts, until Guest Mode opens the guest.
        try Data("{".utf8).write(to: records.fileURL)
        XCTAssertEqual(busy(), .unfinished)
        XCTAssertNil(records.guestReturns())
        XCTAssertNil(busy())
    }

    /// A backup from before the sign-in brings the guest back beside an
    /// account that knows nothing of it. Nothing moves by itself, and the
    /// guest's next sign-in moves it once.
    func testARestoredGuestMovesOnlyByItsNextSignIn() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        _ = try await session.close()
        let backup = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let safety = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { for url in [backup, safety] { try? FileManager.default.removeItem(at: url) } }
        try DataCoreFolderCopy.copy(from: root, to: backup)

        for restored in [false, true] {
            if restored {
                try DataCoreFolderSwap.replace(root, with: backup, safety: safety)
                XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))
                session = try await open(account)
                let step = await transfer().move(into: session, folderTitle: "x")
                XCTAssertEqual(step, .nothingOwed)
                let inAccount = try await titles(session)
                XCTAssertTrue(Set(["First", "Second"]).isDisjoint(with: inAccount))
                _ = try await session.close()
                let guest = try await open("default-account-id")
                let inGuest = try await titles(guest)
                XCTAssertTrue(Set(["First", "Second"]).isSubset(of: inGuest))
                _ = try await guest.close()
            }
            session = try await open(account)
            try records.remember(accountID: account)
            let step = await transfer().move(into: session, folderTitle: "x")
            guard case .moved = step else { return XCTFail("\(step)") }
            let end = await transfer().finish(in: session)
            XCTAssertEqual(end, .retired)
            XCTAssertFalse(exists(guestDirectory))
            let all = try await titles(session)
            XCTAssertEqual(all.filter { $0 == "First" }.count, 1)
            _ = try await session.close()
        }
    }

    /// The folder as it stood between the core's finish and the removal of the
    /// guest's directory, at another path, which is not the one that the core
    /// recorded. No backup is made of it and none with it is imported; a copy
    /// by other means ends in the cleanup, in Guest Mode and signed in.
    func testACopyWithARetiredGuestEndsInTheCleanup() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.finishGuestTransfer(transfer: try XCTUnwrap(records.read()?.transfer))
        _ = try await session.close()
        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)

        let original: URL = root
        let copies = (0..<3).map { _ in
            original.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        }
        defer { for url in copies { try? FileManager.default.removeItem(at: url) } }
        for copy in copies { try DataCoreFolderCopy.copy(from: original, to: copy) }
        try FileManager.default.removeItem(at: original)
        for (index, copy) in copies.enumerated() {
            root = copy
            moved = []
            if index == 0 {
                // The account's store cannot be opened.
                let mayOpen = await transfer().settleBeforeGuest(account: nil)
                XCTAssertTrue(mayOpen)
            } else {
                session = try await open(account)
                if index == 1 {
                    let mayOpen = await transfer().settleBeforeGuest(account: session)
                    XCTAssertTrue(mayOpen)
                } else {
                    let step = await transfer().move(into: session, folderTitle: "x")
                    XCTAssertEqual(step, .moved(.empty))
                    let end = await transfer().finish(in: session)
                    XCTAssertEqual(end, .retired)
                }
                _ = try await session.close()
            }
            XCTAssertEqual(moved, [guestDirectory], "\(index)")
            XCTAssertFalse(exists(guestDirectory), "\(index)")
            XCTAssertNil(records.read(), "\(index)")
            XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root), "\(index)")
            let guest = try await open("default-account-id")
            let inGuest = try await titles(guest)
            XCTAssertTrue(Set(["First", "Second"]).isDisjoint(with: inGuest), "\(index)")
            _ = try await guest.close()
            session = try await open(account)
            let all = try await titles(session)
            XCTAssertEqual(all.filter { $0 == "First" }.count, 1, "\(index)")
            _ = try await session.close()
        }
    }

    /// A backup of a guest that opened again before its transfer was settled,
    /// restored at another path: the guest keeps its data, nothing moves by
    /// itself, and its next sign-in ends the transfer without a second copy.
    func testARestoredGuestOfAnUnsettledTransferEndsWithItsNextSignIn() async throws {
        _ = try await fillGuest()
        var session = try await open(account)
        try records.remember(accountID: account)
        _ = await transfer().move(into: session, folderTitle: "x")
        _ = try await session.close()
        _ = await transfer().settleBeforeGuest(account: nil)
        XCTAssertEqual(records.read()?.phase, .reopened)
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))

        let original: URL = root
        let copy = original.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DataCoreFolderCopy.copy(from: original, to: copy)
        try FileManager.default.removeItem(at: original)
        root = copy
        session = try await open(account)
        var step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertNil(records.read())
        XCTAssertTrue(exists(guestDirectory))

        try records.remember(accountID: account)
        step = await transfer().move(into: session, folderTitle: "x")
        guard case .moved = step else { return XCTFail("\(step)") }
        let end = await transfer().finish(in: session)
        XCTAssertEqual(end, .retired)
        XCTAssertFalse(exists(guestDirectory))
        let all = try await titles(session)
        XCTAssertEqual(all.filter { $0 == "First" }.count, 1)
        _ = try await session.close()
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
        // The guest's default Space can be a new Space of the account.
        let moved = DataCoreGuestMappings([
            pin("p", "p-1") { $0.space = .with { $0.profile = "Default"; $0.space.space = "moved-default" } },
            pin("p", "p-2") { $0.space = .with { $0.profile = "Default"; $0.space.space = "work" } },
        ], owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId))
        guard case .pin(let atMoved) = moved.target(of: "p", at: PinPlace(profileId: "Default", spaceId: "moved-default"))
        else { return XCTFail("no Pin at the moved default Space") }
        XCTAssertEqual(atMoved.id, "p-1")
        XCTAssertTrue(moved.moves("p"))
        XCTAssertFalse(moved.moves("unknown"))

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
            try writeLegacyGuest(bookmark: "First")
            let session = try await open(account)
            let imported = try await bookmark("Imported", in: session)
            _ = try writeJournal(phase: phase, bookmarks: ["First": imported])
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

    /// The import completed and the user deleted its rows since: they do not
    /// come back.
    func testACompletedImportIsNotRepeatedWhenItsRowsAreGone() async throws {
        for phase in ["targetImported", "sourceDirectoryStaged"] {
            let operation = try writeJournal(phase: phase, bookmarks: ["imported": "deleted-since"])
            let staged = DataCoreLegacyGuestJournals.stagedDirectory(of: guestDirectory, operationID: operation)
            if phase == "targetImported" {
                try writeLegacyGuest(bookmark: "imported")
            } else {
                try? FileManager.default.removeItem(at: guestDirectory)
                try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
            }
            let session = try await open(account)
            let step = await transfer().move(into: session, folderTitle: "x")
            XCTAssertEqual(step, .nothingOwed, phase)
            XCTAssertNil(records.read(), phase)
            XCTAssertFalse(exists(guestDirectory) || exists(staged) || exists(journals.fileURL), phase)
            let titles = try await titles(session)
            XCTAssertFalse(titles.contains("imported"), phase)
            _ = try await session.close()
        }
    }

    /// The earlier version's cleanup deletes the staged directory before the
    /// journal. After a quit between them nothing but its rows says whose the
    /// directory at the ordinary place is.
    func testALaterGuestIsKeptWhenTheStagedDirectoryIsAlreadyGone() async throws {
        try writeLegacyGuest(bookmark: "later")
        let session = try await open(account)
        let imported = try await bookmark("Imported", in: session)
        _ = try writeJournal(phase: "targetImported", bookmarks: ["imported": imported])
        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertTrue(exists(guestDirectory))
        XCTAssertEqual(moved, [])
        XCTAssertFalse(exists(journals.fileURL))
        XCTAssertEqual(try journals.guestAccess(guestDirectory: guestDirectory), .unrestricted)
        _ = try await session.close()
    }

    /// This version's own cleanup says that the directory was staged before
    /// it deletes it.
    func testTheJournalNamesTheStagedDirectoryBeforeItIsDeleted() async throws {
        try writeLegacyGuest(bookmark: "imported")
        let session = try await open(account)
        let imported = try await bookmark("Imported", in: session)
        let operation = try writeJournal(phase: "targetImported", bookmarks: ["imported": imported])
        let staged = DataCoreLegacyGuestJournals.stagedDirectory(of: guestDirectory, operationID: operation)
        let file = guestDirectory.appendingPathComponent("locked")
        try Data().write(to: file)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        let lockedFile = staged.appendingPathComponent("locked")
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: lockedFile.path) }

        let step = await transfer().move(into: session, folderTitle: "x")
        guard case .later = step else { return XCTFail("\(step)") }
        XCTAssertTrue(exists(staged))
        XCTAssertEqual(try journals.read()?.phase, .sourceDirectoryStaged)
        XCTAssertEqual(try journals.guestAccess(guestDirectory: guestDirectory),
                       .deferredCleanup(targetUserID: account))
        _ = try await session.close()
    }

    /// The earlier version imported the guest, and its legacy store cannot be
    /// read to tell whether the directory is that guest's: nothing moves or
    /// goes until it can.
    func testAGuestWhoseIdentityCannotBeProvedNeitherMovesNorGoes() async throws {
        try writeLegacyGuest(bookmark: "First")
        let session = try await open(account)
        let imported = try await bookmark("Imported", in: session)
        _ = try writeJournal(phase: "targetImported", bookmarks: ["First": imported])
        let folder = guestDirectory.appendingPathComponent("localDB", isDirectory: true)
        let store = folder.appendingPathComponent("LocalStore.sqlite")
        for (locked, open) in [(store, 0o600), (folder, 0o700)] {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: open], ofItemAtPath: locked.path) }
            try records.remember(accountID: account)
            let step = await transfer().move(into: session, folderTitle: "x")
            guard case .later = step else { return XCTFail("\(step)") }
            XCTAssertTrue(exists(journals.fileURL) && exists(guestDirectory))
            XCTAssertNil(records.read(), "nothing is owed for a guest that may be the imported one")
            XCTAssertEqual(moved, [])
        }
        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertFalse(exists(journals.fileURL) || exists(guestDirectory))
        let all = try await titles(session)
        XCTAssertFalse(all.contains("First"))
        _ = try await session.close()
    }

    /// Nothing of the import is in the account, and a guest is at the
    /// ordinary place beside the staged directory: the journal does not speak
    /// for that guest.
    func testAGuestBesideAStagedDirectoryNeedsASignInOfItsOwn() async throws {
        let operation = UUID()
        let staged = DataCoreLegacyGuestJournals.stagedDirectory(of: guestDirectory, operationID: operation)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        _ = try await fillGuest()
        let session = try await open(account)
        _ = try writeJournal(phase: "prepared", bookmarks: ["g": "never-written"], operation: operation)
        let step = await transfer().move(into: session, folderTitle: "x")
        XCTAssertEqual(step, .nothingOwed)
        XCTAssertNil(records.read())
        XCTAssertTrue(exists(guestDirectory) && exists(staged) && exists(journals.fileURL))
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
