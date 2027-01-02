// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

/// Decisions made once SpaceManager's windowless restore gate has settled.
final class PersistentAgentRebindTests: XCTestCase {
    private let storeId = UUID()

    @MainActor
    private func space(id: String = "id", task: String = "saved", profile: String = "profile",
                       color: String? = nil, store: UUID? = nil) -> Space {
        Space(spaceId: id, profileId: profile, name: task,
              colorHex: color ?? AgentSpaceManager.persistentSpaceColorHex,
              iconName: AgentSpaceManager.spaceIconName, sortOrder: 0, storeIdentifier: store ?? storeId)
    }

    @MainActor
    private func route(_ spaces: [Space], claimed: Bool = false, allowed: Bool = true,
                       hasSlot: Bool = true, restore: Bool = true) -> AgentSpaceManager.PersistentRebindRoute {
        AgentSpaceManager.persistentRebindRoute(
            survivor: space(), taskId: "saved", profileId: "profile", spaces: spaces,
            claimed: claimed, profileAllowed: allowed, hasSlot: hasSlot, restoreEnabled: restore)
    }

    @MainActor
    func testWindowlessReopensOnlyWithReplayDisabled() {
        XCTAssertEqual(route([space()], hasSlot: false, restore: false), .reopen)
        XCTAssertEqual(route([space()], hasSlot: false, restore: true), .refuse)
    }

    @MainActor
    func testLiveOrRestoredSlotUsesExistingControllerChecks() {
        XCTAssertEqual(route([space()], restore: false), .rebind)
        XCTAssertEqual(route([space()], restore: true), .rebind)
    }

    @MainActor
    func testConcurrentClaimOrRevokedPermissionRefusesEvenWhenWindowless() {
        for hasSlot in [false, true] {
            XCTAssertEqual(route([space()], claimed: true, hasSlot: hasSlot, restore: false), .refuse)
            XCTAssertEqual(route([space()], allowed: false, hasSlot: hasSlot, restore: false), .refuse)
        }
    }

    @MainActor
    func testDeletedRenamedReprofiledReplacedOrConvertedSpaceIsNeverRebound() {
        XCTAssertEqual(route([]), .refuse)
        XCTAssertEqual(route([space(id: "different")]), .refuse)
        XCTAssertEqual(route([space(task: "different")]), .refuse)
        XCTAssertEqual(route([space(profile: "different")]), .refuse)
        XCTAssertEqual(route([space(store: UUID())]), .refuse)
        XCTAssertEqual(route([space(color: "#000000")]), .refuse)
    }
}
