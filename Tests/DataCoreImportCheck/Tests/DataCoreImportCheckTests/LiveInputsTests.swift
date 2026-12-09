// Copyright 2026 Phinomenon Inc.
import Foundation
import XCTest

@testable import DataCoreImportCheck

/// The decisions of the app's live environment (`DataCoreImportCheckLiveInputs`),
/// which the other suites inject. The first run on a device
/// found two of them wrong: "no journal" read as a pending guest migration,
/// and the free space was the opportunistic capacity (50 MB on a volume with
/// 12.3 GB free).
final class LiveInputsTests: XCTestCase {
    private struct Unreadable: Error {}
    private struct Journal {}

    func testOnlyAJournalOrAnUnreadableOneIsAPendingGuestMigration() {
        XCTAssertFalse(DataCoreImportCheckLiveInputs.guestMigrationPending { () throws -> Journal? in nil },
                       "no journal: nothing is pending")
        XCTAssertTrue(DataCoreImportCheckLiveInputs.guestMigrationPending { () throws -> Journal? in Journal() },
                      "a journal is pending")
        XCTAssertTrue(DataCoreImportCheckLiveInputs.guestMigrationPending { () throws -> Journal? in throw Unreadable() },
                      "an unreadable journal counts as pending")
    }

    /// The Canary build runs the check without asking the flag; a release
    /// build follows the flag.
    func testOnlyAReleaseBuildAsksTheRemoteFlag() {
        var asked = 0
        XCTAssertTrue(DataCoreImportCheckLiveInputs.enabled(needsRemoteSwitch: false) { asked += 1; return false })
        XCTAssertEqual(asked, 0, "the Canary build never asks the flag")
        XCTAssertFalse(DataCoreImportCheckLiveInputs.enabled(needsRemoteSwitch: true) { asked += 1; return false })
        XCTAssertTrue(DataCoreImportCheckLiveInputs.enabled(needsRemoteSwitch: true) { asked += 1; return true })
        XCTAssertEqual(asked, 2)
    }

    /// The volume's free space as `statfs` reports it to an ordinary process.
    private func statfsAvailable(_ url: URL) throws -> Int64 {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { throw Unreadable() }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    func testTheFreeSpaceIsTheVolumesAvailableCapacity() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-import-check-capacity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tolerance: Int64 = 512 << 20
        let free = try XCTUnwrap(DataCoreImportCheckLiveInputs.availableBytes(at: directory))
        let reference = try statfsAvailable(directory)
        XCTAssertLessThan(abs(free - reference), tolerance, "\(free) against statfs \(reference)")
        // A work root that does not exist yet is measured on its volume.
        let missing = directory.appendingPathComponent("not/yet/there", isDirectory: true)
        let measured = try XCTUnwrap(DataCoreImportCheckLiveInputs.availableBytes(at: missing))
        XCTAssertLessThan(abs(measured - reference), tolerance)
        // Not the opportunistic figure, where the volume makes the two differ.
        let opportunistic = try directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForOpportunisticUsageKey]).volumeAvailableCapacityForOpportunisticUsage
        if let opportunistic, abs(opportunistic - reference) > 2 * tolerance {
            XCTAssertGreaterThan(abs(free - opportunistic), tolerance)
        }
    }

    func testTheBackendFollowsTheSyncHost() {
        XCTAssertEqual(DataCoreImportCheckLiveInputs.backend(syncBaseURL: "https://sync.stag.phibrowser.com"), "staging")
        XCTAssertEqual(DataCoreImportCheckLiveInputs.backend(syncBaseURL: "https://sync.phibrowser.com"), "production")
        XCTAssertEqual(DataCoreImportCheckLiveInputs.backend(syncBaseURL: "https://sync.stag.phibrowser.com/"), "staging")
    }

    func testTheWorkRootIsInTheCachesDirectory() {
        XCTAssertEqual(
            DataCoreImportCheckLiveInputs.workRoot(cachesDirectory: "/Users/u/Library/Caches/com.phibrowser.canary.Mac").path,
            "/Users/u/Library/Caches/com.phibrowser.canary.Mac/data-core-import-check")
    }
}
