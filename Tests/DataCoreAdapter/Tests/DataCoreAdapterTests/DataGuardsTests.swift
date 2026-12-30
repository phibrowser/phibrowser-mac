// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import XCTest
@testable import DataCoreAdapter

/// Step G: the pure decisions of the data folder guards.
final class DataGuardsTests: XCTestCase {
    func testTheBranchRestoresNoTimeMachineBackup() {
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
}
