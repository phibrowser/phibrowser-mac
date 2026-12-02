// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import XCTest
@testable import DataCoreAdapter

/// Step G: the pure decisions of the data folder guards.
final class DataGuardsTests: XCTestCase {
    func testTheBranchBacksUpNoBrowserDataImportsNothingAndRestoresNoBackup() {
        XCTAssertFalse(DataCoreDataGuards.backsUpBrowserData)
        XCTAssertFalse(DataCoreDataGuards.importsUserData)
        XCTAssertFalse(DataCoreDataGuards.restoresTimeMachineBackups)
        XCTAssertEqual(DataCoreDataGuards.closeBeforeClearing, .seconds(5))
    }

    /// Step T: a process that hosts XCTest never gets the real data folder
    /// for the core: every account directory and the native Profile record
    /// are under the process's temporary root.
    func testATestProcessKeepsTheCoreOutOfTheRealDataFolder() {
        XCTAssertTrue(DataCoreTestIsolation.isHostingTests)
        let real = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Phi/users/acct", isDirectory: true)
        let used = DataCoreTestIsolation.accountDirectory(real, accountID: "acct")
        XCTAssertTrue(used.path.hasPrefix(DataCoreTestIsolation.root.path), used.path)
        XCTAssertTrue(used.path.hasSuffix("/users/acct"), used.path)
        XCTAssertTrue(DataCoreTestIsolation.root.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertEqual(DataCoreTestIsolation.userDataDirectory(real.deletingLastPathComponent()),
                       DataCoreTestIsolation.root)
    }

    func testTheGuestRecoveryNeverWritesAnAccountThatTheCoreClaimed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guards-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A directory that only the legacy store wrote.
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("localDB"),
                                                withIntermediateDirectories: true)
        XCTAssertTrue(DataCoreDataGuards.guestRecoveryMayWriteTarget(accountDirectory: directory))
        // The admission's claim, as a first mount writes it.
        let owner = DataCoreMountOwner(accountID: "auth0|someone", accountBackend: "staging")
        let fresh = directory.appendingPathComponent("fresh", isDirectory: true)
        _ = try DataCoreAdmission.request(owner: owner, accountDirectory: fresh)
        XCTAssertFalse(DataCoreDataGuards.guestRecoveryMayWriteTarget(accountDirectory: fresh))
    }

    /// The deferred legacy guest import never runs while the account's
    /// legacy store is the shell, which it always is on this branch, whether
    /// or not the core has claimed the directory; it would run only for a
    /// store elsewhere (the account's own `localDB`), which this branch never
    /// opens. The guard reads and writes nothing.
    func testTheDeferredLegacyGuestImportNeverRunsWhileTheLegacyStoreIsTheShell() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-guards-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = DataCoreAdmission.legacyShellDirectory(in: directory)
        XCTAssertFalse(DataCoreDataGuards.legacyGuestImportMayRun(localStoreDirectory: shell,
                                                                  accountDirectory: directory))
        XCTAssertFalse(DataCoreDataGuards.legacyGuestImportMayRun(
            localStoreDirectory: URL(fileURLWithPath: shell.path + "/"), accountDirectory: directory))
        XCTAssertTrue(DataCoreDataGuards.legacyGuestImportMayRun(
            localStoreDirectory: directory.appendingPathComponent("localDB"), accountDirectory: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the guard creates nothing")
    }
}
