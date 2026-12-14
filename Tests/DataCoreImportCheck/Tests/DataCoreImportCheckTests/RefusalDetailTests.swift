// Copyright 2026 Phinomenon Inc.
import XCTest

@testable import DataCoreImportCheck

/// The refusal detail as the event `data_core_import_check_finished` carries
/// it (`DataCoreImportCheck.refusalDetailEntries`): numbers only.
final class RefusalDetailTests: XCTestCase {
    private typealias Detail = DataCoreImportCheckDriver.RefusalDetail

    func testEntriesAreSortedByReasonThenRecordKind() {
        let (entries, truncated) = DataCoreImportCheck.refusalDetailEntries([
            Detail(reason: 80, record: 8, count: 2),
            Detail(reason: 9, record: 8, count: 1),
            Detail(reason: 9, record: 7, count: 3),
            Detail(reason: 11, record: 3, count: 1),
        ])
        XCTAssertEqual(entries, ["9:7:3", "9:8:1", "11:3:1", "80:8:2"])
        XCTAssertFalse(truncated)
    }

    func testNoDetailIsAnEmptyListThatIsNotTruncated() {
        let (entries, truncated) = DataCoreImportCheck.refusalDetailEntries([])
        XCTAssertEqual(entries, [])
        XCTAssertFalse(truncated)
    }

    /// The same reason and record kind twice (never sent by the core, whose
    /// reasons each have one class) is one entry with the counts added.
    func testEqualPairsAreAdded() {
        let (entries, _) = DataCoreImportCheck.refusalDetailEntries([
            Detail(reason: 9, record: 9, count: 1), Detail(reason: 9, record: 9, count: 4),
        ])
        XCTAssertEqual(entries, ["9:9:5"])
    }

    /// A value that a newer core adds keeps its raw number.
    func testAnUnknownReasonOrKindIsReportedByItsNumber() {
        let (entries, _) = DataCoreImportCheck.refusalDetailEntries([
            Detail(reason: 4_321, record: 77, count: 1),
            Detail(reason: 0, record: 0, count: 2),
        ])
        XCTAssertEqual(entries, ["0:0:2", "4321:77:1"])
    }

    func testAtMostTheLimitIsKeptAndTheCutIsFlagged() {
        let limit = DataCoreImportCheck.maxRefusalDetails
        XCTAssertEqual(limit, 64)
        let exact = (1...limit).map { Detail(reason: $0, record: 7, count: 1) }
        let (kept, notCut) = DataCoreImportCheck.refusalDetailEntries(exact)
        XCTAssertEqual(kept.count, limit)
        XCTAssertFalse(notCut)

        let over = (1...(limit + 3)).reversed().map { Detail(reason: $0, record: 7, count: 1) }
        let (entries, truncated) = DataCoreImportCheck.refusalDetailEntries(over)
        XCTAssertEqual(entries.count, limit)
        XCTAssertEqual(entries.first, "1:7:1")
        XCTAssertEqual(entries.last, "\(limit):7:1")
        XCTAssertTrue(truncated)
    }
}
