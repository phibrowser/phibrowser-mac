// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Step M8: what the app says about held input (core ABI 1.47).
final class HeldInputTests: XCTestCase {
    private func inbound(_ reason: Phi_Host_V1_InboundHold, _ count: UInt64,
                         family: Phi_Host_V1_Family? = nil) -> Phi_Host_V1_InboundHeldCount {
        var entry = Phi_Host_V1_InboundHeldCount()
        if let family { entry.family = family }
        entry.reason = reason
        entry.count = count
        return entry
    }

    private func outbound(_ reason: Phi_Host_V1_OutboundHold, _ count: UInt64,
                          family: Phi_Host_V1_Family) -> Phi_Host_V1_OutboundHeldCount {
        var entry = Phi_Host_V1_OutboundHeldCount()
        entry.family = family
        entry.reason = reason
        entry.count = count
        return entry
    }

    /// The summary sums a reason over the families, keeps every reason
    /// apart, and gives the pane's line and the report's members.
    func testTheSummarySumsAReasonOverTheFamiliesAndNamesEveryReason() {
        var held = Phi_Host_V1_HeldInput()
        held.inbound = [inbound(.unreadable, 2), inbound(.awaitingLanding, 3, family: .bookmarks),
                        inbound(.awaitingLanding, 4, family: .pins), inbound(.pinRepair, 1, family: .pins)]
        held.outbound = [outbound(.rejected, 5, family: .rules), outbound(.editWaiting, 1, family: .spaces),
                         outbound(.rejected, 2, family: .bookmarks)]
        held.pinInputUnclassified = true
        let summary = DataCoreHeldInputSummary.make(held)
        XCTAssertEqual(summary.inbound, ["unreadable": 2, "awaitingLanding": 7, "pinRepair": 1])
        XCTAssertEqual(summary.outbound, ["rejected": 7, "editWaiting": 1])
        XCTAssertEqual(summary.inboundTotal, 10)
        XCTAssertEqual(summary.outboundTotal, 8)
        XCTAssertEqual(summary.line, "Waiting to sync: 10 from your account, 8 from this Mac")
        XCTAssertEqual(summary.feedbackMetadata, [
            "sync_held_inbound": "awaitingLanding=7,pinRepair=1,unreadable=2",
            "sync_held_outbound": "editWaiting=1,rejected=7",
            "sync_held_pin_unclassified": "true",
        ])
    }

    /// A store that holds nothing has no line, and its report says so.
    func testAStoreThatHoldsNothingHasNoLine() {
        let summary = DataCoreHeldInputSummary.make(Phi_Host_V1_HeldInput())
        XCTAssertNil(summary.line)
        XCTAssertEqual(summary.feedbackMetadata, [
            "sync_held_inbound": "none", "sync_held_outbound": "none", "sync_held_pin_unclassified": "false",
        ])
    }

    /// Every reason of the schema has its own name, so no count stands
    /// under another reason, and a reason of a later core keeps its number.
    func testEveryReasonHasItsOwnName() {
        let inboundNames = Phi_Host_V1_InboundHold.allCases.map(DataCoreHeldInputSummary.name)
        XCTAssertEqual(Set(inboundNames).count, Phi_Host_V1_InboundHold.allCases.count)
        let outboundNames = Phi_Host_V1_OutboundHold.allCases.map(DataCoreHeldInputSummary.name)
        XCTAssertEqual(Set(outboundNames).count, Phi_Host_V1_OutboundHold.allCases.count)
        XCTAssertEqual(DataCoreHeldInputSummary.name(Phi_Host_V1_InboundHold.UNRECOGNIZED(99)), "unrecognized(99)")
        XCTAssertEqual(DataCoreHeldInputSummary.name(Phi_Host_V1_OutboundHold.UNRECOGNIZED(98)), "unrecognized(98)")
    }

    /// On a real session of a store that never synced the read answers and
    /// the summary is empty; the cache keeps the latest summary and forgets
    /// it with the mount.
    func testARealStoreThatNeverSyncedHoldsNothing() async throws {
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey())
        let held = try await device.session.readHeldInput()
        let summary = DataCoreHeldInputSummary.make(held)
        XCTAssertEqual(summary, DataCoreHeldInputSummary())
        let cache = DataCoreHeldInputCache()
        XCTAssertNil(cache.summary)
        cache.set(summary)
        XCTAssertEqual(cache.summary, summary)
        cache.set(nil)
        XCTAssertNil(cache.summary)
        await device.close()
    }
}
