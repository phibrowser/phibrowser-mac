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
            (.stopped, .stopped), (.deviceKeyUnavailable, .deviceKeyUnavailable),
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

    /// The pane's offer of the cleanup actions (the coordinator's rulings of
    /// 2026-12-03 for imported accounts, after the core's M6-4 fix): Remove
    /// and Reset while sync is on, at a missing key, and while sync is off on
    /// a Mac that the account's list shows as this Mac and active; not at
    /// "needs join", where the setup row's join is the way; Set Up Again only
    /// while sync is on. The missing key's detail names the way out.
    func testTheCleanupActionsAreOfferedWhereTheCoreFinishesThem() {
        func device(this: Bool, _ status: Phi_Host_V1_AccountDeviceStatus) -> Phi_Host_V1_AccountDevice {
            var device = Phi_Host_V1_AccountDevice()
            device.thisDevice = this
            device.status = status
            return device
        }
        let registered = [device(this: false, .active), device(this: true, .active)]
        for state in DataCoreSyncState.allCases {
            let offered = DataCoreCleanupOffer.removeAndReset(state: state, devices: nil)
            XCTAssertEqual(offered, [.ready, .deviceKeyMissing].contains(state), "\(state)")
            XCTAssertEqual(DataCoreCleanupOffer.removeAndReset(state: state, devices: registered),
                           [.ready, .deviceKeyMissing, .notStarted].contains(state), "\(state)")
            XCTAssertEqual(DataCoreCleanupOffer.setUpAgain(state: state), state == .ready, "\(state)")
        }
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: .needsJoin, devices: registered))
        XCTAssertTrue(DataCoreCleanupOffer.removeAndReset(state: .notStarted, devices: registered))
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: .notStarted, devices: []))
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: .notStarted,
                                                           devices: [device(this: true, .revoked)]))
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: .notStarted,
                                                           devices: [device(this: false, .active)]))
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: .waiting, devices: registered))
        XCTAssertEqual(DataCoreSyncState.deviceKeyMissing.detail,
                       "Nothing is synced. Remove this Mac or reset sync, then set it up again.")
        XCTAssertEqual(DataCoreSyncState.stopped.detail, "Nothing is synced until this Mac is set up again.")
    }

    /// A Keychain that cannot be read now (core ABI 1.67) is its own state:
    /// it says so and offers Try Again (a new unlock), never the missing
    /// key's words or its way out (Remove, Reset, a setup), because whether
    /// this Mac's key is gone is not known.
    func testAnUnreadableKeychainOffersTryAgainAndNoCleanupOrSetup() {
        let state = DataCoreSyncState.deviceKeyUnavailable
        XCTAssertEqual(state.title, "Phi can’t read this Mac’s sync key right now")
        XCTAssertEqual(state.detail, "Unlock your keychain and try again.")
        XCTAssertNotEqual(state.title, DataCoreSyncState.deviceKeyMissing.title)
        XCTAssertFalse(state.title.localizedCaseInsensitiveContains("missing"), state.title)
        XCTAssertFalse(state.detail.localizedCaseInsensitiveContains("remove"), state.detail)
        XCTAssertFalse(state.detail.localizedCaseInsensitiveContains("reset"), state.detail)
        for other in DataCoreSyncState.allCases {
            XCTAssertEqual(other.offersUnlockRetry, other == .deviceKeyUnavailable, "\(other)")
        }
        var thisMac = Phi_Host_V1_AccountDevice()
        thisMac.thisDevice = true
        thisMac.status = .active
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: state, devices: nil))
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: state, devices: [thisMac]))
        XCTAssertFalse(DataCoreCleanupOffer.setUpAgain(state: state))
        // The store stays paired: a deletion still reaches the other devices.
        XCTAssertEqual(DataCoreLaunchAnalytics.paired(state), true)
    }
}
