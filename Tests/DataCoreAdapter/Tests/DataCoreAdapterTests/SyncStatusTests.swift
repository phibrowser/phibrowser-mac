// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

private final class SeenStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [DataCoreSyncState] = []
    func add(_ state: DataCoreSyncState) { lock.withLock { states.append(state) } }
    var all: [DataCoreSyncState] { lock.withLock { states } }
}

/// Step A1: the core's sync status as the Sync pane shows it.
final class SyncStatusTests: XCTestCase {
    func testEachStatusOfTheCoreIsItsOwnStateAndNothingElseIsInvented() {
        let expected: [(Phi_Host_V1_SyncStatus?, DataCoreSyncState)] = [
            (nil, .notStarted), (.unspecified, .notStarted), (.UNRECOGNIZED(99), .notStarted),
            (.unlocking, .unlocking), (.resolving, .resolving), (.ready, .ready), (.waiting, .waiting),
            (.needsJoin, .needsJoin), (.notSignedIn, .notSignedIn), (.deviceKeyMissing, .deviceKeyMissing),
            (.stopped, .stopped),
        ]
        for (status, state) in expected {
            XCTAssertEqual(DataCoreSyncState(status), state, "\(String(describing: status))")
        }
        // Every state has its own status line, and none claims what the core
        // does not report (a last success, "up to date").
        let titles = DataCoreSyncState.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, DataCoreSyncState.allCases.count)
        for state in DataCoreSyncState.allCases {
            XCTAssertFalse(state.title.isEmpty)
            XCTAssertFalse(state.detail.isEmpty)
            XCTAssertFalse(state.title.localizedCaseInsensitiveContains("up to date"), state.title)
            XCTAssertFalse(state.detail.localizedCaseInsensitiveContains("last synced"), state.detail)
        }
    }

    func testTheFeedTakesTheStatusOfItsMountAndForgetsItWhenTheMountCloses() {
        let feed = DataCoreSyncStatusFeed()
        let seen = SeenStates()
        let observation = feed.observe { seen.add($0) }
        XCTAssertEqual(seen.all, [.notStarted])
        feed.begin(mount: 1)
        feed.take(.unlocking, mount: 1)
        feed.take(.ready, mount: 1)
        XCTAssertEqual(feed.state, .ready)
        // The same state again is no change.
        feed.take(.ready, mount: 1)
        feed.end()
        XCTAssertEqual(feed.state, .notStarted)
        // A late status of the closed mount, and one of an earlier mount
        // after a new one began, are not taken.
        feed.take(.waiting, mount: 1)
        XCTAssertEqual(feed.state, .notStarted)
        feed.begin(mount: 2)
        feed.take(.needsJoin, mount: 1)
        XCTAssertEqual(feed.state, .notStarted)
        feed.take(.needsJoin, mount: 2)
        XCTAssertEqual(feed.state, .needsJoin)
        XCTAssertEqual(seen.all, [.notStarted, .unlocking, .ready, .notStarted, .needsJoin])
        observation.cancel()
        feed.take(.ready, mount: 2)
        XCTAssertEqual(seen.all.count, 5)
    }

    /// A mount that nobody asked to unlock reports no status: the pane shows
    /// `notStarted`, as it does on this branch until step A4.
    func testAMountThatWasNotUnlockedHasNoStatus() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(store.session.syncStatus)
        XCTAssertEqual(DataCoreSyncState(store.session.syncStatus), .notStarted)
        await store.close()
    }
}
