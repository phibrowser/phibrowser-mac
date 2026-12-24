// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class LibraryOverlayControllerTests: XCTestCase {
    private var directory: URL?
    private var store: LocalStore?

    override func tearDown() async throws {
        try await store?.closeForAccountDirectoryRemoval()
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    private func nativeSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        return view.subviews.lazy.compactMap { self.nativeSplit(in: $0) }.first
    }

    func testFlightStartsAtAvatarForBothLayerAnchorsAndLayoutPositions() {
        let card = CGRect(x: 32, y: 32, width: 1100, height: 740)
        for origin in [CGRect(x: 24, y: 20, width: 24, height: 24),
                       CGRect(x: 1100, y: 790, width: 24, height: 24)] {
            for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5)] {
                let transform = LibraryOverlayController.flightTransform(card: card, origin: origin, anchorPoint: anchor)
                let centerX = card.minX + card.width * anchor.x + (card.width / 2 - card.width * anchor.x) * transform.m11 + transform.m41
                let centerY = card.minY + card.height * anchor.y + (card.height / 2 - card.height * anchor.y) * transform.m22 + transform.m42
                XCTAssertEqual(centerX, origin.midX, accuracy: 0.001)
                XCTAssertEqual(centerY, origin.midY, accuracy: 0.001)
                XCTAssertLessThan(transform.m11, 1)
            }
        }
    }

    func testOverlayUsesAttachedPanelAndRestoresFocus() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let content = try XCTUnwrap(parent.contentView)
        let source = NSButton(frame: NSRect(x: 24, y: 20, width: 24, height: 24))
        content.addSubview(source)
        parent.makeKeyAndOrderFront(nil)
        parent.makeFirstResponder(source)
        let previousResponder = parent.firstResponder
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        controller.show(from: source, animated: false)
        XCTAssertTrue(controller.isVisible)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        XCTAssertEqual(parent.childWindows?.count, 1)
        XCTAssertTrue(panel is NSPanel)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertEqual(content.subviews.count, 1)
        let overlay = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(panel.frame, parent.convertToScreen(content.convert(content.bounds, to: nil)))
        XCTAssertEqual(overlay.bounds.size, content.bounds.size)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(nativeSplit(in: overlay), "Embedded Library must not expose a draggable sidebar")
        XCTAssertNil(parent.toolbar, "Embedded Library must not add a sidebar toggle to the browser toolbar")
        parent.setContentSize(NSSize(width: 1100, height: 750))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame, parent.convertToScreen(content.convert(content.bounds, to: nil)))
        XCTAssertEqual(overlay.bounds.size, content.bounds.size)
        parent.setFrameOrigin(NSPoint(x: 180, y: 140))
        XCTAssertEqual(panel.frame, parent.convertToScreen(content.convert(content.bounds, to: nil)))
        controller.dismiss(animated: false)
        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(parent.childWindows?.isEmpty ?? true)
        XCTAssertNil(panel.contentView)
        XCTAssertTrue(parent.firstResponder === previousResponder)
        XCTAssertEqual(content.subviews.count, 1)
        controller.show(from: source, animated: false)
        parent.close()
        XCTAssertFalse(controller.isVisible)
    }

    func testTabChangeDismissesOverlayWithoutRestoringPreviousFocus() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let firstTab = Tab(guid: 1, url: "https://one.example", isActive: true, index: 0)
        let secondTab = Tab(guid: 2, url: "https://two.example", isActive: false, index: 1)
        state.focusingTab = firstTab
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let content = try XCTUnwrap(parent.contentView)
        let source = NSButton(frame: NSRect(x: 20, y: 20, width: 24, height: 24))
        let nextResponder = NSButton(frame: NSRect(x: 60, y: 20, width: 24, height: 24))
        content.addSubview(source)
        content.addSubview(nextResponder)
        parent.makeKeyAndOrderFront(nil)
        XCTAssertTrue(parent.makeFirstResponder(source))
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        state.focusingTab = firstTab
        XCTAssertTrue(controller.isVisible, "Republishing the same tab must keep Library open")

        XCTAssertTrue(parent.makeFirstResponder(nextResponder))
        state.focusingTab = secondTab

        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(parent.childWindows?.isEmpty ?? true)
        XCTAssertNil(panel.contentView)
        XCTAssertTrue(parent.firstResponder === nextResponder)

        controller.show(from: source, animated: false)
        XCTAssertTrue(controller.isVisible)
        state.focusingTab = nil
        XCTAssertFalse(controller.isVisible, "Closing the last tab must also dismiss Library")
    }

    func testBlankContentClickKeepsLibraryOpenButScrimClickDismisses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let content = try XCTUnwrap(parent.contentView)
        let source = NSButton(frame: NSRect(x: 20, y: 20, width: 24, height: 24))
        content.addSubview(source)
        parent.makeKeyAndOrderFront(nil)
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        let overlay = try XCTUnwrap(panel.contentView)
        let card = try XCTUnwrap(overlay.subviews.first)

        func click(_ point: NSPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: overlay.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            // Reproduce an unhandled hosting-view click reaching the overlay.
            overlay.mouseDown(with: event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }

        try click(NSPoint(x: card.frame.midX, y: card.frame.midY))
        XCTAssertTrue(controller.isVisible, "Blank Library content must not dismiss the overlay")
        try click(NSPoint(x: 8, y: overlay.bounds.midY))
        XCTAssertFalse(controller.isVisible, "The scrim outside the Library card must dismiss it")
    }

    func testDismissEndsSearchEditingBeforeAnimationAndPreservesFocusOwnership() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let content = try XCTUnwrap(parent.contentView)
        let source = NSButton(frame: NSRect(x: 20, y: 20, width: 24, height: 24))
        let otherControl = NSTextField(frame: NSRect(x: 60, y: 20, width: 200, height: 24))
        content.addSubview(source)
        content.addSubview(otherControl)
        parent.makeKeyAndOrderFront(nil)
        XCTAssertTrue(parent.makeFirstResponder(source))
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        let overlay = try XCTUnwrap(panel.contentView)
        let search = NSSearchField(frame: NSRect(x: 50, y: 50, width: 240, height: 32))
        overlay.addSubview(search)
        search.stringValue = "report"
        XCTAssertTrue(panel.makeFirstResponder(search))
        XCTAssertNotNil(search.currentEditor())

        controller.dismiss()

        XCTAssertTrue(controller.isVisible, "The card stays mounted during its exit animation")
        XCTAssertNil(search.currentEditor(), "Search editing must end before the exit animation")
        XCTAssertEqual(search.stringValue, "report")
        XCTAssertTrue(panel.firstResponder === overlay)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(parent.firstResponder === source)

        controller.show(from: source, animated: false)
        XCTAssertTrue(panel.makeFirstResponder(search))
        controller.dismiss()
        parent.makeKey()
        XCTAssertTrue(parent.makeFirstResponder(otherControl))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(controller.isVisible)
        XCTAssertNotNil(otherControl.currentEditor(), "Dismissal must not steal newly assigned focus")
        XCTAssertTrue(parent.firstResponder === otherControl.currentEditor())
    }

    func testScreenshotEditorClosesBackToLibraryAndLeavesWithIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let parent = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let source = NSButton(frame: NSRect(x: 20, y: 20, width: 24, height: 24))
        parent.contentView?.addSubview(source)
        parent.makeKeyAndOrderFront(nil)
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        let canvas = try XCTUnwrap(ScreenshotSceneRenderer.bitmapContext(width: 400, height: 320)?.makeImage())
        func showEditor() throws -> NSWindow {
            let editor = ScreenshotEditorWindowController(
                canvas: canvas, fileName: "Test.png", parent: panel,
                placement: .init(insets: NSEdgeInsets(top: 60, left: 52, bottom: 40, right: 52), cornerRadius: 14))
            editor.showWindow(nil)
            return try XCTUnwrap(editor.window)
        }

        let first = try showEditor()
        XCTAssertTrue(first.parent === panel)
        XCTAssertEqual(first.frame, panel.frame)
        let content = try XCTUnwrap(first.contentView)
        XCTAssertEqual(content.subviews.first?.frame,
                       NSRect(x: 52, y: 40, width: content.bounds.width - 104, height: content.bounds.height - 100))
        first.performClose(nil)
        XCTAssertFalse(first.isVisible)
        XCTAssertTrue(controller.isVisible, "Closing the editor must return to the Library")

        let second = try showEditor()
        controller.dismiss(animated: false)
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(second.isVisible, "Dismissing the Library must not strand its editor")
        XCTAssertNil(second.parent)
    }

    func testReopeningDuringDismissalKeepsOverlayMounted() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        let state = BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let source = NSButton(frame: NSRect(x: 20, y: 20, width: 24, height: 24))
        parent.contentView?.addSubview(source)
        parent.makeKeyAndOrderFront(nil)
        let controller = LibraryOverlayController(parent: parent, browserState: state)
        controller.show(from: source, animated: false)
        let panel = try XCTUnwrap(parent.childWindows?.first)
        controller.dismiss()
        controller.show(from: source, animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(parent.childWindows?.count, 1)
        XCTAssertTrue(parent.childWindows?.first === panel)
        controller.dismiss(animated: false)
    }
}
