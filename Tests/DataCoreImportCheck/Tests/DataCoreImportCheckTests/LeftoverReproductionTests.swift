// Copyright 2026 Phinomenon Inc.
import Foundation
import SwiftData
import XCTest

@testable import DataCoreImportCheck

/// Legacy store leftovers and what the import check makes of them. Each test
/// writes, in a temporary synthetic store, the rows that a legacy client code
/// path leaves behind, runs the check's driver with the linked core and
/// asserts the refusal counts by class. The empty roots that no list can show
/// are left out of the export (`DataCoreLegacyExport.tabsForExport`); the
/// tests named `testAn…IsLeftOut` show that, and the tests named
/// `…IsStill…` that a root which holds, names or shows something is exported
/// as before. A test named `testReproduction…` documents a state that is
/// still refused: its expected counts are the current behaviour, not a goal,
/// and a remedy changes them on purpose.
///
/// Every per-record signature below is counted by the core once per record
/// and class, so the counts of a report are sums of these signatures.
final class LeftoverReproductionTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    // The core's refusal class codes (`RefusalClass::code`).
    private static let dangling = 1
    private static let wrongKind = 2
    private static let unplaced = 7

    private struct Device {
        let dataRoot: URL
        let workRoot: URL
        let directory: URL
    }

    private func device() throws -> Device {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-import-leftovers-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let dataRoot = root.appendingPathComponent("Application Support/Phi", isDirectory: true)
        let directory = dataRoot.appendingPathComponent("users/synthetic-account", isDirectory: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("localDB", isDirectory: true),
                                                withIntermediateDirectories: true)
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":15,\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("localDB/LocalStoreCompatibility.json"))
        return Device(dataRoot: dataRoot,
                      workRoot: root.appendingPathComponent("Caches/data-core-import-check", isDirectory: true),
                      directory: directory)
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    /// Writes a store with the kept models of format 15: the default Profile
    /// with its root, the Spaces "default-space" and "work" with their roots,
    /// the Pin scope row, and whatever `extra` adds.
    private func store(_ device: Device, scope: String = "space",
                       extra: (ModelContext, Base) throws -> Void) throws {
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: device.directory.appendingPathComponent("localDB/LocalStore.sqlite")))
        let context = ModelContext(container)
        let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1")
        profile.createdDate = Self.date(1)
        context.insert(profile)
        let defaultSpace = SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                      colorHex: "#808080", iconName: "default", sortOrder: 0,
                                      createdDate: Self.date(2), updatedDate: Self.date(3))
        let work = SpaceModel(spaceId: "work", profileId: "Default", name: "Work", colorHex: "#123456",
                              iconName: "phi:work", sortOrder: 1, createdDate: Self.date(4), updatedDate: Self.date(5))
        context.insert(defaultSpace)
        context.insert(work)
        let base = Base(context: context, profile: profile)
        let defaultRoot = base.root("root-default", profileID: "Default", space: "default-space", owner: profile)
        profile.bookmarkRoot = defaultRoot
        defaultSpace.bookmarkRoot = defaultRoot
        work.bookmarkRoot = base.root("root-work", profileID: "Default", space: "work", owner: profile)
        context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: scope))
        try extra(context, base)
        try context.save()
    }

    /// Row builders that write rows as the legacy client's own writers do.
    private struct Base {
        let context: ModelContext
        let profile: ProfileModel

        /// A hidden root as `LocalStore.bookmarkRoot(profileId:spaceId:in:createIfNeeded:)`
        /// creates it: the localized root title, the folder placeholder
        /// address, index 0, stamped with the Profile and Space it was asked for.
        @discardableResult
        func root(_ guid: String, profileID: String, space: String, owner: ProfileModel?,
                  title: String = "Bookmarks") -> TabDataModel {
            let tab = TabDataModel(title: title, guid: guid, index: 0, url: URL(string: "https://bookmark.phi/folder")!,
                                   favicon: nil, createdDate: LeftoverReproductionTests.date(60),
                                   updatedDate: LeftoverReproductionTests.date(60))
            tab.type = TabDataType.bookmarkFolder.rawValue
            tab.profileId = profileID
            tab.spaceId = space
            tab.isCreatedByChromium = false
            context.insert(tab)
            tab.profile = owner
            return tab
        }

        @discardableResult
        func bookmark(_ guid: String, parent: TabDataModel) -> TabDataModel {
            let tab = TabDataModel(title: "Page", guid: guid, index: 0, url: URL(string: "https://example.com/page")!,
                                   favicon: nil, createdDate: LeftoverReproductionTests.date(70),
                                   updatedDate: LeftoverReproductionTests.date(70))
            tab.type = TabDataType.bookmark.rawValue
            tab.profileId = parent.profileId
            tab.spaceId = parent.spaceId
            context.insert(tab)
            tab.profile = parent.profile
            tab.parent = parent
            return tab
        }

        @discardableResult
        func pin(_ guid: String, profileID: String?, space: String?, owner: ProfileModel?) -> TabDataModel {
            let tab = TabDataModel(title: "Pinned", guid: guid, index: 0, url: URL(string: "https://pinned.example/")!,
                                   favicon: nil, createdDate: LeftoverReproductionTests.date(80),
                                   updatedDate: LeftoverReproductionTests.date(80))
            tab.type = TabDataType.pinnedTab.rawValue
            tab.profileId = profileID
            tab.spaceId = space
            tab.pinLineageId = "lineage-" + guid
            context.insert(tab)
            tab.profile = owner
            return tab
        }
    }

    private func run(_ device: Device) -> DataCoreImportCheckDriver.Report {
        var configuration = DataCoreImportCheckDriver.Configuration()
        configuration.copyRetryDelays = [0]
        return DataCoreImportCheckDriver(
            accountDirectory: device.directory, dataRoot: device.dataRoot, workRoot: device.workRoot,
            backend: "staging", storageID: "synthetic-account", configuration: configuration,
            isCancelled: { false }, devicePersistentDomain: { [:] }).run()
    }

    /// The tab rows that reached the export.
    private func exportedTabs(_ device: Device) -> UInt64? { run(device).rows[.macTab] }

    /// The core's refusal detail as (reason, record kind, count) codes, in
    /// the core's order (class, reason, record kind).
    private func details(_ device: Device) -> [[UInt64]]? {
        run(device).refusalDetails?.map { [UInt64($0.reason), UInt64($0.record), $0.count] }
    }

    /// The refusal counts by class code, or nil when the store would import.
    private func refusals(_ device: Device, file: StaticString = #filePath, line: UInt = #line) -> [Int: UInt64]? {
        let report = run(device)
        switch report.outcome {
        case .wouldImport: return nil
        case .needsRepair(let counts): return counts
        default:
            XCTFail("unexpected outcome \(report.outcome)", file: file, line: line)
            return [:]
        }
    }

    // MARK: Controls

    func testTheBaseStoreWouldImport() throws {
        let device = try device()
        try store(device) { _, _ in }
        XCTAssertNil(refusals(device))
    }

    /// A soft-deleted rule whose Space still exists is accepted: the refusal
    /// of the reproduction below comes from the missing Space alone.
    func testASoftDeletedRuleOfALiveSpaceWouldImport() throws {
        let device = try device()
        try store(device) { context, _ in
            context.insert(SpaceURLRule(id: "rule-live", spaceId: "work", host: "live.example", sortOrder: 0,
                                        createdDate: Self.date(90), syncId: "8d0e7a3c-58a4-4c1e-9c55-0f6a1d2b3c4d",
                                        deletedDate: Self.date(95)))
        }
        XCTAssertNil(refusals(device))
    }

    // MARK: Empty roots that no list shows: left out

    /// `bookmarkRoot(profileId:spaceId:in:createIfNeeded: true)` has no check
    /// that the Space exists, unlike the import writers
    /// (`importTargetSpaceIsWritable`). A late `createDefaultRootDir` (a
    /// bookmark list bound to a window's `(profileId, spaceId)`) or a
    /// parentless `createBookmark` for a Space whose cascade already ran
    /// leaves an empty root that no Space links. Exported, it was one
    /// unplaced and one dangling reference; it is left out.
    func testAnEmptyRootOfADeletedSpaceIsLeftOut() throws {
        let device = try device()
        try store(device) { _, base in
            base.root("root-of-gone-space", profileID: "Default", space: "gone-space", owner: base.profile)
        }
        XCTAssertNil(refusals(device))
        XCTAssertEqual(exportedTabs(device), 2)
    }

    /// The moved-Space root that a window of another Profile leaves under
    /// the Space, with a title other than the Space's real root (the root
    /// title is localized when the root is made). Exported, it was one
    /// unplaced; it is left out whatever its title.
    func testAStaleRootOfAMovedSpaceIsLeftOutWhateverItsTitle() throws {
        let device = try device()
        try store(device) { context, base in
            let other = ProfileModel(guid: "other-guid", profileId: "Profile 2", displayName: "Person 2")
            other.createdDate = Self.date(6)
            context.insert(other)
            base.root("stale-root", profileID: "Profile 2", space: "work", owner: other, title: "Lesezeichen")
        }
        XCTAssertNil(refusals(device))
        XCTAssertEqual(exportedTabs(device), 2)
    }

    /// A Profile whose row was deleted (`deleteProfileRowCascadeThrowing`
    /// keeps every row that has a Space) and then created again by
    /// `profile(with:in:createIfNeeded: true)`: the old root keeps the
    /// Profile ID but lost the relationship, and the new row links no root.
    /// Exported, the empty root was unplaced and of the wrong kind; it is
    /// left out.
    func testAnEmptyRootOfARecreatedProfileIsLeftOut() throws {
        let device = try device()
        try store(device) { context, base in
            let recreated = ProfileModel(guid: "recreated-guid", profileId: "Profile 2", displayName: "Person 2")
            recreated.createdDate = Self.date(7)
            context.insert(recreated)
            base.root("root-of-recreated", profileID: "Profile 2", space: "default-space", owner: nil)
        }
        XCTAssertNil(refusals(device))
        XCTAssertEqual(exportedTabs(device), 2)
    }

    // MARK: Roots that hold, show or are named: still exported

    /// The root of a deleted Space holding one bookmark: exported and
    /// refused; the root carries the unplaced refusal, each row the
    /// dangling Space.
    func testARootOfADeletedSpaceWithABookmarkIsStillRefused() throws {
        let device = try device()
        try store(device) { _, base in
            let root = base.root("root-of-gone-space", profileID: "Default", space: "gone-space", owner: base.profile)
            base.bookmark("bookmark-in-gone-space", parent: root)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1, Self.dangling: 2])
        // Each row's Space is missing (9) and the root reaches no linked root
        // (80); 7 is a bookmark, 8 a folder.
        XCTAssertEqual(details(device), [[9, 7, 1], [9, 8, 1], [80, 8, 1]])
    }

    /// An edit stamp keeps the root of a deleted Space in the export.
    func testAnEditedRootOfADeletedSpaceIsStillRefused() throws {
        let device = try device()
        try store(device) { _, base in
            let root = base.root("root-of-gone-space", profileID: "Default", space: "gone-space", owner: base.profile)
            root.contentUpdatedDate = Self.date(65)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1, Self.dangling: 1])
    }

    /// A root that a pointer names is exported, even when its Space is gone.
    func testARootNamedByAPointerIsStillExported() throws {
        let device = try device()
        try store(device) { context, base in
            let other = ProfileModel(guid: "other-guid", profileId: "Profile 2", displayName: "Person 2")
            other.createdDate = Self.date(6)
            context.insert(other)
            other.bookmarkRoot = base.root("named-root", profileID: "Profile 2", space: "gone-space", owner: other)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1, Self.dangling: 1, Self.wrongKind: 1])
        XCTAssertEqual(exportedTabs(device), 3)
    }

    /// An empty unlinked root that a Space's list does show (the Space's
    /// Profile and ID, beside the Space's linked root, as a race of two
    /// bookmark lists can leave it): the legacy list shows it, so it is
    /// exported and refused as before.
    func testAnEmptyRootThatASpaceListShowsIsStillRefused() throws {
        let device = try device()
        try store(device) { _, base in
            base.root("second-root-of-work", profileID: "Default", space: "work", owner: base.profile)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1])
        XCTAssertEqual(exportedTabs(device), 3)
    }

    /// The root and bookmark of a re-created Profile: the root holds a row,
    /// so both are exported. The root is unplaced and of the wrong kind,
    /// its bookmark of the wrong kind.
    func testReproductionRowsOfARecreatedProfileAreWrongKind() throws {
        let device = try device()
        try store(device) { context, base in
            let recreated = ProfileModel(guid: "recreated-guid", profileId: "Profile 2", displayName: "Person 2")
            recreated.createdDate = Self.date(7)
            context.insert(recreated)
            let root = base.root("root-of-recreated", profileID: "Profile 2", space: "default-space", owner: nil)
            base.bookmark("bookmark-of-recreated", parent: root)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1, Self.wrongKind: 2])
    }

    // MARK: Other rows

    /// Deleting a Space (`deleteSpaceCascadeBody`, origin `.userIntent`)
    /// soft-deletes its rules and keeps them with the Space's ID; only the
    /// sync engine hard-deletes them later (after a published tombstone, or
    /// after 30 days). The core (ABI 1.69) drops such a rule when nothing is
    /// owed to the account, as here (no legacy sync state), and refuses it
    /// (reason 105) only while its tombstone is still owed.
    func testASoftDeletedRuleOfADeletedSpaceIsDroppedWhenNothingIsOwed() throws {
        let device = try device()
        try store(device) { context, _ in
            context.insert(SpaceURLRule(id: "rule-gone", spaceId: "gone-space", host: "gone.example", sortOrder: 0,
                                        createdDate: Self.date(90), syncId: "3f2b1c4d-6e7f-4a8b-9c0d-1e2f3a4b5c6d",
                                        deletedDate: Self.date(95)))
        }
        XCTAssertNil(refusals(device))
        XCTAssertEqual(details(device), [])
    }

    /// A Pin written under Space scope for a Space whose cascade already ran
    /// (`createPinnedTab` does not check the Space): one dangling reference.
    func testReproductionPinOfADeletedSpaceIsDangling() throws {
        let device = try device()
        try store(device) { _, base in
            base.pin("pin-of-gone-space", profileID: "Default", space: "gone-space", owner: base.profile)
        }
        XCTAssertEqual(refusals(device), [Self.dangling: 1])
        // The Pin's (9: pinned tab) Space is missing (9).
        XCTAssertEqual(details(device), [[9, 9, 1]])
    }

    /// A Space-scoped Pin kept as a backup under Profile scope after its
    /// Space moved to another Profile and the former Profile was deleted
    /// (the deletion removes only the rows without a Space): the
    /// relationship is empty and the Profile ID names nothing.
    func testReproductionPinBackupOfADeletedProfileIsWrongKindAndDangling() throws {
        let device = try device()
        try store(device, scope: "profile") { _, base in
            base.pin("pin-backup", profileID: "Profile 9", space: "work", owner: nil)
        }
        XCTAssertEqual(refusals(device), [Self.wrongKind: 1, Self.dangling: 1])
        // Its Profile ID names no Profile (8) and disagrees with its empty
        // relationship (18).
        XCTAssertEqual(details(device), [[8, 9, 1], [18, 9, 1]])
    }

    // MARK: Combinations of the reports' counts

    /// One unplaced and one dangling reference: on core 0.2.0 without the
    /// exporter's rule above, a soft-deleted rule of a deleted Space beside a
    /// stale root of another title gave exactly that; now the root is left
    /// out and the core drops the rule, so the store would import.
    func testARuleBesideAStaleRootOfTheEarlierReportsNowImports() throws {
        let device = try device()
        try store(device) { context, base in
            context.insert(SpaceURLRule(id: "rule-gone", spaceId: "gone-space", host: "gone.example", sortOrder: 0,
                                        createdDate: Self.date(90), syncId: "3f2b1c4d-6e7f-4a8b-9c0d-1e2f3a4b5c6d",
                                        deletedDate: Self.date(95)))
            let other = ProfileModel(guid: "other-guid", profileId: "Profile 2", displayName: "Person 2")
            other.createdDate = Self.date(6)
            context.insert(other)
            base.root("stale-root", profileID: "Profile 2", space: "work", owner: other, title: "Lesezeichen")
        }
        XCTAssertNil(refusals(device))
    }

    /// Two unplaced, one dangling and two of the wrong kind: before the rule
    /// above, an empty root of a deleted Space beside the root and bookmark
    /// of a re-created Profile gave exactly that; now the empty root is left
    /// out and the re-created Profile's rows remain refused.
    func testReproductionAnEmptyRootBesideARecreatedProfilesRows() throws {
        let device = try device()
        try store(device) { context, base in
            base.root("root-of-gone-space", profileID: "Default", space: "gone-space", owner: base.profile)
            let recreated = ProfileModel(guid: "recreated-guid", profileId: "Profile 2", displayName: "Person 2")
            recreated.createdDate = Self.date(7)
            context.insert(recreated)
            let root = base.root("root-of-recreated", profileID: "Profile 2", space: "default-space", owner: nil)
            base.bookmark("bookmark-of-recreated", parent: root)
        }
        XCTAssertEqual(refusals(device), [Self.unplaced: 1, Self.wrongKind: 2])
    }
}
