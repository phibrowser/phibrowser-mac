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
        // source, which only the adapter knows, ranks it.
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

    // MARK: Extra panes (decision A)

    func testExtraPanesAreDroppedUntilTheCoreCarriesThem() async throws {
        XCTAssertFalse(DataCoreBookmarkExtraPanes.carried)
        let harness = try await Harness()
        let answer = await harness.adapter.perform(.createBookmark(
            BookmarkContent(url: "https://one.example", title: "One", secondaryUrl: "https://two.example",
                            extraPanes: [SplitBookmarkExtraPane(url: "https://three.example", title: "Three")]),
            at: harness.root, index: nil))
        XCTAssertTrue(answer.isTaken)
        let id = try XCTUnwrap(answer.ids.first)
        await harness.shows { $0.record(id) != nil }
        XCTAssertEqual(harness.tree.record(id)?.secondaryUrl, "https://two.example")
        XCTAssertEqual(harness.tree.record(id)?.extraPanes, [])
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
        XCTAssertEqual(harness.notes.all, [])
        await harness.close()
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
        XCTAssertNil(main.record("c")?.createdDate)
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
        XCTAssertFalse(dropped)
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
