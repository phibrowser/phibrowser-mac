// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// Pins where focus goes when a Kiosk that closes or is minimized leaves Phi with no window on the
/// current macOS desktop (`KioskCloseFocusHandoff`).
@MainActor
final class KioskCloseFocusHandoffTests: XCTestCase {
    /// A window whose desktop state the test sets.
    private final class StubWindow: NSWindow {
        var stubVisible = true
        var stubMiniaturized = false
        var stubOnActiveSpace = true
        var stubCanBecomeKey = true
        var stubParent: NSWindow?

        override var isVisible: Bool { stubVisible }
        override var isMiniaturized: Bool { stubMiniaturized }
        override var isOnActiveSpace: Bool { stubOnActiveSpace }
        override var canBecomeKey: Bool { stubCanBecomeKey }
        override var parent: NSWindow? {
            get { stubParent }
            set { stubParent = newValue }
        }
    }

    private func makeWindow() -> StubWindow {
        let window = StubWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func leavesNoWindowHere(
        closing kiosk: NSWindow,
        others: [NSWindow],
        pictureInPicture: [NSWindow] = []
    ) -> Bool {
        KioskCloseFocusHandoff.leavesNoWindowHere(
            closing: kiosk,
            windows: [kiosk] + others,
            isPictureInPicture: { window in pictureInPicture.contains { $0 === window } })
    }

    // MARK: - Whether Phi still shows a window here

    func testAKioskAloneOnThisDesktopLeavesNoWindow() {
        // The defect: a Kiosk over another app's fullscreen window closed and
        // Phi stayed the active app with nothing on that desktop.
        XCTAssertTrue(leavesNoWindowHere(closing: makeWindow(), others: []))
    }

    func testAPhiWindowOnThisDesktopKeepsFocus() {
        XCTAssertFalse(leavesNoWindowHere(closing: makeWindow(), others: [makeWindow()]))
    }

    func testWindowsTheUserCannotWorkInHereDoNotCount() {
        let onAnotherDesktop = makeWindow()
        onAnotherDesktop.stubOnActiveSpace = false
        let minimized = makeWindow()
        minimized.stubMiniaturized = true
        let orderedOut = makeWindow()
        orderedOut.stubVisible = false
        let transparent = makeWindow()
        transparent.alphaValue = 0
        let tooltip = makeWindow()
        tooltip.stubCanBecomeKey = false

        XCTAssertTrue(leavesNoWindowHere(
            closing: makeWindow(),
            others: [onAnotherDesktop, minimized, orderedOut, transparent, tooltip]))
    }

    func testAPictureInPictureWindowDoesNotCount() {
        let pictureInPicture = makeWindow()

        XCTAssertTrue(leavesNoWindowHere(
            closing: makeWindow(), others: [pictureInPicture],
            pictureInPicture: [pictureInPicture]))
    }

    func testWindowsAttachedToTheClosingKioskDoNotCount() {
        let kiosk = makeWindow()
        let bubble = makeWindow()
        bubble.stubParent = kiosk

        XCTAssertTrue(leavesNoWindowHere(closing: kiosk, others: [bubble]))
    }

    func testAMinimizedKioskLeavesNoWindow() {
        // The Kiosk itself is the minimized window when it asks.
        let kiosk = makeWindow()
        kiosk.stubMiniaturized = true

        XCTAssertTrue(leavesNoWindowHere(closing: kiosk, others: []))
        XCTAssertFalse(leavesNoWindowHere(closing: kiosk, others: [makeWindow()]))
    }

    func testAnotherKioskOnThisDesktopKeepsFocus() {
        let otherKiosk = makeWindow()
        let itsBubble = makeWindow()
        itsBubble.stubParent = otherKiosk

        XCTAssertFalse(leavesNoWindowHere(closing: makeWindow(), others: [otherKiosk, itsBubble]))
    }

    // MARK: - Which application is in front

    private let display = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func entry(
        pid: pid_t,
        layer: Int = 0,
        alpha: Double = 1,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    ) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: pid,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
        ]
    }

    func testTheFrontmostOrdinaryWindowDecides() {
        let owner = KioskCloseFocusHandoff.frontWindowOwner(
            in: [entry(pid: 20), entry(pid: 30)], on: display, isCandidate: { _ in true })

        XCTAssertEqual(owner, 20)
    }

    func testMenuBarOverlaysAndInvisibleWindowsAreSkipped() {
        let owner = KioskCloseFocusHandoff.frontWindowOwner(
            in: [entry(pid: 10, layer: 25), entry(pid: 11, alpha: 0), entry(pid: 30)],
            on: display, isCandidate: { _ in true })

        XCTAssertEqual(owner, 30)
    }

    func testWindowsOfRejectedApplicationsAreSkipped() {
        // Phi itself and applications that cannot take focus are rejected by
        // the caller.
        let owner = KioskCloseFocusHandoff.frontWindowOwner(
            in: [entry(pid: 1), entry(pid: 30)], on: display, isCandidate: { $0 != 1 })

        XCTAssertEqual(owner, 30)
    }

    func testAWindowOnAnotherDisplayIsSkipped() {
        let elsewhere = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let windows = [entry(pid: 20, bounds: elsewhere), entry(pid: 30)]

        XCTAssertEqual(
            KioskCloseFocusHandoff.frontWindowOwner(
                in: windows, on: display, isCandidate: { _ in true }),
            30)
        XCTAssertEqual(
            KioskCloseFocusHandoff.frontWindowOwner(
                in: windows, on: nil, isCandidate: { _ in true }),
            20)
    }

    func testNoApplicationInFrontLeavesFocusWithPhi() {
        XCTAssertNil(KioskCloseFocusHandoff.frontWindowOwner(
            in: [entry(pid: 10, layer: 25)], on: display, isCandidate: { _ in true }))
        XCTAssertNil(KioskCloseFocusHandoff.frontWindowOwner(
            in: [], on: display, isCandidate: { _ in true }))
    }
}
