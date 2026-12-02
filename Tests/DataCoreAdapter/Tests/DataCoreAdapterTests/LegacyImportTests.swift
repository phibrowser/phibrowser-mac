// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import SQLite3
import SwiftData
import XCTest

@testable import DataCoreAdapter

/// The import of an account's legacy data (M6-6) with the real core: a
/// synthetic legacy store written by the kept V14 models in a temporary
/// account directory, as the released legacy client leaves an account that
/// never set up sync (`localDB/LocalStore.sqlite` with its sidecars and its
/// compatibility record, no `sync/`), and the driver that exports it,
/// builds, verifies and activates it. Nothing here touches the user's data:
/// every directory is temporary and the device's defaults are a suite of
/// the test.
final class LegacyImportTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    // MARK: A synthetic legacy account

    private struct Account {
        let directory: URL
        let device: UserDefaults
        let owner: DataCoreMountOwner
    }

    private func account() throws -> Account {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-legacy-import-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let directory = root.appendingPathComponent("users/legacy-account", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "data-core-legacy-import-\(UUID().uuidString)"
        suites.append(suite)
        return Account(directory: directory, device: UserDefaults(suiteName: suite)!,
                       owner: DataCoreMountOwner(accountID: "legacy-account", accountBackend: "staging"))
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    /// Writes a legacy store with the kept models into `account`'s `localDB`.
    private func writeStore(_ account: Account, _ fill: (ModelContext) throws -> Void) throws {
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        try fill(context)
        try context.save()
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":14,\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("LocalStoreCompatibility.json"))
    }

    /// A never-synced account: the default Profile, the default Space and
    /// one more, a root folder for each with bookmarks in a folder, Pins
    /// under the Space scope with a split pair and a dormant Pin, the Pin
    /// scope row and appearance defaults; text with NUL, non-ASCII and empty
    /// values; with `rule`, one URL rule as the earlier version writes it.
    private func neverSynced(_ account: Account, syncIdentity: Bool = false, dangling: Bool = false,
                             rule: Bool = false) throws {
        try writeStore(account) { context in
            let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1 · 工作")
            profile.createdDate = Self.date(1)
            context.insert(profile)
            context.insert(SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                      colorHex: "#808080", iconName: "default", sortOrder: 0,
                                      createdDate: Self.date(2), updatedDate: Self.date(3)))
            let work = SpaceModel(spaceId: "work", profileId: "Default", name: "Work 工作", colorHex: "#123456",
                                  iconName: "phi:work", sortOrder: 1, createdDate: Self.date(4),
                                  updatedDate: Self.date(5))
            context.insert(work)
            var index = 0
            func row(_ guid: String, _ type: Int, _ title: String, url: String = "https://example.com/",
                     space: String?, parent: TabDataModel? = nil) -> TabDataModel {
                index += 1
                let tab = TabDataModel(title: title, guid: guid, index: index, url: URL(string: url)!, favicon: nil,
                                       createdDate: Self.date(Double(10 + index)),
                                       updatedDate: Self.date(Double(20 + index)))
                tab.type = type
                tab.profileId = "Default"
                tab.spaceId = space
                tab.profile = profile
                tab.parent = parent
                context.insert(tab)
                return tab
            }
            let defaultRoot = row("root-default", 3, "Bookmarks", space: "default-space")
            let workRoot = row("root-work", 3, "Bookmarks", space: "work")
            profile.bookmarkRoot = defaultRoot
            work.bookmarkRoot = workRoot
            let folder = row("folder", 3, "Folder ü", space: "work", parent: workRoot)
            let bookmark = row("bookmark", 2, "a\u{0}b", url: "https://example.com/p%20q?x=1#frag", space: "work",
                               parent: folder)
            bookmark.overrideTitle = ""
            bookmark.favicon = Data([0, 255, 0, 255])
            if syncIdentity { bookmark.syncId = "bookmark-sync-id" }
            _ = row("empty-title", 2, "", url: "https://例子.example/", space: "default-space", parent: defaultRoot)
            let left = row("pin-left", 1, "Left", url: "https://left.example/", space: "work")
            let right = row("pin-right", 1, "Right", url: "https://right.example/", space: "work")
            for (pin, partner) in [(left, right), (right, left)] {
                pin.pinLineageId = "lineage-" + pin.guid
                pin.splitPartnerGuid = dangling ? "no-such-row" : partner.guid
                pin.layout = "horizontal"
            }
            let dormant = row("pin-dormant", 1, "Dormant", url: "https://dormant.example/", space: nil)
            dormant.pinLineageId = "lineage-dormant"
            dormant.isPinnedTabDormant = true
            if rule {
                // As the earlier version creates a rule: with its sync identity
                // minted at the insertion, synced or not.
                context.insert(SpaceURLRule(id: "rule", spaceId: "work", host: "rule.example", pathPrefix: "/docs",
                                            sortOrder: 0, createdDate: Self.date(40),
                                            syncId: UUID().uuidString.lowercased()))
            }
            context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
        }
        let defaults = account.directory.appendingPathComponent("defaults", isDirectory: true)
        try FileManager.default.createDirectory(at: defaults, withIntermediateDirectories: true)
        let plist: [String: Any] = ["spaceThemeIds": ["work": "phi.theme.ocean"], "lastKnownSidebarWidth": 240]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: defaults.appendingPathComponent("account_defaults.plist"))
        account.device.set("sidebar", forKey: "layoutMode")
        account.device.set(Data([1, 2, 3]), forKey: "phi.sync.pendingDeviceRegistration.DEVICE")
    }

    /// SHA-256 of every file of the legacy store and of `sync/`, by path.
    private func legacyDigests(_ account: Account) -> [String: Data] {
        var out: [String: Data] = [:]
        for name in ["localDB", "sync"] {
            let directory = account.directory.appendingPathComponent(name)
            for entry in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
                let file = directory.appendingPathComponent(entry)
                if let data = try? Data(contentsOf: file) {
                    out["\(name)/\(entry)"] = Data(SHA256.hash(data: data))
                }
            }
        }
        return out
    }

    private func driver(_ account: Account, build: String = "1", isStopped: @escaping () -> Bool = { false })
        -> DataCoreMigrationDriver {
        DataCoreMigrationDriver(accountDirectory: account.directory, backend: account.owner.backend,
                                storageID: account.owner.storageID, appBuild: build, device: account.device,
                                isStopped: isStopped)
    }

    private func mountedSnapshots(_ account: Account) async throws -> [Phi_Host_V1_Family: Phi_Host_V1_Snapshot] {
        let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
        XCTAssertFalse(request.noLegacySource, "an imported directory never claims that it had no legacy source")
        let session = try await AccountSession.open(request)
        let first = await DataCoreFirstData.read(session, families: [.profiles, .spaces, .pins, .bookmarks, .rules])
        _ = try await session.close()
        return first.snapshots
    }

    // MARK: Witnesses

    func testANeverSyncedLegacyAccountMigratesAndMountsWithEveryRow() async throws {
        let account = try account()
        try neverSynced(account)
        let before = legacyDigests(account)
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory))
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before, "the legacy files are only read")
        let snapshots = try await mountedSnapshots(account)
        XCTAssertEqual(snapshots[.profiles]?.profiles.profiles.map(\.id), ["Default"])
        XCTAssertEqual(Set(snapshots[.spaces]?.spaces.spaces.map(\.id) ?? []), ["default-space", "work"])
        let bookmarks = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
        XCTAssertTrue(bookmarks.isSuperset(of: ["folder", "bookmark", "empty-title"]), "\(bookmarks)")
        let titles = snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []
        // SwiftData's own save keeps a title up to its NUL (the legacy store's
        // recorded NUL loss, `mac-v13-nul-loss.json`): the export carries "a".
        XCTAssertTrue(titles.contains("a") && titles.contains("") && titles.contains("Folder ü"), "\(titles)")
        XCTAssertEqual(Set(snapshots[.pins]?.pins.pins.map(\.id) ?? []).count, 2, "the two active Pins")
        XCTAssertEqual(snapshots[.rules]?.rules.rules.count ?? 0, 0)
        XCTAssertEqual(legacyDigests(account), before)
        // The host's sealed copy and export files are gone; the marker says so.
        let work = account.directory.appendingPathComponent("core/migration")
        let left = try FileManager.default.contentsOfDirectory(atPath: work.path)
        XCTAssertEqual(left, ["marker.json"])
        // The parked device registration never entered the export: the
        // export accepted by the core carries only listed keys (a key off
        // the list would have been refused).
    }

    /// The same never-synced store with one URL rule: the rule carries the
    /// sync identity that the earlier version minted at its creation, the
    /// core does not mount a rule identity without its state yet, and the
    /// account waits with its legacy files untouched.
    func testANeverSyncedStoreWithAURLRuleWaitsWithItsFilesUntouched() throws {
        let account = try account()
        try neverSynced(account, rule: true)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .waitsForSyncImport)
        XCTAssertEqual(legacyDigests(account), before)
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory))
    }

    func testAStoreWithSyncIdentitiesWaitsForTheSyncImportAndIsNotRepeated() throws {
        let account = try account()
        try neverSynced(account, syncIdentity: true)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .waitsForSyncImport)
        XCTAssertEqual(legacyDigests(account), before)
        let claim = account.directory.appendingPathComponent("core/claim.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: claim.path))
        let marker = try marker(account)
        // The same build and source: the hopeless attempt is not repeated.
        XCTAssertEqual(driver(account).run(), .waitsForSyncImport)
        XCTAssertEqual(try self.marker(account).migration, marker.migration)
        // A newer build begins again from a fresh attempt.
        XCTAssertEqual(driver(account, build: "2").run(), .waitsForSyncImport)
        XCTAssertNotEqual(try self.marker(account).migration, marker.migration)
        XCTAssertEqual(legacyDigests(account), before)
    }

    func testAPlantedDanglingReferenceIsRefusedAndNothingChanges() throws {
        let account = try account()
        try neverSynced(account, dangling: true)
        let before = legacyDigests(account)
        guard case .needsRepair = driver(account).run() else {
            return XCTFail("a split partner that names no row is refused")
        }
        XCTAssertEqual(legacyDigests(account), before)
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory))
    }

    func testAnInterruptionAtEachStepEndsInTheSameActivatedStore() async throws {
        var stores: [[Phi_Host_V1_Family: Int]] = []
        for stopAfter in 1...10 {
            let account = try account()
            try neverSynced(account)
            let before = legacyDigests(account)
            var checks = 0
            _ = driver(account, isStopped: {
                checks += 1
                return checks > stopAfter
            }).run()
            XCTAssertEqual(driver(account).run(), .activated, "stopped after \(stopAfter) checks")
            XCTAssertEqual(legacyDigests(account), before)
            let snapshots = try await mountedSnapshots(account)
            stores.append([
                .profiles: snapshots[.profiles]?.profiles.profiles.count ?? -1,
                .spaces: snapshots[.spaces]?.spaces.spaces.count ?? -1,
                .bookmarks: snapshots[.bookmarks]?.bookmarks.bookmarks.count ?? -1,
                .pins: snapshots[.pins]?.pins.pins.count ?? -1,
                .rules: snapshots[.rules]?.rules.rules.count ?? -1,
            ])
        }
        let shapes = stores.map { store in store.keys.sorted { $0.rawValue < $1.rawValue }.map { "\($0.rawValue)=\(store[$0]!)" } }
        XCTAssertEqual(Set(shapes).count, 1, "\(shapes)")
    }

    /// The reflection witness: every stored property of the five models is a
    /// member that the export sets, so a model change cannot drop a field.
    func testTheExportCarriesEveryStoredPropertyOfTheFiveModels() throws {
        let schema = Schema([TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
                             BrowserDataSettingsModel.self])
        var missing: [String] = []
        for entity in schema.entities {
            let exported = DataCoreLegacyExport.exportedProperties[entity.name] ?? []
            for property in entity.properties.map(\.name) where !exported.contains(property) {
                missing.append("\(entity.name).\(property)")
            }
        }
        XCTAssertEqual(missing, [])
        XCTAssertEqual(Set(schema.entities.map(\.name)), Set(DataCoreLegacyExport.exportedProperties.keys))
    }

    /// The URL text: what the store holds is what `absoluteString` gives, for
    /// unusual URLs (read from the stored column of a copy with read-only
    /// SQLite).
    func testTheStoredURLTextIsTheAbsoluteString() throws {
        let account = try account()
        let urls = ["https://example.com/p%20q?x=%E4%B8%AD#frag", "https://例子.example/路径",
                    "about:blank", "file:///tmp/a%2Fb", "https://example.com/#"]
        try writeStore(account) { context in
            for (index, text) in urls.enumerated() {
                context.insert(TabDataModel(title: "t", guid: "g\(index)", index: index, url: URL(string: text)!,
                                            favicon: nil, createdDate: Self.date(1), updatedDate: Self.date(2)))
            }
        }
        let store = account.directory.appendingPathComponent("localDB/LocalStore.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT ZGUID, ZURL FROM ZTABDATAMODEL", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var stored: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let guid = String(cString: sqlite3_column_text(statement, 0))
            let bytes = sqlite3_column_blob(statement, 1)
            let count = Int(sqlite3_column_bytes(statement, 1))
            stored[guid] = bytes.map { String(decoding: Data(bytes: $0, count: count), as: UTF8.self) } ?? ""
        }
        for (index, text) in urls.enumerated() {
            XCTAssertEqual(stored["g\(index)"], DataCoreLegacyExport.urlText(URL(string: text)!), text)
        }
    }

    /// The export's bytes are the core's canonical encoding also for text
    /// that SwiftData cannot hold: records with NUL, non-ASCII and empty
    /// values, built by the exporter, are taken by a real migration session
    /// (the core decodes and encodes them again and refuses any difference).
    func testTheExportIsTheCoresCanonicalEncodingForNulNonASCIIAndEmptyText() throws {
        let account = try account()
        let store = account.directory.appendingPathComponent("core/store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        var request = Phi_Host_V1_OpenRequest()
        request.backendIdentity = account.owner.backend
        request.accountStorageID = account.owner.storageID
        request.controlDirectory = try CoreClient.resolvedPath(store)
        request.dataFile = DataCoreAdmission.dataFileName
        request.migration = true
        let client = try CoreClient(request)
        defer {
            try? client.beginClose()
            for _ in 0..<100 where (try? client.joinClose(waitMs: 100)) == nil {}
        }
        func answer(_ step: Phi_Host_V1_MigrationRequest.OneOf_Step) throws -> Phi_Host_V1_MigrationAnswer {
            let ticket = try client.submit(.with { $0.migration = .with { $0.step = step } })
            while true {
                guard let event = try client.poll(waitMs: 500) else { continue }
                if case .completed(let completed)? = event.kind, completed.ticket == ticket,
                   case .migration(let answer)? = completed.result {
                    return answer
                }
            }
        }
        // The session announces itself before it takes a step.
        while true {
            guard let event = try client.poll(waitMs: 500) else { continue }
            if case .migrationSession? = event.kind { break }
        }
        let migration = Data(repeating: 7, count: 16)
        let digest = Data(repeating: 1, count: 32)
        XCTAssertEqual(try answer(.begin(.with {
            $0.migration = migration
            $0.source = .with { $0.digest = digest; $0.kind = .mac; $0.schemaVersion = 14 }
        })).outcome, .done)
        var profile = Phi_Host_V1_LegacyMacProfile()
        profile.guid = "a\u{0}b 工作"
        profile.profileID = "Default"
        profile.displayName = ""
        var space = Phi_Host_V1_LegacyMacSpace()
        space.spaceID = "s\u{0}"
        space.profileID = "Default"
        space.name = "名前 \u{1F600}"
        space.colorHex = ""
        space.iconName = "\u{0}"
        let records: [Phi_Host_V1_LegacyExportRecord] = [
            .with { $0.handle = Data("P1".utf8); $0.macProfile = profile },
            .with { $0.handle = Data("S1".utf8); $0.macSpace = space },
        ]
        let export = try DataCoreLegacyExport.build(records: records, files: [], defaults: [],
                                                    migration: migration, sourceDigest: digest)
        XCTAssertEqual(try answer(.submitManifest(.with {
            $0.migration = migration
            $0.manifest = export.manifest
        })).outcome, .done)
        for (index, chunk) in export.chunks.enumerated() {
            let taken = try answer(.importChunk(.with {
                $0.migration = migration
                $0.exportDigest = export.digest
                $0.index = UInt32(index)
                $0.chunk = chunk
            }))
            XCTAssertEqual(taken.outcome, .done, "\(taken.problem)")
        }
    }

    private func marker(_ account: Account) throws -> DataCoreMigrationDriver.Marker {
        let data = try Data(contentsOf: account.directory.appendingPathComponent("core/migration/marker.json"))
        return try JSONDecoder().decode(DataCoreMigrationDriver.Marker.self, from: data)
    }
}
