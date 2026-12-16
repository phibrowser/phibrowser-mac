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

    // MARK: Dispositions and shown differences (core ABI 1.70)

    private typealias Disposition = DataCoreImportCheckDriver.Disposition
    private typealias Difference = DataCoreImportCheckDriver.ShownDifference

    /// Reason, record kind, action, count: sorted by the first three, equal
    /// triples added, unknown codes by their number, the cut flagged.
    func testDispositionEntries() {
        let (entries, truncated) = DataCoreImportCheck.dispositionEntries([
            Disposition(reason: 80, record: 8, action: 2, count: 2),
            Disposition(reason: 9, record: 8, action: 4, count: 1),
            Disposition(reason: 9, record: 8, action: 1, count: 3),
            Disposition(reason: 9, record: 8, action: 1, count: 4),
            Disposition(reason: 4_321, record: 77, action: 9, count: 1),
        ])
        XCTAssertEqual(entries, ["9:8:1:7", "9:8:4:1", "80:8:2:2", "4321:77:9:1"])
        XCTAssertFalse(truncated)
        let limit = DataCoreImportCheck.maxDispositions
        let over = (1...(limit + 1)).map { Disposition(reason: $0, record: 7, action: 2, count: 1) }
        let (kept, cut) = DataCoreImportCheck.dispositionEntries(over)
        XCTAssertEqual(kept.count, limit)
        XCTAssertEqual(kept.last, "\(limit):7:2:1")
        XCTAssertTrue(cut)
    }

    func testShownDifferencesAreReportedOnlyWhenAComparisonWasMade() {
        var report = DataCoreImportCheckDriver.Report()
        report.outcome = .wouldImport
        report.dispositions = []
        XCTAssertNil(DataCoreImportCheck.properties(report)["shown_differences"])
        report.shownDifferences = []
        XCTAssertEqual(DataCoreImportCheck.properties(report)["shown_differences"] as? [String], [])
        XCTAssertEqual(DataCoreImportCheck.properties(report)["shown_difference_total"] as? Int, 0)
        report.shownDifferences = [Difference(surface: 2, kind: 1, count: 3), Difference(surface: 1, kind: 4, count: 1)]
        XCTAssertEqual(DataCoreImportCheck.properties(report)["shown_differences"] as? [String], ["1:4:1", "2:1:3"])
        XCTAssertEqual(DataCoreImportCheck.properties(report)["shown_difference_total"] as? Int, 4)
    }
}
