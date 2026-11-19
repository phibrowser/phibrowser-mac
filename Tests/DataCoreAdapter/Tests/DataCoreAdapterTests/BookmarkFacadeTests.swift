// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import XCTest
@testable import DataCoreAdapter

/// The pure rules of the bookmark facade (docs/phi-data-core.md, "The bookmark
/// facade"): root resolution, the tree the app shows, the rows of a copy, the
/// index translation of step B2 and the answer of a write. The legacy
/// implementation itself is app-only and witnessed by nothing here.
final class BookmarkFacadeTests: XCTestCase {
    private let owner = BookmarkOwner(profileId: "profile", spaceId: "space")

    private func row(_ id: String, parent: String?, index: Int, folder: Bool = false) -> BookmarkTree.StoredRow {
        let record = BookmarkRecord(id: id, parentId: parent, owner: owner, isFolder: folder, isRoot: false,
                                    title: id, overrideTitle: nil, url: "https://\(id).example/", icon: "default",
                                    secondaryUrl: nil, secondaryTitle: nil, extraPanes: [], layout: nil,
                                    lastSeen: nil, favicon: nil, createdDate: nil, updatedDate: nil)
        return BookmarkTree.StoredRow(record: record, storedParentId: parent, index: index)
    }

    // MARK: Root resolution (point iii)

    func testNilPlaceholdersAndTheStoreRootResolveToTheRoot() {
        let placeholder = BookmarkParent.makeSyntheticRootId()
        XCTAssertEqual(BookmarkParent.resolve(nil, storeRootId: "root"), .root)
        XCTAssertEqual(BookmarkParent.resolve("", storeRootId: "root"), .root)
        XCTAssertEqual(BookmarkParent.resolve(placeholder, storeRootId: nil), .root)
        XCTAssertEqual(BookmarkParent.resolve("root", storeRootId: "root"), .root)
        XCTAssertEqual(BookmarkParent.resolve("folder", storeRootId: "root"), .folder("folder"))
        XCTAssertEqual(BookmarkParent.resolve("folder", storeRootId: nil).folderId, "folder")
        XCTAssertNil(BookmarkParent.root.folderId)
    }

    func testEachPlaceholderHasItsOwnIdAndStillResolvesToTheRoot() {
        // Two managers' placeholders must differ: the drop resolver compares
        // them to tell a drop inside one tree from a drop across trees.
        let first = BookmarkParent.makeSyntheticRootId()
        let second = BookmarkParent.makeSyntheticRootId()
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(BookmarkParent.isSyntheticRootId(first))
        XCTAssertFalse(BookmarkParent.isSyntheticRootId(UUID().uuidString))
        XCTAssertEqual(BookmarkTree.empty(owner).parent(forFolderId: second), .root)
    }

    // MARK: The tree the app shows

    private func legacyRows() -> [BookmarkTree.StoredRow] {
        [
            row("x", parent: "missing", index: 0),
            row("c", parent: "f", index: 1),
            row("R", parent: nil, index: 0, folder: true),
            row("a", parent: "R", index: 1),
            row("y", parent: "a", index: 0),
            row("f", parent: "R", index: 2, folder: true),
            row("o", parent: nil, index: 5),
            row("d", parent: "f", index: 0),
            row("b", parent: "R", index: 0),
        ]
    }

    func testTheTreeTakesTheParentlessFolderAsRootAndListsRowsInPreOrder() {
        let tree = BookmarkTree.build(owner: owner, rows: legacyRows())
        XCTAssertEqual(tree.rootId, "R")
        XCTAssertEqual(tree.rows.map(\.id), ["o", "b", "a", "f", "d", "c", "x"])
        XCTAssertEqual(tree.rows.map(\.parentId), [nil, nil, nil, nil, "f", "f", nil])
        XCTAssertFalse(tree.rows.contains { $0.isRoot })
    }

    func testARowUnderABookmarkIsNotShown() {
        let tree = BookmarkTree.build(owner: owner, rows: legacyRows())
        XCTAssertNil(tree.record("y"))
    }

    func testTheTreeAnswersSiblingsIndexesAndTheFolderOutline() {
        let tree = BookmarkTree.build(owner: owner, rows: legacyRows()
            + [row("g", parent: "f", index: 2, folder: true), row("h", parent: "g", index: 0, folder: true)])
        XCTAssertEqual(tree.children(of: nil).map(\.id), ["o", "b", "a", "f", "x"])
        XCTAssertEqual(tree.children(of: "f").map(\.id), ["d", "c", "g"])
        XCTAssertEqual(tree.siblingIndex(of: "c"), 1)
        XCTAssertEqual(tree.siblingIndex(of: "a"), 2)
        XCTAssertNil(tree.siblingIndex(of: "R"))
        XCTAssertEqual(tree.folderOutline().map { "\($0.folder.id)\($0.depth)" }, ["f0", "g1", "h2"])
    }

    func testAnOwnerWithoutRowsHasNoRoot() {
        let tree = BookmarkTree.build(owner: owner, rows: [])
        XCTAssertNil(tree.rootId)
        XCTAssertEqual(tree, .empty(owner))
    }

    // MARK: The rows of a copy (CloneBookmarks, decision D)

    private func copyTree() -> BookmarkTree {
        BookmarkTree.build(owner: owner, rows: [
            row("R", parent: nil, index: 0, folder: true),
            row("F", parent: "R", index: 0, folder: true),
            row("b1", parent: "F", index: 0),
            row("G", parent: "F", index: 1, folder: true),
            row("b2", parent: "G", index: 0),
            row("b3", parent: "G", index: 1),
            row("b4", parent: "F", index: 2),
            row("z", parent: "R", index: 1),
        ])
    }

    func testAFolderSelectedAloneIsCopiedWhole() {
        XCTAssertEqual(copyTree().cloneRows(for: ["F"]), [
            .init(id: "F", whole: true), .init(id: "b1", whole: false), .init(id: "G", whole: true),
            .init(id: "b2", whole: false), .init(id: "b3", whole: false), .init(id: "b4", whole: false),
        ])
    }

    func testAFolderSelectedWithADescendantIsAShellThatHoldsOnlyTheSelection() {
        // The unselected folder G between them is not copied: b2's copy goes
        // under F's copy, as the legacy copy puts it.
        XCTAssertEqual(copyTree().cloneRows(for: ["b2", "F"]),
                       [.init(id: "F", whole: false), .init(id: "b2", whole: false)])
    }

    func testACopyListsTheTreeOrderAndLeavesUnknownRowsOut() {
        XCTAssertEqual(copyTree().cloneRows(for: ["z", "G", "unknown"]), [
            .init(id: "G", whole: true), .init(id: "b2", whole: false), .init(id: "b3", whole: false),
            .init(id: "z", whole: false),
        ])
        XCTAssertEqual(copyTree().cloneRows(for: ["unknown"]), [])
        XCTAssertEqual(BookmarkTree.cloneLimit, 1_000)
    }

    // MARK: Index translation for step B2

    func testASingleMoveTranslatesTheAppIndexToTheCoreIndex() {
        XCTAssertNil(BookmarkMoveIndex.beforeRemoval(afterRemoval: nil, currentIndex: 0))
        XCTAssertNil(BookmarkMoveIndex.beforeRemoval(afterRemoval: Int.max, currentIndex: nil))
        // From another folder: nothing leaves the destination.
        XCTAssertEqual(BookmarkMoveIndex.beforeRemoval(afterRemoval: 2, currentIndex: nil), 2)
        // Down inside one folder: the row itself still counts before it leaves.
        XCTAssertEqual(BookmarkMoveIndex.beforeRemoval(afterRemoval: 3, currentIndex: 1), 4)
        XCTAssertEqual(BookmarkMoveIndex.beforeRemoval(afterRemoval: 2, currentIndex: 2), 3)
        // Up inside one folder.
        XCTAssertEqual(BookmarkMoveIndex.beforeRemoval(afterRemoval: 1, currentIndex: 3), 1)
        XCTAssertEqual(BookmarkMoveIndex.beforeRemoval(afterRemoval: -4, currentIndex: nil), 0)
    }

    // MARK: The answer of a write (point i)

    func testATicketAnswersItsIdsAtOnceAndItsOutcomeOnce() async {
        let ticket = BookmarkWriteTicket(ids: ["planned"])
        XCTAssertEqual(ticket.ids, ["planned"])
        XCTAssertNil(ticket.settledAnswer)
        let waiter = Task { await ticket.answer() }
        ticket.settle(.taken)
        ticket.settle(.refused(.notFound))
        let answer = await waiter.value
        XCTAssertEqual(answer, BookmarkWriteAnswer(outcome: .taken, ids: ["planned"]))
        XCTAssertTrue(answer.isTaken)
        let late = await ticket.answer()
        XCTAssertEqual(late.outcome, .taken)
        XCTAssertEqual(ticket.settledAnswer?.outcome, .taken)
    }

    func testASettledTicketAnswersARefusalWithItsIds() async {
        let ticket = BookmarkWriteTicket.settled(ids: ["planned"], .refused(.invalidURL))
        let answer = await ticket.answer()
        XCTAssertFalse(answer.isTaken)
        XCTAssertEqual(answer.ids, ["planned"])
        XCTAssertEqual(answer.outcome, .refused(.invalidURL))
    }
}
