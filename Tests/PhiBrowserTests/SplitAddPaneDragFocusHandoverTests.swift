// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// PHI-2304: pressing a sidebar row focuses the dragged tab, and the drag
/// hands focus back to the split once it is over the page. The drop
/// container asks for the new pane's space in that same turn, a main-queue
/// hop before the page container switches to the split's controller. The
/// split must still open the space once it is on screen.
@MainActor
final class SplitAddPaneDragFocusHandoverTests: XCTestCase {

    private var tempDirectory: URL!
    private var window: NSWindow!
    private var state: BrowserState!

    override func tearDownWithError() throws {
        state?.tabDraggingSession.cancel()
        window?.close()
        window = nil
        state = nil
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    func testPanesMakeWayWhenTheDragHandsFocusBackToTheSplit() throws {
        tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let store = LocalStore(account: Account(userID: UUID().uuidString),
                               storeDirectoryURL: tempDirectory)
        state = BrowserState(windowId: 123459304, localStore: store, profileId: "Default")

        // Held here: a wrapper's `nativeView` is weak.
        let webViews = (0..<3).map { _ in NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)) }
        let tabs = webViews.enumerated().map { index, webView in
            let wrapper = PageColorTestWebContentWrapper(urlString: "https://tab\(index).example/")
            wrapper.nativeView = webView
            return Tab(guid: 940 + index, url: wrapper.urlString, isActive: index == 0,
                       index: index, webContentView: wrapper)
        }
        state.tabs = tabs
        state.updateNormalTabs()
        state.focusingTab = tabs[0]
        // The first two tabs are a split; the third is the tab dragged in.
        state.handleSplitCreated(splitId: "focused-split",
                                 tabIds: [tabs[0].guid, tabs[1].guid],
                                 layout: .vertical,
                                 fractions: [0.5, 0.5])

        let container = WebContentContainerViewController(state: state)
        container.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                          styleMask: [.titled, .resizable],
                          backing: .buffered,
                          defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = container
        window.orderFront(nil)
        try waitUntilMounted(webViews[0])
        try waitUntilMounted(webViews[1])
        let restingMinX = webViews[0].convert(webViews[0].bounds, to: nil).minX

        // Press the third tab's sidebar row: it takes focus, then the drag
        // starts.
        state.tabDraggingSession.recordFocusBeforeMouseDown()
        state.focuseTab(tabs[2])
        try waitUntilMounted(webViews[2])
        state.tabDraggingSession.begin(draggingItem: tabs[2], screenLocation: nil)

        // The drag enters the page at the left edge: "Add Left".
        let drop = container.splitTabDropContainer
        let area = drop.pageAreaProvider?() ?? drop.bounds
        let pointInWindow = drop.convert(CGPoint(x: area.minX + area.width * 0.06, y: area.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: pointInWindow)
        XCTAssertTrue(drop.isSplitDragContextValid(at: screenPoint, draggedTabId: tabs[2].guid))
        XCTAssertEqual(state.focusingTab?.guid, tabs[0].guid, "focus was not handed back to the split")
        XCTAssertEqual(drop.splitZoneForScreenPoint(screenPoint, draggedTabId: tabs[2].guid), .insert(0))
        drop.showSplitDropHints(draggedTabId: tabs[2].guid, at: screenPoint)

        // The page container switches to the split a main-queue hop later.
        try waitUntilMounted(webViews[0])
        let previewMinX = webViews[0].convert(webViews[0].bounds, to: nil).minX
        XCTAssertGreaterThan(previewMinX, restingMinX + 100,
                             "the first pane did not make way for the pane being added")
    }

    /// Waits for `webView` to join the window, then lets the display cycle
    /// run.
    private func waitUntilMounted(_ webView: NSView,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(2)
        while webView.window == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        _ = try XCTUnwrap(webView.window, "the tab was never mounted", file: file, line: line)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    }
}
