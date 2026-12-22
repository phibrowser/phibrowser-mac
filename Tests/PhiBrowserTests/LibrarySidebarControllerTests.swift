// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import SwiftUI
import XCTest
@testable import Phi

@MainActor
final class LibrarySidebarControllerTests: XCTestCase {
    private var directory: URL?
    private var store: LocalStore?

    override func tearDown() async throws {
        try await store?.closeForAccountDirectoryRemoval()
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    func testStandaloneBlankClickEndsEditingAndKeepsWindowOpen() throws {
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
        let controller = LibraryWindowController(parent: parent, browserState: state)
        defer { controller.close() }
        controller.present()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let window = try XCTUnwrap(controller.window)
        let module = try XCTUnwrap(window.contentViewController as? LibraryViewModule)
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let search = try XCTUnwrap(searchField(in: module.view))
        search.stringValue = "report"
        XCTAssertTrue(window.makeFirstResponder(search))
        XCTAssertNotNil(search.currentEditor())

        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 700, y: 400),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        // Exercise propagation from the hosting view through its controllers.
        module.view.mouseDown(with: event)

        XCTAssertNil(search.currentEditor())
        XCTAssertEqual(search.stringValue, "report")
        XCTAssertTrue(window.firstResponder === module)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.makeFirstResponder(search))
        XCTAssertNotNil(search.currentEditor(), "Controls must remain focusable after a blank click")
    }

    func testDownloadCopyButtonEndsSearchEditingBeforeAction() throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var query = "report"
        var copied = false
        weak var search: NSSearchField?
        let host = NSHostingController(rootView: HStack {
            DownloadsSearchField(text: Binding(get: { query }, set: { query = $0 }))
                .frame(width: 240, height: 32)
            DownloadCopyLinkButton(action: {
                XCTAssertNil(search?.currentEditor(), "Editing must end before the button action")
                copied = true
            }, tooltip: "Copy Link")
        }.frame(width: 400, height: 100))
        window.contentViewController = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func findSearch(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { findSearch(in: $0) }.first
        }
        search = try XCTUnwrap(findSearch(in: host.view))
        XCTAssertTrue(window.makeFirstResponder(search))
        XCTAssertNotNil(search?.currentEditor())
        let field = try XCTUnwrap(search)
        let frame = field.convert(field.bounds, to: nil)
        let point = NSPoint(x: frame.maxX + 20, y: frame.midY)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point,
            modifierFlags: [], timestamp: down.timestamp + 0.1,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(down, atStart: true)
        while let event = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp],
                                         until: Date().addingTimeInterval(0.2),
                                         inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(copied)
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(query, "report")
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
    }

    func testStandaloneSidebarResizesWithoutToolbarOrContentInsets() throws {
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
        parent.makeKeyAndOrderFront(nil)
        let controller = LibraryWindowController(parent: parent, browserState: state)
        defer { controller.close() }
        controller.present()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let window = try XCTUnwrap(controller.window)
        let module = try XCTUnwrap(window.contentViewController as? LibraryViewModule)
        controller.present(section: .spaces)
        XCTAssertEqual(module.navigationState.selection, .spaces)
        controller.present(section: .downloads)
        XCTAssertEqual(module.navigationState.selection, .downloads)
        let content = try XCTUnwrap(window.contentView)
        XCTAssertTrue(parent.childWindows?.isEmpty ?? true)
        XCTAssertFalse(window.toolbar?.isVisible ?? false, "Standalone Library must not show a toolbar")
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))

        let split = try XCTUnwrap(nativeSplit(in: content))
        XCTAssertEqual(split.arrangedSubviews.first?.frame.width ?? -1, 80, accuracy: 1,
                       "Standalone Library must open at the minimum sidebar width")
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let search = try XCTUnwrap(searchField(in: content))
        for (requestedWidth, width): (CGFloat, CGFloat) in [(200, 200), (100, 100), (80, 80), (64, 80), (200, 200), (64, 80)] {
            split.setPosition(requestedWidth, ofDividerAt: 0)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(split.arrangedSubviews.count, 2)
            XCTAssertEqual(split.arrangedSubviews.first?.frame.width ?? -1, width, accuracy: 1)
        }
        module.navigationState.sidebarCollapsed.toggle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(split.arrangedSubviews.count, 1)
        module.navigationState.sidebarCollapsed.toggle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        XCTAssertEqual(split.arrangedSubviews.first?.frame.width ?? -1, 80, accuracy: 1)
        XCTAssertTrue(searchField(in: content) === search, "Collapsing must preserve the search field")

        for size in [NSSize(width: 1120, height: 780), NSSize(width: 900, height: 650)] {
            window.setContentSize(size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let frame = split.convert(split.bounds, to: nil)
            let contentFrame = content.convert(content.bounds, to: nil)
            XCTAssertEqual(frame.minX, contentFrame.minX, accuracy: 1)
            XCTAssertEqual(frame.maxX, contentFrame.maxX, accuracy: 1)
            XCTAssertEqual(frame.minY, contentFrame.minY, accuracy: 1)
            XCTAssertEqual(frame.maxY, contentFrame.maxY, accuracy: 1)
            let visibleFrame = split.convert(split.visibleRect, to: nil)
            XCTAssertEqual(visibleFrame.minY, contentFrame.minY, accuracy: 1)
            XCTAssertEqual(visibleFrame.maxY, contentFrame.maxY, accuracy: 1,
                           "Standalone Library must remain visible beneath the title bar")
            let searchFrame = search.convert(search.bounds, to: nil)
            XCTAssertGreaterThan(searchFrame.maxY, window.contentLayoutRect.maxY,
                                 "Library content must extend into the transparent title bar")
            XCTAssertEqual(search.visibleRect.intersection(search.bounds).height, search.bounds.height, accuracy: 1,
                           "The title bar must not clip the search field")
        }

        controller.close()
        XCTAssertNil(window.contentViewController)
        controller.present()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(controller.window === window)
        XCTAssertFalse(window.toolbar?.isVisible ?? false, "Reopening Library must not restore a toolbar")
        let reopenedSplit = try XCTUnwrap(nativeSplit(in: try XCTUnwrap(window.contentView)))
        module.navigationState.sidebarCollapsed.toggle()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(reopenedSplit.arrangedSubviews.count, 1)
    }

    private func nativeSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        return view.subviews.lazy.compactMap { self.nativeSplit(in: $0) }.first
    }

    func testLibraryCoverReplacesSidebarContentAndItsFileDrops() throws {
        let state = try makeState()
        let sidebar = SidebarViewController(presented: PresentedSession(fixed: state),
                                            mediaController: SidebarMediaController(browserState: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = sidebar
        let dropView = try XCTUnwrap(sidebar.view as? SidebarFileDropView)
        let content = try XCTUnwrap(sidebar.view.subviews.first { $0 is NSStackView })
        XCTAssertFalse(content.isHidden)

        let cover = NSView()
        sidebar.setLibraryCover(cover)
        sidebar.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidebar.libraryCover === cover)
        XCTAssertTrue(cover.superview === sidebar.view)
        XCTAssertEqual(cover.frame, sidebar.view.bounds)
        XCTAssertTrue(content.isHidden, "Covered rows must stop tracking the mouse")
        XCTAssertFalse(dropView.opensDroppedFiles, "A file dragged out of Library must not open as a tab here")

        sidebar.setLibraryCover(nil)
        XCTAssertNil(cover.superview)
        XCTAssertFalse(content.isHidden)
        XCTAssertTrue(dropView.opensDroppedFiles)
    }

    /// Chromium archives the browser window's first responder and skips only windows and views; anything else raises.
    func testWindowStateCanBeArchivedWhileLibraryHasFocus() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(module.view)
        module.takeFocus()
        XCTAssertTrue(module.ownsFocus)
        let skipsViews = ViewSkippingArchiverDelegate()
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.delegate = skipsViews
        window.encodeRestorableState(with: archiver)
        XCTAssertTrue(skipsViews.skipped.contains { $0 === module.view })
        module.view.removeFromSuperview()
    }

    func testSidebarSearchSharesTheWindowControlsRow() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 700),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        module.view.frame = content.bounds
        content.addSubview(module.view)
        func searchFrame() throws -> NSRect {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            func searchField(in view: NSView) -> NSSearchField? {
                if let field = view as? NSSearchField { return field }
                return view.subviews.lazy.compactMap { searchField(in: $0) }.first
            }
            let search = try XCTUnwrap(searchField(in: module.view))
            return search.convert(search.bounds, to: nil)
        }
        let plain = try searchFrame()
        XCTAssertEqual(window.frame.height - plain.midY, 26, accuracy: 1, "The title bar must not push Library down")

        module.navigationState.windowControls = .leading
        module.navigationState.searchRowOffset = -6
        let beside = try searchFrame()
        XCTAssertEqual(window.frame.height - beside.midY, 20, accuracy: 1)
        XCTAssertGreaterThanOrEqual(beside.minX, 76)
        XCTAssertEqual(beside.maxX, plain.maxX, accuracy: 1)

        module.navigationState.windowControls = .trailing
        XCTAssertEqual(window.frame.height - (try searchFrame()).midY, 66, accuracy: 1)
        module.view.removeFromSuperview()
    }

    func testLibraryDockMovesThePageOverWithoutCoveringIt() throws {
        let state = try makeState()
        let container = WebContentContainerViewController(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = container
        window.setContentSize(NSSize(width: 1200, height: 800))
        container.view.layoutSubtreeIfNeeded()
        let page = try XCTUnwrap(container.view.subviews.first { $0 is SplitTabDropContainer })
        let fullWidth = page.frame.width

        let dock = NSView()
        container.attachLibraryDock(dock)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertTrue(container.libraryDockView === dock)
        XCTAssertEqual(dock.frame.minX, 0)
        XCTAssertEqual(dock.frame.width, WebContentContainerViewController.libraryDockWidth)
        XCTAssertEqual(page.frame.minX, dock.frame.maxX, accuracy: 0.5)
        XCTAssertEqual(page.frame.width, fullWidth - dock.frame.width, accuracy: 0.5)
        XCTAssertEqual(dock.frame.minY, page.frame.minY, accuracy: 0.5)
        XCTAssertEqual(dock.frame.maxY, page.frame.maxY, accuracy: 0.5)

        container.detachLibraryDock()
        container.view.layoutSubtreeIfNeeded()
        XCTAssertNil(dock.superview)
        XCTAssertTrue(dock.constraints.isEmpty, "The dock's width must not follow Library into the sidebar")
        XCTAssertNil(container.libraryDockView)
        XCTAssertEqual(page.frame.width, fullWidth, accuracy: 0.5)
    }

    private func makeState() throws -> BrowserState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        self.store = store
        return BrowserState(windowId: UUID().hashValue, localStore: store, profileId: "Default")
    }
}

/// Mirrors `-[NativeWidgetMacNSWindow archiver:willEncodeObject:]`.
private final class ViewSkippingArchiverDelegate: NSObject, NSKeyedArchiverDelegate {
    private(set) var skipped: [NSObject] = []

    func archiver(_ archiver: NSKeyedArchiver, willEncode object: Any) -> Any? {
        guard let responder = object as? NSObject, responder is NSWindow || responder is NSView else { return object }
        skipped.append(responder)
        return nil
    }
}
