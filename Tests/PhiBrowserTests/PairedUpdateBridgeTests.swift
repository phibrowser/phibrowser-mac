// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class PairedUpdateBridgeTests: XCTestCase {
    func testDelegateOnlyHoldsStagedPairedUpdates() throws {
        let bridge = try XCTUnwrap(ChromiumLauncher.sharedInstance().bridge)
        let delegate = try XCTUnwrap(bridge.delegate)
        XCTAssertTrue(delegate is PhiChromiumCoordinator)
        let selector = NSSelectorFromString("holdForPairedUpdate:")
        #if ATHENA_CANARY_TRIAL
        XCTAssertTrue(delegate.responds(to: selector))
        let app = try XCTUnwrap(AppController.shared)
        try XCTSkipUnless(app.pairedUpdate == .idle, "The host has a pending update")
        defer { app.pairedUpdate = .idle }
        for state in [PairedUpdateState.idle, .released] {
            app.pairedUpdate = state
            XCTAssertEqual(delegate.hold?(forPairedUpdate: { _ in
                XCTFail("An unheld quit has no pending reply")
            }), false)
        }
        #else
        XCTAssertFalse(delegate.responds(to: selector))
        #endif
    }

    #if ATHENA_CANARY_TRIAL
    func testCancellationRepliesToBothQuitPathsAndAllowsRetry() async throws {
        let bridge = try XCTUnwrap(ChromiumLauncher.sharedInstance().bridge)
        let delegate = try XCTUnwrap(bridge.delegate)
        let app = try XCTUnwrap(AppController.shared)
        try XCTSkipUnless(app.pairedUpdate == .idle && !SpaceManager.shared.isTerminating,
                          "The host has a pending quit or update")
        for chromiumFirst in [true, false] {
            app.pairedUpdate = .staged
            let replies = expectation(description: "Both quit paths receive a refusal")
            replies.expectedFulfillmentCount = 2
            replies.assertForOverFulfill = true
            var results: [String: Bool] = [:]
            let paths = chromiumFirst ? ["Chromium", "AppKit"] : ["AppKit", "Chromium"]
            for path in paths {
                let reply: (Bool) -> Void = { ready in
                    results[path] = ready
                    replies.fulfill()
                }
                if path == "Chromium" {
                    XCTAssertEqual(delegate.hold?(forPairedUpdate: reply), true)
                } else {
                    SpaceManager.shared.markTerminating()
                    XCTAssertTrue(app.holdAppKitForPairedUpdate(reply))
                }
            }
            XCTAssertTrue(results.isEmpty)
            XCTAssertEqual(app.pairedUpdate, .draining)
            // Cancel on the same actor before the task can contact any running companion.
            app.cancelPairedUpdate()
            await fulfillment(of: [replies], timeout: 2)
            XCTAssertEqual(results, ["Chromium": false, "AppKit": false])
            XCTAssertEqual(app.pairedUpdate, .idle)
            XCTAssertFalse(SpaceManager.shared.isTerminating)
        }
    }
    #endif
}
