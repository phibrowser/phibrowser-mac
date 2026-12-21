// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import SwiftData
import XCTest

@testable import DataCoreAdapter

/// The carry-over of an imported legacy store's tab archives into the
/// account's legacy-format shell (`DataCoreArchiveCarryOver`), after a real
/// import with the core. Every directory is temporary, the legacy stores are
/// synthetic, and the shell is a container on the shell's place in the
/// temporary account directory, as `Account.localStorage` opens it.
final class ArchiveCarryOverTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    private struct Account {
        let directory: URL
        let suite: String
        let owner: DataCoreMountOwner
    }

    private func account(id: String = "archive-account") throws -> Account {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-archive-carry-over-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let suite = "data-core-archive-carry-over-\(UUID().uuidString)"
        suites.append(suite)
        let directory = root.appendingPathComponent("users/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return Account(directory: directory, suite: suite,
                       owner: DataCoreMountOwner(accountID: id, accountBackend: "staging"))
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    private static let payload = "ARCHIVED-TAB-PAYLOAD"

    /// The rows that the legacy store holds, field by field.
    private static let legacyRows = DataCoreArchiveCarryOver.Rows(
        archives: [
            .init(id: "archive-0", profileId: "Default", spaceId: "work", archivedAt: date(50),
                  reason: "autoArchived", payload: Data((payload + "-0").utf8), isPending: false),
            .init(id: "archive-1", profileId: "Default", spaceId: "default-space", archivedAt: date(51.5),
                  reason: "manuallyArchived", payload: Data((payload + "-1 \u{0} 工作").utf8), isPending: true),
        ],
        preferences: [
            .init(profileId: "Default", idleMinutes: 720, enabledAt: date(52)),
            .init(profileId: "Profile 1", idleMinutes: 0, enabledAt: nil),
        ],
        activity: [
            .init(key: "Default\u{1F}work\u{1F}https://a.example/", profileId: "Default", lastUsedAt: date(60)),
            .init(key: "Default\u{1F}work\u{1F}https://b.example/", profileId: "Default", lastUsedAt: date(61)),
            .init(key: "Default\u{1F}default-space\u{1F}https://c.example/", profileId: "Default",
                  lastUsedAt: date(62)),
        ])

    /// A legacy store of format 15 (or 14 with `format14`) in `localDB`, with
    /// a Profile, a Space and a bookmark, and, at format 15, `legacyRows`.
    private func writeLegacyStore(_ account: Account, format14: Bool = false) throws {
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("LocalStore.sqlite")
        if format14 {
            let schema = Schema(versionedSchema: TabDataModelSchemaV14.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = ModelContext(container)
            let profile = TabDataModelSchemaV14.ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "P")
            profile.createdDate = Self.date(1)
            context.insert(profile)
            context.insert(TabDataModelSchemaV14.SpaceModel(spaceId: "default-space", profileId: "Default",
                                                            name: "Space", colorHex: "#808080", iconName: "default",
                                                            sortOrder: 0, createdDate: Self.date(2),
                                                            updatedDate: Self.date(3)))
            let root = TabDataModelSchemaV14.TabDataModel(title: "Bookmarks", guid: "root", index: 0,
                                                          url: URL(string: "https://example.com/")!, favicon: nil,
                                                          createdDate: Self.date(4), updatedDate: Self.date(5))
            root.type = 3
            root.profileId = "Default"
            root.spaceId = "default-space"
            root.profile = profile
            context.insert(root)
            profile.bookmarkRoot = root
            context.insert(TabDataModelSchemaV14.BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
            try context.save()
        } else {
            let container = try ModelContainer(
                for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
                BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
                TabArchiveActivityModel.self,
                migrationPlan: TabDataModelMigrationPlan.self, configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "P")
            profile.createdDate = Self.date(1)
            context.insert(profile)
            for (index, id) in ["default-space", "work"].enumerated() {
                context.insert(SpaceModel(spaceId: id, profileId: "Default", name: id, colorHex: "#808080",
                                          iconName: "default", sortOrder: index, createdDate: Self.date(2),
                                          updatedDate: Self.date(3)))
            }
            let root = TabDataModel(title: "Bookmarks", guid: "root", index: 0, url: URL(string: "https://example.com/")!,
                                    favicon: nil, createdDate: Self.date(4), updatedDate: Self.date(5))
            root.type = 3
            root.profileId = "Default"
            root.spaceId = "default-space"
            root.profile = profile
            context.insert(root)
            profile.bookmarkRoot = root
            context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
            for row in Self.legacyRows.archives {
                context.insert(TabArchiveModel(id: row.id, profileId: row.profileId, spaceId: row.spaceId,
                                               archivedAt: row.archivedAt, reason: row.reason, payload: row.payload,
                                               isPending: row.isPending))
            }
            for row in Self.legacyRows.preferences {
                let preference = TabArchivePreferenceModel(profileId: row.profileId)
                preference.idleMinutes = row.idleMinutes
                preference.enabledAt = row.enabledAt
                context.insert(preference)
            }
            for row in Self.legacyRows.activity {
                context.insert(TabArchiveActivityModel(key: row.key, profileId: row.profileId, lastUsedAt: row.lastUsedAt))
            }
            try context.save()
        }
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":\(format14 ? 14 : 15),\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("LocalStoreCompatibility.json"))
    }

    /// Imports the account's legacy store with the real core.
    private func importLegacyStore(_ account: Account) {
        DataCoreDeviceDefaultsSeal.ensure(
            dataRoot: DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: account.directory),
            persistentDomain: { [suite = account.suite] in UserDefaults().persistentDomain(forName: suite) })
        let driver = DataCoreMigrationDriver(
            accountDirectory: account.directory, backend: account.owner.backend, storageID: account.owner.storageID,
            appBuild: "1", isStopped: { false },
            devicePersistentDomain: { [suite = account.suite] in UserDefaults().persistentDomain(forName: suite) })
        XCTAssertEqual(driver.run(), .activated)
    }

    /// SHA-256 of every file of the legacy store, by path.
    private func legacyDigests(_ account: Account) -> [String: Data] {
        let directory = account.directory.appendingPathComponent("localDB")
        var out: [String: Data] = [:]
        for entry in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(entry)) {
                out[entry] = Data(SHA256.hash(data: data))
            }
        }
        return out
    }

    /// The account's shell, as `LocalStore` opens it at its place.
    private func shell(_ account: Account) throws -> ModelContainer {
        let directory = DataCoreAdmission.legacyShellDirectory(in: account.directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
    }

    private struct Crash: Error {}

    /// The shell's writer: each step one context, the merge saved as one
    /// transaction; with `crashInMerge`, the merge throws before its save,
    /// as a crash inside the transaction leaves nothing of it.
    private func writer(_ shell: ModelContainer, crashInMerge: Bool = false) -> DataCoreArchiveCarryOver.Writer {
        DataCoreArchiveCarryOver.Writer(
            isCarried: { try DataCoreArchiveCarryOver.isCarried(in: ModelContext(shell)) },
            merge: { rows in
                let context = ModelContext(shell)
                let outcome = try DataCoreArchiveCarryOver.merge(rows, into: context)
                if crashInMerge { throw Crash() }
                try context.save()
                return outcome
            })
    }

    /// The shell's rows of the three entities, without the completion mark.
    private func shellRows(_ shell: ModelContainer) throws -> DataCoreArchiveCarryOver.Rows {
        let context = ModelContext(shell)
        return DataCoreArchiveCarryOver.Rows(
            archives: try context.fetch(FetchDescriptor<TabArchiveModel>(sortBy: [SortDescriptor(\.id)])).map {
                .init(id: $0.id, profileId: $0.profileId, spaceId: $0.spaceId, archivedAt: $0.archivedAt,
                      reason: $0.reason, payload: $0.payload, isPending: $0.isPending)
            },
            preferences: try context.fetch(FetchDescriptor<TabArchivePreferenceModel>(sortBy: [SortDescriptor(\.profileId)])).map {
                .init(profileId: $0.profileId, idleMinutes: $0.idleMinutes, enabledAt: $0.enabledAt)
            },
            activity: try context.fetch(FetchDescriptor<TabArchiveActivityModel>(sortBy: [SortDescriptor(\.key)]))
                .filter { $0.key != DataCoreArchiveCarryOver.completionMarkKey }
                .map { .init(key: $0.key, profileId: $0.profileId, lastUsedAt: $0.lastUsedAt) })
    }

    private func sorted(_ rows: DataCoreArchiveCarryOver.Rows) -> DataCoreArchiveCarryOver.Rows {
        DataCoreArchiveCarryOver.Rows(archives: rows.archives.sorted { $0.id < $1.id },
                                      preferences: rows.preferences.sorted { $0.profileId < $1.profileId },
                                      activity: rows.activity.sorted { $0.key < $1.key })
    }

    private func sourceExists(_ account: Account) -> Bool {
        FileManager.default.fileExists(atPath: DataCoreArchiveCarryOver.sourceDirectory(in: account.directory).path)
    }

    private static let allCarried = DataCoreArchiveCarryOver.Outcome.carried(.init(archives: 2, preferences: 2, activity: 3))

    // MARK: Witnesses

    /// After the import, the shell holds every archive, setting and last-use
    /// time with all its fields; the import's sealed copy waited for it and is
    /// gone after it; the legacy files are only read; the log holds counts and
    /// no content; a second run carries nothing.
    func testTheArchivesOfAnImportedStoreArriveInTheShellWithAllTheirFields() async throws {
        let account = try account()
        try writeLegacyStore(account)
        let before = legacyDigests(account)
        importLegacyStore(account)
        XCTAssertTrue(sourceExists(account), "the activation keeps the sealed copy for the carry-over")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: account.directory.appendingPathComponent("core/migration").path), ["marker.json"])
        let shell = try shell(account)
        var notes: [String] = []
        let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell),
                                                         note: { notes.append($0) })
        XCTAssertEqual(outcome, Self.allCarried)
        XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows))
        XCTAssertTrue(try DataCoreArchiveCarryOver.isCarried(in: ModelContext(shell)))
        XCTAssertFalse(sourceExists(account), "the copy goes once the mark is there")
        XCTAssertEqual(legacyDigests(account), before)
        XCTAssertTrue(notes.contains { $0.contains("2 archives") && $0.contains("3 last-use times") }, "\(notes)")
        for text in [Self.payload, "archive-0", "a.example", "Profile 1"] {
            XCTAssertFalse(notes.contains { $0.contains(text) }, text)
        }

        let again = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
        XCTAssertEqual(again, .alreadyCarried)
        XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows))
    }

    /// A crash after each step, and one inside the merge's transaction, ends
    /// at the next run with every row once.
    func testAStopAfterEachStepOrInsideTheMergeEndsWithEveryRowOnce() async throws {
        let stops: [DataCoreArchiveCarryOver.Step?] = [.sourcePrepared, .rowsRead, nil, .merged]
        for stop in stops {
            let account = try account()
            try writeLegacyStore(account)
            importLegacyStore(account)
            let shell = try shell(account)
            let first = await DataCoreArchiveCarryOver.run(
                accountDirectory: account.directory, writer: writer(shell, crashInMerge: stop == nil),
                stop: { $0 == stop })
            if stop == nil {
                guard case .failed = first else { return XCTFail("a crash inside the merge fails the run") }
                XCTAssertEqual(try shellRows(shell), .empty, "nothing of the transaction is left")
            } else {
                XCTAssertEqual(first, .stopped, "\(String(describing: stop))")
            }
            XCTAssertTrue(sourceExists(account), "the copy stays until the run after the mark")
            let second = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
            XCTAssertEqual(second, stop == .merged ? .alreadyCarried : Self.allCarried, "\(String(describing: stop))")
            XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows), "\(String(describing: stop))")
            XCTAssertFalse(sourceExists(account))
        }
    }

    /// What the user did after the switch wins: a Profile's setting that the
    /// user chose before the rows arrived is kept, a last-use time only moves
    /// later, and once the mark is there an archive that the user restored or
    /// deleted and a setting that the user changed are never carried again,
    /// also after a crash between the merge and the removal of the copy.
    func testWhatTheUserDidAfterTheSwitchIsNeverOverwrittenOrDuplicated() async throws {
        let account = try account()
        try writeLegacyStore(account)
        importLegacyStore(account)
        let shell = try shell(account)
        let user = ModelContext(shell)
        let off = TabArchivePreferenceModel(profileId: "Default")
        off.idleMinutes = 0
        user.insert(off)
        let laterKey = Self.legacyRows.activity[0].key
        let earlierKey = Self.legacyRows.activity[1].key
        user.insert(TabArchiveActivityModel(key: laterKey, profileId: "Default", lastUsedAt: Self.date(1000)))
        user.insert(TabArchiveActivityModel(key: earlierKey, profileId: "Default", lastUsedAt: Self.date(1)))
        user.insert(TabArchiveModel(id: "new-archive", profileId: "Default", spaceId: "work", archivedAt: Self.date(900),
                                    reason: "autoArchived", payload: Data("new".utf8), isPending: false))
        try user.save()

        let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell),
                                                         stop: { $0 == .merged })
        XCTAssertEqual(outcome, .stopped)
        let rows = try shellRows(shell)
        XCTAssertEqual(rows.archives.map(\.id), ["archive-0", "archive-1", "new-archive"])
        XCTAssertEqual(rows.preferences.first { $0.profileId == "Default" },
                       .init(profileId: "Default", idleMinutes: 0, enabledAt: nil), "the user's choice is kept")
        XCTAssertEqual(rows.preferences.first { $0.profileId == "Profile 1" }, Self.legacyRows.preferences[1])
        XCTAssertEqual(rows.activity.first { $0.key == laterKey }?.lastUsedAt, Self.date(1000), "never earlier")
        XCTAssertEqual(rows.activity.first { $0.key == earlierKey }?.lastUsedAt, Self.date(61), "moved later")

        // The user restores one archive, deletes another and turns Auto
        // Archive on; the next binds carry nothing.
        let after = ModelContext(shell)
        for row in try after.fetch(FetchDescriptor<TabArchiveModel>()) where row.id != "new-archive" {
            after.delete(row)
        }
        try after.fetch(FetchDescriptor<TabArchivePreferenceModel>()).first { $0.profileId == "Default" }?.idleMinutes = 1440
        try after.save()
        for _ in 0..<2 {
            let again = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
            XCTAssertEqual(again, .alreadyCarried)
        }
        let final = try shellRows(shell)
        XCTAssertEqual(final.archives.map(\.id), ["new-archive"])
        XCTAssertEqual(final.preferences.first { $0.profileId == "Default" }?.idleMinutes, 1440)
        XCTAssertFalse(sourceExists(account))
    }

    /// An import that an earlier build activated kept no copy: the run takes
    /// a byte copy of the retained legacy store (a partial copy that a crash
    /// left is replaced), never touches the legacy files, and removes the copy.
    func testWithoutTheSealedCopyTheRetainedStoreIsReadByAByteCopy() async throws {
        let account = try account()
        try writeLegacyStore(account)
        let before = legacyDigests(account)
        importLegacyStore(account)
        try FileManager.default.removeItem(at: DataCoreArchiveCarryOver.sourceDirectory(in: account.directory))
        let partial = account.directory.appendingPathComponent("core/legacy-archive-source.partial", isDirectory: true)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data("torn".utf8).write(to: partial.appendingPathComponent("LocalStore.sqlite"))
        let shell = try shell(account)
        let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
        XCTAssertEqual(outcome, Self.allCarried)
        XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows))
        XCTAssertEqual(legacyDigests(account), before, "the retained store is only read")
        XCTAssertFalse(sourceExists(account))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
    }

    /// A compatibility record that lags behind the store (the legacy client
    /// writes it after the store's migration) hides no archive.
    func testARecordThatLagsBehindTheStoreHidesNoArchive() async throws {
        for keepsCopy in [true, false] {
            let account = try account()
            try writeLegacyStore(account)
            try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":14,\"backups\":[]}".utf8)
                .write(to: account.directory.appendingPathComponent("localDB/LocalStoreCompatibility.json"))
            importLegacyStore(account)
            if !keepsCopy {
                try FileManager.default.removeItem(at: DataCoreArchiveCarryOver.sourceDirectory(in: account.directory))
            }
            let shell = try shell(account)
            let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
            XCTAssertEqual(outcome, Self.allCarried)
            XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows))
        }
    }

    /// A store older than format 15 has no archive entities: the run writes
    /// only the mark, whether it reads the sealed copy or the retained store.
    func testAStoreOlderThanFormat15HasNothingToCarry() async throws {
        for keepsCopy in [true, false] {
            let account = try account()
            try writeLegacyStore(account, format14: true)
            importLegacyStore(account)
            if !keepsCopy {
                try FileManager.default.removeItem(at: DataCoreArchiveCarryOver.sourceDirectory(in: account.directory))
            }
            let shell = try shell(account)
            let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
            XCTAssertEqual(outcome, .carried(.init()))
            XCTAssertEqual(try shellRows(shell), .empty)
            XCTAssertTrue(try DataCoreArchiveCarryOver.isCarried(in: ModelContext(shell)))
            XCTAssertFalse(sourceExists(account))
        }
    }

    /// The guest's legacy store is imported into the guest's store, and its
    /// archives go to the guest's shell in the same way.
    func testTheGuestsArchivesAreCarriedIntoTheGuestsShell() async throws {
        let guest = try account(id: DataCoreMountOwner.guestStorageID)
        XCTAssertEqual(guest.owner, .guest)
        try writeLegacyStore(guest)
        importLegacyStore(guest)
        let shell = try shell(guest)
        let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: guest.directory, writer: writer(shell))
        XCTAssertEqual(outcome, Self.allCarried)
        XCTAssertEqual(try shellRows(shell), sorted(Self.legacyRows))
    }

    /// Before the activation, and for a directory that had no legacy data,
    /// nothing is carried and nothing is written.
    func testWithoutAnImportedClaimNothingIsCarried() async throws {
        let account = try account()
        try writeLegacyStore(account)
        let shell = try shell(account)
        let before = await DataCoreArchiveCarryOver.run(accountDirectory: account.directory, writer: writer(shell))
        XCTAssertEqual(before, .notImported)
        let fresh = try self.account()
        _ = try DataCoreAdmission.request(owner: fresh.owner, accountDirectory: fresh.directory)
        let freshShell = try self.shell(fresh)
        let outcome = await DataCoreArchiveCarryOver.run(accountDirectory: fresh.directory, writer: writer(freshShell))
        XCTAssertEqual(outcome, .notImported)
        XCTAssertFalse(try DataCoreArchiveCarryOver.isCarried(in: ModelContext(shell)))
        XCTAssertFalse(try DataCoreArchiveCarryOver.isCarried(in: ModelContext(freshShell)))
    }

    /// The shell keeps the writes of the tab archive's rows once the core
    /// owns the account, and of nothing else.
    func testTheShellKeepsOnlyTheTabArchivesRows() {
        XCTAssertTrue(DataCoreDataGuards.shellKeepsWrites(of: TabArchiveModel(
            id: "a", profileId: "Default", spaceId: "s", archivedAt: Self.date(0), reason: "autoArchived",
            payload: Data(), isPending: false)))
        XCTAssertTrue(DataCoreDataGuards.shellKeepsWrites(of: TabArchivePreferenceModel(profileId: "Default")))
        XCTAssertTrue(DataCoreDataGuards.shellKeepsWrites(of: TabArchiveActivityModel(
            key: "k", profileId: "Default", lastUsedAt: Self.date(0))))
        XCTAssertFalse(DataCoreDataGuards.shellKeepsWrites(of: SpaceModel(
            spaceId: "s", profileId: "Default", name: "n", colorHex: "#000000", iconName: "default", sortOrder: 0,
            createdDate: Self.date(0), updatedDate: Self.date(0))))
        XCTAssertFalse(DataCoreDataGuards.shellKeepsWrites(of: ProfileModel(guid: "g", profileId: "Default",
                                                                            displayName: "P")))
        XCTAssertFalse(DataCoreDataGuards.shellKeepsWrites(of: BrowserDataSettingsModel(pinnedTabScopeRawValue: "space")))
    }
}
