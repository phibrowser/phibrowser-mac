// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class SpaceUndoRenameTests: XCTestCase {
    private var directory: URL!
    private var store: LocalStore!
    private var state: BrowserState!
    private var undoWindow: TestUndoWindow!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        // No Chromium Browser has this id; bridge requests reach no real tabs.
        state = BrowserState(windowId: -982641, localStore: store, profileId: "Default", spaceId: "space-a")
        state.tabs = (1...3).map { Tab(guid: $0, url: "https://e\($0).example", isActive: false, index: $0 - 1) }
        state.updateNormalTabs()
        undoWindow = TestUndoWindow([state])
        TestUndoWindow.install([undoWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        undoWindow = nil
        state = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private var undoTitle: String? { SpaceUndoCenter.shared.menuTitle(redo: false, in: undoWindow) }

    private func perform(redo: Bool) async {
        await SpaceUndoCenter.shared.perform(redo: redo, in: undoWindow)
    }

    private func tab(_ id: Int) throws -> Tab {
        try XCTUnwrap(state.tabs.first { $0.guid == id })
    }

    func testTabRenameIsUndoneAndRedone() async throws {
        state.renameTab(try tab(2), to: "Mail")
        XCTAssertEqual(try tab(2).title, "Mail")
        XCTAssertEqual(undoTitle, "Undo Rename Tab")

        await perform(redo: false)
        XCTAssertNil(try tab(2).customTitle)
        await perform(redo: true)
        XCTAssertEqual(try tab(2).customTitle, "Mail")
        XCTAssertEqual(try tab(2).title, "Mail")
    }

    func testClearingATabNameIsUndone() async throws {
        state.renameTab(try tab(2), to: "Mail")
        state.renameTab(try tab(2), to: "")
        XCTAssertNil(try tab(2).customTitle)

        await perform(redo: false)
        XCTAssertEqual(try tab(2).customTitle, "Mail")
    }

    func testUnchangedTabNameIsNotRecorded() async throws {
        state.renameTab(try tab(2), to: "")
        XCTAssertNil(undoTitle)
    }

    func testTabRenamedAgainSinceIsNotOverwritten() async throws {
        state.renameTab(try tab(2), to: "Mail")
        try tab(2).rename(to: "Other")

        await perform(redo: false)
        XCTAssertEqual(try tab(2).customTitle, "Other")
    }

    /// What Remove Split Name does.
    func testClearingASplitNameIsUndone() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: "Trip")
        state.renameSplit("split", to: "")
        XCTAssertNil(state.splitGroup(forId: "split")?.title)

        await perform(redo: false)
        XCTAssertEqual(state.splitGroup(forId: "split")?.title, "Trip")
    }

    func testSplitRenameIsUndoneAndRedone() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: " Trip ")
        XCTAssertEqual(state.splitGroup(forId: "split")?.title, "Trip")
        XCTAssertEqual(undoTitle, "Undo Rename Split")

        await perform(redo: false)
        XCTAssertNil(state.splitGroup(forId: "split")?.title)
        await perform(redo: true)
        XCTAssertEqual(state.splitGroup(forId: "split")?.title, "Trip")
    }

    func testSplitRecreatedUnderANewIdIsFoundByItsPanes() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: "Trip")
        state.splits = [SplitGroup(id: "split-2", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5],
                                   title: "Trip")]

        await perform(redo: false)
        XCTAssertNil(state.splitGroup(forId: "split-2")?.title)
    }

    func testUndoDoesNotNameAnotherSplitSharingOnePane() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: "Trip")
        state.renameSplit("split", to: "")
        state.splits = [SplitGroup(id: "split-2", tabIds: [1, 3], layout: .vertical, fractions: [0.5, 0.5])]

        await perform(redo: false)
        XCTAssertNil(state.splitGroup(forId: "split-2")?.title)
    }

    func testNamesAreCappedInLength() throws {
        state.renameTab(try tab(1), to: String(repeating: "a", count: 300))
        XCTAssertEqual(try tab(1).customTitle?.count, SplitGroup.maxNameLength)

        state.handleSplitCreated(splitId: "split", tabIds: [2, 3], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: String(repeating: "b", count: 300))
        XCTAssertEqual(state.splitGroup(forId: "split")?.title?.count, SplitGroup.maxNameLength)
    }

    func testSplitRenamedAgainSinceIsNotOverwritten() async throws {
        state.handleSplitCreated(splitId: "split", tabIds: [1, 2], layout: .vertical, fractions: [0.5, 0.5])
        state.renameSplit("split", to: "Trip")
        state.handleSplitVisualsChanged(splitId: "split", layout: .vertical, fractions: [0.5, 0.5], title: "Other")

        await perform(redo: false)
        XCTAssertEqual(state.splitGroup(forId: "split")?.title, "Other")
    }
}
