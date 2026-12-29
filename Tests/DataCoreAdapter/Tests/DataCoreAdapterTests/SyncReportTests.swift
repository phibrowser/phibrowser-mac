// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Step A7a: the pane's lines for the core's reduced sync report.
final class SyncReportTests: XCTestCase {
    private func report(_ fill: (inout Phi_Host_V1_SyncReport) -> Void) -> Phi_Host_V1_SyncReport {
        var report = Phi_Host_V1_SyncReport()
        report.problem = .none
        fill(&report)
        return report
    }

    private func lines(_ report: Phi_Host_V1_SyncReport) -> DataCoreSyncReportLines {
        DataCoreSyncReportLines.make(report) { "T\(Int($0.timeIntervalSince1970))" }
    }

    func testBeforeTheFirstSuccessOfThisLaunchNoTimeIsClaimed() {
        let first = lines(report { _ in })
        XCTAssertNil(first.status)
        XCTAssertNil(first.problem)
        XCTAssertTrue(first.lastSuccess.contains("since Phi started"), first.lastSuccess)
        XCTAssertEqual(lines(report { $0.roundRunning = true }).status, "Syncing…")
        let done = lines(report { $0.lastSuccessMs = 1_700_000_000_000 })
        XCTAssertEqual(done.status, "Up to date")
        XCTAssertEqual(done.lastSuccess, "Last successful sync on this Mac: T1700000000")
        XCTAssertEqual(lines(report { $0.lastSuccessMs = 1_700_000_000_000; $0.roundRunning = true }).status, "Syncing…")
    }

    func testEachProblemHasItsMessageAndTheUnnamedOneItsCount() {
        let categories: [Phi_Host_V1_SyncProblem] = [.offline, .serviceError, .notSignedIn, .deviceRemoved,
                                                      .deviceKeyMissing, .resetRequired, .unnamedFailure,
                                                      .deviceKeyUnavailable]
        var messages: Set<String> = []
        for problem in categories {
            let shown = lines(report { $0.problem = problem; $0.failedRounds = 4; $0.lastSuccessMs = 1 })
            let message = try? XCTUnwrap(shown.problem, "\(problem)")
            XCTAssertNil(shown.status, "\(problem): a problem is not up to date")
            if let message { messages.insert(message) }
        }
        XCTAssertEqual(messages.count, categories.count)
        XCTAssertTrue(lines(report { $0.problem = .unnamedFailure; $0.failedRounds = 4 }).problem?.contains("4") == true)
        // The count is of rounds in a row: none and one are no row.
        for (count, text) in [(UInt32(0), nil), (1, "The last attempt didn’t finish. Phi tries again by itself.")] {
            let shown = lines(report { $0.problem = .unnamedFailure; $0.failedRounds = count; $0.lastSuccessMs = 1 })
            XCTAssertEqual(shown.problem, text)
            XCTAssertNil(shown.status, "a problem is not up to date")
        }
        XCTAssertNil(lines(report { $0.problem = .none }).problem)
        XCTAssertTrue(lines(report { $0.problem = .deviceRemoved; $0.setupRequired = true }).setupRequired)
        XCTAssertFalse(lines(report { $0.problem = .offline }).setupRequired)
        // A Keychain that cannot be read now (ABI 1.67) is not a missing key:
        // the status line's words, never the missing key's.
        XCTAssertEqual(lines(report { $0.problem = .deviceKeyUnavailable }).problem,
                       DataCoreSyncState.deviceKeyUnavailable.title)
        XCTAssertNotEqual(lines(report { $0.problem = .deviceKeyUnavailable }).problem,
                          lines(report { $0.problem = .deviceKeyMissing }).problem)
    }

    func testAClosedMountTakesItsReportWithIt() {
        let feed = DataCoreSyncReportFeed()
        feed.begin(mount: 1)
        feed.take(report { $0.roundRunning = true }, mount: 1)
        XCTAssertEqual(feed.report?.roundRunning, true)
        feed.take(report { $0.problem = .offline }, mount: 2)
        XCTAssertEqual(feed.report?.problem, Phi_Host_V1_SyncProblem.none)
        feed.end()
        XCTAssertNil(feed.report)
        feed.take(report { $0.problem = .offline }, mount: 1)
        XCTAssertNil(feed.report)
    }

    /// 2026-12-01: the log gets one line when a round starts and one when it
    /// ends, however many reports come in between.
    func testTheRoundLogWritesTheStartAndTheEndOfARoundOnce() {
        let lines = TimingLines()
        let log = DataCoreRoundLog { lines.add($0) }
        log.take(report { _ in })
        XCTAssertEqual(lines.all, [])
        log.take(report { $0.roundRunning = true })
        log.take(report { $0.roundRunning = true; $0.failedRounds = 1 })
        XCTAssertEqual(lines.all, ["sync round started"])
        log.take(report { $0.problem = .offline; $0.failedRounds = 2 })
        log.take(report { $0.problem = .offline; $0.failedRounds = 2 })
        XCTAssertEqual(lines.all.count, 2)
        XCTAssertTrue(lines.all[1].hasPrefix("sync round ended after "), lines.all[1])
        XCTAssertTrue(lines.all[1].hasSuffix(" ms (problem offline, failed rounds 2)"), lines.all[1])
    }

    /// The store problem that the Sync pane shows: the latest attempt's
    /// outcome stands, a mounted store clears it, and the outcome of an
    /// earlier attempt that comes late changes nothing.
    func testTheStoreProblemIsTheLatestAttemptsAndAMountClearsIt() {
        let feed = DataCoreStoreProblemFeed()
        let seen = TimingLines()
        let observation = feed.observe { seen.add($0.map { "\($0)" } ?? "none") }
        XCTAssertNil(feed.problem)
        let first = feed.begin()
        feed.set(.mountFailed, attempt: first)
        XCTAssertEqual(feed.problem, .mountFailed)
        let second = feed.begin()
        // The first attempt reports again, late: nothing changes.
        feed.set(.refused, attempt: first)
        XCTAssertEqual(feed.problem, .mountFailed)
        feed.set(nil, attempt: second)
        XCTAssertNil(feed.problem)
        feed.set(nil, attempt: second)
        let third = feed.begin()
        feed.set(.refused, attempt: third)
        XCTAssertEqual(seen.all, ["none", "mountFailed", "none", "refused"])
        observation.cancel()
        feed.set(.runtimeEnded, attempt: third)
        XCTAssertEqual(seen.all.count, 4)
        for problem in [DataCoreStoreProblem.refused, .mountFailed, .runtimeEnded] {
            XCTAssertFalse(problem.message.isEmpty)
        }
    }

    /// The window's alert about the store follows the problem: the note of a
    /// running import closes when the import ends, in a store that is in use
    /// or in a failure, which is then told; a failure's alert closes when the
    /// store opens and stays once a run otherwise.
    func testTheStoreAlertClosesWhenItsProblemNoLongerHolds() {
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .importing, current: .importing), .keep)
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .importing, current: nil), .close(tellNext: true))
        for failure in [DataCoreStoreProblem.importFailed, .importNeedsRepair, .importWaitsForSync, .refused] {
            XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .importing, current: failure), .close(tellNext: true))
        }
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .mountFailed, current: .mountFailed), .keep)
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .mountFailed, current: nil), .close(tellNext: false))
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .runtimeEnded, current: .mountFailed),
                       .close(tellNext: false))
    }

    /// The import's sequence as the feed gives it (a device run, 2026-12-25):
    /// the import sets `importing` under its attempt, and the activation's
    /// mount clears it under the next one. The alert's rule sees the end.
    func testAnImportThatActivatesEndsItsNoteInTheFeed() {
        let feed = DataCoreStoreProblemFeed()
        let seen = TimingLines()
        let observation = feed.observe { seen.add($0.map { "\($0)" } ?? "none") }
        let importing = feed.begin()
        feed.set(.importing, attempt: importing)
        let mount = feed.begin()
        feed.set(nil, attempt: mount)
        XCTAssertEqual(seen.all, ["none", "importing", "none"])
        XCTAssertEqual(DataCoreStoreAlertChange.of(shown: .importing, current: feed.problem), .close(tellNext: true))
        observation.cancel()
    }
}
