// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
import Combine
import SwiftData
import Cocoa
@testable import Phi

@MainActor
final class LocalStoreProfileTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() async throws {
        await CoreBackedStore.closeAll()
        try await super.tearDown()
    }

    override func tearDownWithError() throws {
        let fileManager = FileManager.default
        for directory in tempDirectories {
            try? fileManager.removeItem(at: directory)
        }
        tempDirectories.removeAll()
    }

    func testMigratingLegacyStoreAssignsRowsToDefaultProfile() throws {
        let directory = try makeTemporaryStoreDirectory()
        try seedLegacyStore(at: directory)

        let store = LocalStore(
            account: Account(userID: "legacy-account"),
            storeDirectoryURL: directory
        )
        let context = try XCTUnwrap(store.getMainContext())

        let profiles: [ProfileModel] = try context.fetch(FetchDescriptor<ProfileModel>())
        XCTAssertEqual(profiles.map { $0.profileId }, ["Default"])

        let tabs: [TabDataModel] = try context.fetch(FetchDescriptor<TabDataModel>())
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(tabs.first?.profile?.profileId, "Default")
        XCTAssertEqual(tabs.first?.pinLineageId, "legacy-guid")
        XCTAssertEqual(try store.pinnedTabScope(in: context), .profile)
    }

    /// The backup import's writer of the legacy Profile rows, which stays
    /// (docs/phi-data-core.md, "The legacy store's writers").
    func testUpsertProfileDisplayNamesCreatesAndUpdatesProfileRows() throws {
        let store = try makeLegacyStore()
        let context = try XCTUnwrap(store.getMainContext())

        let defaultProfile = ProfileModel(profileId: "Default", displayName: "Old Default")
        context.insert(defaultProfile)
        try context.save()

        store.upsertProfileDisplayNames([
            "Default": "Personal",
            "Profile 1": " Work "
        ])

        let profiles = try context.fetch(FetchDescriptor<ProfileModel>())
        XCTAssertEqual(profiles.first(where: { $0.profileId == "Default" })?.displayName, "Personal")
        XCTAssertEqual(profiles.first(where: { $0.profileId == "Profile 1" })?.displayName, "Work")
    }

    func testBrowserStateStoresProfileId() throws {
        let store = try makeStore()

        let state = BrowserState(windowId: 7, localStore: store, profileId: "Work")

        XCTAssertEqual(state.profileId, "Work")
    }

    func testBrowserStatePinnedTabEditingURLPrefersPersistedURLOverRuntimeNavigationURL() throws {
        let store = try makeStore()
        // Seeded through the core (step T), which gives the Pin its ID.
        let pinId = try CoreBackedStore.backing(store).seed { core in
            try await core.addPin(url: "https://github.com", title: "GitHub")
        }

        let state = BrowserState(windowId: 7, localStore: store, profileId: "Default")
        let pinnedTab = Tab(
            guid: 42,
            url: "https://github.com/features/copilot",
            isActive: true,
            index: 0,
            title: "GitHub Copilot",
            customGuid: pinId
        )
        pinnedTab.isPinned = true
        pinnedTab.pinnedUrl = "https://stale.example"
        state.pinnedTabs = [pinnedTab]

        let editingURL = state.pinnedTabEditingURL(
            for: pinId,
            fallbackURL: "https://github.com/features/copilot"
        )

        XCTAssertEqual(
            editingURL,
            "https://github.com",
            "Editing a pinned tab should show the persisted URL instead of the currently navigated page URL."
        )
    }

    func testBrowserDataImporterStoresTargetContext() {
        let importer = BrowserDataImporter(
            targetProfileId: "Work",
            targetSpaceId: "space-work",
            targetWindowId: 42
        )

        XCTAssertEqual(importer.targetProfileId, "Work")
        XCTAssertEqual(importer.targetSpaceId, "space-work")
        XCTAssertEqual(importer.targetWindowId, 42)

        // Omitting targetSpaceId must default to the default Space so existing
        // call sites (e.g. onboarding) keep their pre-Spaces behavior.
        let defaultImporter = BrowserDataImporter(targetProfileId: "Work")
        XCTAssertEqual(defaultImporter.targetSpaceId, LocalStore.defaultSpaceId)
    }

    /// The importer must resolve its store through the browser's local-data
    /// accessor rather than through the signed-in account: imports performed
    /// before sign-in (Guest Mode) used to resolve to nil, and every bookmark
    /// was dropped without a trace while the UI reported success.
    func testPersistImportedBookmarksWritesIntoTheResolvedStore() async throws {
        let store = try await CoreBackedStore.make().store
        let importer = BrowserDataImporter(
            targetProfileId: LocalStore.defaultProfileId,
            targetSpaceId: LocalStore.defaultSpaceId,
            localDataStoreProvider: { store }
        )
        let leaf = StubBookmarkWrapper(title: "Example", urlString: "https://example.com")
        let importFolder = StubBookmarkWrapper(
            title: "Aus Chrome importiert", isFolder: true, children: [leaf])
        let bookmarksBar = StubBookmarkWrapper(
            title: "Lesezeichenleiste", isFolder: true, children: [importFolder])

        let persisted = await importer.persistImportedBookmarks(
            [bookmarksBar],
            arcSpaceRoot: nil
        )

        XCTAssertTrue(persisted)
        // Read through the core's facade (step T), once the import shows.
        try await CoreBackedStore.waitUntil("the imported folder") {
            !store.storedBookmarks(parentId: nil, profileId: LocalStore.defaultProfileId,
                                   spaceId: LocalStore.defaultSpaceId).isEmpty
        }
        let top = store.storedBookmarks(
            parentId: nil,
            profileId: LocalStore.defaultProfileId,
            spaceId: LocalStore.defaultSpaceId
        )
        XCTAssertEqual(top.map { $0.title }, ["Aus Chrome importiert"])
    }

    /// With no store to resolve, persistence has to return quietly. There is no
    /// observable state to assert on — the test guards against the path crashing
    /// or force-unwrapping its way to a store.
    func testPersistImportedBookmarksWithoutAStoreReturnsQuietly() async {
        let importer = BrowserDataImporter(
            targetProfileId: LocalStore.defaultProfileId,
            targetSpaceId: LocalStore.defaultSpaceId,
            localDataStoreProvider: { nil }
        )
        let bookmarksBar = StubBookmarkWrapper(
            title: "Lesezeichenleiste",
            isFolder: true,
            children: [StubBookmarkWrapper(title: "Example", urlString: "https://example.com")]
        )

        let persisted = await importer.persistImportedBookmarks(
            [bookmarksBar],
            arcSpaceRoot: nil
        )

        XCTAssertFalse(persisted)
    }

    func testImportTargetLockTracksImportingSpaces() {
        let lock = ImportTargetLock.shared
        let spaceId = "space-lock-\(UUID().uuidString)"

        XCTAssertFalse(lock.isImporting(into: spaceId))
        lock.begin(into: spaceId)
        XCTAssertTrue(lock.isImporting(into: spaceId))
        lock.end(into: spaceId)
        XCTAssertFalse(lock.isImporting(into: spaceId))
    }

    func testFormatImportTargetLabel() {
        XCTAssertEqual(
            ImportFromOtherBrowserViewController.formatImportTargetLabel(spaceName: "Work", profileName: "Personal"),
            "Work (Personal)"
        )
        XCTAssertEqual(
            ImportFromOtherBrowserViewController.formatImportTargetLabel(spaceName: "Work", profileName: nil),
            "Work"
        )
        XCTAssertEqual(
            ImportFromOtherBrowserViewController.formatImportTargetLabel(spaceName: "Work", profileName: ""),
            "Work"
        )
    }

    /// The single import window is retargeted (not duplicated) when re-invoked
    /// from another Space. `updateTarget` is the seam that swaps the destination
    /// window/profile/Space — including across profiles — that `rebindTarget`
    /// drives once an import is no longer in flight.
    func testBrowserDataImporterUpdateTargetRetargetsDestination() {
        let importer = BrowserDataImporter(
            targetProfileId: "Default",
            targetSpaceId: "space-A",
            targetWindowId: 1
        )
        XCTAssertFalse(importer.isImporting)

        importer.updateTarget(profileId: "Work", spaceId: "space-B", windowId: 2)

        XCTAssertEqual(importer.targetProfileId, "Work")
        XCTAssertEqual(importer.targetSpaceId, "space-B")
        XCTAssertEqual(importer.targetWindowId, 2)
    }

    /// The import window's Dia row drives the importer like Chrome's: the run
    /// announces "Importing Dia data...", and when nothing can take the request
    /// — here, no Chromium bridge — the completion names Dia as the source that
    /// failed, while analytics report the run as started for "dia" and finished
    /// on the bridge-unavailable code. History only, so neither the bookmark
    /// staging nor the store is touched. This is the test that fails if Dia
    /// falls back into Zen's empty phase arm.
    func testImportFromDiaWithoutABridgeNamesDiaAndReportsIt() async {
        final class Recorder {
            var events: [(name: String, properties: [String: Any])] = []
            var statuses: [String] = []
        }
        let recorder = Recorder()
        let importer = BrowserDataImporter(
            targetProfileId: LocalStore.defaultProfileId,
            targetSpaceId: "space-dia-\(UUID().uuidString)",
            targetWindowId: 1,
            localDataStoreProvider: { nil },
            bridgeProvider: { nil },
            analyticsCapture: { name, properties in
                recorder.events.append((name, properties))
            }
        )
        let subscription = importer.$status.sink { recorder.statuses.append($0) }
        defer { subscription.cancel() }

        let started = await importer.startImportData(
            [.dia],
            diaProfileDirectory: "Profile 1",
            dataTypesPerBrowser: [.dia: [ImportDataType.history.rawValue]]
        )

        XCTAssertTrue(started)
        XCTAssertFalse(importer.isImporting)
        XCTAssertTrue(recorder.statuses.contains(NSLocalizedString(
            "oobe.importBrowserData.progress.importingDia", value: "Importing Dia data...",
            comment: "Browser data importer - Status message while importing Dia browser data")))
        XCTAssertEqual(importer.status, String(
            format: NSLocalizedString(
                "oobe.importBrowserData.progress.completedWithErrors",
                value: "Import completed with errors. Failed to import from: %@",
                comment: "Browser data importer - Status message when some imports failed, shows list of failed browsers"),
            "Dia"))
        XCTAssertEqual(
            recorder.events.map(\.name),
            ["import_types_selected", "import_started", "import_finished"])
        XCTAssertEqual(recorder.events[1].properties["source_browsers"] as? [String], ["dia"])
        XCTAssertEqual(recorder.events[2].properties["failed_sources"] as? [String], ["dia"])
        XCTAssertEqual(recorder.events[2].properties["error_code"] as? String, "bridge_unavailable")
    }

    func testArcBookmarkRootGatedByArcOption() {
        let root = ArcDataParserTool.Bookmark(guid: "s", title: "Work", url: nil, isFolder: true)
        let space = ArcSpace(id: "s", title: "Work", profile: .default, colorHex: "#3A6FF8", icon: nil, root: root)

        // Arc NOT among the selected browsers -> no Arc bookmarks even with a cached space.
        XCTAssertNil(BrowserDataImporter.arcBookmarkRoot(options: [.chrome], arcSpace: space, wantsBookmarks: true))
        // Arc selected + bookmarks wanted -> the chosen space's root.
        XCTAssertTrue(BrowserDataImporter.arcBookmarkRoot(options: [.arc], arcSpace: space, wantsBookmarks: true) === root)
        // Arc selected but no space chosen -> nil.
        XCTAssertNil(BrowserDataImporter.arcBookmarkRoot(options: [.arc], arcSpace: nil, wantsBookmarks: true))
        // Arc selected but bookmarks deselected -> nil.
        XCTAssertNil(BrowserDataImporter.arcBookmarkRoot(options: [.arc], arcSpace: space, wantsBookmarks: false))
    }

    func testProjectDataTypesDropsEmptyBrowsersAndNilsWhenAllEmpty() {
        // Nothing selected anywhere → nil.
        XCTAssertNil(ImportFromOtherBrowserViewController.projectDataTypes([:]))
        XCTAssertNil(ImportFromOtherBrowserViewController.projectDataTypes([.chrome: [], .safari: []]))

        // Non-empty browsers project to sorted rawValue arrays; empty ones dropped.
        let result = ImportFromOtherBrowserViewController.projectDataTypes([
            .chrome: [.bookmarks, .history],
            .safari: [],
            .arc: [.cookies],
        ])
        XCTAssertEqual(result?[.chrome], ["favorites", "history"])  // bookmarks rawValue is "favorites", sorted
        XCTAssertEqual(result?[.arc], ["cookies"])
        XCTAssertNil(result?[.safari])  // empty set omitted
    }

    /// A store over a new account's core store (step T).
    private func makeStore() throws -> LocalStore {
        try CoreBackedStore.makeBlocking().store
    }

    /// A legacy store alone, for the legacy store's own kept code (its
    /// migrations and the backup import's writer); it mounts no core.
    private func makeLegacyStore() throws -> LocalStore {
        let directory = try makeTemporaryStoreDirectory()
        return LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
    }

    private func makeTemporaryStoreDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        return directory
    }

    private func seedLegacyStore(at directory: URL) throws {
        let configuration = ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite"))
        let container = try ModelContainer(for: TabDataModelSchemaV2.TabDataModel.self, configurations: configuration)
        let context = container.mainContext

        let row = TabDataModelSchemaV2.TabDataModel(
            title: "Legacy Pinned",
            guid: "legacy-guid",
            index: 0,
            url: URL(string: "https://legacy.example")!,
            favicon: nil,
            createdDate: Date(),
            updatedDate: Date()
        )
        row.type = TabDataType.pinnedTab.rawValue
        row.profileId = "legacy-account"
        context.insert(row)
        try context.save()
    }

    private func waitForBackgroundWrite() throws {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func waitUntil(timeout: TimeInterval = 1, condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Condition was not met before timeout.")
    }

    // MARK: - ArcSpace parser helpers

    private func makeArcSidebar(profileJSON: String, title: String? = "Work") -> Data {
        let titleField = title.map { "\"title\": \"\($0)\"," } ?? ""
        return Data("""
        {
          "sidebarSyncState": { "items": [] },
          "sidebar": { "containers": [ {
            "spaces": [ { "id": "S1", \(titleField) "profile": \(profileJSON), "containerIDs": ["pinned", "C1"] } ],
            "items": [
              { "id": "C1", "childrenIds": ["T1"],
                "data": { "itemContainer": { "containerType": { "spaceItems": { "_0": "S1" } } } } },
              { "id": "T1", "childrenIds": [], "title": "Linear",
                "data": { "tab": { "savedURL": "https://linear.app", "savedTitle": "Linear" } } }
            ]
          } ] }
        }
        """.utf8)
    }

    private func makeArcSidebarEmptySpace() -> Data {
        return Data("""
        {
          "sidebarSyncState": { "items": [] },
          "sidebar": { "containers": [ {
            "spaces": [ { "id": "S1", "profile": {"default": true}, "containerIDs": [] } ],
            "items": []
          } ] }
        }
        """.utf8)
    }

    func testParseCustomProfileSpace() throws {
        let json = makeArcSidebar(
            profileJSON: #"{"custom":{"_0":{"machineID":"M","directoryBasename":"Profile 1"}}}"#)
        let spaces = try ArcDataParserTool.parse(data: json).spaces
        XCTAssertEqual(spaces.count, 1)
        let s = try XCTUnwrap(spaces.first)
        XCTAssertEqual(s.id, "S1")
        XCTAssertEqual(s.title, "Work")
        XCTAssertEqual(s.profile, .custom(directoryBasename: "Profile 1"))
        XCTAssertEqual(s.profile.directoryName, "Profile 1")
        XCTAssertEqual(s.root.children.count, 1)
        XCTAssertEqual(s.root.children.first?.title, "Linear")
    }

    func testParseDefaultProfileSpace() throws {
        let spaces = try ArcDataParserTool.parse(data: makeArcSidebar(profileJSON: #"{"default": true}"#)).spaces
        XCTAssertEqual(spaces.first?.profile, .default)
        XCTAssertEqual(spaces.first?.profile.directoryName, "Default")
    }

    func testParseMalformedProfileBecomesUnknownWithoutAborting() throws {
        let spaces = try ArcDataParserTool.parse(data: makeArcSidebar(profileJSON: #"{"weird":1}"#)).spaces
        XCTAssertEqual(spaces.count, 1)               // parse did not abort
        XCTAssertEqual(spaces.first?.profile, .unknown)
        XCTAssertNil(spaces.first?.profile.directoryName)
    }

    func testParseUntitledEmptySpaceIsSurfaced() throws {
        let spaces = try ArcDataParserTool.parse(data: makeArcSidebarEmptySpace()).spaces
        XCTAssertEqual(spaces.count, 1)
        XCTAssertEqual(spaces.first?.title, NSLocalizedString("oobe.importBrowserData.arc.untitledSpaceName", value: "Untitled Space", comment: "Arc import - Fallback name for an Arc Space with no title"))
        XCTAssertEqual(spaces.first?.root.children.count, 0)
    }

    func testArcSourceProfileDecoding() throws {
        let dec = JSONDecoder()

        XCTAssertEqual(
            try dec.decode(ArcSourceProfile.self, from: Data(#"{"default": true}"#.utf8)),
            .default)
        XCTAssertEqual(ArcSourceProfile.default.directoryName, "Default")

        let custom = try dec.decode(
            ArcSourceProfile.self,
            from: Data(#"{"custom":{"_0":{"machineID":"M","directoryBasename":"Profile 1"}}}"#.utf8))
        XCTAssertEqual(custom, .custom(directoryBasename: "Profile 1"))
        XCTAssertEqual(custom.directoryName, "Profile 1")

        XCTAssertNil(ArcSourceProfile.unknown.directoryName)
        XCTAssertThrowsError(try dec.decode(ArcSourceProfile.self, from: Data(#"{"weird":1}"#.utf8)))
    }

    func testArcSourceProfileRejectsInvalidCustomBasename() throws {
        func profile(_ basename: String) throws -> ArcSourceProfile {
            let dict: [String: Any] = ["custom": ["_0": ["directoryBasename": basename]]]
            let data = try JSONSerialization.data(withJSONObject: dict)
            return try JSONDecoder().decode(ArcSourceProfile.self, from: data)
        }
        // Empty / whitespace / path separators / traversal must NOT become a usable
        // dir (which Chromium would map to Default → wrong-profile data import).
        XCTAssertEqual(try profile(""), .unknown)
        XCTAssertEqual(try profile("   "), .unknown)
        XCTAssertEqual(try profile("a/b"), .unknown)
        XCTAssertEqual(try profile(".."), .unknown)
        XCTAssertEqual(try profile("../evil"), .unknown)
        XCTAssertEqual(try profile("."), .unknown)
        XCTAssertEqual(try profile("a\\b"), .unknown)   // backslash separator
        XCTAssertNil(try profile("").directoryName)
        // A valid basename still works and is trimmed.
        XCTAssertEqual(try profile(" Profile 1 "), .custom(directoryBasename: "Profile 1"))
        XCTAssertEqual(try profile("Profile 1").directoryName, "Profile 1")
    }

    /// Writes `json` as a `Local State` file in a fresh temporary directory.
    private func writeLocalState(_ json: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Local State")
        try Data(json.utf8).write(to: url)
        return url
    }

    func testLoadChromiumProfilesFromInjectedLocalState() throws {
        let url = try writeLocalState("""
        {"profile":{"profiles_order":["Default","Profile 1"],
          "info_cache":{"Default":{"name":"Your Arc","user_name":""},
                        "Profile 1":{"name":"aa","user_name":""}}}}
        """)

        let importer = BrowserDataImporter()
        let profiles = importer.loadChromiumProfiles(localStateURL: url)
        XCTAssertEqual(profiles.map { $0.directory }, ["Default", "Profile 1"])
        XCTAssertEqual(profiles.map { $0.name }, ["Your Arc", "aa"])
    }

    func testLoadChromiumProfilesFallsBackToDirectoryWhenNameIsEmpty() throws {
        let url = try writeLocalState("""
        {"profile":{"profiles_order":["Profile 1"],
          "info_cache":{"Profile 1":{"name":"","user_name":""}}}}
        """)

        let profiles = BrowserDataImporter().loadChromiumProfiles(localStateURL: url)
        XCTAssertEqual(profiles.map { $0.name }, ["Profile 1"])
    }

    func testLoadArcMigrationSourceJoinsProfilesWithSidebar() throws {
        let localStateURL = try writeLocalState("""
        {"profile":{"profiles_order":["Default"],
          "info_cache":{"Default":{"name":"Your Arc","user_name":""}}}}
        """)
        let sidebarURL = localStateURL.deletingLastPathComponent()
            .appendingPathComponent("StorableSidebar.json")
        try makeArcSidebar(profileJSON: #"{"default": true}"#).write(to: sidebarURL)

        let source = try XCTUnwrap(BrowserDataImporter().loadArcMigrationSource(
            sidebarURL: sidebarURL, localStateURL: localStateURL))
        XCTAssertEqual(source.profiles.map { $0.name }, ["Your Arc"])
        XCTAssertEqual(source.sidebar.spaces.map { $0.title }, ["Work"])
    }

    /// Writes `json` as one source profile's `Secure Preferences` under a fresh
    /// temporary user-data directory, and returns that directory.
    private func writeSecurePreferences(
        _ json: String, profile: String = "Profile 1"
    ) throws -> URL {
        let userDataURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let profileURL = userDataURL.appendingPathComponent(profile, isDirectory: true)
        try FileManager.default.createDirectory(
            at: profileURL, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: profileURL.appendingPathComponent("Secure Preferences"))
        return userDataURL
    }

    /// The count the migration report names has to be the set the Chromium-side
    /// extension importer will act on, since its own per-extension result never
    /// comes back: Web Store origin and a Web Store install location, both.
    func testWebStoreExtensionCountCountsOnlyWebStoreExtensions() throws {
        let url = try writeSecurePreferences("""
        {"extensions":{"settings":{
          "aaaa":{"from_webstore":true,"location":1,"manifest":{"name":"Kept"}},
          "bbbb":{"from_webstore":true,"location":1},
          "cccc":{"from_webstore":false,"location":1},
          "dddd":{"from_webstore":true,"location":10},
          "eeee":{},
          "ffff":"not a dictionary"}}}
        """)

        XCTAssertEqual(
            BrowserDataImporter.webStoreExtensionCount(
                userDataURL: url, sourceProfileDirectory: "Profile 1"),
            2)
    }

    /// A source profile Phi cannot read names no extensions — which is what the
    /// Chromium-side importer finds there too.
    func testWebStoreExtensionCountIsZeroWithoutAReadableFile() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        XCTAssertEqual(
            BrowserDataImporter.webStoreExtensionCount(
                userDataURL: missing, sourceProfileDirectory: "Profile 1"),
            0)

        let malformed = try writeSecurePreferences("not json")
        XCTAssertEqual(
            BrowserDataImporter.webStoreExtensionCount(
                userDataURL: malformed, sourceProfileDirectory: "Profile 1"),
            0)
    }

    func testLoadArcMigrationSourceIsNilWithoutSidebarFile() throws {
        let localStateURL = try writeLocalState(#"{"profile":{"profiles_order":[],"info_cache":{}}}"#)
        let missingSidebarURL = localStateURL.deletingLastPathComponent()
            .appendingPathComponent("StorableSidebar.json")

        XCTAssertNil(BrowserDataImporter().loadArcMigrationSource(
            sidebarURL: missingSidebarURL, localStateURL: localStateURL))
    }
}

/// Stand-in for the Chromium bridge's bookmark payload. The concrete
/// `BookmarkWrapper` class ships in the framework, but conforming to the
/// protocol is enough to drive the persist path from a unit test.
private final class StubBookmarkWrapper: NSObject, BookmarkWrapper {
    let title: String?
    let urlString: String?
    let favIconURL: String? = nil
    let guid = 0
    let isFolder: Bool
    let indexInParent: Int
    let children: [BookmarkWrapper]

    init(
        title: String?,
        urlString: String? = nil,
        isFolder: Bool = false,
        indexInParent: Int = 0,
        children: [BookmarkWrapper] = []
    ) {
        self.title = title
        self.urlString = urlString
        self.isFolder = isFolder
        self.indexInParent = indexInParent
        self.children = children
        super.init()
    }
}
