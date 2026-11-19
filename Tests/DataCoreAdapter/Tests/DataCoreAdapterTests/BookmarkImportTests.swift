// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import XCTest
@testable import DataCoreAdapter

/// The chunked browser import of the bookmark facade (docs/phi-data-core.md,
/// "The bookmark facade"): the pre-order rule, the chunks of at most 1,000
/// rows, and the driver that lands each chunk in the folder an earlier one
/// wrote. The legacy writing of a chunk is app-only and witnessed by nothing.
final class BookmarkImportTests: XCTestCase {
    private let owner = BookmarkOwner(profileId: "profile", spaceId: "space")

    private func folder(_ title: String, _ parent: Int?) -> BookmarkImportRow {
        BookmarkImportRow(parent: parent, kind: .folder(title: title), source: 1)
    }

    private func bookmark(_ url: String, _ parent: Int?) -> BookmarkImportRow {
        BookmarkImportRow(parent: parent, kind: .bookmark(url: url, title: url, secondaryUrl: nil,
                                                          secondaryTitle: nil, layout: nil), source: 1)
    }

    /// F0 { a1, b2, c3 }, d4, G5 { e6 }
    private func sample() -> [BookmarkImportRow] {
        [folder("F", nil), bookmark("a", 0), bookmark("b", 0), bookmark("c", 0),
         bookmark("d", nil), folder("G", nil), bookmark("e", 5)]
    }

    // MARK: Pre-order

    func testRowsMustNameAFolderOnThePathOfTheRowBefore() {
        XCTAssertTrue(BookmarkImportChunking.isPreOrder(sample()))
        XCTAssertTrue(BookmarkImportChunking.isPreOrder([]))
        // Back under F after leaving it for G.
        XCTAssertFalse(BookmarkImportChunking.isPreOrder(sample() + [bookmark("x", 0)]))
        // A bookmark as a parent, and a parent that comes later.
        XCTAssertFalse(BookmarkImportChunking.isPreOrder([bookmark("a", nil), bookmark("b", 0)]))
        XCTAssertFalse(BookmarkImportChunking.isPreOrder([bookmark("a", 1), folder("F", nil)]))
        XCTAssertNil(BookmarkImportChunking.chunks([bookmark("a", 1), folder("F", nil)], index: 0))
        XCTAssertNil(BookmarkImportChunking.chunks(sample(), index: 0, limit: 0))
    }

    // MARK: Chunks

    func testASmallImportIsOneChunkWithParentsCountedInIt() throws {
        let chunks = try XCTUnwrap(BookmarkImportChunking.chunks(sample(), index: 0))
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].rows, sample())
        XCTAssertEqual(chunks[0].importIndices, Array(0..<7))
        XCTAssertNil(chunks[0].landsIn)
        XCTAssertEqual(chunks[0].index, 0)
        XCTAssertEqual(BookmarkImportChunking.limit, 1_000)
    }

    func testAChunkThatContinuesAFolderOfAnEarlierChunkLandsInIt() throws {
        let chunks = try XCTUnwrap(BookmarkImportChunking.chunks(sample(), index: 0, limit: 3))
        XCTAssertEqual(chunks.map(\.importIndices), [[0, 1, 2], [3], [4, 5, 6]])
        XCTAssertEqual(chunks.map(\.landsIn), [nil, 0, nil])
        // The rows at the import's destination follow each other from index 0:
        // F is at 0, so d continues at 1; inside F the rows are appended.
        XCTAssertEqual(chunks.map(\.index), [0, nil, 1])
        XCTAssertEqual(chunks[0].rows.map(\.parent), [nil, 0, 0])
        XCTAssertEqual(chunks[1].rows.map(\.parent), [nil])
        XCTAssertEqual(chunks[2].rows.map(\.parent), [nil, nil, 1])
    }

    func testAnAppendedImportKeepsAppending() throws {
        let chunks = try XCTUnwrap(BookmarkImportChunking.chunks(sample(), index: nil, limit: 3))
        XCTAssertEqual(chunks.map(\.index), [nil, nil, nil])
    }

    func testAThousandRowsMakeOneChunk() throws {
        let rows = (0..<2_500).map { bookmark("u\($0)", nil) }
        let chunks = try XCTUnwrap(BookmarkImportChunking.chunks(rows, index: 2))
        XCTAssertEqual(chunks.map(\.rows.count), [1_000, 1_000, 500])
        XCTAssertEqual(chunks.map(\.index), [2, 1_002, 2_002])
    }

    // MARK: The driver

    /// Answers each chunk at once: one ID per row, the bookmarks whose URL
    /// is "bad" skipped, and the chunk `refusing` refused.
    private final class RecordingStore: BookmarkStore {
        var writes: [BookmarkWrite] = []
        var refusing: Int?

        @MainActor func tree(of owner: BookmarkOwner) -> BookmarkTree { .empty(owner) }
        @MainActor func treeUpdates(of owner: BookmarkOwner) -> AnyPublisher<BookmarkTreeDelivery, Never> {
            Empty().eraseToAnyPublisher()
        }
        @MainActor func record(id: String) -> BookmarkRecord? { nil }
        func images(of ids: [String]) async -> [String: Data] { [:] }

        func submit(_ write: BookmarkWrite) -> BookmarkWriteTicket {
            writes.append(write)
            guard case .importBookmarks(let chunk, _) = write else { return .settled(.taken) }
            let number = writes.count - 1
            let ids = chunk.rows.indices.map { "c\(number)-\($0)" }
            if number == refusing { return .settled(ids: ids, .refused(.failed("test"))) }
            let skipped = chunk.rows.indices.filter {
                if case .bookmark(let url, _, _, _, _) = chunk.rows[$0].kind { return url == "bad" }
                return false
            }
            let ticket = BookmarkWriteTicket(ids: ids)
            ticket.settle(.taken, skipped: skipped)
            return ticket
        }
    }

    func testTheDriverLandsEachChunkInTheFolderAnEarlierOneWrote() async throws {
        let store = RecordingStore()
        var rows = sample()
        rows[2] = bookmark("bad", 0)
        let destination = BookmarkDestination(owner: owner, parent: .folder("target"))
        let outcome = await store.importBookmarks(rows, at: destination, index: 0)
        // One chunk; the unreadable bookmark is skipped and reported, and its ID still answered.
        XCTAssertEqual(outcome?.ids, (0..<7).map { "c0-\($0)" })
        XCTAssertEqual(outcome?.skipped, [2])
        XCTAssertEqual(outcome?.bookmarksWritten, 4)
        guard case .importBookmarks(_, let at) = store.writes[0] else { return XCTFail("no import") }
        XCTAssertEqual(at, destination)
    }

    func testTheDriverNamesTheEarlierChunksFolderAndMapsSkippedRowsBack() async throws {
        // 1,001 bookmarks under one folder: the last one goes into a second
        // chunk that lands in the folder the first chunk wrote.
        let rows = [folder("F", nil)] + (0..<1_000).map { bookmark($0 == 999 ? "bad" : "u\($0)", 0) }
        let store = RecordingStore()
        let written = await store.importBookmarks(
            rows, at: BookmarkDestination(owner: owner, parent: .root), index: 0)
        let outcome = try XCTUnwrap(written)
        XCTAssertEqual(store.writes.count, 2)
        guard case .importBookmarks(let second, let at) = store.writes[1] else { return XCTFail("no import") }
        XCTAssertEqual(at.parent, .folder("c0-0"))
        XCTAssertEqual(second.rows.count, 1)
        XCTAssertNil(second.index)
        XCTAssertEqual(outcome.skipped, [1_000])
        XCTAssertEqual(outcome.ids.last, "c1-0")
        XCTAssertEqual(outcome.bookmarksWritten, 999)
    }

    func testARefusedChunkStopsTheImport() async {
        let rows = (0..<2_500).map { bookmark("u\($0)", nil) }
        let store = RecordingStore()
        store.refusing = 1
        let outcome = await store.importBookmarks(rows, at: BookmarkDestination(owner: owner, parent: .root),
                                                  index: nil)
        XCTAssertNil(outcome)
        XCTAssertEqual(store.writes.count, 2)
    }

    func testRowsOutOfPreOrderWriteNothing() async {
        let store = RecordingStore()
        let outcome = await store.importBookmarks([bookmark("a", 1), folder("F", nil)],
                                                  at: BookmarkDestination(owner: owner, parent: .root), index: 0)
        XCTAssertNil(outcome)
        XCTAssertTrue(store.writes.isEmpty)
    }
}
