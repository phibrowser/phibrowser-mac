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
        XCTAssertEqual(split.arrangedSubviews.first?.frame.width ?? -1, 88, accuracy: 1,
                       "Standalone Library must open at the minimum sidebar width")
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        let search = try XCTUnwrap(searchField(in: content))
        for (requestedWidth, width): (CGFloat, CGFloat) in [(200, 200), (100, 100), (88, 88), (64, 88), (200, 200), (64, 88)] {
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
        XCTAssertEqual(split.arrangedSubviews.first?.frame.width ?? -1, 88, accuracy: 1)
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

    func testCoveredSidebarHidesItsContentAndTakesNoFiles() throws {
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

        sidebar.setContentCovered(true)
        XCTAssertTrue(content.isHidden, "Covered rows must stop tracking the mouse")
        XCTAssertFalse(dropView.opensDroppedFiles, "A file dragged out of Library must not open as a tab here")

        sidebar.setContentCovered(false)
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

        module.navigationState.hasWindowControls = true
        module.navigationState.searchRowOffset = -6
        let beside = try searchFrame()
        XCTAssertEqual(window.frame.height - beside.midY, 20, accuracy: 1)
        XCTAssertGreaterThanOrEqual(beside.minX, 76)
        XCTAssertEqual(beside.minX, plain.minX, accuracy: 1, "The rail alone clears the window controls")
        XCTAssertEqual(beside.maxX, plain.maxX, accuracy: 1)

        module.navigationState.railEdge = .trailing
        let mirrored = try searchFrame()
        XCTAssertEqual(window.frame.height - mirrored.midY, 20, accuracy: 1)
        XCTAssertLessThanOrEqual(mirrored.maxX, 300 - 76, "The rail is on the right, under the window controls")
        XCTAssertEqual(mirrored.width, beside.width, accuracy: 1)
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

        let pane = LibraryPaneView(content: NSView(), themeSource: state.themeContext)
        container.showLibrary(pane, width: 360, animated: false)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.minX, 0)
        XCTAssertEqual(pane.frame.width, 360)
        XCTAssertEqual(page.frame.minX, pane.frame.maxX, accuracy: 0.5)
        XCTAssertEqual(page.frame.width, fullWidth - 360, accuracy: 0.5)
        XCTAssertEqual(pane.frame.minY, page.frame.minY, accuracy: 0.5)
        XCTAssertEqual(pane.frame.maxY, page.frame.maxY, accuracy: 0.5)

        container.setLibraryWidth(640, animated: false)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.width, 640)
        XCTAssertEqual(page.frame.minX, 640, accuracy: 0.5)

        container.setLibraryWidth(2000, animated: false)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.width, 1160, "Some of the page stays in view")
        XCTAssertEqual(window.frame.width, 1200)

        container.setLibraryWidth(360, animated: false)
        container.setLibraryWidth(2000, pushesPage: true, animated: false)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(page.frame.minX, 1160, accuracy: 0.5)
        XCTAssertEqual(page.frame.width, fullWidth - 360, accuracy: 0.5, "A pushed page keeps its width")
        XCTAssertEqual(window.frame.width, 1200)
        container.setLibraryWidth(640, animated: false)
        container.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(page.frame.width, fullWidth - 640, accuracy: 0.5)

        window.orderFront(nil)
        container.hideLibrary(animated: true)
        container.view.layoutSubtreeIfNeeded()
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        XCTAssertTrue(pane.superview === container.view, "Library shows until it has slid out")
        XCTAssertNotNil(page.layer?.mask)
        XCTAssertEqual(page.frame.width, fullWidth, accuracy: 0.5)
        RunLoop.main.run(until: Date().addingTimeInterval(LibrarySlide.Timing.slide.duration + 0.4))
        XCTAssertNil(pane.superview)
        XCTAssertNil(page.layer?.mask)
        XCTAssertEqual(page.frame.width, fullWidth, accuracy: 0.5)
    }

    func testSpacesWidthFitsEveryCard() {
        let spaces = LibraryViewModule.Section.spaces
        XCTAssertEqual([0, 2, 3, 12].map { spaces.sidebarWidth(spaceCount: $0) }, [684, 684, 946, 3304])
        XCTAssertEqual(LibraryViewModule.Section.media.sidebarWidth(spaceCount: 12), 360)
    }

    func testEscapeClosesLibraryUnlessTextOrThePageHasIt() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        var closed = 0
        module.onClose = { closed += 1 }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        module.view.frame = NSRect(x: 0, y: 0, width: 360, height: 700)
        let page = FocusableView(frame: NSRect(x: 360, y: 0, width: 240, height: 700))
        content.addSubview(module.view)
        content.addSubview(page)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func pressEscape() throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
        }
        func searchField(in view: NSView) -> NSSearchField? {
            if let field = view as? NSSearchField { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }

        XCTAssertTrue(window.makeFirstResponder(page))
        try pressEscape()
        XCTAssertEqual(closed, 0, "The page keeps its own Escape")

        module.takeFocus()
        try pressEscape()
        XCTAssertEqual(closed, 1)

        let search = try XCTUnwrap(searchField(in: module.view))
        XCTAssertTrue(window.makeFirstResponder(search))
        try pressEscape()
        XCTAssertEqual(closed, 2, "An empty search has no use for Escape")

        XCTAssertTrue(window.makeFirstResponder(search))
        search.currentEditor()?.string = "report"
        try pressEscape()
        XCTAssertEqual(closed, 2, "The search clears its text first")
        module.view.removeFromSuperview()
    }

    func testCloseTabTabSwitchAndLayoutChangeLeaveLibrary() throws {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        defer { PhiPreferences.GeneralSettings.saveLayoutMode(layoutMode) }
        let state = try makeState()
        state.tabs = (1...4).map { Tab(guid: $0, url: "https://e\($0).example", isActive: $0 == 1, index: $0 - 1) }
        state.splits = [SplitGroup(id: "split", tabIds: [1, 2], layout: .vertical,
                                   fractions: SplitGroup.equalFractions(paneCount: 2))]
        state.updateNormalTabs()
        state.focusingTab = state.tabs[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = SpaceSessionWindowController(
            window: window, windowId: state.windowId, profileId: state.profileId, spaceId: state.spaceId,
            account: try XCTUnwrap(store).account, browserState: state, dormant: true)
        defer {
            controller.discardDormant()
            window.close()
        }
        let source = NSView()
        try XCTUnwrap(window.contentView).addSubview(source)
        var isVisible: Bool { controller.isLibraryVisible }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        func open(line: UInt = #line) {
            controller.showLibrary(from: source, section: .history)
            settle()
            XCTAssertTrue(isVisible, line: line)
        }
        let closeTab = NSMenuItem(title: "Close Tab", action: nil, keyEquivalent: "")
        closeTab.tag = CommandWrapper.IDC_CLOSE_TAB.rawValue

        open()
        XCTAssertTrue(CommandDispatcher.dispatchCommand(closeTab, window: window), "Close Tab goes to Library")
        XCTAssertFalse(isVisible)
        XCTAssertEqual(state.tabs.count, 4)
        XCTAssertFalse(CommandDispatcher.dispatchCommand(closeTab, window: window), "Then to the tab again")

        open()
        state.focusingTab = state.tabs[1]
        settle()
        XCTAssertTrue(isVisible, "Another pane of the same split is no tab switch")
        state.focusingTab = state.tabs[2]
        settle()
        XCTAssertFalse(isVisible)

        open()
        controller.showLibrary(from: source)
        settle()
        XCTAssertFalse(isVisible, "The Library button also closes it")

        open()
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        settle()
        XCTAssertFalse(isVisible)
        open()
        XCTAssertTrue(controller.isLibraryOverlayVisible, "Without a sidebar Library is over the window")
        XCTAssertTrue(CommandDispatcher.dispatchCommand(closeTab, window: window))
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertFalse(isVisible)
        open()
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        settle()
        XCTAssertFalse(isVisible)

        open()
        XCTAssertFalse(controller.isLibraryOverlayVisible)
    }

    func testMediaPreviewTakesFocusFromTheBrowserWindow() throws {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        defer { PhiPreferences.GeneralSettings.saveLayoutMode(layoutMode) }
        let state = try makeState()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let session = SpaceSessionWindowController(
            window: window, windowId: state.windowId, profileId: state.profileId, spaceId: state.spaceId,
            account: try XCTUnwrap(store).account, browserState: state, dormant: true)
        window.contentViewController = session.mainSplitViewController
        window.setContentSize(NSSize(width: 1200, height: 800))
        let library = LibrarySidebarController(session: session)
        defer {
            library.dismiss(animated: false)
            session.discardDormant()
            window.close()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        library.show(section: .media)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        try XCTSkipUnless(window.isKeyWindow, "The test host is not the active app")

        // The preview closes itself for an unknown item, so its focus is recorded rather than read afterwards.
        var focused: [String] = []
        var previewTookFocus = false
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                              queue: nil) { notification in
            guard let focusedWindow = notification.object as? NSWindow else { return }
            focused.append(String(describing: type(of: focusedWindow)))
            if focusedWindow.parent === window { previewTookFocus = true }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        library.module.navigationState.mediaPreview = UUID()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(previewTookFocus, "Opening the preview moves focus to it; focused: \(focused), active: \(NSApp.isActive), "
            + "key: \(window.isKeyWindow), visible: \(library.isVisible), children: \(window.childWindows ?? [])")

        library.module.closeMediaPreview()
        library.dismiss(animated: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(window.isKeyWindow, "Closing it gives focus back")
    }

    func testBrowserShortcutsLeaveTheFocusedMediaPreview() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }
        let window = makeWindow()
        let preview = makeWindow()
        defer {
            window.close()
            preview.close()
        }
        window.contentView?.addSubview(module.view)
        window.orderFront(nil)
        preview.orderFront(nil)
        module.previewWindow = preview
        func press(_ command: CommandWrapper) throws {
            let key = try XCTUnwrap(Shortcuts.key(for: command))
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: key.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: preview.windowNumber, context: nil, characters: key.characters,
                charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: 0)))
        }

        let item = UUID()
        module.navigationState.mediaPreview = item
        try press(.IDC_ZOOM_PLUS)
        XCTAssertEqual(module.navigationState.mediaPreview, item, "Other shortcuts leave the preview open")
        for command in [CommandWrapper.PHI_TAB_SWITCHER_FORWARD, .PHI_TAB_SWITCHER_BACKWARD, .IDC_TAB_SEARCH,
                        .PHI_TOGGLE_SIDEBAR, .PHI_TOGGLE_CHATBAR] {
            module.navigationState.mediaPreview = item
            try press(command)
            XCTAssertNil(module.navigationState.mediaPreview, "\(command) goes to the browser window")
        }
        module.view.removeFromSuperview()
    }

    func testRailIsOnTheSidebarsSide() throws {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        let position = PhiPreferences.GeneralSettings.loadSidebarPosition()
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        defer {
            PhiPreferences.GeneralSettings.saveLayoutMode(layoutMode)
            PhiPreferences.GeneralSettings.saveSidebarPosition(position)
        }
        let state = try makeState()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let session = SpaceSessionWindowController(
            window: window, windowId: state.windowId, profileId: state.profileId, spaceId: state.spaceId,
            account: try XCTUnwrap(store).account, browserState: state, dormant: true)
        defer {
            session.discardDormant()
            window.close()
        }
        let library = LibrarySidebarController(session: session)
        for (side, edge) in [(SidebarPosition.left, HorizontalEdge.leading), (.right, .trailing)] {
            PhiPreferences.GeneralSettings.saveSidebarPosition(side)
            library.show(section: .history)
            XCTAssertEqual(library.placement, .coveringTabs)
            XCTAssertEqual(library.module.navigationState.railEdge, edge)
            XCTAssertTrue(library.module.navigationState.hasWindowControls)
            library.dismiss(animated: false)
        }
    }

    func testStandaloneSplitMovesWithAPushedPage() throws {
        let layoutMode = PhiPreferences.GeneralSettings.loadLayoutMode()
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        defer { PhiPreferences.GeneralSettings.saveLayoutMode(layoutMode) }
        let state = try makeState()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let split = MainSplitViewController(state: state, hosted: false)
        window.contentViewController = split
        split.setSidebarCollapsed(false, animated: false)
        window.setContentSize(NSSize(width: 1200, height: 800))
        var page: NSRect {
            split.view.layoutSubtreeIfNeeded()
            let view = split.webContentContainerViewController.view
            return view.convert(view.bounds, to: split.view)
        }
        let before = page
        let onLeft = !SidebarPosition.isOnRight
        let pane = LibraryPaneView(content: NSView(), themeSource: state.themeContext)

        split.showLibrary(pane, width: 2000, pushesPage: true, animated: false)
        XCTAssertEqual(page.width, before.width, accuracy: 1)
        XCTAssertEqual(onLeft ? page.minX : 1200 - page.maxX, 1160, accuracy: 1)
        XCTAssertEqual(pane.frame.width, 1160, accuracy: 1)
        window.setContentSize(NSSize(width: 1000, height: 800))
        XCTAssertEqual(split.view.bounds.width, 1000, "Library leaves the window free to get narrower")
        XCTAssertEqual(onLeft ? page.minX : 1000 - page.maxX, 960, accuracy: 1)
        window.setContentSize(NSSize(width: 1200, height: 800))

        split.setLibraryWidth(360, animated: false)
        XCTAssertEqual(page.width, 840, accuracy: 1.5)
        XCTAssertEqual(onLeft ? page.minX : 1200 - page.maxX, 360, accuracy: 1.5)
        split.setLibraryWidth(2000, pushesPage: true, animated: false)
        split.hideLibrary(animated: false)
        XCTAssertEqual(page.minX, before.minX, accuracy: 1)
        XCTAssertEqual(page.width, before.width, accuracy: 1)
    }

    func testReopeningAtAnotherSectionBuildsOnlyThatOne() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        let window = makeWindow(showing: module)
        defer { window.close() }
        module.navigationState.selection = .spaces
        settle()
        let sections = try XCTUnwrap(sectionsController(in: module.view))
        XCTAssertEqual(Set(sections.pages.keys), [.downloads, .spaces], "Precondition.")
        module.view.removeFromSuperview()
        settle()

        // As the Downloads button does.
        module.navigationState.selection = .downloads
        window.contentView?.addSubview(module.view)
        XCTAssertEqual(Set(sections.pages.keys), [.downloads])
        settle()
        XCTAssertEqual(Set(sections.pages.keys), [.downloads])
    }

    func testComingBackToDownloadsRefreshesThem() throws {
        let module = LibraryViewModule(browserState: try makeState(), presentation: .sidebar)
        let window = makeWindow(showing: module)
        defer { window.close() }
        module.navigationState.selection = .media
        settle()
        var refreshes = 0
        let subscription = module.downloadsManager.$isLoading.dropFirst().filter { $0 }.sink { _ in refreshes += 1 }
        defer { subscription.cancel() }

        module.navigationState.selection = .history
        settle()
        XCTAssertEqual(refreshes, 0)
        module.navigationState.selection = .downloads
        settle()
        XCTAssertEqual(refreshes, 1)
    }

    private func makeWindow(showing module: LibraryViewModule) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        module.view.frame = NSRect(x: 0, y: 0, width: 360, height: 600)
        window.contentView?.addSubview(module.view)
        window.orderFront(nil)
        settle()
        return window
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    private func sectionsController(in view: NSView) -> LibrarySectionsController? {
        if let controller = view.nextResponder as? LibrarySectionsController { return controller }
        return view.subviews.lazy.compactMap { self.sectionsController(in: $0) }.first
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

private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {}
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
