// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

final class SpaceManagerDefaultSpaceProfileBindingTests: XCTestCase {
    func testGuestUsesObservedChromiumProfile() {
        XCTAssertEqual(
            SpaceManager.profileIdForDefaultSpaceCreation(
                isGuest: true,
                isGuestAccountPromotionInProgress: false,
                isBoundToDefaultAccount: true,
                observedNormalWindowProfileId: "Profile 1"
            ),
            "Profile 1"
        )
    }

    func testGuestWaitsUntilAChromiumProfileIsObserved() {
        XCTAssertNil(
            SpaceManager.profileIdForDefaultSpaceCreation(
                isGuest: true,
                isGuestAccountPromotionInProgress: false,
                isBoundToDefaultAccount: true,
                observedNormalWindowProfileId: nil
            )
        )
    }

    func testGuestPromotionDoesNotCreateDefaultSpace() {
        XCTAssertNil(
            SpaceManager.profileIdForDefaultSpaceCreation(
                isGuest: true,
                isGuestAccountPromotionInProgress: true,
                isBoundToDefaultAccount: true,
                observedNormalWindowProfileId: "Profile 1"
            )
        )
    }

    func testGuestBindingDoesNotApplyToNonDefaultAccount() {
        XCTAssertNil(
            SpaceManager.profileIdForDefaultSpaceCreation(
                isGuest: true,
                isGuestAccountPromotionInProgress: false,
                isBoundToDefaultAccount: false,
                observedNormalWindowProfileId: "Profile 1"
            )
        )
    }

    func testSignedInAccessKeepsTheDefaultProfile() {
        XCTAssertEqual(
            SpaceManager.profileIdForDefaultSpaceCreation(
                isGuest: false,
                isGuestAccountPromotionInProgress: false,
                isBoundToDefaultAccount: false,
                observedNormalWindowProfileId: "Profile 1"
            ),
            LocalStore.defaultProfileId
        )
    }
}

@MainActor
final class LocalStoreDefaultSpaceProfileBindingTests: XCTestCase {
    /// The default Space of a new store belongs to the Profile that the app
    /// names as the owner of the first rows, and the store has exactly one
    /// (the core's `InitializeAccount`; the legacy `ensureDefaultSpace` is
    /// removed on this branch). Seeded and read through the core.
    func testTheFirstRowsGiveTheDefaultSpaceToTheOwnerProfile() async throws {
        let core = try await CoreBackedStore.make(profiles: [("Profile 1", "Work"),
                                                             (LocalStore.defaultProfileId, "Person 1")])
        let strip = try XCTUnwrap(core.core.readModel?.spaces)
        XCTAssertEqual(strip.defaultSpace, LocalStore.defaultSpaceId)
        let defaultSpaces = strip.spaces.filter { $0.id == LocalStore.defaultSpaceId }
        XCTAssertEqual(defaultSpaces.count, 1)
        XCTAssertEqual(defaultSpaces.first?.profile, "Profile 1")
        await core.close()
    }
}
