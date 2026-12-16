// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import ObjectiveC
import XCTest
@testable import Phi

/// Counts the role requests and forwards everything else to the live bridge.
private final class RoleRequestBridgeStub: NSObject {
    static let roleRequested = NSSelectorFromString("applicationAccessibilityRoleRequested")

    var roleRequests = 0
    /// False stands for a framework built before the method existed.
    var knowsRoleRequests = true
    var forwardingBridge: PhiChromiumBridgeProtocol?

    override func responds(to selector: Selector!) -> Bool {
        if selector == Self.roleRequested { return knowsRoleRequests }
        return super.responds(to: selector) || forwardingBridge?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { forwardingBridge }

    @objc func applicationAccessibilityRoleRequested() {
        roleRequests += 1
    }
}

@MainActor
final class PhiApplicationAccessibilityTests: XCTestCase {
    private var originalBridge: PhiChromiumBridgeProtocol?
    private var bridge: RoleRequestBridgeStub!

    override func setUp() async throws {
        originalBridge = ChromiumLauncher.sharedInstance().bridge
        bridge = RoleRequestBridgeStub()
        bridge.forwardingBridge = originalBridge
        let bridgeProtocol = try XCTUnwrap(objc_getProtocol("PhiChromiumBridgeProtocol"))
        class_addProtocol(RoleRequestBridgeStub.self, bridgeProtocol)
        ChromiumLauncher.sharedInstance().bridge = try XCTUnwrap(bridge as? PhiChromiumBridgeProtocol)
    }

    override func tearDown() async throws {
        ChromiumLauncher.sharedInstance().bridge = originalBridge
        bridge = nil
    }

    func testReadingTheRoleTellsChromium() throws {
        let app = try XCTUnwrap(NSApp as? PhiApplication)

        XCTAssertEqual(app.accessibilityRole(), .application)
        XCTAssertEqual(bridge.roleRequests, 1)
    }

    func testReadingTheRoleWorksWithAnOlderFramework() throws {
        let app = try XCTUnwrap(NSApp as? PhiApplication)
        bridge.knowsRoleRequests = false

        XCTAssertEqual(app.accessibilityRole(), .application)
        XCTAssertEqual(bridge.roleRequests, 0)
    }
}
