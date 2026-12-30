// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// What the adapter reported as dropped.
private final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// The page canonicalization of the tests: case-insensitive, as the app's
/// `canonicalFaviconURLString` treats a scheme and a host.
private let canonical: @Sendable (String) -> String? = { $0.isEmpty ? nil : $0.lowercased() }

private let arcTitle = "Imported From Arc"
private let diaTitle = "Imported From Dia"

private func configuration(attempts: Int? = nil, notes: Notes = Notes()) -> DataCoreBookmarkStore.Configuration {
    DataCoreBookmarkStore.Configuration(
        owners: DataCoreBookmarkOwners(defaultSpace: "default-space"),
        importedFolders: DataCoreImportedFolders(arcTitle: arcTitle, diaTitle: diaTitle),
        canonicalURL: canonical, note: { notes.add($0) }, writeAttempts: attempts)
}

/// A real session with its first rows, a started read model and the adapter.
@MainActor
private final class Harness {
    let store: TemporaryStore
    let model: DataCoreReadModel
    let adapter: DataCoreBookmarkStore
    let notes = Notes()
    let owner = BookmarkOwner(profileId: "Default", spaceId: "default-space")

    init(attempts: Int? = nil, start: Bool = true) async throws {
        store = try await TemporaryStore()
        try await store.writeFirstRows()
        model = DataCoreReadModel(session: store.session)
        adapter = DataCoreBookmarkStore(models: Just<DataCoreReadModel?>(model).eraseToAnyPublisher(),
                                        configuration: configuration(attempts: attempts, notes: notes))
        if start { await self.start() }
    }

    func start() async {
        model.start()
        await eventually { adapter.isLoaded }
    }

    var root: BookmarkDestination { BookmarkDestination(owner: owner, parent: .root) }

    func into(_ folder: String) -> BookmarkDestination {
        BookmarkDestination(owner: owner, parent: .folder(folder))
    }

    var tree: BookmarkTree { adapter.tree(of: owner) }

    func titles(under parent: String? = nil) -> [String] {
        tree.children(of: parent).map(\.title)
    }

    @discardableResult
    func bookmark(_ url: String, _ title: String, at destination: BookmarkDestination? = nil,
                  favicon: Data? = nil) async -> String {
        let answer = await adapter.perform(.createBookmark(
            BookmarkContent(url: url, title: title, favicon: favicon), at: destination ?? root, index: nil))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        return answer.ids.first ?? ""
    }

    @discardableResult
    func folder(_ title: String, at destination: BookmarkDestination? = nil) async -> String {
        let answer = await adapter.perform(.createFolder(title: title, at: destination ?? root, index: nil))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        return answer.ids.first ?? ""
    }

    /// Waits until the delivered tree satisfies `condition`.
    func shows(_ condition: (BookmarkTree) -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        await eventually({ condition(tree) }, file: file, line: line)
    }

    func close() async {
        model.end()
        await store.close()
    }
}

@MainActor
final class BookmarkAdapterTests: XCTestCase {
    // MARK: Not loaded

    func testNothingIsDeliveredBeforeTheFamilyIsLoadedAndTheTreeComesWithIt() async throws {
        let harness = try await Harness(start: false)
        var deliveries: [BookmarkTree] = []
        let subscription = harness.adapter.treeUpdates(of: harness.owner).sink {
            if case .tree(let tree) = $0 { deliveries.append(tree) }
        }
        XCTAssertFalse(harness.adapter.isLoaded)
        XCTAssertEqual(harness.tree, .empty(harness.owner))
        // A write decided from the tree is refused while nothing is loaded.
        let early = await harness.adapter.perform(.delete(ids: ["any"], owner: harness.owner))
        XCTAssertEqual(early.outcome, .refused(.storeUnavailable))
        XCTAssertEqual(deliveries, [])
        await harness.start()
        await eventually { deliveries.count == 1 }
        let rootId = try XCTUnwrap(deliveries.first?.rootId)
        XCTAssertEqual(deliveries.first?.rows, [])
        // The root is a row of `record(id:)`, never of the tree.
        let root = try XCTUnwrap(harness.adapter.record(id: rootId))
        XCTAssertTrue(root.isRoot)
        XCTAssertTrue(root.isFolder)
        XCTAssertNil(root.parentId)
        // An owner without a root (an unknown Space) has an empty tree.
        XCTAssertEqual(harness.adapter.tree(of: BookmarkOwner(profileId: "Default", spaceId: "nowhere")),
                       .empty(BookmarkOwner(profileId: "Default", spaceId: "nowhere")))
        subscription.cancel()
        await harness.close()
    }

    // MARK: Order and planned IDs

    func testCreationsNameTheirIdsAtOnceAndWritesRunInTheOrderOfSubmission() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        // Five writes in one turn; each later one depends on an earlier one.
        let folder = adapter.submit(.createFolder(title: "Work", at: harness.root, index: nil))
        let folderId = try XCTUnwrap(folder.ids.first)
        let inside = adapter.submit(.createBookmark(BookmarkContent(url: "example.com/a", title: "A"),
                                                    at: harness.into(folderId), index: nil))
        let insideId = try XCTUnwrap(inside.ids.first)
        let split = adapter.submit(.createFolderWithBookmarks(
            title: "Split", at: harness.root, index: 0,
            bookmarks: [BookmarkContent(url: "https://b.example", title: "B"),
                        BookmarkContent(url: "https://c.example", title: nil)]))
        let moved = adapter.submit(.move(id: insideId, owner: harness.owner, to: .root, index: 0))
        let renamed = adapter.submit(.edit(id: folderId, owner: harness.owner, BookmarkEdit(title: "Desk")))
        // The planned IDs are bound before any answer.
        XCTAssertEqual(folder.ids.count, 1)
        XCTAssertEqual(inside.ids.count, 1)
        XCTAssertEqual(split.ids.count, 3)
        XCTAssertEqual(moved.ids, [])
        XCTAssertNil(folder.settledAnswer)
        XCTAssertNil(renamed.settledAnswer)
        for ticket in [folder, inside, split, moved, renamed] {
            let answer = await ticket.answer()
            XCTAssertTrue(answer.isTaken, "\(answer)")
            XCTAssertEqual(answer.ids, ticket.ids)
        }
        await harness.shows { $0.children(of: nil).map(\.title) == ["A", "Split", "Desk"] }
        let a = try XCTUnwrap(harness.tree.record(inside.ids[0]))
        XCTAssertEqual(a.url, "https://example.com/a")
        XCTAssertNil(a.parentId)
        XCTAssertEqual(harness.tree.children(of: split.ids[0]).map(\.id), Array(split.ids[1...]))
        // An empty title takes the URL, as a new bookmark did.
        XCTAssertEqual(harness.tree.record(split.ids[2])?.title, "https://c.example")
        XCTAssertEqual(harness.tree.children(of: folder.ids[0]), [])
        await harness.close()
    }

    /// A write that changed the store is answered once the tree shows it, as
    /// the legacy store's tree showed a write right after its answer (the
    /// importer's and the migration's favicon backfills read it so).
    func testAnAnsweredWriteIsInTheTreeAtOnce() async throws {
        let harness = try await Harness()
        for n in 0..<5 {
            let created = await harness.adapter.perform(.createBookmark(
                BookmarkContent(url: "https://seen\(n).example", title: "\(n)"), at: harness.root, index: nil))
            XCTAssertTrue(created.isTaken)
            XCTAssertNotNil(harness.tree.record(created.ids[0]), "write \(n)")
            let renamed = await harness.adapter.perform(.edit(id: created.ids[0], owner: harness.owner,
                                                              BookmarkEdit(title: "R\(n)")))
            XCTAssertTrue(renamed.isTaken)
            XCTAssertEqual(harness.tree.record(created.ids[0])?.title, "R\(n)")
        }
        let imported = await harness.adapter.importBookmarks(
            [BookmarkImportRow(parent: nil, kind: .bookmark(url: "https://imp.example", title: "Imp", secondaryUrl: nil,
                                                            secondaryTitle: nil, layout: nil), source: 1)],
            at: harness.root, index: nil)
        XCTAssertNotNil(harness.tree.record(try XCTUnwrap(imported?.ids.first)))
        await harness.close()
    }

    func testALaterWriteNeverOvertakesAnEarlierOne() async throws {
        let harness = try await Harness()
        let id = await harness.bookmark("https://example.com/x", "X")
        await harness.shows { $0.record(id) != nil }
        // A deletion and an edit of the same row, both in flight: the edit
        // runs after the deletion and finds nothing.
        let deleted = harness.adapter.submit(.delete(ids: [id], owner: harness.owner))
        let edited = harness.adapter.submit(.edit(id: id, owner: harness.owner, BookmarkEdit(title: "Late")))
        let marked = harness.adapter.submit(.markSeen(id: id, at: Date()))
        let deletedAnswer = await deleted.answer()
        let editedAnswer = await edited.answer()
        let markedAnswer = await marked.answer()
        XCTAssertTrue(deletedAnswer.isTaken)
        XCTAssertEqual(editedAnswer.outcome, .refused(.notFound))
        XCTAssertEqual(markedAnswer.outcome, .refused(.notFound))
        await harness.close()
    }

    func testAWriteDecidedFromTheTreeWaitsUntilTheModelShowsItsPredecessor() async throws {
        let harness = try await Harness()
        let folder = await harness.folder("F")
        for n in 0..<5 {
            // Each move is decided right after its bookmark's answer, before
            // the read model would have read the family again by itself.
            let created = harness.adapter.submit(.createBookmark(
                BookmarkContent(url: "https://n\(n).example", title: "\(n)"), at: harness.root, index: nil))
            let id = try XCTUnwrap(created.ids.first)
            let moved = harness.adapter.submit(.move(id: id, owner: harness.owner, to: .folder(folder), index: nil))
            let createdAnswer = await created.answer()
            let movedAnswer = await moved.answer()
            XCTAssertTrue(createdAnswer.isTaken)
            XCTAssertTrue(movedAnswer.isTaken, "\(movedAnswer)")
        }
        await harness.shows { $0.children(of: folder).map(\.title) == ["0", "1", "2", "3", "4"] }
        await harness.close()
    }

    // MARK: Round trips

    func testEditsSendTheCoreCommandAndComeBackInTheTree() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let split = await adapter.perform(.createBookmark(
            BookmarkContent(url: "https://one.example", title: "One", secondaryUrl: "https://two.example",
                            secondaryTitle: "Two", layout: "horizontal"),
            at: harness.root, index: nil))
        let id = try XCTUnwrap(split.ids.first)
        await harness.shows { $0.record(id)?.layout == "horizontal" }
        XCTAssertEqual(harness.tree.record(id)?.secondaryUrl, "https://two.example")
        XCTAssertEqual(harness.tree.record(id)?.secondaryTitle, "Two")
        // A title alone (an empty title is ignored).
        let renamed = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(title: "Uno")))
        XCTAssertTrue(renamed.isTaken)
        await harness.shows { $0.record(id)?.title == "Uno" }
        let ignored = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(title: "")))
        XCTAssertTrue(ignored.isTaken)
        // The layout of a split, then the second URL cleared with its title
        // and layout.
        _ = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(layout: "vertical")))
        await harness.shows { $0.record(id)?.layout == "vertical" }
        let cleared = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(
            url: "three.example", secondaryUrl: .some(""))))
        XCTAssertTrue(cleared.isTaken)
        await harness.shows { $0.record(id)?.secondaryUrl == nil }
        let record = try XCTUnwrap(harness.tree.record(id))
        XCTAssertEqual(record.url, "https://three.example")
        XCTAssertNil(record.secondaryTitle)
        XCTAssertNil(record.layout)
        // A layout of a single page is dropped, as the legacy store dropped it.
        let layout = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(layout: "vertical")))
        XCTAssertTrue(layout.isTaken)
        // A folder's icon.
        let folder = await harness.folder("Icons")
        let icon = await adapter.perform(.edit(id: folder, owner: harness.owner, BookmarkEdit(icon: "star")))
        XCTAssertTrue(icon.isTaken)
        await harness.shows { $0.record(folder)?.icon == "star" }
        XCTAssertNil(harness.tree.record(id)?.layout)
        await harness.close()
    }

    func testAFolderKeepsItsIconAndColorApart() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let folder = await harness.folder("F")
        func edit(_ edit: BookmarkEdit) async -> BookmarkWriteAnswer {
            await adapter.perform(.edit(id: folder, owner: harness.owner, edit))
        }
        _ = await edit(BookmarkEdit(icon: "star"))
        let colored = await edit(BookmarkEdit(folderColor: .some("#F25E6B")))
        XCTAssertTrue(colored.isTaken, "\(colored)")
        XCTAssertEqual(harness.tree.record(folder)?.icon, "star")
        XCTAssertEqual(harness.tree.record(folder)?.folderColor, "#F25E6B")
        _ = await edit(BookmarkEdit(icon: "github"))
        XCTAssertEqual(harness.tree.record(folder)?.folderColor, "#F25E6B")
        _ = await edit(BookmarkEdit(folderColor: .some(nil)))
        XCTAssertEqual(harness.tree.record(folder)?.icon, "github")
        XCTAssertNil(harness.tree.record(folder)?.folderColor)
        let both = await edit(BookmarkEdit(icon: "star", folderColor: .some("#123456")))
        XCTAssertTrue(both.isTaken, "\(both)")
        XCTAssertEqual(harness.tree.record(folder)?.icon, "star")
        XCTAssertEqual(harness.tree.record(folder)?.folderColor, "#123456")
        let invalid = await edit(BookmarkEdit(folderColor: .some("red")))
        XCTAssertFalse(invalid.isTaken)
        await harness.close()
    }

    func testABookmarkNeverShowsWithoutTheIconsItIsCreatedWith() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let icons = BookmarkIcons(panes: ["emoji:1", nil, "emoji:3"], split: "emoji:4")
        var shown: [BookmarkIcons] = []
        let following = adapter.treeUpdates(of: harness.owner).sink { delivery in
            if case .tree(let tree) = delivery { shown += tree.rows.filter { !$0.isFolder }.map(\.icons) }
        }
        defer { following.cancel() }
        let content = BookmarkContent(url: "https://one.example", title: "One", secondaryUrl: "https://two.example",
                                      extraPanes: [SplitBookmarkExtraPane(url: "https://three.example/", title: nil)],
                                      icons: icons)
        let created = await adapter.perform(.createBookmark(content, at: harness.root, index: nil))
        XCTAssertTrue(created.isTaken, "\(created)")
        let folder = await adapter.perform(.createFolderWithBookmarks(title: "F", at: harness.root, index: nil,
                                                                      bookmarks: [content]))
        XCTAssertTrue(folder.isTaken, "\(folder)")
        XCTAssertEqual(harness.tree.record(folder.ids[1])?.icons, icons)
        XCTAssertFalse(shown.isEmpty)
        XCTAssertTrue(shown.allSatisfy { $0 == icons }, "\(shown)")
        await harness.close()
    }

    func testIconsFollowThePagesOfAnEditUnlessItStatesThem() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let created = await adapter.perform(.createBookmark(
            BookmarkContent(url: "https://one.example/", title: "One", secondaryUrl: "https://two.example/",
                            icons: BookmarkIcons(panes: ["emoji:1", "emoji:2"], split: "emoji:3")),
            at: harness.root, index: nil))
        let id = try XCTUnwrap(created.ids.first)
        let swapped = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(
            url: "https://two.example/", secondaryUrl: .some("https://one.example/"))))
        XCTAssertTrue(swapped.isTaken, "\(swapped)")
        XCTAssertEqual(harness.tree.record(id)?.icons,
                       BookmarkIcons(panes: ["emoji:2", "emoji:1"], split: "emoji:3"))
        let stated = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(
            url: "https://four.example/", icons: BookmarkIcons(panes: ["emoji:4"]))))
        XCTAssertTrue(stated.isTaken, "\(stated)")
        XCTAssertEqual(harness.tree.record(id)?.icons, BookmarkIcons(panes: ["emoji:4"]))
        await harness.close()
    }

    func testAMoveTranslatesTheAppIndexAndAMissingFolderIsRefused() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let a = await harness.bookmark("https://a.example", "a")
        let b = await harness.bookmark("https://b.example", "b")
        let c = await harness.bookmark("https://c.example", "c")
        await harness.shows { $0.children(of: nil).count == 3 }
        // The app's index counts the siblings after the row left them.
        _ = await adapter.perform(.move(id: a, owner: harness.owner, to: .root, index: 1))
        await harness.shows { $0.children(of: nil).map(\.title) == ["b", "a", "c"] }
        _ = await adapter.perform(.move(id: c, owner: harness.owner, to: .root, index: 0))
        await harness.shows { $0.children(of: nil).map(\.title) == ["c", "b", "a"] }
        _ = await adapter.perform(.move(id: c, owner: harness.owner, to: .root, index: Int.max))
        await harness.shows { $0.children(of: nil).map(\.title) == ["b", "a", "c"] }
        let folder = await harness.folder("F")
        let into = await adapter.perform(.move(id: b, owner: harness.owner, to: .folder(folder), index: nil))
        XCTAssertTrue(into.isTaken)
        await harness.shows { $0.children(of: folder).map(\.id) == [b] }
        // A placeholder of the root is the root.
        let back = await adapter.perform(.move(id: b, owner: harness.owner,
                                               to: .folder(BookmarkParent.makeSyntheticRootId()), index: 0))
        XCTAssertTrue(back.isTaken)
        await harness.shows { $0.children(of: nil).first?.id == b }
        // The legacy store fell back to the root; the adapter refuses.
        let missing = await adapter.perform(.move(id: a, owner: harness.owner, to: .folder("missing"), index: nil))
        XCTAssertEqual(missing.outcome, .refused(.notFound))
        let rootId = try XCTUnwrap(harness.tree.rootId)
        let root = await adapter.perform(.move(id: rootId, owner: harness.owner, to: .folder(folder), index: nil))
        XCTAssertEqual(root.outcome, .refused(.root))
        await harness.close()
    }

    func testSelectionsSpaceMovesDeletionsAndCopies() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let x = await harness.bookmark("https://x.example", "x")
        let y = await harness.bookmark("https://y.example", "y")
        let z = await harness.bookmark("https://z.example", "z")
        let folder = await harness.folder("F")
        // A selection into a folder.
        let selection = await adapter.perform(.moveSelection(ids: [x, z], owner: harness.owner,
                                                             to: .folder(folder), index: nil))
        XCTAssertTrue(selection.isTaken)
        await harness.shows { $0.children(of: folder).map(\.id) == [x, z] }
        // Another Space of the Profile, with its root.
        let created = try await harness.store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let space)? = created.kind else { return XCTFail("\(created)") }
        let work = BookmarkOwner(profileId: "Default", spaceId: space.id)
        await eventually { harness.adapter.tree(of: work).rootId != nil }
        let toSpace = await adapter.perform(.moveToSpace(ids: [y], from: harness.owner,
                                                         to: BookmarkDestination(owner: work, parent: .root),
                                                         index: nil))
        XCTAssertTrue(toSpace.isTaken)
        await eventually { harness.adapter.tree(of: work).rows.map(\.id) == [y] }
        XCTAssertEqual(harness.adapter.record(id: y)?.owner, work)
        // A copy to the end of the other Space's root: the folder whole.
        let copy = await adapter.perform(.clone(ids: [folder], from: harness.owner, to: work))
        XCTAssertTrue(copy.isTaken)
        XCTAssertEqual(copy.ids, [])
        await eventually { harness.adapter.tree(of: work).rows.map(\.title) == ["y", "F", "x", "z"] }
        // A deletion leaves out a row that is gone and a row of another owner.
        let deleted = await adapter.perform(.delete(ids: ["missing", y, folder], owner: harness.owner))
        XCTAssertTrue(deleted.isTaken)
        await harness.shows { $0.rows.isEmpty }
        XCTAssertNotNil(harness.adapter.record(id: y))
        let nothing = await adapter.perform(.delete(ids: ["missing"], owner: harness.owner))
        XCTAssertEqual(nothing.outcome, .refused(.notFound))
        await harness.close()
    }

    /// The sidebar's Duplicate of a folder (dev `af7e1d2c`): one copy of the
    /// folder with every row in it, right after the original, with the
    /// copies' IDs planned at submission so that Undo can record the folder.
    func testACopyOfAFolderRightAfterItNamesTheCopiesAtOnce() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let before = await harness.bookmark("https://before.example", "Before")
        let folder = await harness.folder("F")
        let inner = await harness.folder("Inner", at: harness.into(folder))
        let a = await harness.bookmark("https://a.example", "a", at: harness.into(folder))
        let b = await harness.bookmark("https://b.example", "b", at: harness.into(inner))
        let after = await harness.bookmark("https://after.example", "After")
        let rows = harness.tree.cloneRows(for: [folder])
        XCTAssertEqual(rows.map(\.id), [folder, inner, b, a])
        let ticket = adapter.submit(.copy(rows: rows, from: harness.owner, to: harness.root, index: 2))
        XCTAssertEqual(ticket.ids.count, 4)
        XCTAssertNil(ticket.settledAnswer)
        let answer = await ticket.answer()
        XCTAssertTrue(answer.isTaken, "\(answer)")
        XCTAssertEqual(answer.ids, ticket.ids)
        let copy = ticket.ids[0]
        await harness.shows { $0.children(of: nil).map(\.id) == [before, folder, copy, after] }
        XCTAssertEqual(harness.tree.record(copy)?.title, "F")
        XCTAssertEqual(harness.tree.children(of: copy).map(\.id), [ticket.ids[1], ticket.ids[3]])
        XCTAssertEqual(harness.tree.children(of: ticket.ids[1]).map(\.url), ["https://b.example"])
        XCTAssertEqual(harness.tree.children(of: folder).map(\.id), [inner, a])
        // An empty list and one over the limit are refused at submission.
        let empty = adapter.submit(.copy(rows: [], from: harness.owner, to: harness.root, index: nil))
        XCTAssertEqual(empty.settledAnswer?.outcome, .refused(.notFound))
        let many = Array(repeating: BookmarkTree.ClonedRow(id: a, whole: false), count: BookmarkTree.cloneLimit + 1)
        let tooMany = adapter.submit(.copy(rows: many, from: harness.owner, to: harness.root, index: nil))
        XCTAssertEqual(tooMany.settledAnswer?.outcome, .refused(.tooManyRows(limit: BookmarkTree.cloneLimit)))
        await harness.close()
    }

    func testLastSeenAndImagesWithTheExactUrlGuard() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let id = await harness.bookmark("https://example.com/page", "Page")
        let folder = await harness.folder("F")
        let seen = Date(timeIntervalSince1970: 1_800_000_000.25)
        let marked = await adapter.perform(.markSeen(id: id, at: seen))
        XCTAssertTrue(marked.isTaken)
        await harness.shows { $0.record(id)?.lastSeen == seen }
        let folderSeen = await adapter.perform(.markSeen(id: folder, at: seen))
        XCTAssertEqual(folderSeen.outcome, .refused(.notFound))
        // The app's canonical match decides; the core then checks the exact URL.
        let icon = Data([0x89, 0x50, 0x4E, 0x47, 1])
        let written = await adapter.perform(.setImage(id: id, image: icon, expectedURL: "HTTPS://EXAMPLE.COM/page",
                                                      onlyIfMissing: false))
        XCTAssertTrue(written.isTaken)
        await harness.shows { $0.record(id)?.favicon == icon }
        let again = await adapter.perform(.setImage(id: id, image: icon, expectedURL: nil, onlyIfMissing: false))
        XCTAssertEqual(again.outcome, .refused(.notFound))
        let missingOnly = await adapter.perform(.setImage(id: id, image: Data([2]), expectedURL: nil,
                                                          onlyIfMissing: true))
        XCTAssertEqual(missingOnly.outcome, .refused(.notFound))
        let otherPage = await adapter.perform(.setImage(id: id, image: Data([3]),
                                                        expectedURL: "https://example.com/other",
                                                        onlyIfMissing: false))
        XCTAssertEqual(otherPage.outcome, .refused(.notFound))
        let onFolder = await adapter.perform(.setImage(id: folder, image: icon, expectedURL: nil, onlyIfMissing: false))
        XCTAssertEqual(onFolder.outcome, .refused(.notFound))
        XCTAssertEqual(harness.tree.record(id)?.favicon, icon)
        let images = await adapter.images(of: [id, folder, "missing"])
        XCTAssertEqual(images, [id: icon])
        await harness.close()
    }

    // MARK: Images

    func testTheImageCacheAcrossADeliveryAndAnEditThatMovesTheRevision() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        let first = Data("first-image".utf8)
        let second = Data("second-image".utf8)
        let a = await harness.bookmark("https://a.example", "A", favicon: first)
        let b = await harness.bookmark("https://b.example", "B", favicon: second)
        await harness.shows { $0.record(a)?.favicon == first && $0.record(b)?.favicon == second }
        XCTAssertEqual(adapter.imageRowsRead, 2)
        // A delivery that changes neither row reads nothing.
        _ = await harness.folder("F")
        await harness.shows { $0.rows.count == 3 }
        XCTAssertEqual(adapter.imageRowsRead, 2)
        // A rename moves the row's revision: that row alone is read again,
        // and the tree keeps its image.
        _ = await adapter.perform(.edit(id: a, owner: harness.owner, BookmarkEdit(title: "A2")))
        await harness.shows { $0.record(a)?.title == "A2" }
        XCTAssertEqual(harness.tree.record(a)?.favicon, first)
        XCTAssertEqual(adapter.imageRowsRead, 3)
        // So does a mark of the last seen.
        _ = await adapter.perform(.markSeen(id: b, at: Date()))
        await harness.shows { $0.record(b)?.lastSeen != nil }
        XCTAssertEqual(harness.tree.record(b)?.favicon, second)
        XCTAssertEqual(adapter.imageRowsRead, 4)
        // A new image is delivered with its row.
        let third = Data("third-image".utf8)
        _ = await adapter.perform(.setImage(id: a, image: third, expectedURL: nil, onlyIfMissing: false))
        await harness.shows { $0.record(a)?.favicon == third }
        XCTAssertEqual(adapter.imageRowsRead, 5)
        XCTAssertEqual(harness.tree.record(b)?.favicon, second)
        await harness.close()
    }

    /// The cost of the first delivery: every image of the family is read
    /// once before the trees are delivered (1,000 bookmarks of 4 KiB here;
    /// the time is printed, not asserted).
    func testTheFirstDeliveryReadsEveryImageOnce() async throws {
        let harness = try await Harness()
        let rows = (0..<1_000).map { n in
            BookmarkImportRow(parent: nil, kind: .bookmark(url: "https://site\(n).example", title: "\(n)",
                                                           secondaryUrl: nil, secondaryTitle: nil, layout: nil),
                              source: 1)
        }
        let imported = await harness.adapter.importBookmarks(rows, at: harness.root, index: nil)
        let ids = try XCTUnwrap(imported).ids
        let image = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 * 31) })
        for start in stride(from: 0, to: ids.count, by: 100) {
            let writes = ids[start..<start + 100].map { AccountSession.rowImageWrite(row: $0, encoded: image) }
            let written = try await harness.store.session.setRowImages(writes)
            XCTAssertTrue(written.results.allSatisfy { $0.outcome == .changed })
        }
        await eventually { harness.model.bookmarks?.bookmarks.filter(\.imagePrimary).count == 1_000 }
        // A second adapter on the same model starts with an empty cache.
        let fresh = DataCoreBookmarkStore(models: Just<DataCoreReadModel?>(harness.model).eraseToAnyPublisher(),
                                          configuration: configuration())
        let clock = ContinuousClock()
        let started = clock.now
        for _ in 0..<1_000 where !fresh.isLoaded {
            try await Task.sleep(for: .milliseconds(5))
        }
        let elapsed = clock.now - started
        XCTAssertTrue(fresh.isLoaded)
        XCTAssertEqual(fresh.imageRowsRead, 1_000)
        XCTAssertTrue(fresh.tree(of: harness.owner).rows.allSatisfy { $0.favicon == image })
        print("B1 first delivery with 1,000 images of 4 KiB: \(elapsed)")
        await harness.close()
    }

    // MARK: Imports

    func testAnImportInTwoChunksLandsTheSecondInAFolderOfTheFirstAndReportsASkippedRow() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        var rows = [BookmarkImportRow(parent: nil, kind: .folder(title: "Chrome bar"), source: 1)]
        for n in 1...1001 {
            let url = n == 7 ? "" : "https://site\(n).example"
            rows.append(BookmarkImportRow(parent: 0, kind: .bookmark(url: url, title: "Site \(n)", secondaryUrl: nil,
                                                                     secondaryTitle: nil, layout: nil),
                                          source: 1))
        }
        XCTAssertEqual(BookmarkImportChunking.chunks(rows, index: nil)?.map(\.rows.count), [1000, 2])
        let imported = await adapter.importBookmarks(rows, at: harness.root, index: nil)
        let outcome = try XCTUnwrap(imported)
        XCTAssertEqual(outcome.ids.count, rows.count)
        XCTAssertEqual(outcome.skipped, [7])
        XCTAssertEqual(outcome.bookmarksWritten, 1000)
        let folder = outcome.ids[0]
        await harness.shows { $0.children(of: folder).count == 1000 }
        let children = harness.tree.children(of: folder)
        XCTAssertEqual(children.last?.id, outcome.ids[1001])
        XCTAssertEqual(children.last?.title, "Site 1001")
        XCTAssertFalse(children.contains { $0.id == outcome.ids[7] })
        // Decision D: a copy of more than 1,000 rows is refused before it is sent.
        let created = try await harness.store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let space)? = created.kind else { return XCTFail("\(created)") }
        let copy = await adapter.perform(.clone(ids: [folder], from: harness.owner,
                                                to: BookmarkOwner(profileId: "Default", spaceId: space.id)))
        XCTAssertEqual(copy.outcome, .refused(.tooManyRows(limit: 1_000)))
        await harness.close()
    }

    func testAChunkNamesAFolderOfAnEarlierChunkBeforeThatOneIsAnswered() async throws {
        let harness = try await Harness()
        let first = BookmarkImportChunk(
            rows: [BookmarkImportRow(parent: nil, kind: .folder(title: "Landing"), source: 3)],
            importIndices: [0], landsIn: nil, index: nil)
        let firstTicket = harness.adapter.submit(.importBookmarks(first, at: harness.root))
        let second = BookmarkImportChunk(
            rows: [BookmarkImportRow(parent: nil, kind: .bookmark(url: "arc.example", title: "Arc",
                                                                  secondaryUrl: "not a url at all ::",
                                                                  secondaryTitle: "", layout: "v"),
                                     source: 3)],
            importIndices: [1], landsIn: 0, index: nil)
        let secondTicket = harness.adapter.submit(.importBookmarks(second, at: harness.into(firstTicket.ids[0])))
        let firstAnswer = await firstTicket.answer()
        let secondAnswer = await secondTicket.answer()
        XCTAssertTrue(firstAnswer.isTaken)
        XCTAssertTrue(secondAnswer.isTaken)
        XCTAssertEqual(secondAnswer.skipped, [])
        await harness.shows { $0.children(of: firstTicket.ids[0]).map(\.id) == secondTicket.ids }
        await harness.close()
    }

    func testTheImportedFoldersAreSortedAtTheRootAsTheLegacyImportSortedThem() async throws {
        let harness = try await Harness()
        let adapter = harness.adapter
        _ = await harness.bookmark("https://loose.example", "loose")
        _ = await harness.folder("Safari Favorites")
        _ = await harness.folder("Other")
        // An Arc landing folder whose title is not the landing title: its
        // source, which the row carries, ranks it.
        let arc = await adapter.importBookmarks(
            [BookmarkImportRow(parent: nil, kind: .folder(title: "Space One"), source: 3)],
            at: harness.root, index: nil)
        XCTAssertNotNil(arc)
        _ = await harness.folder("Chrome Bar")
        _ = await harness.folder(diaTitle)
        await harness.shows { $0.children(of: nil).count == 6 }
        let sorted = await adapter.perform(.reorderImportedFolders(owner: harness.owner))
        XCTAssertTrue(sorted.isTaken)
        let expected = ["Other", "Chrome Bar", "Space One", diaTitle, "Safari Favorites", "loose"]
        await harness.shows { $0.children(of: nil).map(\.title) == expected }
        // Sorted already: nothing is sent.
        let revision = harness.model.loadedRevision(.bookmarks)
        let again = await adapter.perform(.reorderImportedFolders(owner: harness.owner))
        XCTAssertTrue(again.isTaken)
        XCTAssertEqual(harness.model.loadedRevision(.bookmarks), revision)
        await harness.close()
    }

    // MARK: Refusals

    func testRefusalsBecomeTheFacadesAnswers() async throws {
        let harness = try await Harness(attempts: 1)
        let adapter = harness.adapter
        let id = await harness.bookmark("https://example.com", "E")
        await harness.shows { $0.record(id) != nil }
        let invalid = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(url: "")))
        XCTAssertEqual(invalid.outcome, .refused(.invalidURL))
        let invalidCreation = await adapter.perform(.createBookmark(BookmarkContent(url: "", title: "x"),
                                                                    at: harness.root, index: nil))
        XCTAssertEqual(invalidCreation.outcome, .refused(.invalidURL))
        XCTAssertEqual(invalidCreation.ids.count, 1)
        let missingParent = await adapter.perform(.createFolder(title: "x", at: harness.into("missing"), index: nil))
        XCTAssertEqual(missingParent.outcome, .refused(.notFound))
        let otherOwner = await adapter.perform(.edit(id: id, owner: BookmarkOwner(profileId: "Default", spaceId: "x"),
                                                     BookmarkEdit(title: "y")))
        XCTAssertEqual(otherOwner.outcome, .refused(.notFound))
        let noSpace = await adapter.perform(.createFolder(
            title: "x", at: BookmarkDestination(owner: BookmarkOwner(profileId: "Default", spaceId: "nowhere"),
                                                parent: .root), index: nil))
        XCTAssertEqual(noSpace.outcome, .refused(.notFound))
        // `STALE_REVISION` after the last attempt: the model no longer hears
        // the store, which another writer moves.
        harness.store.session.onChange { _, _ in }
        _ = try await harness.store.session.execute(operation: UUID(), createSpace("Elsewhere"))
        let stale = await adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(title: "Late")))
        XCTAssertEqual(stale.outcome, .refused(.failed("staleRevision")))
        await harness.close()
    }

    func testWithoutAMountOrAfterAnotherMountNothingIsSent() async throws {
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        let adapter = DataCoreBookmarkStore(models: models.eraseToAnyPublisher(), configuration: configuration())
        let owner = BookmarkOwner(profileId: "Default", spaceId: "default-space")
        let unmounted = adapter.submit(.createFolder(title: "x", at: BookmarkDestination(owner: owner, parent: .root),
                                                     index: nil))
        XCTAssertEqual(unmounted.settledAnswer?.outcome, .refused(.storeUnavailable))
        XCTAssertEqual(unmounted.ids, [])
        let first = try await TemporaryStore(account: "account-1")
        try await first.writeFirstRows()
        let firstModel = DataCoreReadModel(session: first.session)
        firstModel.start()
        models.send(firstModel)
        await eventually { adapter.isLoaded }
        let second = try await TemporaryStore(account: "account-2")
        try await second.writeFirstRows()
        let secondModel = DataCoreReadModel(session: second.session)
        // Planned in the first store; the mount changes before it runs.
        let planned = adapter.submit(.createFolder(title: "x", at: BookmarkDestination(owner: owner, parent: .root),
                                                   index: nil))
        XCTAssertEqual(planned.ids.count, 1)
        models.send(secondModel)
        XCTAssertFalse(adapter.isLoaded)
        let answer = await planned.answer()
        XCTAssertEqual(answer.outcome, .refused(.storeUnavailable))
        secondModel.start()
        await eventually { adapter.isLoaded }
        XCTAssertEqual(adapter.tree(of: owner).rows, [])
        firstModel.end()
        secondModel.end()
        await first.close()
        await second.close()
    }

    // MARK: Extra panes (decision A, ABI 1.35)

    func testPanesAfterTheFourthAreDroppedWithANote() async throws {
        XCTAssertTrue(DataCoreBookmarkExtraPanes.carried)
        let harness = try await Harness()
        let panes = (3...5).map { SplitBookmarkExtraPane(url: "https://p\($0).example/", title: "P\($0)") }
        let answer = await harness.adapter.perform(.createBookmark(
            BookmarkContent(url: "https://one.example", title: "One", secondaryUrl: "https://two.example",
                            extraPanes: panes),
            at: harness.root, index: nil))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        let id = try XCTUnwrap(answer.ids.first)
        await harness.shows { $0.record(id) != nil }
        XCTAssertEqual(harness.tree.record(id)?.extraPanes, Array(panes.prefix(2)))
        XCTAssertEqual(harness.notes.all.count, 1)
        // Without a second page no pane after it is sent, as the legacy store kept none.
        let single = await harness.adapter.perform(.createBookmark(
            BookmarkContent(url: "https://solo.example", title: "Solo", extraPanes: [panes[0]]),
            at: harness.root, index: nil))
        XCTAssertTrue(single.isTaken, "\(single)")
        await harness.shows { $0.record(single.ids[0])?.extraPanes == [] }
        XCTAssertEqual(harness.notes.all.count, 1)
        await harness.close()
    }

    func testExtraPanesRoundTrip() async throws {
        try XCTSkipUnless(DataCoreBookmarkExtraPanes.carried,
                          "B2: needs the core's panes 3 and 4 (branch m5-wide-splits)")
        let harness = try await Harness()
        let panes = [SplitBookmarkExtraPane(url: "https://three.example/", title: "Three"),
                     SplitBookmarkExtraPane(url: "https://four.example/", title: nil)]
        let answer = await harness.adapter.perform(.createBookmark(
            BookmarkContent(url: "https://one.example", title: "One", secondaryUrl: "https://two.example",
                            extraPanes: panes),
            at: harness.root, index: nil))
        let id = try XCTUnwrap(answer.ids.first)
        await harness.shows { $0.record(id)?.extraPanes == panes }
        let edited = await harness.adapter.perform(.edit(id: id, owner: harness.owner,
                                                         BookmarkEdit(extraPanes: [panes[0]])))
        XCTAssertTrue(edited.isTaken)
        await harness.shows { $0.record(id)?.extraPanes == [panes[0]] }
        // A folder's bookmarks carry them too.
        let folder = await harness.adapter.perform(.createFolderWithBookmarks(
            title: "Split", at: harness.root, index: nil,
            bookmarks: [BookmarkContent(url: "https://a.example", title: "A", secondaryUrl: "https://b.example",
                                        extraPanes: panes)]))
        XCTAssertTrue(folder.isTaken, "\(folder)")
        await harness.shows { $0.record(folder.ids[1])?.extraPanes == panes }
        // A copy keeps them.
        let created = try await harness.store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let space)? = created.kind else { return XCTFail("\(created)") }
        let work = BookmarkOwner(profileId: "Default", spaceId: space.id)
        await eventually { harness.adapter.tree(of: work).rootId != nil }
        let copy = await harness.adapter.perform(.clone(ids: [id], from: harness.owner, to: work))
        XCTAssertTrue(copy.isTaken, "\(copy)")
        await eventually { harness.adapter.tree(of: work).rows.first?.extraPanes == [panes[0]] }
        // None clears them; clearing the second page clears them as well.
        let cleared = await harness.adapter.perform(.edit(id: id, owner: harness.owner, BookmarkEdit(extraPanes: [])))
        XCTAssertTrue(cleared.isTaken)
        await harness.shows { $0.record(id)?.extraPanes == [] }
        _ = await harness.adapter.perform(.edit(id: folder.ids[1], owner: harness.owner,
                                                BookmarkEdit(secondaryUrl: .some(""))))
        await harness.shows { $0.record(folder.ids[1])?.extraPanes == [] && $0.record(folder.ids[1])?.secondaryUrl == nil }
        XCTAssertEqual(harness.notes.all, [])
        await harness.close()
    }

    // MARK: Dates and sources (ABI 1.35)

    func testRowsCarryTheirDatesAndTheirImportSource() async throws {
        let harness = try await Harness()
        let before = Date(timeIntervalSinceNow: -5)
        let folder = await harness.folder("F")
        let bookmark = await harness.bookmark("https://dated.example", "Dated")
        let imported = await harness.adapter.importBookmarks(
            [BookmarkImportRow(parent: nil, kind: .folder(title: "Space One"), source: 3)],
            at: harness.root, index: nil)
        let importedId = try XCTUnwrap(imported?.ids.first)
        await harness.shows { $0.record(importedId) != nil && $0.record(bookmark) != nil }
        let row = try XCTUnwrap(harness.tree.record(bookmark))
        XCTAssertGreaterThan(try XCTUnwrap(row.createdDate), before)
        XCTAssertGreaterThan(try XCTUnwrap(harness.tree.record(folder)?.updatedDate), before)
        // A mark of the last seen moves a bookmark's update date, not its creation.
        let created = row.createdDate
        let updated = try XCTUnwrap(row.updatedDate)
        try await Task.sleep(for: .milliseconds(5))
        _ = await harness.adapter.perform(.markSeen(id: bookmark, at: Date()))
        await harness.shows { ($0.record(bookmark)?.updatedDate ?? .distantPast) > updated }
        XCTAssertEqual(harness.tree.record(bookmark)?.createdDate, created)
        // The source is the row's: a second adapter that imported nothing ranks
        // an Arc folder whose title is not the landing title by it.
        let fresh = DataCoreBookmarkStore(models: Just<DataCoreReadModel?>(harness.model).eraseToAnyPublisher(),
                                          configuration: configuration())
        await eventually { fresh.isLoaded }
        let sorted = await fresh.perform(.reorderImportedFolders(owner: harness.owner))
        XCTAssertTrue(sorted.isTaken)
        await harness.shows { $0.children(of: nil).map(\.id) == [folder, importedId, bookmark] }
        await harness.close()
    }

    // MARK: Refused writes

    func testAStructuralWriteThatIsNotTakenDeliversTheTreeAgain() async throws {
        let harness = try await Harness()
        let id = await harness.bookmark("https://kept.example", "Kept")
        await harness.shows { $0.record(id) != nil }
        var deliveries = 0
        let subscription = harness.adapter.treeUpdates(of: harness.owner).sink { _ in deliveries += 1 }
        await eventually { deliveries == 1 }
        let moved = await harness.adapter.perform(.move(id: id, owner: harness.owner, to: .folder("missing"), index: nil))
        XCTAssertEqual(moved.outcome, .refused(.notFound))
        await eventually { deliveries == 2 }
        // A mark of the last seen that is not taken delivers nothing again.
        let seen = await harness.adapter.perform(.markSeen(id: "missing", at: Date()))
        XCTAssertEqual(seen.outcome, .refused(.notFound))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deliveries, 2)
        XCTAssertTrue(DataCoreBookmarkStore.restoresTreeWhenRefused(.delete(ids: [], owner: harness.owner)))
        XCTAssertFalse(DataCoreBookmarkStore.restoresTreeWhenRefused(.setImage(id: "x", image: Data(),
                                                                                 expectedURL: nil,
                                                                                 onlyIfMissing: false)))
        subscription.cancel()
        await harness.close()
    }

    /// A close sends nil from any thread: the writes stop at once and the
    /// reads follow on the main actor; a later model is not replaced by it.
    func testACloseFromAnotherThreadStopsTheWritesAndNeverReplacesALaterModel() async throws {
        let models = PassthroughSubject<DataCoreReadModel?, Never>()
        let adapter = DataCoreBookmarkStore(models: models.eraseToAnyPublisher(), configuration: configuration())
        let owner = BookmarkOwner(profileId: "Default", spaceId: "default-space")
        let first = try await TemporaryStore(account: "account-1")
        try await first.writeFirstRows()
        let firstModel = DataCoreReadModel(session: first.session)
        firstModel.start()
        models.send(firstModel)
        await eventually { adapter.isLoaded }
        // Sent from another thread while the main actor waits for it, so the
        // reads' hop to the main actor cannot run before the submission below.
        // (A thread of its own: `DispatchQueue.global().sync` would run the
        // block on the main thread.)
        let sent = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            models.send(nil)
            sent.signal()
        }
        sent.wait()
        XCTAssertTrue(adapter.isLoaded, "the reads follow on the main actor later")
        let refused = adapter.submit(.createFolder(title: "x", at: BookmarkDestination(owner: owner, parent: .root),
                                                   index: nil))
        XCTAssertEqual(refused.settledAnswer?.outcome, .refused(.storeUnavailable))
        let second = try await TemporaryStore(account: "account-2")
        try await second.writeFirstRows()
        let secondModel = DataCoreReadModel(session: second.session)
        secondModel.start()
        models.send(secondModel)
        await eventually { adapter.isLoaded }
        // The late nil of the other thread reached the main queue before or
        // after: the second model stays.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(adapter.isLoaded)
        let taken = await adapter.perform(.createFolder(title: "y", at: BookmarkDestination(owner: owner, parent: .root),
                                                        index: nil))
        XCTAssertTrue(taken.isTaken, "\(taken)")
        firstModel.end()
        secondModel.end()
        await first.close()
        await second.close()
    }
}

/// The interim conversions between bookmarks and Pins (decision F).
final class BookmarkPinConversionTests: XCTestCase {
    private let owner = BookmarkOwner(profileId: "P", spaceId: "S")

    private func record(_ id: String, parent: String? = nil, folder: Bool = false, secondary: String? = nil,
                        extra: [SplitBookmarkExtraPane] = [], layout: String? = nil,
                        owner: BookmarkOwner? = nil) -> BookmarkRecord {
        BookmarkRecord(id: id, parentId: parent, owner: owner ?? self.owner, isFolder: folder, isRoot: false,
                       title: "T\(id)", overrideTitle: "O\(id)", url: "https://\(id).example/", icon: "",
                       secondaryUrl: secondary, secondaryTitle: nil, extraPanes: extra, layout: layout,
                       lastSeen: Date(timeIntervalSince1970: 9), favicon: Data(id.utf8),
                       createdDate: Date(timeIntervalSince1970: 1), updatedDate: nil)
    }

    func testTheCoreGoesFirstAndAPinWriteThatIsNotTakenUndoesIt() {
        typealias C = DataCoreBookmarkPinConversions
        XCTAssertEqual(C.afterCore(.taken), .writePins)
        XCTAssertEqual(C.afterCore(.refused(.notFound)), .refused(.notFound))
        XCTAssertEqual(C.afterCore(.refused(.root)), .refused(.notFound))
        XCTAssertEqual(C.afterCore(.refused(.targetNotWritable)), .refused(.notFound))
        XCTAssertEqual(C.afterCore(.refused(.invalidURL)), .refused(.invalidURL))
        XCTAssertEqual(C.afterCore(.refused(.storeUnavailable)), .refused(.storeUnavailable))
        XCTAssertEqual(C.afterCore(.refused(.failed("x"))), .refused(.failed("x")))
        XCTAssertEqual(C.ending(.taken), .taken)
        XCTAssertEqual(C.ending(.refused(.notFound)), .undo(.notFound))
        XCTAssertEqual(C.ending(.refused(.failed("y"))), .undo(.failed("y")))
    }

    func testALibraryConversionNamesBookmarksOfItsOwnerOnly() {
        let rows = ["a": record("a"), "f": record("f", folder: true),
                    "o": record("o", owner: BookmarkOwner(profileId: "P", spaceId: "other"))]
        typealias C = DataCoreBookmarkPinConversions
        XCTAssertEqual(C.bookmarks(["a"], owner: owner) { rows[$0] }?.map(\.id), ["a"])
        XCTAssertNil(C.bookmarks(["a", "f"], owner: owner) { rows[$0] })
        XCTAssertNil(C.bookmarks(["a", "o"], owner: owner) { rows[$0] })
        XCTAssertNil(C.bookmarks(["a", "missing"], owner: owner) { rows[$0] })
        XCTAssertNil(C.bookmarks(["a", "a"], owner: owner) { rows[$0] })
        XCTAssertNil(C.bookmarks([], owner: owner) { rows[$0] })
    }

    func testTheContentOfEachDirectionIsTheLegacyConversions() {
        let split = record("s", secondary: "https://two.example/",
                           extra: [SplitBookmarkExtraPane(url: "https://three.example/", title: nil),
                                   SplitBookmarkExtraPane(url: "https://four.example/", title: "Four")],
                           layout: "horizontal")
        let unit = DataCoreBookmarkPinConversions.unit(of: split)
        XCTAssertEqual(unit.unit.panes.map(\.url),
                       ["https://s.example/", "https://two.example/", "https://three.example/", "https://four.example/"])
        XCTAssertEqual(unit.unit.panes.map(\.title), ["Ts", "Ts", "Ts", "Four"])
        XCTAssertEqual(unit.unit.layout, "horizontal")
        XCTAssertEqual(unit.favicon, Data("s".utf8))
        let single = DataCoreBookmarkPinConversions.unit(of: record("a", layout: "horizontal"))
        XCTAssertEqual(single.unit.panes, [PinContent(url: "https://a.example/", title: "Ta")])
        XCTAssertNil(single.unit.layout)

        func pin(_ id: String, layout: String? = nil) -> PinRecord {
            PinRecord(id: id, owner: .profile("P"), url: "https://\(id).example/", title: "Pin \(id)", index: 0,
                      splitPartnerId: nil, splitPaneIds: [], layout: layout, lastSeen: nil, icon: nil,
                      favicon: Data(id.utf8), lineageId: nil, createdDate: nil)
        }
        let content = try? XCTUnwrap(DataCoreBookmarkPinConversions.bookmark(of: [pin("a"), pin("b", layout: "h"),
                                                                                  pin("c")]))
        XCTAssertEqual(content?.url, "https://a.example/")
        XCTAssertEqual(content?.title, "Pin a")
        XCTAssertEqual(content?.secondaryUrl, "https://b.example/")
        XCTAssertEqual(content?.secondaryTitle, "Pin b")
        XCTAssertEqual(content?.extraPanes, [SplitBookmarkExtraPane(url: "https://c.example/", title: "Pin c")])
        XCTAssertEqual(content?.layout, "h")
        XCTAssertEqual(content?.favicon, Data("a".utf8))
        let solo = DataCoreBookmarkPinConversions.bookmark(of: [pin("x", layout: "h")])
        XCTAssertNil(solo?.secondaryUrl)
        XCTAssertNil(solo?.layout)
        XCTAssertNil(DataCoreBookmarkPinConversions.bookmark(of: []))
    }

    func testTheUndoOfADeletionCreatesEachBookmarkAgainAtItsPlace() {
        let rows = [record("x"), record("f", folder: true), record("a", parent: "f"), record("b", parent: "f"),
                    record("c", parent: "f"), record("y")]
        let tree = BookmarkTree(owner: owner, rootId: "root", rows: rows)
        // Named out of order: they come back by parent, then by place.
        let writes = DataCoreBookmarkPinConversions.recreations(of: [rows[4], rows[5], rows[2], rows[1]], in: tree)
        XCTAssertEqual(writes.count, 3)
        guard case .createBookmark(let first, let firstAt, let firstIndex) = writes[0],
              case .createBookmark(_, let secondAt, let secondIndex) = writes[1],
              case .createBookmark(_, let thirdAt, let thirdIndex) = writes[2] else { return XCTFail("\(writes)") }
        XCTAssertEqual(firstAt, BookmarkDestination(owner: owner, parent: .root))
        XCTAssertEqual(firstIndex, 2)
        XCTAssertEqual(first.url, "https://y.example/")
        XCTAssertEqual(first.title, "Ty")
        XCTAssertEqual(first.favicon, Data("y".utf8))
        XCTAssertEqual(secondAt, BookmarkDestination(owner: owner, parent: .folder("f")))
        XCTAssertEqual(secondIndex, 0)
        XCTAssertEqual(thirdAt, BookmarkDestination(owner: owner, parent: .folder("f")))
        XCTAssertEqual(thirdIndex, 2)
    }
}

/// The pure rules of the adapter.
final class BookmarkAdapterRuleTests: XCTestCase {
    private let owners = DataCoreBookmarkOwners(defaultSpace: "default-space")

    private func row(_ id: String, parent: String?, folder: Bool, title: String, profile: String = "Default",
                     space: String? = nil, fill: (inout Phi_Host_V1_BookmarkRow) -> Void = { _ in }) -> Phi_Host_V1_BookmarkRow {
        var row = Phi_Host_V1_BookmarkRow()
        row.id = id
        if let parent { row.parent = parent }
        row.owner = owners.spaceOwner(BookmarkOwner(profileId: profile, spaceId: space ?? "default-space"))
        row.folder = folder
        row.title = title
        row.url = folder ? "chrome://folder" : "https://\(id).example/"
        fill(&row)
        return row
    }

    func testOwnersMapTheDefaultSpaceBothWays() {
        let owner = BookmarkOwner(profileId: "P", spaceId: "default-space")
        XCTAssertEqual(owners.spaceOwner(owner).space.kind, .defaultSpace(Phi_Host_V1_Empty()))
        XCTAssertEqual(owners.owner(owners.spaceOwner(owner)), owner)
        let space = BookmarkOwner(profileId: "P", spaceId: "S")
        XCTAssertEqual(owners.spaceOwner(space).space.kind, .space("S"))
        XCTAssertEqual(owners.owner(owners.spaceOwner(space)), space)
        XCTAssertEqual(owners.destination(space, .root).parent, .useRoot(Phi_Host_V1_Empty()))
        XCTAssertEqual(owners.destination(space, .folder(BookmarkParent.makeSyntheticRootId())).parent,
                       .useRoot(Phi_Host_V1_Empty()))
        XCTAssertEqual(owners.destination(space, .folder("F")).parent, .folder("F"))
    }

    func testTheForestBuildsEachOwnersTreeWithItsRoot() {
        var snapshot = Phi_Host_V1_BookmarksSnapshot()
        snapshot.bookmarks = [
            row("root", parent: nil, folder: true, title: "Bookmarks"),
            row("f", parent: "root", folder: true, title: "F"),
            row("b", parent: "root", folder: false, title: "B") {
                $0.secondaryURL = ""
                $0.secondaryTitle = ""
                $0.lastSeenMs = 1_500
                $0.overrideTitle = "Shown"
            },
            row("c", parent: "f", folder: false, title: "C") {
                $0.secondaryURL = "https://two.example/"
                $0.layout = "v"
                var three = Phi_Host_V1_ExtraPaneRow()
                three.url = "https://three.example/"
                three.title = ""
                var four = Phi_Host_V1_ExtraPaneRow()
                four.url = "https://four.example/"
                four.title = "Four"
                $0.extraPanes = [three, four]
                $0.source = 3
                $0.createdMs = 2_000
                $0.updatedMs = 3_000
            },
            row("root2", parent: nil, folder: true, title: "Bookmarks", space: "S"),
            row("d", parent: "root2", folder: false, title: "D", space: "S"),
        ]
        let forest = DataCoreBookmarkForest.build(snapshot, owners: owners, favicon: { Data($0.id.utf8) })
        let main = forest.tree(of: BookmarkOwner(profileId: "Default", spaceId: "default-space"))
        XCTAssertEqual(main.rootId, "root")
        XCTAssertEqual(main.rows.map(\.id), ["f", "c", "b"])
        XCTAssertEqual(main.record("c")?.parentId, "f")
        XCTAssertNil(main.record("f")?.parentId)
        XCTAssertNil(main.record("b")?.secondaryUrl)
        XCTAssertNil(main.record("b")?.secondaryTitle)
        XCTAssertEqual(main.record("b")?.displayTitle, "Shown")
        XCTAssertEqual(main.record("b")?.lastSeen, Date(timeIntervalSince1970: 1.5))
        XCTAssertEqual(main.record("b")?.favicon, Data("b".utf8))
        XCTAssertNil(main.record("f")?.favicon)
        XCTAssertEqual(main.record("c")?.layout, "v")
        XCTAssertEqual(main.record("c")?.extraPanes,
                       [SplitBookmarkExtraPane(url: "https://three.example/", title: nil),
                        SplitBookmarkExtraPane(url: "https://four.example/", title: "Four")])
        XCTAssertEqual(main.record("c")?.createdDate, Date(timeIntervalSince1970: 2))
        XCTAssertEqual(main.record("c")?.updatedDate, Date(timeIntervalSince1970: 3))
        // A row without dates has none.
        XCTAssertNil(main.record("b")?.createdDate)
        XCTAssertNil(main.record("b")?.updatedDate)
        XCTAssertEqual(forest.sources, ["c": 3])
        XCTAssertEqual(forest.records["root"]?.isRoot, true)
        XCTAssertEqual(forest.records["root2"]?.owner, BookmarkOwner(profileId: "Default", spaceId: "S"))
        XCTAssertEqual(forest.tree(of: BookmarkOwner(profileId: "Default", spaceId: "S")).rows.map(\.id), ["d"])
        XCTAssertEqual(DataCoreBookmarkForest.resolve(.folder("missing"), in: main), .missing)
        XCTAssertEqual(DataCoreBookmarkForest.resolve(.folder("c"), in: main), .missing)
        XCTAssertEqual(DataCoreBookmarkForest.resolve(.folder("root"), in: main), .root)
        XCTAssertEqual(DataCoreBookmarkForest.resolve(.folder("f"), in: main), .folder("f"))
        XCTAssertEqual(DataCoreBookmarkForest.resolve(.root, in: .empty(main.owner)), .missing)
    }

    private func command(_ fill: DataCoreSpaceCommands.Fill?) -> Phi_Host_V1_Command? {
        guard let fill else { return nil }
        var command = Phi_Host_V1_Command()
        fill(&command)
        return command
    }

    func testATitleAloneIsARenameAndTheOtherEditsAnEditBookmark() {
        let record = BookmarkRecord(id: "b", parentId: nil, owner: BookmarkOwner(profileId: "P", spaceId: "S"),
                                    isFolder: false, isRoot: false, title: "B", overrideTitle: nil,
                                    url: "https://b.example/", icon: "", secondaryUrl: nil, secondaryTitle: nil,
                                    extraPanes: [], layout: nil, lastSeen: nil, favicon: nil, createdDate: nil,
                                    updatedDate: nil)
        let owner = owners.spaceOwner(record.owner)
        var dropped = false
        let rename = command(DataCoreBookmarkCommands.edit(BookmarkEdit(title: "New"), of: record, owner: owner,
                                                           dropped: &dropped))
        XCTAssertEqual(rename?.renameBookmark.title, "New")
        XCTAssertEqual(rename?.renameBookmark.emptyTitle, .useURL)
        // An empty title and a layout of a single page change nothing.
        XCTAssertNil(command(DataCoreBookmarkCommands.edit(BookmarkEdit(title: "", layout: "v"), of: record,
                                                           owner: owner, dropped: &dropped)))
        let edit = command(DataCoreBookmarkCommands.edit(
            BookmarkEdit(title: "T", secondaryUrl: .some("two.example"), secondaryTitle: .some(""), layout: "v"),
            of: record, owner: owner, dropped: &dropped))
        XCTAssertEqual(edit?.editBookmark.title, "T")
        XCTAssertEqual(edit?.editBookmark.secondaryURL.set.userText, "two.example")
        XCTAssertEqual(edit?.editBookmark.secondaryTitle.kind, .clear(Phi_Host_V1_Empty()))
        XCTAssertEqual(edit?.editBookmark.layout.set, "v")
        XCTAssertFalse(edit?.editBookmark.hasURL ?? true)
        // Clearing the second URL sends no patch of its title.
        let clear = command(DataCoreBookmarkCommands.edit(
            BookmarkEdit(secondaryUrl: .some(nil), secondaryTitle: .some("kept")), of: record, owner: owner,
            dropped: &dropped))
        XCTAssertEqual(clear?.editBookmark.secondaryURL.kind, .clear(Phi_Host_V1_Empty()))
        XCTAssertFalse(clear?.editBookmark.hasSecondaryTitle ?? true)
        XCTAssertFalse(clear?.editBookmark.hasExtraPanes ?? true)
        XCTAssertFalse(dropped)
        // Panes 3 and 4 of a split: set, cleared by none, nothing for a single page.
        let split = BookmarkRecord(id: "s", parentId: nil, owner: record.owner, isFolder: false, isRoot: false,
                                   title: "S", overrideTitle: nil, url: "https://s.example/", icon: "",
                                   secondaryUrl: "https://t.example/", secondaryTitle: nil,
                                   extraPanes: [SplitBookmarkExtraPane(url: "https://u.example/", title: nil)],
                                   layout: nil, lastSeen: nil, favicon: nil, createdDate: nil, updatedDate: nil)
        let set = command(DataCoreBookmarkCommands.edit(
            BookmarkEdit(extraPanes: [SplitBookmarkExtraPane(url: "v.example", title: ""),
                                      SplitBookmarkExtraPane(url: "w.example", title: "W")]),
            of: split, owner: owner, dropped: &dropped))
        guard case .set(let panes)? = set?.editBookmark.extraPanes.kind else { return XCTFail("\(String(describing: set))") }
        XCTAssertEqual(panes.panes.map(\.url.userText), ["v.example", "w.example"])
        XCTAssertEqual(panes.panes.map(\.hasTitle), [false, true])
        let none = command(DataCoreBookmarkCommands.edit(BookmarkEdit(extraPanes: []), of: split, owner: owner,
                                                         dropped: &dropped))
        XCTAssertEqual(none?.editBookmark.extraPanes.kind, .clear(Phi_Host_V1_Empty()))
        XCTAssertNil(command(DataCoreBookmarkCommands.edit(BookmarkEdit(extraPanes: split.extraPanes), of: split,
                                                           owner: owner, dropped: &dropped)))
        XCTAssertNil(command(DataCoreBookmarkCommands.edit(BookmarkEdit(extraPanes: split.extraPanes), of: record,
                                                           owner: owner, dropped: &dropped)))
        XCTAssertFalse(dropped)
        _ = command(DataCoreBookmarkCommands.edit(
            BookmarkEdit(extraPanes: (0..<3).map { SplitBookmarkExtraPane(url: "p\($0).example", title: nil) }),
            of: split, owner: owner, dropped: &dropped))
        XCTAssertTrue(dropped)
        XCTAssertEqual(DataCoreBookmarkCommands.index(-3), 0)
        XCTAssertEqual(DataCoreBookmarkCommands.index(Int.max), Int64.max)
        XCTAssertNil(DataCoreBookmarkCommands.index(nil))
    }

    func testANewBookmarkKeepsALayoutOnlyWithASecondPage() {
        let destination = owners.destination(BookmarkOwner(profileId: "P", spaceId: "S"), .root)
        var dropped = false
        let single = command(DataCoreBookmarkCommands.createBookmark(
            BookmarkContent(url: "a.example", title: nil, layout: "v", favicon: Data([1])), at: destination,
            index: 2, dropped: &dropped))
        XCTAssertFalse(single?.createBookmark.hasSecondary ?? true)
        XCTAssertFalse(single?.createBookmark.hasTitle ?? true)
        XCTAssertEqual(single?.createBookmark.asset.encoded, Data([1]))
        XCTAssertEqual(single?.createBookmark.index, 2)
        let split = command(DataCoreBookmarkCommands.createBookmark(
            BookmarkContent(url: "a.example", title: "A", secondaryUrl: "b.example", secondaryTitle: "",
                            layout: "v"), at: destination, index: nil, dropped: &dropped))
        XCTAssertEqual(split?.createBookmark.secondary.url.userText, "b.example")
        XCTAssertFalse(split?.createBookmark.secondary.hasTitle ?? true)
        XCTAssertEqual(split?.createBookmark.secondary.layout, "v")
        XCTAssertFalse(split?.createBookmark.hasIndex ?? true)
        XCTAssertFalse(dropped)
        // Panes 3 and 4 go only with a second page.
        let panes = [SplitBookmarkExtraPane(url: "c.example", title: "C")]
        let wide = command(DataCoreBookmarkCommands.createBookmark(
            BookmarkContent(url: "a.example", title: "A", secondaryUrl: "b.example", extraPanes: panes),
            at: destination, index: nil, dropped: &dropped))
        XCTAssertEqual(wide?.createBookmark.extraPanes.map(\.url.userText), ["c.example"])
        XCTAssertEqual(wide?.createBookmark.extraPanes.first?.title, "C")
        let lone = command(DataCoreBookmarkCommands.createBookmark(
            BookmarkContent(url: "a.example", title: "A", extraPanes: panes), at: destination, index: nil,
            dropped: &dropped))
        XCTAssertEqual(lone?.createBookmark.extraPanes.count, 0)
        let folder = command(DataCoreBookmarkCommands.createFolderWithBookmarks(
            title: "F", at: destination, index: nil,
            bookmarks: [BookmarkContent(url: "a.example", title: "A", secondaryUrl: "b.example", extraPanes: panes)],
            dropped: &dropped))
        XCTAssertEqual(folder?.createFolderWithBookmarks.bookmarks.first?.extraPanes.map(\.url.userText), ["c.example"])
        XCTAssertFalse(dropped)
    }

    func testEveryRejectionHasAFacadeAnswer() {
        let expected: [Phi_Host_V1_RejectionCode: BookmarkWriteRefusal] = [
            .invalidURL: .invalidURL, .notFound: .notFound, .wrongOwner: .notFound, .invalidParent: .notFound,
            .protectedRoot: .root, .unavailableOwner: .targetNotWritable,
            .staleRevision: .failed("staleRevision"), .invalidState: .failed("invalidState"),
            .wouldCycle: .failed("wouldCycle"), .invalidAsset: .failed("invalidAsset"),
            .pinIdentityRepairRequired: .failed("pinIdentityRepairRequired"),
        ]
        for (code, refusal) in expected {
            XCTAssertEqual(DataCoreBookmarkAnswers.refusal(code), refusal, "\(code)")
        }
        var outcome = Phi_Host_V1_Outcome()
        outcome.revision = 9
        outcome.unchanged = Phi_Host_V1_Empty()
        XCTAssertEqual(DataCoreBookmarkAnswers.outcome(outcome), .taken)
        XCTAssertNil(DataCoreBookmarkAnswers.changedRevision(outcome))
        outcome.created = Phi_Host_V1_LocalIds()
        XCTAssertEqual(DataCoreBookmarkAnswers.changedRevision(outcome), 9)
    }

    private func folder(_ id: String, _ title: String, isFolder: Bool = true) -> BookmarkRecord {
        BookmarkRecord(id: id, parentId: nil, owner: BookmarkOwner(profileId: "P", spaceId: "S"), isFolder: isFolder,
                       isRoot: false, title: title, overrideTitle: nil, url: "", icon: "", secondaryUrl: nil,
                       secondaryTitle: nil, extraPanes: [], layout: nil, lastSeen: nil, favicon: nil,
                       createdDate: nil, updatedDate: nil)
    }

    func testTheImportedFoldersRuleIsTheLegacyOne() {
        let rule = DataCoreImportedFolders(arcTitle: arcTitle, diaTitle: diaTitle)
        let children = [folder("s", "Safari"), folder("b", "bookmark", isFolder: false), folder("o", "Other"),
                        folder("a2", "Arc space"), folder("c", "My chrome"), folder("a1", arcTitle),
                        folder("d", diaTitle), folder("c2", "Chrome 2")]
        XCTAssertEqual(rule.order(rootChildren: children, sources: ["a2": 3]),
                       ["o", "c", "c2", "a2", "a1", "d", "s"])
        // Without the source the folder is not an import's.
        XCTAssertEqual(rule.order(rootChildren: children, sources: [:]),
                       ["o", "a2", "c", "c2", "a1", "d", "s"])
        let sorted = ["o", "c", "a1", "s"].map { id in children.first { $0.id == id }! } + [children[1]]
        XCTAssertNil(rule.order(rootChildren: sorted, sources: [:]))
        XCTAssertNil(rule.order(rootChildren: [folder("o", "Other")], sources: [:]))
    }
}
