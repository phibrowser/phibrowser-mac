// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class ThemeManagerSubscriptionTests: XCTestCase {
    func testReleasedSubscriptionStopsReceivingAppearanceChanges() {
        let manager = ThemeManager.shared
        var calls = 0
        var subscription: AnyObject? = manager.subscribe { _, _ in calls += 1 }
        XCTAssertEqual(calls, 1)

        postAppearanceChange(from: manager)
        XCTAssertEqual(calls, 2)

        XCTAssertNotNil(subscription)
        subscription = nil
        postAppearanceChange(from: manager)
        XCTAssertEqual(calls, 2)
    }

    private func postAppearanceChange(from manager: ThemeManager) {
        NotificationCenter.default.post(name: .appearanceDidChange, object: manager)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}
