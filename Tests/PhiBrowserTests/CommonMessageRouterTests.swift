// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

final class CommonMessageRouterTests: XCTestCase {
    private let tokenIdentity = User(
        name: "Token Name",
        email: "token@example.com",
        picture: "https://api.example.com/api/avatar/7",
        sub: "auth0|user-1"
    )

    func testCoreProfileWinsOverTokenIdentity() {
        let profile = Profile(
            id: 7,
            auth0_id: "auth0|user-1",
            email: "core@example.com",
            name: "Core Name",
            picture: "https://api.example.com/api/avatar/9f3c2a7e-6b1d-4e8a-a5c4-1d2e3f4a5b6c",
            last_login: "",
            created_at: ""
        )

        let payload = CommonMessageRouter.auth0ProfilePayload(
            coreProfile: profile,
            tokenIdentity: tokenIdentity
        )

        XCTAssertEqual(payload, [
            "name": "Core Name",
            "email": "core@example.com",
            "picture": "https://api.example.com/api/avatar/9f3c2a7e-6b1d-4e8a-a5c4-1d2e3f4a5b6c"
        ])
    }

    /// The ID token keeps the avatar URL Auth0 stored at the last upload,
    /// which Core may no longer serve, so it must never reach the caller.
    func testTokenIdentityNeverSuppliesPicture() {
        let payload = CommonMessageRouter.auth0ProfilePayload(
            coreProfile: nil,
            tokenIdentity: tokenIdentity
        )

        XCTAssertEqual(payload, [
            "name": "Token Name",
            "email": "token@example.com",
            "picture": ""
        ])
    }

    func testNoIdentityYieldsNoPayload() {
        XCTAssertNil(CommonMessageRouter.auth0ProfilePayload(
            coreProfile: nil,
            tokenIdentity: nil
        ))
    }
}
