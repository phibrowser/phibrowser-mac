// Copyright 2026 Phinomenon Inc.
import Foundation
import PhiDataCore
import XCTest

@testable import DataCoreImportCheck

/// How the export fills its chunks (docs/data-core-import-check.md): by the
/// format's two bounds, exactly as a chunk measures when it is serialized
/// whole, and in a time that grows with the records and not with their square.
final class LegacyExportChunkTests: XCTestCase {
    private typealias Record = Phi_Host_V1_LegacyExportRecord
    private typealias Chunk = Phi_Host_V1_LegacyExportChunk

    private let migration = Data(repeating: 3, count: 16)

    private func tab(_ ordinal: Int, favicon: Int) -> Record {
        .with {
            $0.handle = Data(String(format: "T%08d", ordinal).utf8)
            $0.macTab = .with {
                $0.guid = "guid-\(ordinal)"
                $0.title = "Title \(ordinal)"
                $0.favicon = Data(repeating: UInt8(truncatingIfNeeded: ordinal), count: favicon)
            }
        }
    }

    private func chunks(_ records: [Record]) throws -> [Data] {
        try DataCoreLegacyExport.build(records: records, files: [], defaults: [], migration: migration,
                                       sourceDigest: Data(repeating: 7, count: 32)).chunks
    }

    /// The chunks are the greedy filling of `ordered`, which these
    /// properties define without filling again: the chunks hold the records
    /// in order; each is within both bounds as it serializes whole; and each
    /// but the last is full, that is, with the next chunk's first record it
    /// would break a bound.
    private func assertGreedy(_ built: [Data], of ordered: [Record], file: StaticString = #filePath,
                              line: UInt = #line) throws {
        let decoded = try built.map { try Chunk(serializedBytes: $0) }
        XCTAssertEqual(decoded.flatMap(\.records), ordered, "the records in order", file: file, line: line)
        for (index, chunk) in decoded.enumerated() {
            XCTAssertEqual(chunk.index, UInt32(index), file: file, line: line)
            XCTAssertEqual(chunk.migration, migration, file: file, line: line)
            XCTAssertFalse(chunk.records.isEmpty, file: file, line: line)
            XCTAssertLessThanOrEqual(chunk.records.count, DataCoreLegacyExport.maxChunkRecords, file: file, line: line)
            // One record alone may be larger than the byte bound.
            if chunk.records.count > 1 {
                XCTAssertLessThanOrEqual(built[index].count, DataCoreLegacyExport.maxChunkBytes, file: file, line: line)
            }
            guard index + 1 < decoded.count else { continue }
            var more = chunk
            more.records.append(decoded[index + 1].records[0])
            let bytes = try more.serializedData().count
            let full = more.records.count > DataCoreLegacyExport.maxChunkRecords
                || bytes > DataCoreLegacyExport.maxChunkBytes
            XCTAssertTrue(full, "chunk \(index) ends before it is full", file: file, line: line)
        }
    }

    func testChunksAreFilledToBothBoundsAsTheWholeChunkMeasures() throws {
        // More small records than one chunk takes, then records whose sizes
        // vary, so that the byte bound ends chunks at different fills and in
        // chunks whose index no longer serializes as nothing.
        var records = (0..<4200).map { tab($0, favicon: $0 % 7) }
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for ordinal in 4200..<4320 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            records.append(tab(ordinal, favicon: Int(seed >> 33) % (400 << 10)))
        }
        let built = try chunks(records.reversed())
        try assertGreedy(built, of: records)
        XCTAssertGreaterThan(built.count, 3)
        XCTAssertEqual(try Chunk(serializedBytes: built[0]).records.count, DataCoreLegacyExport.maxChunkRecords)
    }

    /// A chunk may be exactly as large as the bound; one byte more starts
    /// the next chunk.
    func testAChunkOfExactlyTheByteBoundIsKeptWhole() throws {
        let first = tab(0, favicon: 4 << 20)
        func size(_ second: Record) throws -> Int {
            try Chunk.with {
                $0.migration = migration
                $0.records = [first, second]
            }.serializedData().count
        }
        var favicon = 3 << 20
        for _ in 0..<4 { favicon += DataCoreLegacyExport.maxChunkBytes - (try size(tab(1, favicon: favicon))) }
        XCTAssertEqual(try size(tab(1, favicon: favicon)), DataCoreLegacyExport.maxChunkBytes)
        for (extra, expected) in [(0, 1), (1, 2)] {
            let records = [first, tab(1, favicon: favicon + extra)]
            let built = try chunks(records)
            try assertGreedy(built, of: records)
            XCTAssertEqual(built.count, expected)
        }
    }

    /// 4,096 bookmarks with an icon of 1 KiB each: filling the chunks measures
    /// each record once and not the growing chunk for every record (which took
    /// 18 seconds in this test before).
    func testFillingTheChunksDoesNotMeasureTheChunkAgainForEveryRecord() throws {
        let records = (0..<4096).map { tab($0, favicon: 1024) }
        let started = Date()
        let built = try chunks(records)
        let seconds = Date().timeIntervalSince(started)
        print("LegacyExportChunkTests: 4096 records of 1 KiB in \(String(format: "%.3f", seconds)) s")
        XCTAssertEqual(built.count, 1)
        XCTAssertLessThan(seconds, 2)
    }
}
