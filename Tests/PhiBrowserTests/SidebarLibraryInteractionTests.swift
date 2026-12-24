// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class SidebarLibraryInteractionTests: XCTestCase {
    func testPointerDriftInsideLibraryStillOpensOnTheFirstClick() throws {
        try withLibraryButton { window, state, center in
            // Three points on each axis passes the four-point drag threshold.
            let release = CGPoint(x: center.x + 3, y: center.y + 3)
            for (type, point) in [(NSEvent.EventType.leftMouseUp, release),
                                  (.leftMouseDragged, release), (.leftMouseDown, center)] {
                NSApp.postEvent(try mouseEvent(type, at: point, in: window), atStart: true)
            }
            // Dispatch through the app so the footer's drag monitor sees the press.
            while let event = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp],
                                              until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            XCTAssertNil(state.draggedItem)
        }
    }

    func testCaptureExpiringDuringPressKeepsTheLibraryButtonActive() throws {
        let context = try XCTUnwrap(ScreenshotSceneRenderer.bitmapContext(width: 16, height: 16))
        let thumbnail = try XCTUnwrap(context.makeImage())
        try withLibraryButton { window, state, center in
            state.libraryCaptures.send(thumbnail)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            // Split the events at the window to control the exact end of the animation.
            window.sendEvent(try mouseEvent(.leftMouseDown, at: center, in: window))
            state.libraryCaptures.send(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            window.sendEvent(try mouseEvent(.leftMouseUp, at: center, in: window))
        }
    }

    func testOnlyButtonsAndTheSpacerGripKeepTheWindowStill() throws {
        try withLibraryButton { window, state, center in
            let host = try XCTUnwrap(window.contentView)
            func descendants(of view: NSView) -> [NSView] {
                view.subviews.flatMap { [$0] + descendants(of: $0) }
            }
            let exclusions = descendants(of: host)
                .filter { !$0.mouseDownCanMoveWindow }
                .map { $0.convert($0.bounds, to: host) }
            for (item, frame) in state.itemFrames where item != .spacer {
                XCTAssertTrue(exclusions.contains { $0.insetBy(dx: -0.5, dy: -0.5).contains(frame) }, "\(item)")
            }
            let spacer = try XCTUnwrap(state.itemFrames[.spacer])
            XCTAssertGreaterThan(spacer.width, 40)
            XCTAssertTrue(exclusions.contains { $0.contains(CGPoint(x: spacer.midX, y: spacer.midY)) })
            XCTAssertFalse(exclusions.contains { $0.contains(CGPoint(x: spacer.minX + 10, y: spacer.midY)) })

            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try mouseEvent(type, at: center, in: window))
            }
        }
    }

    private func withLibraryButton(_ click: (NSWindow, SidebarBottomBarState, CGPoint) throws -> Void) throws {
        let suite = "SidebarLibraryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 308, height: 24),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let state = SidebarBottomBarState()
        var taps = 0
        let footer = SidebarBottomBarSwiftUI(
            state: state, downloadViewModel: DownloadButtonViewModel(), cardManager: .shared,
            onFeedbackTap: {}, onBookmarkTap: {}, onChatTap: {}, onCardEntryTap: {},
            onMemoryTap: {}, onDownloadTap: {}, onLibraryTap: { [weak window] source in
                XCTAssertTrue(source.window === window)
                taps += 1
            }, onArchiveTap: {})
        let host = NSHostingView(rootView: footer.defaultAppStorage(defaults))
        host.sizingOptions = []
        window.contentView = host
        let drag = SidebarBottomBarItemDrag(state: state, hostingView: host)
        drag.setEnabled(true)
        defer { drag.setEnabled(false) }
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let frame = try XCTUnwrap(state.itemFrames[.library])
        try click(window, state, host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(taps, 1)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                        clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
    }
}
