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

@MainActor
final class MV2SupportSectionModelTests: XCTestCase {
    private var relaunches = 0

    private func makeModel(
        setting: Bool = false,
        inEffect: Bool = false
    ) -> (MV2SupportSectionModel, FakeMV2SupportBridge) {
        let bridge = FakeMV2SupportBridge()
        bridge.setting = setting
        bridge.inEffect = inEffect
        let model = MV2SupportSectionModel(
            setting: MV2SupportSetting(bridge: bridge),
            relaunch: { [unowned self] in relaunches += 1 }
        )
        return (model, bridge)
    }

    func testTurningOnAsksToRestartWhenThisRunRefusesMV2() {
        let (model, _) = makeModel(inEffect: false)

        model.setEnabled(true)

        XCTAssertTrue(model.isAskingToRestart)
        XCTAssertFalse(model.showsRestartRow)
    }

    func testTurningOffAsksToRestartWhenThisRunAllowsMV2() {
        let (model, _) = makeModel(setting: true, inEffect: true)

        model.setEnabled(false)

        XCTAssertTrue(model.isAskingToRestart)
        XCTAssertFalse(model.showsRestartRow)
    }

    func testShowsTheRestartRowWhileTheSettingDiffersFromTheValueInEffect() {
        let (model, _) = makeModel(setting: true, inEffect: false)

        XCTAssertTrue(model.showsRestartRow)
        XCTAssertFalse(model.isAskingToRestart)
    }

    func testTogglingBackToTheValueInEffectHidesTheRowWithoutAsking() {
        let (model, bridge) = makeModel(setting: true, inEffect: false)
        XCTAssertTrue(model.showsRestartRow)

        model.setEnabled(false)

        XCTAssertEqual(bridge.writes, [false])
        XCTAssertFalse(model.isAskingToRestart)
        XCTAssertFalse(model.showsRestartRow)
    }

    func testCancelWritesTheValueInEffectBackAndHidesTheRow() {
        let (model, bridge) = makeModel(inEffect: false)
        model.setEnabled(true)

        model.restartPromptEnded(with: MV2SupportSectionModel.cancelResponse)

        XCTAssertEqual(bridge.writes, [true, false])
        XCTAssertFalse(model.isEnabled)
        XCTAssertFalse(model.isAskingToRestart)
        XCTAssertFalse(model.showsRestartRow)
        XCTAssertEqual(relaunches, 0)
    }

    func testRestartLaterKeepsTheChangeAndShowsTheRow() {
        let (model, bridge) = makeModel(inEffect: false)
        model.setEnabled(true)

        model.restartPromptEnded(with: MV2SupportSectionModel.restartLaterResponse)

        XCTAssertEqual(bridge.writes, [true])
        XCTAssertTrue(model.isEnabled)
        XCTAssertFalse(model.isAskingToRestart)
        XCTAssertTrue(model.showsRestartRow)
        XCTAssertEqual(relaunches, 0)
    }

    func testAPromptEndedWithoutAButtonKeepsTheChangeAndShowsTheRow() {
        let (model, bridge) = makeModel(inEffect: false)
        model.setEnabled(true)

        // What the alert reports when it ends without a button, for example
        // because its window closed.
        model.restartPromptEnded(with: .cancel)

        XCTAssertEqual(bridge.writes, [true])
        XCTAssertTrue(model.isEnabled)
        XCTAssertFalse(model.isAskingToRestart)
        XCTAssertTrue(model.showsRestartRow)
        XCTAssertEqual(relaunches, 0)
    }

    func testRestartPhiRelaunchesAndKeepsTheChange() {
        let (model, bridge) = makeModel(inEffect: false)
        model.setEnabled(true)

        model.restartPromptEnded(with: MV2SupportSectionModel.restartResponse)

        XCTAssertEqual(relaunches, 1)
        XCTAssertEqual(bridge.writes, [true])
        XCTAssertTrue(model.isEnabled)
    }
}
