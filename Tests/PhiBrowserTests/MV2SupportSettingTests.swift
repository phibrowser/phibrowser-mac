// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

/// A bridge stand-in that keeps the setting in memory, as Chromium local
/// state would, and records writes.
private final class FakeMV2SupportBridge: MV2SupportBridging {
    var setting = false
    var inEffect = false
    private(set) var writes: [Bool] = []

    func isMV2SupportEnabled() -> Bool { setting }

    func setMV2SupportEnabled(_ enabled: Bool) {
        writes.append(enabled)
        setting = enabled
    }

    func isMV2SupportInEffect() -> Bool { inEffect }
}

final class MV2SupportSettingTests: XCTestCase {
    func testTogglingWritesTheSetting() {
        let bridge = FakeMV2SupportBridge()
        let setting = MV2SupportSetting(bridge: bridge)

        setting.setEnabled(true)

        XCTAssertEqual(bridge.writes, [true])
        XCTAssertTrue(setting.isEnabled)
    }

    func testReadsTheSettingAndTheValueInEffectFromTheBridge() {
        let bridge = FakeMV2SupportBridge()
        bridge.setting = true
        bridge.inEffect = false

        let setting = MV2SupportSetting(bridge: bridge)

        XCTAssertTrue(setting.isEnabled)
        XCTAssertFalse(setting.isInEffect)
    }

    func testReadsOffWithoutABridge() {
        let setting = MV2SupportSetting(bridge: nil)

        XCTAssertFalse(setting.isEnabled)
        XCTAssertFalse(setting.isInEffect)
    }

    func testTogglingWithoutABridgeStaysOff() {
        let setting = MV2SupportSetting(bridge: nil)

        setting.setEnabled(true)

        XCTAssertFalse(setting.isEnabled)
    }
}
