// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The first rows of an account with two native Profiles.
private func writeFirstRowsWithTwoProfiles(_ store: TemporaryStore) async throws {
    let outcome = try await store.session.execute(operation: UUID()) {
        var first = Phi_Host_V1_NativeProfile()
        first.id = "Default"
        first.name = "Person 1"
        var second = Phi_Host_V1_NativeProfile()
        second.id = "Profile 1"
        second.name = "Work"
        $0.initializeAccount.profiles = [first, second]
        $0.initializeAccount.owner = "Default"
        $0.initializeAccount.rootTitle = "Bookmarks"
        func captured(_ key: Phi_Host_V1_SettingKey,
                      _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
            var setting = Phi_Host_V1_EditSetting()
            setting.key = key
            fill(&setting)
            return setting
        }
        $0.initializeAccount.preferences = [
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
        ]
    }
    guard case .changed? = outcome.kind else { return XCTFail("first rows: \(outcome)") }
}

@MainActor
final class SpacesTests: XCTestCase {
    private let mount = UUID()

    private func started(_ store: TemporaryStore) async -> DataCoreReadModel {
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await eventually { model.isLoaded(.spaces) && model.isLoaded(.profiles) }
        return model
    }

    private func ids(_ model: DataCoreReadModel) -> [String]? {
        DataCoreSpaceRows.spaces(model.spaces, store: mount)?.map(\.spaceId)
    }

    func testTheStripBecomesTheAppsSpacesInTheCoresOrder() async throws {
        let store = try await TemporaryStore()
        let model = DataCoreReadModel(session: store.session)
        // Not loaded: the readers get nothing, not an empty strip.
        XCTAssertNil(DataCoreSpaceRows.spaces(model.spaces, store: mount))
        XCTAssertNil(DataCoreSpaceRows.defaultSpace(model.spaces))
        model.start()
        await eventually { model.isLoaded(.spaces) }
        // Loaded before the first rows: empty, and the role names its Space.
        XCTAssertEqual(DataCoreSpaceRows.spaces(model.spaces, store: mount)?.count, 0)
        XCTAssertEqual(DataCoreSpaceRows.defaultSpace(model.spaces), "default-space")
        try await writeFirstRowsWithTwoProfiles(store)
        for name in ["Work", "Play"] {
            _ = try await store.session.execute(operation: UUID(), createSpace(name))
        }
        await eventually { model.spaces?.spaces.count == 3 }
        let spaces = try XCTUnwrap(DataCoreSpaceRows.spaces(model.spaces, store: mount))
        XCTAssertEqual(spaces.map(\.name).dropFirst(), ["Work", "Play"])
        XCTAssertEqual(spaces.first?.spaceId, "default-space")
        XCTAssertEqual(spaces.map(\.sortOrder), [0, 1, 2])
        XCTAssertEqual(Set(spaces.map(\.profileId)), ["Default"])
        XCTAssertEqual(spaces[1].colorHex, "#3A6FF8")
        XCTAssertEqual(spaces[1].iconName, "phi:phi-icon-view-grid-add")
        XCTAssertTrue(spaces.allSatisfy { $0.storeIdentifier == mount })
        XCTAssertTrue(spaces.allSatisfy { $0.createdDate == DataCoreSpaceRows.undated })
        model.end()
        await store.close()
    }

    func testACreationNamesItsSpaceBeforeItIsSentAndLandsAfterItsAnchor() async throws {
        let store = try await TemporaryStore()
        try await writeFirstRowsWithTwoProfiles(store)
        let model = await started(store)
        _ = try await store.session.execute(operation: UUID(), createSpace("Last"))
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        var shown: [String] = []
        var finished: [DataCoreSpaceWriter.Created] = []
        let id = writer.create(profile: "Profile 1", name: "Next", colorHex: "#FF9500",
                               iconName: "phi:phi-icon-star", rootTitle: "Bookmarks",
                               after: "default-space",
                               optimistic: { shown.append($0) },
                               finished: { finished.append($0) })
        let created = try XCTUnwrap(id)
        // The caller's value is shown under the ID before anything was sent.
        XCTAssertEqual(shown, [created])
        XCTAssertTrue(finished.isEmpty)
        await eventually { finished == [.created(created)] }
        await eventually { self.ids(model)?.count == 3 }
        XCTAssertEqual(ids(model)?.first, "default-space")
        XCTAssertEqual(ids(model)?[1], created)
        let row = try XCTUnwrap(DataCoreSpaceRows.spaces(model.spaces, store: mount)?[1])
        XCTAssertEqual([row.profileId, row.name, row.colorHex, row.iconName],
                       ["Profile 1", "Next", "#FF9500", "phi:phi-icon-star"])
        model.end()
        await store.close()
    }

    func testARejectedCreationWithdrawsItsPlannedID() async throws {
        let store = try await TemporaryStore()
        try await writeFirstRowsWithTwoProfiles(store)
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        var finished: [DataCoreSpaceWriter.Created] = []
        // A Profile that the account does not hold.
        let id = writer.create(profile: "Profile 9", name: "Nowhere", colorHex: "#FF9500",
                               iconName: "phi:phi-icon-star", rootTitle: "Bookmarks", after: nil,
                               optimistic: { _ in }, finished: { finished.append($0) })
        let planned = try XCTUnwrap(id)
        await eventually { finished == [.withdrawn(planned)] }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(ids(model), ["default-space"])
        model.end()
        await store.close()
    }

    func testEditRebindAndTheDefaultRoleGoThroughTheWritePath() async throws {
        let store = try await TemporaryStore()
        try await writeFirstRowsWithTwoProfiles(store)
        let model = await started(store)
        let made = try await store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = made.kind else { return XCTFail("\(made)") }
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let edited = try await writer.edit(space: work.id, name: "Office", iconName: "phi:phi-icon-star")
        guard case .changed? = edited?.kind else { return XCTFail("\(String(describing: edited))") }
        await eventually { model.spaces?.spaces.last?.name == "Office" }
        XCTAssertEqual(model.spaces?.spaces.last?.colorHex, "#3A6FF8")
        XCTAssertEqual(model.spaces?.spaces.last?.iconName, "phi:phi-icon-star")
        let rebound = try await writer.rebind(space: work.id, profile: "Profile 1")
        guard case .changed? = rebound?.kind else { return XCTFail("\(String(describing: rebound))") }
        await eventually { model.spaces?.spaces.last?.profile == "Profile 1" }
        let role = try await writer.setDefault(space: work.id)
        guard case .changed? = role?.kind else { return XCTFail("\(String(describing: role))") }
        await eventually { DataCoreSpaceRows.defaultSpace(model.spaces) == work.id }
        // What changes nothing is not sent.
        let again = try await writer.setDefault(space: work.id)
        XCTAssertNil(again)
        let unknown = try await writer.edit(space: "no-such-space", name: "X")
        XCTAssertNil(unknown)
        model.end()
        await store.close()
    }

    func testAReorderNamesTheWholeStripAndGivesUpWhenItChanged() async throws {
        let store = try await TemporaryStore()
        try await writeFirstRowsWithTwoProfiles(store)
        let model = await started(store)
        var created: [String] = []
        for name in ["A", "B"] {
            let made = try await store.session.execute(operation: UUID(), createSpace(name))
            guard case .spaceCreated(let space)? = made.kind else { return XCTFail("\(made)") }
            created.append(space.id)
        }
        await eventually { model.spaces?.spaces.count == 3 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let order = [created[1], "default-space", created[0]]
        let moved = try await writer.reorder(order)
        guard case .changed? = moved?.kind else { return XCTFail("\(String(describing: moved))") }
        await eventually { self.ids(model) == order }
        // A Space that the model does not hold yet: the write is decided
        // again after STALE_REVISION and gives up, sending nothing.
        let other = try await store.session.execute(operation: UUID(), createSpace("C"))
        guard case .spaceCreated? = other.kind else { return XCTFail("\(other)") }
        let stale = try await writer.reorder([created[0], "default-space", created[1]])
        XCTAssertNil(stale)
        await eventually { model.spaces?.spaces.count == 4 }
        XCTAssertEqual(Array(ids(model)?.prefix(3) ?? []), order)
        model.end()
        await store.close()
    }

    func testAStaleRevisionIsDecidedAgainForAnEdit() async throws {
        let store = try await TemporaryStore()
        try await writeFirstRowsWithTwoProfiles(store)
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        // Another write that the model has not read yet: the edit's expected
        // revision is stale, the model reads again and the edit goes through.
        _ = try await store.session.execute(operation: UUID(), createSpace("Elsewhere"))
        let edited = try await writer.edit(space: "default-space", name: "Home")
        guard case .changed? = edited?.kind else { return XCTFail("\(String(describing: edited))") }
        await eventually { model.spaces?.spaces.first?.name == "Home" }
        model.end()
        await store.close()
    }
}
