// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import SwiftData
import XCTest

@testable import DataCoreImportCheck

/// The import check with the real core (docs/data-core-import-check.md): a
/// synthetic legacy store written by the kept models of store format 15 in a
/// temporary data root, the check's decisions and its one event. Every test
/// also shows that the data root (the account directory with it) is byte for
/// byte as it was, that nothing of the check is left in its work root, and
/// that the defaults gained at most the check's one key.
final class ImportCheckTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    // MARK: A synthetic device

    private struct Device {
        let root: URL
        let dataRoot: URL
        let workRoot: URL
        let accountID: String
        let directory: URL
        /// The device's defaults; the check keeps its one key here too, as
        /// the app keeps it in its standard defaults.
        let defaults: UserDefaults
        let suite: String
    }

    private func device(accountID: String = "auth0|synthetic-account-1234") throws -> Device {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-import-check-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let dataRoot = root.appendingPathComponent("Application Support/Phi", isDirectory: true)
        let directory = dataRoot.appendingPathComponent("users/\(accountID)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "data-core-import-check-\(UUID().uuidString)"
        suites.append(suite)
        return Device(root: root, dataRoot: dataRoot,
                      workRoot: root.appendingPathComponent("Caches/data-core-import-check", isDirectory: true),
                      accountID: accountID, directory: directory, defaults: UserDefaults(suiteName: suite)!,
                      suite: suite)
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    private func container(_ device: Device) throws -> ModelContainer {
        let directory = device.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
    }

    /// A never-synced account as the released legacy client leaves it: the
    /// default Profile, two Spaces with bookmark roots, a folder with a
    /// bookmark, a bookmark at a root, a split pair of Pins and a dormant
    /// Pin, the Pin scope row, one listed account default and one listed
    /// device default (8 tab rows, 2 defaults). `dangling` points the split
    /// pair at a row that does not exist; `syncIdentity` gives the bookmark a
    /// sync identity without the legacy cursor file.
    private func legacyStore(_ device: Device, dangling: Bool = false, syncIdentity: Bool = false) throws {
        let container = try container(device)
        let context = ModelContext(container)
        let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1")
        profile.createdDate = Self.date(1)
        context.insert(profile)
        context.insert(SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                  colorHex: "#808080", iconName: "default", sortOrder: 0,
                                  createdDate: Self.date(2), updatedDate: Self.date(3)))
        let work = SpaceModel(spaceId: "work", profileId: "Default", name: "Work", colorHex: "#123456",
                              iconName: "phi:work", sortOrder: 1, createdDate: Self.date(4), updatedDate: Self.date(5))
        context.insert(work)
        var index = 0
        func row(_ guid: String, _ type: Int, _ title: String, url: String = "https://example.com/",
                 space: String?, parent: TabDataModel? = nil) -> TabDataModel {
            index += 1
            let tab = TabDataModel(title: title, guid: guid, index: index, url: URL(string: url)!, favicon: nil,
                                   createdDate: Self.date(Double(10 + index)), updatedDate: Self.date(Double(20 + index)))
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
        let folder = row("folder", 3, "Folder", space: "work", parent: workRoot)
        let bookmark = row("bookmark", 2, "Bookmark", url: "https://example.com/p?x=1", space: "work", parent: folder)
        if syncIdentity { bookmark.syncId = "bookmark-sync-id" }
        _ = row("top", 2, "Top", url: "https://top.example/", space: "default-space", parent: defaultRoot)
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
        context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
        try context.save()
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":15,\"backups\":[]}".utf8)
            .write(to: device.directory.appendingPathComponent("localDB/LocalStoreCompatibility.json"))
        let defaults = device.directory.appendingPathComponent("defaults", isDirectory: true)
        try FileManager.default.createDirectory(at: defaults, withIntermediateDirectories: true)
        let plist: [String: Any] = ["spaceThemeIds": ["work": "phi.theme.ocean"], "lastKnownSidebarWidth": 240]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: defaults.appendingPathComponent("account_defaults.plist"))
        device.defaults.set("comfortable", forKey: "layoutMode")
        device.defaults.set(Data([1, 2, 3]), forKey: "phi.sync.pendingDeviceRegistration.DEVICE")
    }

    /// Adds one bookmark to the original store, as the running app would.
    private func appWrites(_ device: Device, guid: String) throws {
        let container = try container(device)
        let context = ModelContext(container)
        let tab = TabDataModel(title: guid, guid: guid, index: 99, url: URL(string: "https://\(guid).example/")!,
                               favicon: nil, createdDate: Self.date(90), updatedDate: Self.date(91))
        tab.type = 2
        tab.profileId = "Default"
        tab.spaceId = "default-space"
        let roots = try context.fetch(FetchDescriptor<TabDataModel>(predicate: #Predicate { $0.guid == "root-default" }))
        tab.parent = roots.first
        tab.profile = try context.fetch(FetchDescriptor<ProfileModel>()).first
        context.insert(tab)
        try context.save()
    }

    /// A hidden bookmark root as the legacy client creates it (the folder
    /// placeholder address, index 0), stamped with `profileID` and `space`
    /// and linked to `owner` when there is one.
    @discardableResult
    private func addRoot(_ guid: String, profileID: String, space: String, owner: ProfileModel?, title: String,
                         in context: ModelContext) -> TabDataModel {
        let tab = TabDataModel(title: title, guid: guid, index: 0, url: URL(string: "https://bookmark.phi/folder")!,
                               favicon: nil, createdDate: Self.date(60), updatedDate: Self.date(60))
        tab.type = 3
        tab.profileId = profileID
        tab.spaceId = space
        tab.profile = owner
        context.insert(tab)
        return tab
    }

    /// What the legacy client leaves that it can no longer reach: the root of
    /// the Space "work" under a former Profile ("Other", which still exists),
    /// and the hidden roots of two Profiles that the user deleted (their rows
    /// are gone, so the roots' relationship is empty and their Profile ID
    /// names nothing). `configure` changes them before the save.
    private func addUnreachableRoots(_ device: Device, moved: Bool = true, deleted: Bool = true,
                                     configure: (TabDataModel, ModelContext) -> Void = { _, _ in }) throws {
        let container = try container(device)
        let context = ModelContext(container)
        if moved {
            let other = ProfileModel(guid: "other-guid", profileId: "Other", displayName: "Person 2")
            other.createdDate = Self.date(6)
            context.insert(other)
            let otherRoot = addRoot("root-other", profileID: "Other", space: "default-space", owner: other,
                                    title: "Bookmarks", in: context)
            other.bookmarkRoot = otherRoot
            configure(addRoot("stale-root", profileID: "Other", space: "work", owner: other, title: "Bookmarks",
                              in: context), context)
        }
        if deleted {
            for gone in ["Profile 3", "Profile 4"] {
                configure(addRoot("root-of-" + gone, profileID: gone, space: "default-space", owner: nil,
                                  title: "Bookmarks", in: context), context)
            }
        }
        try context.save()
    }

    // MARK: Witnesses of what the check leaves

    /// SHA-256 of every file under `directory`, by relative path; directories
    /// count as entries too.
    private func tree(_ directory: URL) -> [String: String] {
        var out: [String: String] = [:]
        for entry in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
            let url = directory.appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                out[entry] = "directory"
            } else if let data = try? Data(contentsOf: url) {
                out[entry] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        return out
    }

    private func workLeft(_ device: Device) -> [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: device.workRoot.path)) ?? []
    }

    private func domain(_ device: Device) -> [String: Any] {
        UserDefaults().persistentDomain(forName: device.suite) ?? [:]
    }

    // MARK: The check

    private struct Captured {
        var events: [(String, [String: Any])] = []
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func check(_ device: Device, events: Box<Captured>, enabled: Bool = true, guestPending: Bool = false,
                       free: Int64? = 1 << 40, capacity: ((URL) -> Int64?)? = nil,
                       maxSourceBytes: Int64 = DataCoreImportCheck.maxSourceBytes,
                       driver: DataCoreImportCheckDriver.Configuration? = nil) -> DataCoreImportCheck {
        var configuration = driver ?? DataCoreImportCheckDriver.Configuration()
        if driver == nil { configuration.copyRetryDelays = [0] }
        return DataCoreImportCheck(environment: .init(
            defaults: device.defaults,
            capture: { name, properties in events.value.events.append((name, properties)) },
            isRemotelyEnabled: { enabled },
            guestMigrationPending: { guestPending },
            availableCapacity: capacity ?? { _ in free },
            devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) },
            backend: "staging",
            appBuild: "1.2.3 (456)",
            workRoot: device.workRoot,
            note: { line in XCTAssertFalse(line.contains("synthetic-account"), line) },
            driver: configuration,
            maxSourceBytes: maxSourceBytes))
    }

    private func perform(_ check: DataCoreImportCheck, _ device: Device,
                         isCancelled: @escaping () -> Bool = { false }) -> DataCoreImportCheck.Result {
        check.perform(accountID: device.accountID, accountDirectory: device.directory, dataRoot: device.dataRoot,
                      isCancelled: isCancelled)
    }

    /// The event's properties without the two that vary by run and machine:
    /// the duration of a run (checked for its type; a skip or an interrupted
    /// run has none) and the linked core's ABI (checked against the library).
    private func stable(_ properties: [String: Any], ran: Bool = true) throws -> NSDictionary {
        var out = properties
        if ran {
            let duration = try XCTUnwrap(out.removeValue(forKey: "duration_seconds") as? Double)
            XCTAssertGreaterThanOrEqual(duration, 0)
        } else {
            XCTAssertNil(out["duration_seconds"])
        }
        let info = try CoreClient.info()
        XCTAssertEqual(out.removeValue(forKey: "core_abi") as? String, "\(info.abiMajor).\(info.abiMinor)")
        return out as NSDictionary
    }

    /// The properties that every event of a run with an export carries for
    /// the synthetic store, before its outcome's own.
    private func exported(tabs: Int = 8, attempts: Int = 1, sealSource: String = "simulated_trusted",
                          proven: Bool = false) -> [String: Any] {
        [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "copy_attempts": attempts, "store_format": 15,
            "rows_profile": 1, "rows_space": 2, "rows_tab": tabs, "rows_data_settings": 1,
            "rows_default": proven ? 3 : 2,
            "rows_tab_archive": 0, "rows_tab_archive_preference": 0, "rows_tab_archive_activity": 0,
            "other_sync_entries": 0, "has_sync_state": false, "settings_proven": proven,
            "device_seal_source": sealSource,
        ]
    }

    /// What every run that the core verified reports beside its counts: no
    /// refusal, what the import would change
    /// (`"<reason>:<record kind>:<action>:<count>"`) and how what it shows
    /// differs from what the legacy client showed
    /// (`"<surface>:<kind>:<count>"`).
    private func details(dispositions: [String] = [], shown: [String] = [], total: Int = 0) -> [String: Any] {
        ["refusal_details": [String](), "refusal_details_truncated": false,
         "dispositions": dispositions, "dispositions_truncated": false,
         "shown_differences": shown, "shown_difference_total": total]
    }

    private func assertUntouched(_ device: Device, before: [String: String], defaultsBefore: [String: Any],
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(tree(device.dataRoot), before, "the data root is byte for byte as it was", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: device.dataRoot.appendingPathComponent("core-device-defaults.plist").path),
                       "no device-level seal is written", file: file, line: line)
        XCTAssertEqual(workLeft(device), [], "nothing of the check is left", file: file, line: line)
        let after = domain(device)
        XCTAssertEqual(Set(after.keys).subtracting(defaultsBefore.keys).subtracting([DataCoreImportCheck.defaultsKey]),
                       [], "only the check's key is new", file: file, line: line)
        for (key, value) in defaultsBefore where key != DataCoreImportCheck.defaultsKey {
            XCTAssertEqual(after[key] as? NSObject, value as? NSObject, "\(key) is unchanged", file: file, line: line)
        }
        if let stored = after[DataCoreImportCheck.defaultsKey] {
            let bytes = (try? PropertyListSerialization.data(fromPropertyList: stored, format: .xml, options: 0)) ?? Data()
            XCTAssertNil(String(decoding: bytes, as: UTF8.self).range(of: "synthetic-account"),
                         "the defaults never hold the account's identifier", file: file, line: line)
        }
    }

    // MARK: Outcomes

    func testAStoreThatWouldImportIsReportedOnceWithItsCountsAndNothingChanges() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        let check = check(device, events: events)
        XCTAssertEqual(perform(check, device), .reported(outcome: "would_import"))
        XCTAssertEqual(events.value.events.count, 1)
        XCTAssertEqual(events.value.events.first?.0, "data_core_import_check_finished")
        var expected = exported()
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        // Once per account, app build and core revision.
        XCTAssertEqual(perform(check, device), .silent("done"))
        XCTAssertEqual(events.value.events.count, 1)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// The check stops at the verification: the requests that reach the
    /// core end with the abort, never an activation.
    func testTheDriverStopsAtTheVerificationAndAbortsWithoutAnActivation() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        let report = DataCoreImportCheckDriver(
            accountDirectory: device.directory, dataRoot: device.dataRoot, workRoot: device.workRoot,
            backend: "staging", storageID: device.accountID, configuration: configuration, isCancelled: { false },
            devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) }).run()
        XCTAssertEqual(report.outcome, .wouldImport)
        XCTAssertEqual(report.requests, ["begin", "manifest", "chunk", "build", "verify", "abort"])
        XCTAssertEqual(tree(device.dataRoot), before)
        XCTAssertEqual(workLeft(device), [])
    }

    /// A split pair at a row that does not exist: the core would import the
    /// two Pins as the legacy grid drew them (each alone), and says so.
    func testADamagedStoreWouldImportAndReportsWhatTheImportChanges() throws {
        let device = try device()
        try legacyStore(device, dangling: true)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported()
        expected["outcome"] = "would_import"
        expected.merge(details(dispositions: ["108:9:2:2"])) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// The empty hidden roots that the legacy client cannot reach are left
    /// out of the export: the store would import, and nothing is changed.
    func testUnreachableEmptyRootsDoNotRefuseTheStore() throws {
        for (moved, deleted) in [(true, false), (false, true), (true, true)] {
            let device = try device()
            try legacyStore(device)
            try addUnreachableRoots(device, moved: moved, deleted: deleted)
            let before = tree(device.dataRoot)
            let defaultsBefore = domain(device)
            let events = Box(Captured())
            XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"),
                           "moved \(moved), deleted \(deleted)")
            // The Profile "Other" and its linked root are exported; the leftovers are not.
            var expected = exported(tabs: moved ? 9 : 8)
            expected["outcome"] = "would_import"
            expected.merge(details()) { $1 }
            expected["rows_profile"] = moved ? 2 : 1
            XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
            assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        }
    }

    /// A leftover root that holds something (a child, a sync identity, an
    /// edit stamp) is exported; no legacy list shows it, so the core leaves
    /// it out and the store still imports and shows the same.
    func testAnUnreachableRootThatHoldsSomethingIsLeftOutByTheCore() throws {
        for (moved, kept) in [(true, "child"), (false, "child"), (true, "syncId"), (false, "syncId"),
                              (true, "stamp"), (false, "stamp")] {
            let device = try device()
            try legacyStore(device)
            try addUnreachableRoots(device, moved: moved, deleted: !moved) { root, context in
                switch kept {
                case "child":
                    let child = TabDataModel(title: "Keep", guid: "child-of-" + root.guid, index: 0,
                                             url: URL(string: "https://example.com/keep")!, favicon: nil,
                                             createdDate: Self.date(61), updatedDate: Self.date(61))
                    child.type = 2
                    child.profileId = root.profileId
                    child.profile = root.profile
                    child.spaceId = root.spaceId
                    child.parent = root
                    context.insert(child)
                case "syncId":
                    root.syncId = UUID().uuidString.lowercased()
                default:
                    root.contentUpdatedDate = Self.date(62)
                }
            }
            let before = tree(device.dataRoot)
            let events = Box(Captured())
            XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"),
                           "moved \(moved), kept \(kept)")
            let properties = events.value.events[0].1
            XCTAssertFalse((properties["dispositions"] as? [String] ?? []).isEmpty, "moved \(moved), kept \(kept)")
            XCTAssertEqual(properties["shown_differences"] as? [String], [], "moved \(moved), kept \(kept)")
            XCTAssertEqual(tree(device.dataRoot), before)
        }
    }

    /// A root of a deleted Profile that is exported is left out by the core.
    /// (An index other than 0 is not a root as the legacy client makes it, so
    /// the filter keeps it.)
    func testARootOfADeletedProfileIsLeftOutByTheCore() throws {
        let device = try device()
        try legacyStore(device)
        try addUnreachableRoots(device, moved: false) { root, _ in root.index = 7 }
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported(tabs: 10)
        expected["outcome"] = "would_import"
        expected.merge(details(dispositions: ["8:2:2:1", "8:8:1:2"])) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
    }

    /// A bookmark that kept its sync identity in a store without any sync
    /// state: the core drops the identity and keeps the bookmark.
    func testAnIdentityWithoutSyncStateIsDroppedAndTheBookmarkKept() throws {
        let device = try device()
        try legacyStore(device, syncIdentity: true)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported()
        expected["outcome"] = "would_import"
        expected.merge(details(dispositions: ["93:7:3:1"])) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// A store that the kept models cannot open (damaged, or written by a
    /// newer schema) is the source's problem, with the error's type only.
    func testAnUnreadableStoreIsReportedAsSourceUnreadable() throws {
        let device = try device()
        let localDB = device.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: localDB, withIntermediateDirectories: true)
        try Data(repeating: 0x5a, count: 8192).write(to: localDB.appendingPathComponent("LocalStore.sqlite"))
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":16,\"backups\":[]}".utf8)
            .write(to: localDB.appendingPathComponent("LocalStoreCompatibility.json"))
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "source_unreadable"))
        var properties = try stable(events.value.events[0].1) as! [String: Any]
        let errorType = try XCTUnwrap(properties.removeValue(forKey: "source_error_type") as? String)
        XCTAssertEqual(errorType, "swift_data_error")
        XCTAssertEqual(properties as NSDictionary, [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "source_unreadable", "source_problem": "unreadable_store", "store_format": 16,
            "copy_attempts": 1, "other_sync_entries": 0, "has_sync_state": false, "settings_proven": false,
            "device_seal_source": "simulated_trusted",
        ] as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    func testAnAccountWithoutLegacyDataIsReportedAsSuch() throws {
        let device = try device()
        let before = tree(device.dataRoot)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "no_legacy_data"))
        XCTAssertEqual(try stable(events.value.events[0].1), [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "no_legacy_data", "copy_attempts": 0,
        ] as NSDictionary)
        XCTAssertEqual(tree(device.dataRoot), before)
        XCTAssertEqual(workLeft(device), [])
    }

    // MARK: A store that the app writes meanwhile

    /// The app writes the store between the digest and the copy once: the
    /// copy is taken again and the check goes on with the later store.
    func testAStoreThatChangesOnceIsCopiedAgain() throws {
        let device = try device()
        try legacyStore(device)
        let defaultsBefore = domain(device)
        var written: [String: String] = [:]
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        configuration.afterDiscovery = { attempt in
            guard attempt == 1 else { return }
            do { try self.appWrites(device, guid: "written-meanwhile") } catch { XCTFail("\(error)") }
            written = self.tree(device.dataRoot)
        }
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events, driver: configuration), device),
                       .reported(outcome: "would_import"))
        var expected = exported(tabs: 9, attempts: 2)
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: written, defaultsBefore: defaultsBefore)
    }

    /// A store that never holds still is an outcome of its own, not a failure.
    func testAStoreThatNeverHoldsStillIsReportedAsBusy() throws {
        let device = try device()
        try legacyStore(device)
        let defaultsBefore = domain(device)
        var written: [String: String] = [:]
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.maxCopyAttempts = 3
        configuration.copyRetryDelays = [0]
        configuration.afterDiscovery = { attempt in
            do { try self.appWrites(device, guid: "written-\(attempt)") } catch { XCTFail("\(error)") }
            written = self.tree(device.dataRoot)
        }
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events, driver: configuration), device),
                       .reported(outcome: "store_busy"))
        XCTAssertEqual(try stable(events.value.events[0].1), [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "store_busy", "copy_attempts": 3, "other_sync_entries": 0, "has_sync_state": false,
            "settings_proven": false, "device_seal_source": "simulated_trusted",
        ] as NSDictionary)
        assertUntouched(device, before: written, defaultsBefore: defaultsBefore)
    }

    // MARK: A store that grows after the check started

    /// A legacy sync file of the account, which the copy takes with the store.
    private func syncMarker(_ device: Device) throws -> URL {
        let sync = device.directory.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: sync, withIntermediateDirectories: true)
        let marker = sync.appendingPathComponent("marker.json")
        try Data("{}".utf8).write(to: marker)
        return marker
    }

    /// The size limit holds for the store as it is when it is copied, not as
    /// it was when the check began: a store that outgrew the limit meanwhile
    /// (the user imports bookmarks) is not copied, and the check ends as the
    /// skip that it would have been from the start.
    func testAStoreThatOutgrowsTheSizeLimitDuringARunIsNotCopied() throws {
        let device = try device()
        try legacyStore(device)
        let marker = try syncMarker(device)
        let source = try XCTUnwrap(DataCoreImportCheckDriver.sourceBytes(in: device.directory))
        let limit = source + 1024
        var grown: [String: String] = [:]
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        configuration.afterDiscovery = { attempt in
            guard attempt == 1 else { return }
            // Eight times the limit, written while the first copy is prepared.
            do { try Data(count: Int(8 * limit)).write(to: marker) } catch { XCTFail("\(error)") }
            grown = self.tree(device.dataRoot)
        }
        let defaultsBefore = domain(device)

        // The driver asks again just before the copy and stops there.
        var asked: [Int64] = []
        var direct = configuration
        direct.admission = { bytes in
            asked.append(bytes)
            return bytes > limit ? "store_too_large" : nil
        }
        let report = DataCoreImportCheckDriver(
            accountDirectory: device.directory, dataRoot: device.dataRoot, workRoot: device.workRoot,
            backend: "staging", storageID: device.accountID, configuration: direct, isCancelled: { false },
            devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) }).run()
        XCTAssertEqual(report.outcome, .skipped("store_too_large"))
        XCTAssertEqual(report.copyAttempts, 1, "the grown store is never copied")
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(asked.first, source)
        XCTAssertGreaterThan(try XCTUnwrap(asked.last), 8 * limit)
        XCTAssertEqual(report.requests, [], "nothing reaches the core")
        XCTAssertEqual(workLeft(device), [])

        // The check reports it once as the skip, with the size it found.
        try Data("{}".utf8).write(to: marker)
        let events = Box(Captured())
        let check = check(device, events: events, maxSourceBytes: limit, driver: configuration)
        XCTAssertEqual(perform(check, device), .reported(outcome: "skipped"))
        let after = try XCTUnwrap(DataCoreImportCheckDriver.sourceBytes(in: device.directory))
        XCTAssertEqual(try stable(events.value.events[0].1, ran: false), [
            "check_version": 2, "core_revision": "aa256d5fc003",
            "store_size_bucket": DataCoreImportCheck.sizeBucket(after),
            "outcome": "skipped", "skip_reason": "store_too_large",
        ] as NSDictionary)
        XCTAssertEqual(perform(check, device), .silent("done"))
        XCTAssertEqual(events.value.events.count, 1)
        assertUntouched(device, before: grown, defaultsBefore: defaultsBefore)
    }

    /// The free space is judged again for the store's size at the copy: a
    /// store that grew beyond what the volume can spare is not copied.
    func testAStoreThatOutgrowsTheFreeSpaceDuringARunIsNotCopied() throws {
        let device = try device()
        try legacyStore(device)
        let marker = try syncMarker(device)
        let source = try XCTUnwrap(DataCoreImportCheckDriver.sourceBytes(in: device.directory))
        var grown: [String: String] = [:]
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        configuration.afterDiscovery = { attempt in
            guard attempt == 1 else { return }
            do { try Data(count: 1024).write(to: marker) } catch { XCTFail("\(error)") }
            grown = self.tree(device.dataRoot)
        }
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        // Enough for the store as it was, with 16 bytes to spare.
        let check = check(device, events: events, free: 4 * source + DataCoreImportCheck.reservedFreeBytes + 16,
                          driver: configuration)
        XCTAssertEqual(perform(check, device), .reported(outcome: "skipped"))
        XCTAssertEqual(try stable(events.value.events[0].1, ran: false), [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "skipped", "skip_reason": "low_disk_space",
        ] as NSDictionary)
        assertUntouched(device, before: grown, defaultsBefore: defaultsBefore)
    }

    // MARK: Cancellation

    /// A sign-out while the check still decides whether to run (it reads the
    /// store's size and the free space) is a cancellation like any other: no
    /// skip is reported for the account that left, and nothing is remembered,
    /// so the same build checks the account when it signs in again.
    func testASignOutBeforeTheRunReportsAndRemembersNothing() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        func remembered() -> [String] {
            (device.defaults.dictionary(forKey: DataCoreImportCheck.defaultsKey)?["done"] as? [String]) ?? []
        }
        // The account signs out while the free space is read, and the space is short.
        var signedOut = false
        let short = check(device, events: events, capacity: { _ in
            signedOut = true
            return 0
        })
        XCTAssertEqual(perform(short, device, isCancelled: { signedOut }), .silent("cancelled"))
        XCTAssertEqual(events.value.events.count, 0)
        XCTAssertEqual(remembered(), [])
        // The account signs out while a store above the limit is measured.
        var calls = 0
        XCTAssertEqual(perform(check(device, events: events, maxSourceBytes: 1), device,
                               isCancelled: { calls += 1; return calls > 1 }), .silent("cancelled"))
        XCTAssertEqual(events.value.events.count, 0)
        XCTAssertEqual(remembered(), [])
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        // It signs in again: the same build checks it.
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        XCTAssertEqual(events.value.events.count, 1)

        // A run that never finished is not reported for an account that left
        // either; its mark stays for the account's next bind.
        let crashed = try self.device()
        try legacyStore(crashed)
        var memory = DataCoreImportCheck.Memory(crashed.defaults)
        let key = memory.key(accountID: crashed.accountID, appBuild: "1.2.3 (456)",
                             coreRevision: DataCoreImportCheck.pinnedCoreRevision)
        memory.running = key
        memory.save()
        let later = Box(Captured())
        XCTAssertEqual(perform(check(crashed, events: later), crashed, isCancelled: { true }), .silent("cancelled"))
        XCTAssertEqual(later.value.events.count, 0)
        XCTAssertEqual(DataCoreImportCheck.Memory(crashed.defaults).running, key)
        XCTAssertEqual(perform(check(crashed, events: later), crashed), .reported(outcome: "interrupted"))
    }

    /// A sign-out or another account stops a run at any point: nothing is
    /// reported or remembered, and nothing is left.
    func testACancellationAtAnyPointLeavesNothingAndReportsNothing() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        var cancelledSteps: Set<String> = []
        for limit in stride(from: 1, through: 61, by: 4) {
            var calls = 0
            let events = Box(Captured())
            let result = perform(check(device, events: events), device, isCancelled: {
                calls += 1
                return calls > limit
            })
            if result == .silent("cancelled") {
                XCTAssertEqual(events.value.events.count, 0)
                let stored = device.defaults.dictionary(forKey: DataCoreImportCheck.defaultsKey) ?? [:]
                XCTAssertNil(stored["running"], "a cancelled run is not taken for a crash")
                XCTAssertEqual((stored["done"] as? [String]) ?? [], [], "a cancelled run is checked again later")
            } else {
                XCTAssertEqual(result, .reported(outcome: "would_import"))
                device.defaults.removeObject(forKey: DataCoreImportCheck.defaultsKey)
            }
            assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        }
        // Where the cancellation landed, from the driver's own steps.
        for limit in stride(from: 1, through: 61, by: 4) {
            var calls = 0
            var configuration = DataCoreImportCheckDriver.Configuration()
            configuration.copyRetryDelays = [0]
            let report = DataCoreImportCheckDriver(
                accountDirectory: device.directory, dataRoot: device.dataRoot, workRoot: device.workRoot,
                backend: "staging", storageID: device.accountID, configuration: configuration,
                isCancelled: { calls += 1; return calls > limit },
                devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) })
                .run()
            if report.outcome == .cancelled { cancelledSteps.insert(report.step.rawValue) }
            XCTAssertEqual(workLeft(device), [])
            XCTAssertEqual(tree(device.dataRoot), before)
        }
        XCTAssertTrue(cancelledSteps.contains("copy"), "\(cancelledSteps)")
        XCTAssertFalse(cancelledSteps.isDisjoint(with: ["session", "begin", "manifest", "chunks", "build", "verify"]),
                       "a cancellation inside the core's session: \(cancelledSteps)")
    }

    // MARK: Decisions before a run

    func testTheRemoteSwitchOffRunsNothingAndWritesNothing() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events, enabled: false), device), .silent("disabled"))
        XCTAssertEqual(events.value.events.count, 0)
        XCTAssertNil(domain(device)[DataCoreImportCheck.defaultsKey])
        XCTAssertFalse(FileManager.default.fileExists(atPath: device.workRoot.path))
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    func testAPendingGuestMigrationSkipsSilentlyAndIsCheckedLater() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events, guestPending: true), device),
                       .silent("guest_migration_pending"))
        XCTAssertEqual(events.value.events.count, 0)
        XCTAssertNil(domain(device)[DataCoreImportCheck.defaultsKey])
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
    }

    func testLowDiskSpaceIsReportedOnceAsASkip() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        let source = try XCTUnwrap(DataCoreImportCheckDriver.sourceBytes(in: device.directory))
        // One byte short of four times the store and the reserve.
        let check = check(device, events: events, free: 4 * source + DataCoreImportCheck.reservedFreeBytes - 1)
        XCTAssertEqual(perform(check, device), .reported(outcome: "skipped"))
        XCTAssertEqual(try stable(events.value.events[0].1, ran: false), [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "skipped", "skip_reason": "low_disk_space",
        ] as NSDictionary)
        XCTAssertEqual(perform(check, device), .silent("done"))
        XCTAssertEqual(events.value.events.count, 1)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
        // Unknown free space counts as none.
        let unknown = try self.device()
        try legacyStore(unknown)
        let more = Box(Captured())
        XCTAssertEqual(perform(self.check(unknown, events: more, free: nil), unknown), .reported(outcome: "skipped"))
    }

    func testAStoreAboveTheSizeLimitIsReportedOnceAsASkip() throws {
        let device = try device()
        try legacyStore(device)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events, maxSourceBytes: 1), device), .reported(outcome: "skipped"))
        XCTAssertEqual(try stable(events.value.events[0].1, ran: false), [
            "check_version": 2, "core_revision": "aa256d5fc003", "store_size_bucket": "lt_1mb",
            "outcome": "skipped", "skip_reason": "store_too_large",
        ] as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// A run that never finished (the app crashed during it) is reported once
    /// as interrupted and not run again for that build, so a check that
    /// crashes cannot repeat; another build checks again.
    func testARunThatNeverFinishedIsReportedOnceAndNotRepeated() throws {
        let device = try device()
        try legacyStore(device)
        var memory = DataCoreImportCheck.Memory(device.defaults)
        memory.running = memory.key(accountID: device.accountID, appBuild: "1.2.3 (456)",
                                    coreRevision: DataCoreImportCheck.pinnedCoreRevision)
        memory.save()
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        let check = check(device, events: events)
        XCTAssertEqual(perform(check, device), .reported(outcome: "interrupted"))
        XCTAssertEqual(try stable(events.value.events[0].1, ran: false), [
            "check_version": 2, "core_revision": "aa256d5fc003", "outcome": "interrupted",
        ] as NSDictionary)
        XCTAssertEqual(perform(check, device), .silent("done"))
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// The remembered checks are salted digests: the same account under
    /// another salt, build or core revision is another key, and the stored
    /// value never holds the identifier.
    func testTheMemoryHoldsSaltedDigestsOnly() throws {
        let device = try device()
        let memory = DataCoreImportCheck.Memory(device.defaults)
        let key = memory.key(accountID: device.accountID, appBuild: "1", coreRevision: "r")
        XCTAssertEqual(key.count, 32)
        XCTAssertNotEqual(key, memory.key(accountID: device.accountID, appBuild: "2", coreRevision: "r"))
        XCTAssertNotEqual(key, memory.key(accountID: device.accountID, appBuild: "1", coreRevision: "s"))
        let other = DataCoreImportCheck.Memory(UserDefaults(suiteName: device.suite + "-other")!)
        suites.append(device.suite + "-other")
        XCTAssertNotEqual(key, other.key(accountID: device.accountID, appBuild: "1", coreRevision: "r"))
    }

    // MARK: The device's defaults as the real import takes them

    /// The device's settings that name this account: the real import's first
    /// start seals them trusted (no claim of the integration branch exists),
    /// so they are proven for the account; the check takes them the same way
    /// and writes no seal.
    func testDeviceSettingsOfThisAccountAreProvenAsAtTheRealImport() throws {
        let device = try device()
        try legacyStore(device)
        device.defaults.set(device.accountID, forKey: "phi.sync.cursorAccount")
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported(proven: true)
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// A device where a build of the integration branch claimed a directory:
    /// the real import's seal would be untrusted, and so is the check's.
    func testAClaimOfTheIntegrationBranchMakesTheSealUntrusted() throws {
        let device = try device()
        try legacyStore(device)
        device.defaults.set(device.accountID, forKey: "phi.sync.cursorAccount")
        let other = device.dataRoot.appendingPathComponent("users/another/core", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("{\"no_legacy_source\":true}\n".utf8).write(to: other.appendingPathComponent("claim.json"))
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported(sealSource: "simulated_untrusted")
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        expected["rows_default"] = 2
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// A device-level seal that a build of the integration branch already
    /// wrote is what the real import reads, and the check reads it too
    /// without changing it.
    func testAnExistingDeviceSealIsReadAndKept() throws {
        let device = try device()
        try legacyStore(device)
        let seal: [String: Any] = ["trusted": true, "values": ["layoutMode": "comfortable",
                                                              "phi.sync.cursorAccount": device.accountID]]
        try PropertyListSerialization.data(fromPropertyList: seal, format: .binary, options: 0)
            .write(to: device.dataRoot.appendingPathComponent("core-device-defaults.plist"))
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported(sealSource: "existing_file", proven: true)
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        XCTAssertEqual(tree(device.dataRoot), before, "the existing seal is unchanged")
        XCTAssertEqual(workLeft(device), [])
        XCTAssertEqual(Set(domain(device).keys).subtracting(defaultsBefore.keys), [DataCoreImportCheck.defaultsKey])
    }

    /// A proven device setting that the core cannot read (a layout mode that
    /// no build of this line writes) does not refuse the store: the import
    /// takes the value that the legacy client used in its place.
    func testAProvenSettingThatTheCoreCannotReadDoesNotRefuseTheStore() throws {
        let device = try device()
        try legacyStore(device)
        device.defaults.set(device.accountID, forKey: "phi.sync.cursorAccount")
        device.defaults.set("sidebar", forKey: "layoutMode")
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        XCTAssertEqual(perform(check(device, events: events), device), .reported(outcome: "would_import"))
        var expected = exported(proven: true)
        expected["outcome"] = "would_import"
        expected.merge(details(dispositions: ["76:5:2:1"])) { $1 }
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }

    /// The device defaults that mark the agents' Profiles (exporter of Mac
    /// `678e53e7`) pass the check's device seal and reach the export, as at
    /// the real import, and their values (Profile IDs) reach neither the
    /// event nor the log.
    func testTheAgentProfileDefaultsAreExportedAndNeverReported() throws {
        let device = try device()
        try legacyStore(device)
        let agentOnly = "agent-profile-only-5d1c"
        let fallback = "agent-profile-fallback-9e2a"
        device.defaults.set([agentOnly], forKey: "PhiAgentOnlyProfileIds")
        device.defaults.set(fallback, forKey: "PhiAgentFallbackProfileId")
        let seal = DataCoreImportCheckDriver.deviceSeal(
            dataRoot: device.dataRoot,
            persistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) }).seal
        XCTAssertEqual(seal["PhiAgentOnlyProfileIds"] as? [String], [agentOnly])
        XCTAssertEqual(seal["PhiAgentFallbackProfileId"] as? String, fallback)
        let before = tree(device.dataRoot)
        let defaultsBefore = domain(device)
        let events = Box(Captured())
        var lines: [String] = []
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        let check = DataCoreImportCheck(environment: .init(
            defaults: device.defaults,
            capture: { name, properties in events.value.events.append((name, properties)) },
            isRemotelyEnabled: { true }, guestMigrationPending: { false }, availableCapacity: { _ in 1 << 40 },
            devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) },
            backend: "staging", appBuild: "1.2.3 (456)", workRoot: device.workRoot,
            note: { lines.append($0) }, driver: configuration))
        XCTAssertEqual(perform(check, device), .reported(outcome: "would_import"))
        var expected = exported()
        expected["outcome"] = "would_import"
        expected.merge(details()) { $1 }
        expected["rows_default"] = 4
        XCTAssertEqual(try stable(events.value.events[0].1), expected as NSDictionary)
        let reported = try JSONSerialization.data(withJSONObject: events.value.events[0].1)
        for text in [String(decoding: reported, as: UTF8.self)] + lines {
            XCTAssertNil(text.range(of: "agent-profile"), "a Profile identifier was reported: \(text)")
        }
        assertUntouched(device, before: before, defaultsBefore: defaultsBefore)
    }
}
