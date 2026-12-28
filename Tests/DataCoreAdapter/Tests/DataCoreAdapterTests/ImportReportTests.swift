// Copyright 2026 Phinomenon Inc.
import Foundation
import PhiDataCore
import XCTest

@testable import DataCoreAdapter

/// The event that reports an import attempt (docs/analytics.md, "Data core
/// import"): how the driver's result becomes the event's properties, and that
/// nothing but numbers and closed names is among them. `LegacyImportTests`
/// has the runs that fill the report.
final class ImportReportTests: XCTestCase {
    private static let core = Phi_Host_V1_CoreInfo.with {
        $0.coreVersion = "0.8.0"
        $0.abiMajor = 1
        $0.abiMinor = 71
    }

    private func properties(_ report: DataCoreImportReport, isGuest: Bool = false) -> NSDictionary {
        report.properties(isGuest: isGuest, core: Self.core) as NSDictionary
    }

    func testACompletedImport() {
        var report = DataCoreImportReport()
        report.outcome = .completed
        report.step = .claim
        report.seconds = 12.3456
        report.storeFormat = 15
        report.sourceBytes = 3 << 20
        report.otherSyncEntries = 2
        report.hasSyncState = true
        report.rows = [.macProfile: 1, .macSpace: 2, .macTab: 40, .macURLRule: 3, .macDataSettings: 1, .filePart: 4,
                       .default: 5]
        report.outOfScopeRows = ["TabArchiveModel": 6, "TabArchivePreferenceModel": 1, "TabArchiveActivityModel": 7]
        report.refusalDetails = []
        report.dispositions = [.with { $0.reason = .init(rawValue: 9)!; $0.record = .init(rawValue: 7)!
                                       $0.action = .init(rawValue: 1)!; $0.count = 2 }]
        report.shownDifferences = [.with { $0.surface = .bookmark; $0.kind = .missing; $0.count = 3 },
                                   .with { $0.surface = .space; $0.kind = .missing; $0.count = 1 }]
        XCTAssertEqual(properties(report), [
            "outcome": "completed", "report_version": 1, "core_version": "0.8.0", "core_abi": "1.71",
            "is_guest": false, "resumed": false, "interrupted_runs": 0, "duration_seconds": 12.3,
            "store_format": 15, "store_size_bucket": "1mb_10mb", "other_sync_entries": 2, "has_sync_state": true,
            "rows_profile": 1, "rows_space": 2, "rows_tab": 40, "rows_url_rule": 3, "rows_data_settings": 1,
            "rows_file_part": 4, "rows_default": 5,
            "rows_tab_archive": 6, "rows_tab_archive_preference": 1, "rows_tab_archive_activity": 7,
            "refusal_details": [String](), "refusal_details_truncated": false,
            "dispositions": ["9:7:1:2"], "dispositions_truncated": false,
            "shown_differences": ["1:1:1", "2:1:3"], "shown_difference_total": 4,
        ])
    }

    func testARefusedImportCountsByClassAndNamesTheRules() {
        var report = DataCoreImportReport()
        report.outcome = .refused
        report.step = .build
        report.refusals = [.with { $0.class = .danglingReference; $0.count = 2 },
                           .with { $0.class = .unplaced; $0.count = 5 },
                           .with { $0.class = .UNRECOGNIZED(77); $0.count = 1 }]
        // Equal pairs are added, the order is the numbers', and a value that
        // this build does not know keeps its number.
        report.refusalDetails = [
            .with { $0.reason = .UNRECOGNIZED(4321); $0.record = .init(rawValue: 8)!; $0.count = 1 },
            .with { $0.reason = .init(rawValue: 9)!; $0.record = .init(rawValue: 8)!; $0.count = 1 },
            .with { $0.reason = .init(rawValue: 9)!; $0.record = .init(rawValue: 7)!; $0.count = 1 },
            .with { $0.reason = .init(rawValue: 9)!; $0.record = .init(rawValue: 7)!; $0.count = 2 },
        ]
        report.interruptedRuns = 1
        report.resumed = true
        XCTAssertEqual(properties(report, isGuest: true), [
            "outcome": "refused", "report_version": 1, "core_version": "0.8.0", "core_abi": "1.71",
            "is_guest": true, "resumed": true, "interrupted_runs": 1, "last_step": "build",
            "refusal_dangling_reference": 2, "refusal_unplaced": 5, "refusal_code_77": 1, "refusal_total": 8,
            "refusal_details": ["9:7:3", "9:8:1", "4321:8:1"], "refusal_details_truncated": false,
        ])
    }

    func testAtMostSixtyFourEntriesAreKeptAndTheCutIsFlagged() {
        for (count, truncated) in [(64, false), (65, true)] {
            var report = DataCoreImportReport()
            report.outcome = .refused
            report.refusalDetails = (1...count).map { reason in
                .with { $0.reason = .UNRECOGNIZED(1000 + reason); $0.record = .init(rawValue: 1)!; $0.count = 1 }
            }
            report.dispositions = (1...count).map { reason in
                .with { $0.reason = .UNRECOGNIZED(1000 + reason); $0.count = 1 }
            }
            let properties = report.properties(isGuest: false, core: nil)
            XCTAssertEqual((properties["refusal_details"] as? [String])?.count, 64)
            XCTAssertEqual((properties["refusal_details"] as? [String])?.last, "1064:1:1")
            XCTAssertEqual(properties["refusal_details_truncated"] as? Bool, truncated)
            XCTAssertEqual((properties["dispositions"] as? [String])?.count, 64)
            XCTAssertEqual(properties["dispositions_truncated"] as? Bool, truncated)
            XCTAssertEqual(properties["core_version"] as? String, "unknown")
        }
    }

    /// Each other way to end: the step it reached, and what the core or the
    /// system said as a closed name and a number.
    func testTheOtherOutcomes() {
        var report = DataCoreImportReport()
        report.outcome = .failed
        report.step = .export
        report.fail("host_error", CocoaError(.fileWriteOutOfSpace,
                                             userInfo: [NSFilePathErrorKey: "/Users/someone/secret.sqlite"]))
        var found = report.properties(isGuest: false, core: Self.core)
        XCTAssertEqual(found["outcome"] as? String, "failed")
        XCTAssertEqual(found["last_step"] as? String, "export")
        XCTAssertEqual(found["failure"] as? String, "host_error")
        XCTAssertEqual(found["error_domain"] as? String, "NSCocoaErrorDomain")
        XCTAssertEqual(found["error_code"] as? Int, 640)
        XCTAssertFalse("\(found)".contains("secret"), "\(found)")

        report = DataCoreImportReport()
        report.step = .verify
        report.fail("verification_failed")
        report.mismatches = ["TabDataModel.title": 2, "SpaceModel.row": 1]
        found = report.properties(isGuest: false, core: Self.core)
        XCTAssertEqual(found["mismatch_total"] as? Int, 3)
        XCTAssertEqual(found["mismatch_fields"] as? [String], ["SpaceModel.row", "TabDataModel.title"])

        report = DataCoreImportReport()
        report.step = .manifest
        report.fail("invalid_export")
        report.exportProblem = .unlistedDefault
        found = report.properties(isGuest: false, core: Self.core)
        XCTAssertEqual(found["export_problem"] as? String, "unlisted_default")

        report = DataCoreImportReport()
        report.outcome = .notMountable
        report.mountRefusal = .invalidData
        found = report.properties(isGuest: false, core: Self.core)
        XCTAssertEqual(found["outcome"] as? String, "not_mountable")
        XCTAssertEqual(found["mount_refusal"] as? String, "invalid_data")

        report = DataCoreImportReport()
        report.outcome = .sourceUnreadable
        report.sourceProblem = "two_stores"
        found = report.properties(isGuest: false, core: Self.core)
        XCTAssertEqual(found["outcome"] as? String, "source_unreadable")
        XCTAssertEqual(found["source_problem"] as? String, "two_stores")
    }

    /// One end of one source is news once for each build.
    func testTheMemoryIsOfOneBuildAndOneSource() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("import-report-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var memory = DataCoreImportReportMemory.read(at: url, appBuild: "1", source: "a")
        XCTAssertTrue(memory.isNews("failed:export:host_error"))
        XCTAssertFalse(memory.isNews("failed:export:host_error"))
        XCTAssertTrue(memory.isNews("failed:verify:verification_failed"))
        memory.running = "build"
        memory.write(to: url)
        XCTAssertEqual(DataCoreImportReportMemory.read(at: url, appBuild: "1", source: "a"), memory)
        for (build, source) in [("2", "a"), ("1", "b")] {
            XCTAssertEqual(DataCoreImportReportMemory.read(at: url, appBuild: build, source: source),
                           DataCoreImportReportMemory(appBuild: build, source: source))
        }
    }
}
