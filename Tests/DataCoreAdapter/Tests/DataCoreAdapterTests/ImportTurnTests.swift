// Copyright 2026 Phinomenon Inc.
import XCTest

@testable import DataCoreAdapter

/// Which import of an account's legacy data may act on the account's state
/// (`DataCoreImportTurn`, docs/phi-data-core.md, "The import of legacy data").
final class ImportTurnTests: XCTestCase {
    /// One at a time, and one that a close stopped no longer.
    func testOnlyTheLatestImportActs() throws {
        var turn = DataCoreImportTurn()
        let first = try XCTUnwrap(turn.begin())
        XCTAssertNil(turn.begin(), "one import at a time")
        XCTAssertTrue(turn.end(first))
        let second = try XCTUnwrap(turn.begin(), "an import that ended may be tried again")
        turn.stop()
        XCTAssertFalse(turn.runs)
        let third = try XCTUnwrap(turn.begin(), "after a close the next bind imports again")
        XCTAssertFalse(turn.end(second), "the stopped import changes nothing")
        XCTAssertTrue(turn.runs)
        XCTAssertTrue(turn.end(third))
        XCTAssertFalse(turn.end(third))
    }
}
