// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The bounded close at termination and the synced-deletion notice.
final class TerminationAndNoticeTests: XCTestCase {
    func testTheTerminationWaitEndsWhenTheClosesEndAndNoLaterThanItsBound() {
        let started = Date()
        XCTAssertTrue(DataCoreBlockingWait.wait(within: .seconds(5)) {
            try? await Task.sleep(for: .milliseconds(50))
        })
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        let bounded = Date()
        XCTAssertFalse(DataCoreBlockingWait.wait(within: .milliseconds(300)) {
            try? await Task.sleep(for: .seconds(30))
        })
        let waited = Date().timeIntervalSince(bounded)
        XCTAssertGreaterThanOrEqual(waited, 0.25)
        XCTAssertLessThan(waited, 5)
    }

    func testAMountIsClosedWithinTheTerminationWait() async throws {
        let store = try await TemporaryStore()
        let session = store.session
        let closed = DataCoreBlockingWait.wait(within: .seconds(5)) {
            _ = try? await session.close()
        }
        XCTAssertTrue(closed)
        // A closed session takes no work.
        do {
            _ = try await session.refresh(.profiles)
            XCTFail("a closed session answered")
        } catch {}
        try? FileManager.default.removeItem(at: store.directory)
    }

    /// Found in the final run of this step (a crash of the suite: "Task
    /// created in a session that has been invalidated"): the core can ask for
    /// the stream while the mount closes. An open after the transport's
    /// invalidation answers "no response" and creates no task.
    func testAStreamOpenedAfterTheTransportClosedAnswersNoResponse() async {
        let transport = DataCoreURLSessionStreams(configuration: FakeKeyService.configuration())
        transport.invalidate()
        let answered = expectation(description: "no response")
        var request = URLRequest(url: URL(string: "https://sync.invalid/stream")!)
        request.httpMethod = "GET"
        _ = transport.open(request) { event in
            if case .noResponse = event { answered.fulfill() }
        }
        await fulfillment(of: [answered], timeout: 5)
    }

    func testTheNoticeFollowsTheEnrollmentOfAStoreThatSyncs() {
        for state in DataCoreSyncState.allCases {
            let enrolled = [.unlocking, .resolving, .ready, .waiting, .notSignedIn, .deviceKeyMissing,
                            .deviceKeyUnavailable].contains(state)
            XCTAssertEqual(DataCoreDeletionNotice.reachesOtherDevices(state: state, syncs: true), enrolled, "\(state)")
            // The guest's store and the open-source build never sync.
            XCTAssertFalse(DataCoreDeletionNotice.reachesOtherDevices(state: state, syncs: false), "\(state)")
        }
    }

    /// A Profile's deletion reaches the other devices only for a Profile of
    /// the account: never for an agent Profile (device-only), one that is
    /// leaving the account, one not registered yet or one the store does not
    /// hold, as the dev line asked for the Profile's account identity.
    func testTheProfileNoticeNeedsAProfileOfTheAccount() {
        let synced = DataCoreProfileValue(id: "Profile 1", displayName: "Work", available: true, inAccount: true)
        XCTAssertTrue(DataCoreDeletionNotice.reachesOtherDevices(profile: synced, state: .ready, syncs: true))
        XCTAssertFalse(DataCoreDeletionNotice.reachesOtherDevices(profile: synced, state: .ready, syncs: false))
        XCTAssertFalse(DataCoreDeletionNotice.reachesOtherDevices(profile: synced, state: .notStarted, syncs: true))
        let agent = DataCoreProfileValue(id: "Profile 2", displayName: "Helper", available: true, deviceOnly: true)
        let unregistered = DataCoreProfileValue(id: "Profile 3", displayName: "New", available: true)
        let leaving = DataCoreProfileValue(id: "Profile 4", displayName: "Old", available: true, leavingAccount: true)
        var odd = synced
        odd.deviceOnly = true
        for profile in [agent, unregistered, leaving, odd, nil] {
            XCTAssertFalse(DataCoreDeletionNotice.reachesOtherDevices(profile: profile, state: .ready, syncs: true),
                           "\(String(describing: profile))")
        }
    }
}
