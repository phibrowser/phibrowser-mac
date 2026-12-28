// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import SQLite3
import SwiftData
import XCTest

@testable import DataCoreAdapter

/// The import of an account's legacy data (M6-6) with the real core: a
/// synthetic legacy store written by the kept models of store format 15 (or
/// 14) in a temporary account directory, as the released legacy client
/// leaves an account that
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
        /// The name of `device`'s persistent domain.
        let suite: String
        let owner: DataCoreMountOwner
    }

    /// An account directory `users/<id>` in a new data root, or in the data
    /// root of `device` with the same device defaults (another user of the
    /// same Mac). The ID of Guest Mode gives the guest's directory and owner.
    private func account(id: String = "legacy-account", beside device: Account? = nil) throws -> Account {
        let root: URL
        let suite: String
        if let device {
            root = DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: device.directory)
            suite = device.suite
        } else {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("data-core-legacy-import-\(UUID().uuidString)", isDirectory: true)
            roots.append(root)
            suite = "data-core-legacy-import-\(UUID().uuidString)"
            suites.append(suite)
        }
        let directory = root.appendingPathComponent("users/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return Account(directory: directory, device: UserDefaults(suiteName: suite)!, suite: suite,
                       owner: DataCoreMountOwner(accountID: id, accountBackend: "staging"))
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    /// Writes a legacy store of format 15 with the kept models into
    /// `account`'s `localDB`, as the released legacy client (build 1038) does.
    private func writeStore(_ account: Account, _ fill: (ModelContext) throws -> Void) throws {
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        try fill(context)
        try context.save()
        try compatibilityRecord(15, in: directory)
    }

    private func compatibilityRecord(_ format: Int, in directory: URL) throws {
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":\(format),\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("LocalStoreCompatibility.json"))
    }

    /// The text that the synthetic tab archives carry: it must appear in no
    /// host file and no log line.
    private static let archivePayload = "ARCHIVED-TAB-PAYLOAD-NOT-EXPORTED"

    /// A never-synced account: the default Profile, the default Space and
    /// one more, a root folder for each with bookmarks in a folder, Pins
    /// under the Space scope with a split pair and a dormant Pin, the Pin
    /// scope row and appearance defaults; text with NUL, non-ASCII and empty
    /// values; with `rule`, one URL rule as the earlier version writes it.
    /// With `agents`, three more Profiles that belong to the device's agents
    /// (one by `PhiAgentOnlyProfileIds`, one by `PhiAgentFallbackProfileId`
    /// under another name, one by the reserved name) and an ordinary one,
    /// with the two device defaults as the Mac stores them.
    private func neverSynced(_ account: Account, syncIdentity: Bool = false, dangling: Bool = false,
                             rule: Bool = false, archives: Bool = false, extraBookmark: String? = nil,
                             agents: Bool = false) throws {
        try writeStore(account) { context in
            if agents {
                for (guid, id, name) in [("work-guid", "Profile 1", "Work"), ("agent-guid", "Profile 2", "Helper"),
                                         ("fallback-guid", "Profile 3", "Renamed helper"),
                                         ("reserved-guid", "Profile 4", "Phi Agent (reserved)")] {
                    let profile = ProfileModel(guid: guid, profileId: id, displayName: name)
                    profile.createdDate = Self.date(1)
                    context.insert(profile)
                }
            }
            if archives {
                // The development line's device-local tab archives (format 15).
                for (index, space) in ["work", "default-space"].enumerated() {
                    context.insert(TabArchiveModel(id: "archive-\(index)", profileId: "Default", spaceId: space,
                                                   archivedAt: Self.date(50), reason: "autoArchived",
                                                   payload: Data(Self.archivePayload.utf8), isPending: index == 1))
                }
                let preference = TabArchivePreferenceModel(profileId: "Default")
                preference.idleMinutes = 720
                preference.enabledAt = Self.date(51)
                context.insert(preference)
                for key in ["tab-a", "tab-b", "tab-c"] {
                    context.insert(TabArchiveActivityModel(key: key, profileId: "Default", lastUsedAt: Self.date(52)))
                }
            }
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
            if let extraBookmark {
                _ = row(extraBookmark, 2, extraBookmark, url: "https://\(extraBookmark).example/",
                        space: "default-space", parent: defaultRoot)
            }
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
        if agents {
            account.device.set(["Profile 2"], forKey: DataCoreLegacyExport.agentOnlyProfileIdsKey)
            account.device.set("Profile 3", forKey: DataCoreLegacyExport.agentFallbackProfileIdKey)
        }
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

    private func driver(_ account: Account, build: String = "1", isStopped: @escaping () -> Bool = { false },
                        note: @escaping (String) -> Void = { _ in },
                        onReport: @escaping (DataCoreImportReport) -> Void = { _ in }) -> DataCoreMigrationDriver {
        // As the app's first `AccountDataCore.shared(for:)`: the device-level
        // seal of the device's defaults, once per data root.
        DataCoreDeviceDefaultsSeal.ensure(
            dataRoot: DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: account.directory),
            persistentDomain: { [suite = account.suite] in UserDefaults().persistentDomain(forName: suite) })
        return DataCoreMigrationDriver(accountDirectory: account.directory, backend: account.owner.backend,
                                       storageID: account.owner.storageID, appBuild: build,
                                       isStopped: isStopped, note: note,
                                       devicePersistentDomain: { [suite = account.suite] in
                                           UserDefaults().persistentDomain(forName: suite)
                                       }, onReport: onReport)
    }

    /// The properties of the events that a run with these arguments sends.
    private func events(_ account: Account, build: String = "1", isStopped: @escaping () -> Bool = { false },
                        ending: DataCoreMigrationDriver.Outcome? = nil, file: StaticString = #filePath,
                        line: UInt = #line) throws -> [[String: Any]] {
        var reports: [DataCoreImportReport] = []
        let outcome = driver(account, build: build, isStopped: isStopped, onReport: { reports.append($0) }).run()
        if let ending { XCTAssertEqual(outcome, ending, file: file, line: line) }
        let core = try CoreClient.info()
        return reports.map { $0.properties(isGuest: false, core: core) }
    }

    /// The live preference file of the account.
    private func liveDefaults(_ account: Account) -> URL {
        account.directory.appendingPathComponent("defaults/account_defaults.plist")
    }

    /// The seals of the account's defaults in the host's migration directory.
    private func defaultsSeals(_ account: Account) -> [String] {
        let work = account.directory.appendingPathComponent("core/migration")
        return ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [])
            .filter { $0.hasPrefix("account-defaults-") }
    }

    /// Every file under `core/` that contains `text`.
    private func coreFiles(of account: Account, containing text: String) -> [String] {
        let core = account.directory.appendingPathComponent("core")
        let needle = Data(text.utf8)
        return ((try? FileManager.default.subpathsOfDirectory(atPath: core.path)) ?? []).filter { entry in
            guard let data = try? Data(contentsOf: core.appendingPathComponent(entry)) else { return false }
            return data.range(of: needle) != nil
        }
    }

    private func mountedSnapshots(_ account: Account) async throws -> [Phi_Host_V1_Family: Phi_Host_V1_Snapshot] {
        let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
        XCTAssertFalse(request.noLegacySource, "an imported directory never claims that it had no legacy source")
        let session = try await AccountSession.open(request)
        let first = await DataCoreFirstData.read(session, families: [.profiles, .spaces, .pins, .bookmarks, .rules])
        _ = try await session.close()
        return first.snapshots
    }

    // MARK: The report of an import (docs/analytics.md, "Data core import")

    /// A completed import is one event with the counts of what it read, no
    /// text of the store or its defaults, and no file left behind; a run
    /// that was stopped before it says nothing.
    func testACompletedImportReportsItsCountsOnceAndNoContent() throws {
        let account = try account()
        try neverSynced(account, rule: true, archives: true)
        var checks = 0
        XCTAssertTrue(try events(account, isStopped: { checks += 1; return checks > 3 }, ending: .stopped).isEmpty)
        let sent = try events(account, ending: .activated)
        XCTAssertEqual(sent.count, 1)
        let event = try XCTUnwrap(sent.first)
        let expected: [String: Any] = [
            "outcome": "completed", "resumed": true, "interrupted_runs": 0, "store_format": 15, "is_guest": false,
            "has_sync_state": false, "other_sync_entries": 0, "rows_profile": 1, "rows_space": 2, "rows_tab": 8,
            "rows_url_rule": 1, "rows_data_settings": 1, "rows_tab_archive": 2, "rows_tab_archive_preference": 1,
            "rows_tab_archive_activity": 3, "refusal_details": [String](), "refusal_details_truncated": false,
            "shown_differences": [String](), "shown_difference_total": 0,
        ]
        for (name, value) in expected {
            XCTAssertEqual(event[name] as? NSObject, value as? NSObject, name)
        }
        XCTAssertNotNil(event["duration_seconds"])
        XCTAssertNil(event["last_step"])
        XCTAssertNil(event["failure"])
        let text = "\(event)"
        for content in ["Work", "Person", "example", "folder", "pin-left", "Default", "ocean", "legacy-account",
                        account.directory.path, Self.archivePayload] {
            XCTAssertFalse(text.contains(content), content)
        }
        let work = account.directory.appendingPathComponent("core/migration")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), ["marker.json"])
    }

    /// A proven device setting that the core cannot read (a layout mode that
    /// no build writes) does not refuse the store: the import takes the value
    /// that the legacy client used in its place and says so.
    func testAProvenSettingThatTheCoreCannotReadIsRepaired() throws {
        let account = try account()
        try neverSynced(account)
        account.device.set(account.owner.storageID, forKey: "phi.sync.cursorAccount")
        let sent = try events(account, ending: .activated)
        XCTAssertEqual(sent.first?["dispositions"] as? [String], ["76:5:2:1"])
    }

    /// The same end of the same source is one event for a build, however
    /// often the import is tried again; another build reports it again.
    func testAFailureThatRepeatsIsReportedOnceForEachBuild() throws {
        let account = try account()
        try neverSynced(account)
        XCTAssertTrue(try events(account, isStopped: { true }, ending: .stopped).isEmpty)
        let seal = account.directory.appendingPathComponent("core/migration")
            .appendingPathComponent(try XCTUnwrap(defaultsSeals(account).first))
        for (build, count) in [("1", 1), ("1", 0), ("2", 1)] {
            // The failing run removes the seal that it cannot read.
            try Data("not a property list".utf8).write(to: seal)
            let sent = try events(account, build: build)
            XCTAssertEqual(sent.count, count, build)
            if let event = sent.first {
                XCTAssertEqual(event["outcome"] as? String, "failed")
                XCTAssertEqual(event["last_step"] as? String, "export")
                XCTAssertEqual(event["failure"] as? String, "host_error")
                XCTAssertEqual(event["error_domain"] as? String, "NSCocoaErrorDomain")
            }
        }
    }

    /// A run that never ended by itself is told by the next one, which goes
    /// on and reports its own end.
    func testARunThatNeverEndedIsReportedByTheNext() throws {
        let account = try account()
        try neverSynced(account)
        XCTAssertTrue(try events(account, isStopped: { true }, ending: .stopped).isEmpty)
        // As a killed run leaves it.
        let url = account.directory.appendingPathComponent("core/migration/report.json")
        var memory = try JSONDecoder().decode(DataCoreImportReportMemory.self, from: Data(contentsOf: url))
        XCTAssertNil(memory.running, "a stopped run ended by itself")
        memory.running = "build"
        memory.write(to: url)
        let sent = try events(account, ending: .activated)
        XCTAssertEqual(sent.map { $0["outcome"] as? String }, ["interrupted", "completed"])
        XCTAssertEqual(sent.first?["last_step"] as? String, "build")
        XCTAssertEqual(sent.map { $0["interrupted_runs"] as? Int }, [1, 1])
    }

    /// While a run works, the step it reached is on disk.
    func testTheRunningStepIsRememberedWhileTheRunWorks() throws {
        let account = try account()
        try neverSynced(account)
        let url = account.directory.appendingPathComponent("core/migration/report.json")
        var steps: [String] = []
        _ = try events(account, isStopped: {
            if let data = try? Data(contentsOf: url),
               let step = try? JSONDecoder().decode(DataCoreImportReportMemory.self, from: data).running,
               steps.last != step { steps.append(step) }
            return false
        }, ending: .activated)
        XCTAssertEqual(steps, ["session", "begin", "manifest", "build", "verify", "activate"])
    }

    /// A store that this version cannot read.
    func testAnUnreadableStoreIsReportedOnce() throws {
        let account = try account()
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: directory.appendingPathComponent("LocalStore.sqlite"))
        let sent = try events(account)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["outcome"] as? String, "source_unreadable")
        XCTAssertEqual(sent.first?["source_problem"] as? String, "unreadable_store")
        XCTAssertEqual(sent.first?["last_step"] as? String, "export")
        XCTAssertNotNil(sent.first?["error_domain"])
        XCTAssertTrue(try events(account).isEmpty)
    }

    // MARK: Witnesses

    /// An empty root left under an old Profile after its Space changed owners.
    private func addStaleRoot(to account: Account,
                              configure: (TabDataModel, ModelContext) -> Void = { _, _ in }) throws {
        try writeStore(account) { context in
            let spaces = try context.fetch(FetchDescriptor<SpaceModel>())
            let work = try XCTUnwrap(spaces.first { $0.spaceId == "work" })
            let root = try XCTUnwrap(work.bookmarkRoot)
            let folderURL = URL(string: "https://bookmark.phi/folder")!
            root.url = folderURL
            let other = ProfileModel(guid: "other-guid", profileId: "Other")
            context.insert(other)
            func folder(_ id: String, owner: ProfileModel?) -> TabDataModel {
                let tab = TabDataModel(title: root.title, guid: id, index: 0, url: folderURL,
                                       favicon: nil, createdDate: Self.date(1), updatedDate: Self.date(1))
                tab.type = 3
                tab.spaceId = work.spaceId
                tab.profileId = owner?.profileId
                tab.profile = owner
                context.insert(tab)
                return tab
            }
            folder("visible-empty", owner: root.profile).parent = root
            configure(folder("stale-root", owner: other), context)
        }
    }

    func testImportedSpaceUsesItsOriginalPaletteEncodingAfterRemount() async throws {
        for version in [3, 7] {
            let account = try account()
            try neverSynced(account)
            var entry: [String: Any] = ["version": version, "colorCount": 1, "harmony": "single",
                                        "hue": 0.5625, "saturation": 1.0, "brightness": 1.0]
            if version == 7 {
                entry["opacity"] = 0.73
                entry["noise"] = 0.24
                entry["colorSaturation"] = 0.64
            }
            let data = try JSONSerialization.data(withJSONObject: ["work": entry])
            let file = liveDefaults(account)
            var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file),
                                                                             format: nil) as? [String: Any])
            plist["spaceThemePalettes"] = data
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: file)
            XCTAssertEqual(driver(account).run(), .activated)
            for _ in 0..<2 {
                let snapshots = try await mountedSnapshots(account)
                let row = try XCTUnwrap(snapshots[.spaces]?.spaces.spaces.first { $0.id == "work" })
                let json = try XCTUnwrap(DataCoreSpaceTheme(row.appearance).palette?.macJSON)
                let decoded = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
                XCTAssertEqual(decoded, entry as NSDictionary)
            }
        }
    }

    func testStaleEmptyRootDoesNotBlockTheSpaceOrRemoveVisibleEmptyFolders() async throws {
        let account = try account()
        try neverSynced(account)
        try addStaleRoot(to: account)
        let before = legacyDigests(account)
        guard driver(account).run() == .activated else { return XCTFail("The stale root blocked import") }
        let snapshots = try await mountedSnapshots(account)
        let ids = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
        XCTAssertTrue(ids.isSuperset(of: ["visible-empty", "folder", "bookmark"]))
        XCTAssertFalse(ids.contains("stale-root"))
        XCTAssertEqual(legacyDigests(account), before)
    }

    /// The hidden root of a Profile that the user deleted: the Profile's row
    /// is gone, so the root's relationship is empty and its Profile ID names
    /// nothing; it is stamped with the default Space.
    private func addRootOfDeletedProfile(to account: Account,
                                         configure: (TabDataModel, ModelContext) -> Void = { _, _ in }) throws {
        try writeStore(account) { context in
            let root = TabDataModel(title: "Bookmarks", guid: "root-of-deleted-profile", index: 0,
                                    url: URL(string: "https://bookmark.phi/folder")!, favicon: nil,
                                    createdDate: Self.date(1), updatedDate: Self.date(1))
            root.type = 3
            root.profileId = "Profile 9"
            root.spaceId = "default-space"
            context.insert(root)
            configure(root, context)
        }
    }

    func testEmptyRootOfADeletedProfileDoesNotBlockTheImport() async throws {
        let account = try account()
        try neverSynced(account)
        try addRootOfDeletedProfile(to: account)
        let before = legacyDigests(account)
        guard driver(account).run() == .activated else { return XCTFail("The deleted Profile's root blocked import") }
        let snapshots = try await mountedSnapshots(account)
        let ids = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
        XCTAssertTrue(ids.isSuperset(of: ["folder", "bookmark"]))
        XCTAssertFalse(ids.contains("root-of-deleted-profile"))
        XCTAssertEqual(legacyDigests(account), before)
    }

    /// No legacy list shows such a root or its child: the core leaves them
    /// out, and the rest imports.
    func testRootOfADeletedProfileWithAChildOrSyncIdentityIsLeftOut() async throws {
        for hasChild in [true, false] {
            let account = try account()
            try neverSynced(account)
            try addRootOfDeletedProfile(to: account) { root, context in
                if hasChild {
                    let child = TabDataModel(title: "Keep", guid: "child", index: 0,
                                             url: URL(string: "https://example.com/keep")!, favicon: nil,
                                             createdDate: Self.date(2), updatedDate: Self.date(2))
                    child.type = 2
                    child.profileId = root.profileId
                    child.spaceId = root.spaceId
                    child.parent = root
                    context.insert(child)
                } else {
                    root.syncId = UUID().uuidString.lowercased()
                }
            }
            let before = legacyDigests(account)
            XCTAssertEqual(driver(account).run(), .activated)
            let snapshots = try await mountedSnapshots(account)
            let ids = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
            XCTAssertTrue(ids.isSuperset(of: ["folder", "bookmark"]))
            XCTAssertTrue(ids.isDisjoint(with: ["stale-root", "root-of-deleted-profile", "child"]))
            XCTAssertEqual(legacyDigests(account), before)
        }
    }

    func testStaleRootWithAChildOrSyncIdentityIsLeftOut() async throws {
        for hasChild in [true, false] {
            let account = try account()
            try neverSynced(account)
            try addStaleRoot(to: account) { stale, context in
                if hasChild {
                    let child = TabDataModel(title: "Keep", guid: "child", index: 0,
                                             url: URL(string: "https://example.com/keep")!, favicon: nil,
                                             createdDate: Self.date(2), updatedDate: Self.date(2))
                    child.type = 2
                    child.profileId = stale.profileId
                    child.profile = stale.profile
                    child.spaceId = stale.spaceId
                    child.parent = stale
                    context.insert(child)
                } else {
                    stale.syncId = UUID().uuidString.lowercased()
                }
            }
            let before = legacyDigests(account)
            XCTAssertEqual(driver(account).run(), .activated)
            let snapshots = try await mountedSnapshots(account)
            let ids = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
            XCTAssertTrue(ids.isSuperset(of: ["folder", "bookmark"]))
            XCTAssertTrue(ids.isDisjoint(with: ["stale-root", "root-of-deleted-profile", "child"]))
            XCTAssertEqual(legacyDigests(account), before)
        }
    }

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

    /// The device's defaults that mark the agents' Profiles (core ABI 1.63)
    /// are listed, each only when present, and travel in the device's domain
    /// as the Mac stores them: an array of strings and a string, which the
    /// core reads as `stringArray(forKey:)` and `string(forKey:)` do.
    func testTheAgentProfileDefaultsAreListedAndExportedAsTheMacStoresThem() throws {
        let domain: [String: Any] = [
            "PhiAgentOnlyProfileIds": ["Profile 2", "Profile 5"],
            "PhiAgentFallbackProfileId": "Profile 3",
            "PhiUnlistedSyntheticKey": ["Profile 1"],
        ]
        let listed = DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: domain)
        XCTAssertEqual(Set(listed.keys), ["PhiAgentOnlyProfileIds", "PhiAgentFallbackProfileId"])
        XCTAssertEqual(Set(DataCoreLegacyExport.listedDeviceDefaults(
            persistentDomain: ["PhiAgentFallbackProfileId": "Profile 3"]).keys), ["PhiAgentFallbackProfileId"])
        let (records, entries) = try DataCoreLegacyExport.defaultRecords(account: [:], device: listed)
        XCTAssertEqual(Set(entries.map(\.key)), ["PhiAgentOnlyProfileIds", "PhiAgentFallbackProfileId"])
        XCTAssertTrue(entries.allSatisfy { $0.domain == .device })
        var values: [String: Any] = [:]
        for record in records {
            guard case .defaultValue(let entry)? = record.body else { return XCTFail("\(record)") }
            XCTAssertEqual(entry.domain, .device)
            values[entry.key] = try PropertyListSerialization.propertyList(from: entry.value, format: nil)
        }
        XCTAssertEqual(values["PhiAgentOnlyProfileIds"] as? [String], ["Profile 2", "Profile 5"])
        XCTAssertEqual(values["PhiAgentFallbackProfileId"] as? String, "Profile 3")
    }

    /// A legacy store with Profiles of the device's agents (core ABI 1.63):
    /// the export carries the two device defaults, and the core imports the
    /// agents' Profiles device-only (by the ID set, by the fallback ID under
    /// another name, by the reserved name); `Default` and the ordinary
    /// Profile are ordinary Profiles of the store.
    func testTheAgentsProfilesOfALegacyStoreAreImportedDeviceOnly() async throws {
        let account = try account()
        try neverSynced(account, agents: true)
        XCTAssertEqual(driver(account).run(), .activated)
        let snapshots = try await mountedSnapshots(account)
        let marks = Dictionary(uniqueKeysWithValues: (snapshots[.profiles]?.profiles.profiles ?? []).map {
            ($0.id, $0.deviceOnly)
        })
        XCTAssertEqual(marks, ["Default": false, "Profile 1": false, "Profile 2": true, "Profile 3": true,
                               "Profile 4": true])
    }

    /// The same never-synced store with one URL rule: the rule carries the
    /// sync identity that the earlier version minted at its creation and was
    /// never published, so the core imports it as its own unpublished rule
    /// (core M6-4a): the account migrates and mounts with the rule, and the
    /// legacy files are untouched.
    func testANeverSyncedStoreWithAURLRuleMigratesAndMountsWithTheRule() async throws {
        let account = try account()
        try neverSynced(account, rule: true)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before)
        let snapshots = try await mountedSnapshots(account)
        XCTAssertEqual(snapshots[.rules]?.rules.rules.map(\.host), ["rule.example"])
    }

    /// With the legacy engine's rule cursors (`sync/urlrules-cursors.json`)
    /// and no enrollment record, the store carries legacy sync state without
    /// an active setup: since core M6-4 it is imported in form A (until then
    /// it waited) and mounts with the rule, its files untouched.
    func testAStoreWithARuleAndTheRuleCursorFileIsImportedWithoutAnActiveSetup() async throws {
        let account = try account()
        try neverSynced(account, rule: true)
        let sync = account.directory.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: sync, withIntermediateDirectories: true)
        try Data("{\"formatVersion\":1,\"cursors\":{}}".utf8)
            .write(to: sync.appendingPathComponent("urlrules-cursors.json"))
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before)
        let snapshots = try await mountedSnapshots(account)
        XCTAssertEqual(snapshots[.rules]?.rules.rules.map(\.host), ["rule.example"])
    }

    /// The host's files: an abort removes the aborted attempt's sealed copy
    /// and export files, and the activation leaves nothing under
    /// `core/migration/` but the marker (finding of the device run of
    /// 2026-12-02: an aborted attempt's copy was left).
    func testAnAbortedAttemptLeavesNoFilesAndTheActivationOnlyTheMarker() throws {
        try abortedAttempt(byBuild: false)
    }

    /// The same with another build taking the account over, as in the device
    /// run of 2026-12-02.
    func testAnAttemptAbortedByAnotherBuildLeavesNoFiles() throws {
        try abortedAttempt(byBuild: true)
    }

    private func abortedAttempt(byBuild: Bool) throws {
        let account = try account()
        try neverSynced(account)
        let work = account.directory.appendingPathComponent("core/migration")
        let exported = {
            ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).contains { name in
                FileManager.default.fileExists(atPath: work.appendingPathComponent(name)
                    .appendingPathComponent("export/manifest.bin").path)
            }
        }
        XCTAssertEqual(driver(account, isStopped: exported).run(), .stopped)
        let first = try marker(account).migration
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent(first).path))
        if byBuild {
            XCTAssertEqual(driver(account, build: "2").run(), .activated)
        } else {
            // The source changed (a legacy client wrote its progress marker,
            // in the legacy client's shape: since core M6-4 the marker is
            // read, and the store is imported without an active setup):
            // the attempt is aborted and begun again with the same build, and
            // the core's control follows the new attempt's source.
            let sync = account.directory.appendingPathComponent("sync", isDirectory: true)
            try FileManager.default.createDirectory(at: sync, withIntermediateDirectories: true)
            try Data("{\"formatVersion\":1,\"storeBirthday\":\"\"}".utf8)
                .write(to: sync.appendingPathComponent("marker.json"))
            XCTAssertEqual(driver(account).run(), .activated)
        }
        XCTAssertNotEqual(try marker(account).migration, first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), ["marker.json"])
    }

    /// A bookmark that kept its sync identity in a store without any sync
    /// state: the core drops the identity and keeps the bookmark.
    func testAStoreWithSyncIdentitiesButNoSyncStateImportsItsBookmarks() async throws {
        let account = try account()
        try neverSynced(account, syncIdentity: true)
        let before = legacyDigests(account)
        var notes: [String] = []
        XCTAssertEqual(driver(account, note: { notes.append($0) }).run(), .activated)
        XCTAssertTrue(notes.contains { $0.contains("dispositions bookmarkCursorMissing:bookmark:bookkeepingDropped:1") },
                      "\(notes)")
        XCTAssertFalse(notes.contains { $0.contains("shown differences") }, "\(notes)")
        let snapshots = try await mountedSnapshots(account)
        XCTAssertTrue((snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? []).contains("bookmark"))
        XCTAssertEqual(legacyDigests(account), before)
    }

    /// An attempt that the core could not take further (no synthetic store
    /// reaches that since ABI 1.70, so the host's marker is written as such a
    /// run leaves it) is not repeated by the same build over the same source;
    /// a newer build begins a fresh attempt.
    func testAHopelessAttemptIsNotRepeatedByTheSameBuild() throws {
        let account = try account()
        try neverSynced(account)
        let before = legacyDigests(account)
        let work = account.directory.appendingPathComponent("core/migration")
        let exported = {
            ((try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []).contains { name in
                FileManager.default.fileExists(atPath: work.appendingPathComponent(name)
                    .appendingPathComponent("export/manifest.bin").path)
            }
        }
        XCTAssertEqual(driver(account, isStopped: exported).run(), .stopped)
        var hopeless = try marker(account)
        hopeless.outcome = "needsRepair"
        try JSONEncoder().encode(hopeless).write(to: work.appendingPathComponent("marker.json"))
        XCTAssertEqual(driver(account).run(), .needsRepair([]))
        XCTAssertEqual(try marker(account).migration, hopeless.migration)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: account.directory.appendingPathComponent("core/claim.json").path))
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory))
        XCTAssertEqual(driver(account, build: "2").run(), .activated)
        XCTAssertNotEqual(try marker(account).migration, hopeless.migration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent(hopeless.migration).path))
        XCTAssertEqual(legacyDigests(account), before)
    }

    /// Two Pins whose split partner names no row: the legacy grid drew each
    /// alone, and so does the import.
    func testADanglingSplitPartnerImportsThePinsAlone() async throws {
        let account = try account()
        try neverSynced(account, dangling: true)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before)
        let pins = try await mountedSnapshots(account)[.pins]?.pins.pins ?? []
        for id in ["pin-left", "pin-right"] {
            let pin = try XCTUnwrap(pins.first { $0.id == id })
            XCTAssertFalse(pin.hasPartner)
            XCTAssertTrue(pin.panes.isEmpty)
        }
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

    /// Store format 15 (the released legacy client since Mac 52a6f6e2) with
    /// tab archives: the five models migrate and mount with every row, the
    /// archive rows are counted in the marker and the log, their content is
    /// in no log line and, under `core/`, only in the sealed copy that the
    /// activation keeps for the host's carry-over (`ArchiveCarryOverTests`),
    /// and the legacy files are unchanged.
    func testAFormat15StoreWithTabArchivesMigratesAndCountsTheArchivesWithoutCarryingThem() async throws {
        let account = try account()
        try neverSynced(account, archives: true)
        let before = legacyDigests(account)
        var notes: [String] = []
        XCTAssertEqual(driver(account, note: { notes.append($0) }).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before, "the legacy files are only read")
        let snapshots = try await mountedSnapshots(account)
        XCTAssertEqual(snapshots[.profiles]?.profiles.profiles.map(\.id), ["Default"])
        XCTAssertEqual(Set(snapshots[.spaces]?.spaces.spaces.map(\.id) ?? []), ["default-space", "work"])
        let bookmarks = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
        XCTAssertTrue(bookmarks.isSuperset(of: ["folder", "bookmark", "empty-title"]), "\(bookmarks)")
        XCTAssertEqual(Set(snapshots[.pins]?.pins.pins.map(\.id) ?? []).count, 2, "the two active Pins")
        let work = snapshots[.spaces]?.spaces.spaces.first { $0.id == "work" }
        XCTAssertEqual(work?.appearance.theme, "phi.theme.ocean", "the sealed appearance defaults are imported")
        let marker = try marker(account)
        XCTAssertEqual(marker.foundFormat, 15)
        XCTAssertEqual(marker.outOfScopeRows,
                       ["TabArchiveModel": 2, "TabArchivePreferenceModel": 1, "TabArchiveActivityModel": 3])
        XCTAssertTrue(notes.contains { $0.contains("carry-over") && $0.contains("TabArchiveModel 2")
                          && $0.contains("TabArchiveActivityModel 3") && $0.contains("TabArchivePreferenceModel 1") },
                      "\(notes)")
        for text in [Self.archivePayload, "archive-0", "tab-a"] {
            let files = coreFiles(of: account, containing: text)
            XCTAssertTrue(files.allSatisfy { $0.hasPrefix(DataCoreArchiveCarryOver.sourceDirectoryName + "/") },
                          "\(text): \(files)")
            XCTAssertFalse(notes.contains { $0.contains(text) }, text)
        }
        XCTAssertEqual(legacyDigests(account), before)
    }

    /// A store of format 14, written by the V14 models as a client before
    /// Mac 52a6f6e2 left it, still migrates: the V14 to V15 stage runs on the
    /// sealed copy only.
    func testAFormat14StoreMigratesThroughTheV15StageOnTheCopy() async throws {
        let account = try account()
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: TabDataModelSchemaV14.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: directory.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        let profile = TabDataModelSchemaV14.ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "P")
        profile.createdDate = Self.date(1)
        context.insert(profile)
        context.insert(TabDataModelSchemaV14.SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                                        colorHex: "#808080", iconName: "default", sortOrder: 0,
                                                        createdDate: Self.date(2), updatedDate: Self.date(3)))
        let root = TabDataModelSchemaV14.TabDataModel(title: "Bookmarks", guid: "root", index: 0,
                                                      url: URL(string: "https://example.com/")!, favicon: nil,
                                                      createdDate: Self.date(4), updatedDate: Self.date(5))
        root.type = 3
        root.profileId = "Default"
        root.spaceId = "default-space"
        root.profile = profile
        context.insert(root)
        profile.bookmarkRoot = root
        let bookmark = TabDataModelSchemaV14.TabDataModel(title: "Old", guid: "old-bookmark", index: 1,
                                                          url: URL(string: "https://old.example/")!, favicon: nil,
                                                          createdDate: Self.date(6), updatedDate: Self.date(7))
        bookmark.type = 2
        bookmark.profileId = "Default"
        bookmark.spaceId = "default-space"
        bookmark.profile = profile
        bookmark.parent = root
        context.insert(bookmark)
        context.insert(TabDataModelSchemaV14.BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
        try context.save()
        try compatibilityRecord(14, in: directory)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(legacyDigests(account), before)
        XCTAssertEqual(try marker(account).foundFormat, 14)
        XCTAssertEqual(try marker(account).outOfScopeRows, ["TabArchiveModel": 0, "TabArchivePreferenceModel": 0,
                                                            "TabArchiveActivityModel": 0])
        let snapshots = try await mountedSnapshots(account)
        XCTAssertTrue((snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? []).contains("old-bookmark"))
    }

    /// Correction 2: a failure is not hopeless. An export that fails (here an
    /// unreadable seal of the account's defaults, which is removed) is
    /// recorded as `failed`, and the next run with the same build goes on with
    /// the same attempt instead of repeating the failure.
    func testAFailedRunIsTriedAgainAtTheNextBindWithTheSameBuild() async throws {
        let account = try account()
        try neverSynced(account)
        let before = legacyDigests(account)
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        let seals = defaultsSeals(account)
        XCTAssertEqual(seals.count, 1, "sealed before anything else")
        let work = account.directory.appendingPathComponent("core/migration")
        try Data("not a property list".utf8).write(to: work.appendingPathComponent(seals[0]))
        guard case .failed = driver(account).run() else { return XCTFail("an unreadable seal fails the export") }
        let failed = try marker(account)
        XCTAssertEqual(failed.outcome, "failed")
        XCTAssertEqual(defaultsSeals(account), [], "the unreadable seal is removed")
        XCTAssertEqual(driver(account).run(), .activated, "the same build tries a failed attempt again")
        XCTAssertEqual(try marker(account).migration, failed.migration, "the same attempt went on")
        XCTAssertEqual(legacyDigests(account), before)
        let snapshots = try await mountedSnapshots(account)
        XCTAssertEqual(Set(snapshots[.spaces]?.spaces.spaces.map(\.id) ?? []), ["default-space", "work"])
    }

    /// Correction 1: the build identity in the marker is the linker's UUID of
    /// the image that holds the driver (read here independently with
    /// `dwarfdump`) and the core's ABI, not the bundle version, which every
    /// test build shares; an attempt recorded by another build is begun again
    /// (`testAStoreWithSyncIdentitiesWaitsForTheSyncImportAndIsNotRepeated`).
    func testTheBuildIdentityIsTheImagesLinkerUUIDAndTheCoresABI() throws {
        let identity = DataCoreMigrationDriver.buildIdentity
        XCTAssertEqual(identity, DataCoreMigrationDriver.buildIdentity)
        let info = try CoreClient.info()
        XCTAssertTrue(identity.hasSuffix(" core-abi-\(info.abiMajor).\(info.abiMinor)"), identity)
        let address = unsafeBitCast(DataCoreMigrationDriver.self as AnyClass, to: UnsafeRawPointer.self)
        var image = Dl_info()
        XCTAssertNotEqual(dladdr(address, &image), 0)
        let path = String(cString: image.dli_fname)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["dwarfdump", "--uuid", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let uuid = String(identity.prefix { $0 != " " })
        XCTAssertEqual(uuid.count, 36, identity)
        XCTAssertTrue(output.contains("UUID: \(uuid) "), "\(output) / \(identity)")
    }

    /// Correction 3: the account's listed defaults are sealed before anything
    /// else, and the export reads the seal: a later rewrite of the live file
    /// (here every theme pruned and the default Space changed) does not reach
    /// the import, and the live file is never written by the import.
    func testTheExportReadsTheDefaultsSealedAtTheFirstDiscovery() async throws {
        let account = try account()
        try neverSynced(account)
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        XCTAssertEqual(defaultsSeals(account).count, 1)
        let rewritten: [String: Any] = ["spaceThemeIds": [String: String](), "defaultSpaceId": "work",
                                        "lastKnownSidebarWidth": 300]
        let live = try PropertyListSerialization.data(fromPropertyList: rewritten, format: .xml, options: 0)
        try live.write(to: liveDefaults(account))
        XCTAssertEqual(driver(account).run(), .activated)
        XCTAssertEqual(try Data(contentsOf: liveDefaults(account)), live, "the import never writes the live file")
        XCTAssertEqual(defaultsSeals(account), [], "the seal goes with the host's other files")
        let snapshots = try await mountedSnapshots(account)
        let work = snapshots[.spaces]?.spaces.spaces.first { $0.id == "work" }
        XCTAssertEqual(work?.appearance.theme, "phi.theme.ocean", "the sealed theme, not the pruned live map")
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
        // Format 15: the five models and the entities out of the import's
        // scope, with the properties that the core lists for them
        // (`phi_core::legacy_export::MAC_OUT_OF_SCOPE`), are the whole schema.
        let current = Schema(versionedSchema: TabDataModelSchemaV15.self)
        XCTAssertEqual(Set(current.entities.map(\.name)),
                       Set(DataCoreLegacyExport.exportedProperties.keys).union(DataCoreLegacyExport.outOfScopeEntities))
        let outOfScope = Dictionary(uniqueKeysWithValues: current.entities
            .filter { DataCoreLegacyExport.outOfScopeEntities.contains($0.name) }
            .map { ($0.name, Set($0.properties.map(\.name))) })
        XCTAssertEqual(outOfScope, [
            "TabArchiveModel": ["archivedAt", "id", "isPending", "payload", "profileId", "reason", "spaceId"],
            "TabArchivePreferenceModel": ["enabledAt", "idleMinutes", "profileId"],
            "TabArchiveActivityModel": ["key", "lastUsedAt", "profileId"],
        ])
        for entity in current.entities where !DataCoreLegacyExport.outOfScopeEntities.contains(entity.name) {
            XCTAssertEqual(Set(entity.properties.map(\.name)), DataCoreLegacyExport.exportedProperties[entity.name],
                           entity.name)
        }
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
            $0.source = .with { $0.digest = digest; $0.kind = .mac; $0.schemaVersion = DataCoreLegacyExport.sourceSchema }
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

    // MARK: The device's settings at the import (owner's decisions of 2026-12-03)

    /// The device's settings as the legacy client left them: three values that
    /// the user set and, with `owner`, `phi.sync.cursorAccount` naming that
    /// account with its adoption flag and a sidecar stamp of the layout.
    private func deviceSettings(_ account: Account, owner: String?) {
        let device = account.device
        device.set("comfortable", forKey: "layoutMode")
        device.set(true, forKey: "alwaysShowURLPath")
        device.set("ocean", forKey: "PhiCurrentThemeId")
        if let owner {
            device.set(owner, forKey: "phi.sync.cursorAccount")
            device.set(true, forKey: "phi.sync.hasAdopted")
            device.set(7, forKey: "layoutMode.phiSyncTs")
        }
    }

    /// The values above, every other ordinary key at the default that the
    /// legacy client reads for a key it does not hold.
    private static let deviceValues: [Phi_Host_V1_SettingKey: DataCoreSettingValue] = [
        .openNewTabPageOnCmdT: .boolean(true), .alwaysShowURLPath: .boolean(true),
        .alwaysShowBookmarkBar: .boolean(false), .showBookmarkBarOnNewTabPage: .boolean(true),
        .suppressCloseIncognitoSpaceWarning: .boolean(false), .layoutMode: .text("comfortable"),
        .autoPictureInPictureMode: .text("normal"), .appearance: .integer(0), .theme: .text("ocean"),
        .selectionTint: .boolean(true), .newTabsAtTop: .boolean(false),
    ]

    /// Mounts the imported store as the app does and lets the settings mirror
    /// follow it from a screen that shows other values (another store's):
    /// returns what the screen shows after the first delivery. The mirror
    /// must send nothing: every register holds what the screen takes.
    @MainActor
    private func mirroredSettings(_ account: Account) async throws -> [Phi_Host_V1_SettingKey: DataCoreSettingValue] {
        let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
        let session = try await AccountSession.open(request)
        let model = DataCoreReadModel(session: session)
        model.start()
        await eventually { model.isLoaded(.settings) }
        let registers = try XCTUnwrap(DataCoreSettingRows.registers(model.settings))
        XCTAssertEqual(registers.keys, Set(DataCoreSettingRows.ordinary), "every ordinary key has a register")
        let screen = ScreenSettings()
        screen.values = Self.deviceValues.mapValues { _ -> DataCoreSettingValue in .text("another store's") }
        screen.values[.appearance] = .integer(2)
        let mirror = DataCoreSettingsMirror(cache: screen.cache)
        mirror.follow(model)
        XCTAssertTrue(mirror.deliver(registers, from: model).isEmpty, "the mirror writes nothing back")
        XCTAssertTrue(mirror.cacheChanged().isEmpty)
        model.end()
        _ = try await session.close()
        return screen.values
    }

    /// Edits one setting of the imported store and reads it back after a
    /// remount.
    @MainActor
    private func editsAndRemounts(_ account: Account, _ key: Phi_Host_V1_SettingKey,
                                  _ value: DataCoreSettingValue) async throws -> DataCoreSettingValue? {
        let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
        var session = try await AccountSession.open(request)
        var model = DataCoreReadModel(session: session)
        model.start()
        await eventually { model.isLoaded(.settings) }
        let outcome = try await DataCoreSpaceWriter(model: model, session: session).editSetting(key, value)
        guard case .changed? = outcome?.kind else {
            XCTFail("the edit: \(String(describing: outcome))")
            return nil
        }
        model.end()
        _ = try await session.close()
        session = try await AccountSession.open(request)
        model = DataCoreReadModel(session: session)
        model.start()
        await eventually { model.isLoaded(.settings) }
        let kept = DataCoreSettingRows.registers(model.settings)?.values[key]
        model.end()
        _ = try await session.close()
        return kept
    }

    /// The owner's decision of 2026-12-03 on question 2 (the coordinator's
    /// reading): a store that never synced and whose device settings name no
    /// account takes the device's values as its first values without a stamp
    /// (derived seeds, all eleven keys, the default where the device holds
    /// none); the settings mirror shows them and writes nothing back; an edit
    /// afterwards is accepted and kept.
    @MainActor
    func testANeverSyncedStoreTakesTheDeviceSettingsAsItsFirstValues() async throws {
        let account = try account()
        try neverSynced(account)
        deviceSettings(account, owner: nil)
        XCTAssertEqual(driver(account).run(), .activated)
        let shown = try await mirroredSettings(account)
        XCTAssertEqual(shown, Self.deviceValues)
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory),
                       Dictionary(uniqueKeysWithValues: ordinarySettingNames.map { ($0, [0, 0]) }))
        let kept = try await editsAndRemounts(account, .selectionTint, .boolean(false))
        XCTAssertEqual(kept, .boolean(false))
    }

    /// The same when `phi.sync.cursorAccount` names another account: the
    /// values are this store's first values too, and that account's sidecar
    /// stamp is not carried (every register stamp 0, adoption 0).
    @MainActor
    func testDeviceSettingsOfAnotherAccountAreFirstValuesWithoutItsStamps() async throws {
        let account = try account()
        try neverSynced(account)
        deviceSettings(account, owner: "someone-else")
        XCTAssertEqual(driver(account).run(), .activated)
        let shown = try await mirroredSettings(account)
        XCTAssertEqual(shown, Self.deviceValues)
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory),
                       Dictionary(uniqueKeysWithValues: ordinarySettingNames.map { ($0, [0, 0]) }))
    }

    /// The owner's decision of 2026-12-03 on question 7: the guest's legacy
    /// store (`users/default-account-id`, written by the legacy client in Guest
    /// Mode) is imported as the core's guest store, under the guest's identity,
    /// with its data and the device's values as its first values; its legacy
    /// files keep their digests; it is not imported twice. The import of an
    /// account's own legacy store moves nothing of the guest's.
    @MainActor
    func testTheGuestsLegacyStoreIsImportedAsTheGuestsStore() async throws {
        let guest = try account(id: DataCoreMountOwner.guestStorageID)
        XCTAssertEqual(guest.owner, .guest)
        try neverSynced(guest, extraBookmark: "guest-only")
        deviceSettings(guest, owner: "earlier-account")
        let before = legacyDigests(guest)
        XCTAssertThrowsError(try DataCoreAdmission.request(owner: .guest, accountDirectory: guest.directory))
        XCTAssertEqual(driver(guest).run(), .activated)
        XCTAssertEqual(legacyDigests(guest), before, "the guest's legacy files are only read")
        let request = try DataCoreAdmission.request(owner: .guest, accountDirectory: guest.directory)
        XCTAssertEqual(request.accountStorageID, "default-account-id")
        XCTAssertEqual(request.backendIdentity, "local")
        XCTAssertFalse(request.noLegacySource)
        let titles = try await mountedSnapshots(guest)[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []
        XCTAssertTrue(titles.contains("guest-only") && titles.contains("Folder ü"), "\(titles)")
        let shown = try await mirroredSettings(guest)
        XCTAssertEqual(shown, Self.deviceValues)

        // Not imported twice: the claim admits the store; another run finds
        // the import retained and adds nothing.
        XCTAssertEqual(driver(guest).run(), .activated)
        let again = try await mountedSnapshots(guest)[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []
        XCTAssertEqual(again.sorted(), titles.sorted())
        XCTAssertEqual(legacyDigests(guest), before)

        // An account of the same Mac afterwards.
        let signedIn = try account(id: "legacy-account", beside: guest)
        try neverSynced(signedIn)
        XCTAssertEqual(driver(signedIn).run(), .activated)
        let accountTitles = try await mountedSnapshots(signedIn)[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []
        XCTAssertFalse(accountTitles.contains("guest-only"), "\(accountTitles)")
        let guestAfter = try await mountedSnapshots(guest)[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []
        XCTAssertEqual(guestAfter.sorted(), titles.sorted())
        XCTAssertEqual(legacyDigests(guest), before)
    }

    /// A sign-in from Guest Mode with a legacy guest store that was never
    /// imported: the transfer imports it as the guest's store first, moves it
    /// into the account's imported store, and removes the guest's directory.
    @MainActor
    func testASignInMovesALegacyGuestStoreThatWasNeverImported() async throws {
        let guest = try account(id: DataCoreMountOwner.guestStorageID)
        try neverSynced(guest, rule: true, extraBookmark: "guest-only")
        let signedIn = try account(id: "legacy-account", beside: guest)
        try neverSynced(signedIn)
        XCTAssertEqual(driver(signedIn).run(), .activated)
        let session = try await AccountSession.open(
            try DataCoreAdmission.request(owner: signedIn.owner, accountDirectory: signedIn.directory))
        let device = try FakeProfiles(names: [("Default", "Person 1 · 工作")])
        answerProfiles(of: device, in: session, record: guest.directory.deletingLastPathComponent()
            .appendingPathComponent("profiles.json"))
        let root = DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: guest.directory)
        let records = DataCoreGuestTransferRecords(dataDirectory: root)
        try records.remember(accountID: "legacy-account")
        var reports: [DataCoreImportReport] = []
        let transfer = DataCoreGuestTransfer(
            accountID: "legacy-account", guestDirectory: guest.directory, records: records,
            journals: DataCoreLegacyGuestJournals(dataDirectory: root),
            owners: DataCorePinOwners(defaultSpace: LocalStore.defaultSpaceId),
            onImportReport: { reports.append($0) })
        let step = await transfer.move(into: session, folderTitle: "Imported from Guest")
        guard case .moved(let mappings) = step else { return XCTFail("\(step)") }
        XCTAssertFalse(mappings.bookmarkIDs.isEmpty)
        XCTAssertEqual(reports.count, 1)
        let titles = try await session.refresh(.bookmarks).bookmarks.bookmarks.map(\.title)
        XCTAssertTrue(titles.contains("guest-only") && titles.contains("Imported from Guest"), "\(titles)")
        // The guest's split has its place in the account.
        let pins = Set(try await session.refresh(.pins).pins.pins.map(\.id))
        for id in ["pin-left", "pin-right"] {
            let targets = try XCTUnwrap(mappings.pins[id])
            XCTAssertFalse(targets.isEmpty)
            for target in targets {
                XCTAssertTrue(pins.contains(target.id))
                XCTAssertEqual(target.panes.count, 2)
            }
        }
        let end = await transfer.finish(in: session)
        XCTAssertEqual(end, .retired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: guest.directory.path))
        _ = try await session.close()
    }
}

/// The app's settings as a screen shows them, for the mirror under test.
@MainActor
private final class ScreenSettings {
    var values: [Phi_Host_V1_SettingKey: DataCoreSettingValue] = [:]

    var cache: DataCoreSettingsCache {
        DataCoreSettingsCache(read: { [unowned self] in self.values[$0] },
                              store: { [unowned self] written in self.values.merge(written) { _, new in new } })
    }
}

/// The wire names of the eleven ordinary settings (`phi_core::settings::Key`).
let ordinarySettingNames = [
    "openNewTabPageOnCmdT", "newTabsAtTop", "alwaysShowURLPath", "alwaysShowBookmarkBar",
    "showBookmarkBarOnNewTabPage", "suppressCloseIncognitoSpaceWarning", "layoutMode",
    "autoPictureInPictureMode", "PhiUserAppearanceChoice", "PhiCurrentThemeId", "PhiSelectionTintEnabled",
]

/// The stamp and adoption state of each ordinary setting register of the
/// store imported into `accountDirectory`, read from its closed data file:
/// a derived seed is `[0, 0]`.
func settingRegisterStates(accountDirectory: URL) throws -> [String: [Int64]] {
    let store = accountDirectory.appendingPathComponent("core/store/data.sqlite")
    var db: OpaquePointer?
    guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        sqlite3_close(db)
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT key, stamp, adoption_state FROM setting_values", -1, &statement, nil)
        == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
    defer { sqlite3_finalize(statement) }
    var out: [String: [Int64]] = [:]
    while sqlite3_step(statement) == SQLITE_ROW {
        let key = String(cString: sqlite3_column_text(statement, 0))
        if ordinarySettingNames.contains(key) {
            out[key] = [sqlite3_column_int64(statement, 1), sqlite3_column_int64(statement, 2)]
        }
    }
    return out
}
