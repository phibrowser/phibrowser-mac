// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// The page container lays out its tab strip and page area for the layout
/// mode and page geometry preferences. Defaults notifications fire for every
/// key, so unrelated writes must not relay the page area out.
@MainActor
final class WebContentContainerLayoutModeTests: XCTestCase {

    private static let unrelatedKey = "WebContentContainerLayoutModeTests.unrelated"

    private var tempDirectories: [URL] = []
    private var windows: [NSWindow] = []
    private var states: [BrowserState] = []
    private var previousLayout: Any?
    private var previousCompactTabStrip: Any?

    override func setUpWithError() throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        previousCompactTabStrip = UserDefaults.standard.object(forKey: Tinker.Key.compactTabStrip.rawValue)
        Tinker.set(nil, for: .compactTabStrip)
    }

    override func tearDownWithError() throws {
        windows.forEach { $0.close() }
        windows.removeAll()
        states.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.unrelatedKey)
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        previousLayout = nil
        Tinker.set(previousCompactTabStrip, for: .compactTabStrip)
        previousCompactTabStrip = nil
        let fileManager = FileManager.default
        for directory in tempDirectories {
            try? fileManager.removeItem(at: directory)
        }
        tempDirectories.removeAll()
    }

    func testWritingAnotherDefaultDoesNotRelayOutThePageArea() async throws {
        let tabStripBar = try await makeContainerTabStripBar()
        XCTAssertTrue(tabStripBar.isHidden, "precondition: performance hides the tab strip")

        // Undo the layout by hand; only a relayout puts it back.
        tabStripBar.isHidden = false
        UserDefaults.standard.set(UUID().uuidString, forKey: Self.unrelatedKey)
        await drainMainQueue()

        XCTAssertFalse(tabStripBar.isHidden, "a write to another default relaid out the page area")
    }

    func testChangingTheLayoutModeRelaysOutThePageArea() async throws {
        let tabStripBar = try await makeContainerTabStripBar()

        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        await drainMainQueue()
        XCTAssertFalse(tabStripBar.isHidden, "comfortable shows the tab strip")

        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        await drainMainQueue()
        XCTAssertTrue(tabStripBar.isHidden, "performance hides it again")
    }

    func testTheCompactTabStripResizesAnOpenWindow() async throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let tabStripBar = try await makeContainerTabStripBar()
        let container = try XCTUnwrap(tabStripBar.superview)
        let strip = try XCTUnwrap(tabStripBar.subviews.compactMap { $0 as? TabStrip }.first)
        let newTabButton = try XCTUnwrap(strip.subviews.compactMap { $0 as? NewTabButton }.first)
        try XCTUnwrap(states.last).pinnedTabs = (0..<3).map {
            Tab(guid: 990 + $0, url: "https://pin\($0).example/", isActive: false, index: $0)
        }
        await drainMainQueue()
        container.layoutSubtreeIfNeeded()
        // Pinned tabs, their overflow button aside, sit in the strip's first subview.
        let pinnedZone = try XCTUnwrap(strip.subviews.first)
        let pinnedWidth = pinnedZone.frame.width
        XCTAssertGreaterThan(pinnedWidth, 0)
        let regular = tabStripBar.frame

        Tinker.set(true, for: .compactTabStrip)
        await drainMainQueue()
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(tabStripBar.frame.height, regular.height - 4)
        XCTAssertEqual(tabStripBar.frame.maxY, regular.maxY, "the strip's top edge stays")
        XCTAssertEqual(pinnedZone.frame.size, CGSize(width: pinnedWidth, height: regular.height - 8))
        XCTAssertEqual(newTabButton.frame.size, CGSize(width: 28, height: 28))
        XCTAssertEqual(newTabButton.frame.midY, TabStripMetrics.Strip.bottomSpacing + TabStripMetrics.Strip.tabHeight / 2)

        Tinker.set(nil, for: .compactTabStrip)
        await drainMainQueue()
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(tabStripBar.frame, regular)
        XCTAssertEqual(pinnedZone.frame.width, pinnedWidth, "the rebuild keeps the pinned zone")
        XCTAssertEqual(newTabButton.frame.size, CGSize(width: 32, height: 32))
    }

    // MARK: - Helpers

    /// A page container with no tabs, shown in a window; returns the view of
    /// its tab strip bar, which only the comfortable layout shows.
    private func makeContainerTabStripBar() async throws -> NSView {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let store = LocalStore(account: Account(userID: UUID().uuidString),
                               storeDirectoryURL: directory)
        let state = BrowserState(windowId: 17, localStore: store, profileId: "Default")
        states.append(state)

        let container = WebContentContainerViewController(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable],
                              backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        window.contentViewController = container
        window.orderFront(nil)
        // The sidebar-collapse subscription relays out once, asynchronously.
        await drainMainQueue()

        let tabStripBar = container.children.lazy
            .compactMap { $0 as? TabStripBarController }
            .first
        return try XCTUnwrap(tabStripBar, "the container built no tab strip bar").view
    }

    /// The container learns of a new mode on the main queue. Yields the main actor
    /// until everything queued on it so far has run, a few rounds deep for
    /// chained hops: a fixed wait fell short while earlier tests' teardown
    /// was still draining. A round that does not drain within 2 s fails the
    /// test, or the negative case would pass on a relayout that never ran.
    private func drainMainQueue() async {
        for _ in 0..<3 {
            let drained = expectation(description: "Main queue drained")
            DispatchQueue.main.async { drained.fulfill() }
            await fulfillment(of: [drained], timeout: 2)
        }
    }
}
