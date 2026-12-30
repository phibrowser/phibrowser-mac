// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import XCTest
import struct SwiftUI.Text
@testable import Phi

@MainActor
final class HostedSidebarStateTests: XCTestCase {
    private var store: LocalStore!
    /// The account's core store (step T); `store` is its `LocalStore`.
    private var core: CoreBackedStore!
    private var directory: URL!
    private var accountDirectory: URL!
    private var previousLayout: Any?
    private var previousSidebarPosition: Any?
    private var slots: [SpaceWindowSlot] = []
    private var fixtureSessions: [SpaceSessionWindowController] = []
    private var subscriptions = Set<AnyCancellable>()
    /// Stand-in web views of `mountPage`, held here: a wrapper's `nativeView` is weak.
    private var webViews: [NSView] = []
    private let manager = SpaceManager(observeAccountChanges: false)
    private var nextWindowId = 123456789

    override func setUp() async throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        // The geometry below is the left sidebar's, whatever side the
        // developer running the suite chose.
        previousSidebarPosition = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.sidebarPositionKey)
        PhiPreferences.GeneralSettings.saveSidebarPosition(.left)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        core = try await CoreBackedStore.make()
        accountDirectory = core.account.userDataStorage
        store = core.store
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        webViews.removeAll()
        manager.discardSpacePrewarm()
        for slot in slots { slot.closeShellIfPresent() }
        for session in fixtureSessions where BrowserWindowControllersManager.shared.controller(for: session.windowId) === session {
            session.discardDormant()
        }
        fixtureSessions.removeAll()
        slots.removeAll()
        // Drain queued UI reads before resetting their SwiftData context.
        await drainPresentationUpdates()
        await core?.close()
        store = nil
        for url in [directory, accountDirectory].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        UserDefaults.standard.set(previousSidebarPosition, forKey: PhiPreferences.GeneralSettings.sidebarPositionKey)
        try await super.tearDown()
    }

    func testFloatingSidebarCanBeReleasedBeforeLoadingItsView() {
        let state = makeState(spaceId: "unloaded-floating-sidebar")
        weak var releasedSidebar: FloatingSidebarViewController?
        autoreleasepool {
            let sidebar = FloatingSidebarViewController(
                presented: PresentedSession(fixed: state),
                mediaController: SidebarMediaController(browserState: state))
            releasedSidebar = sidebar
            XCTAssertFalse(sidebar.isViewLoaded)
        }
        XCTAssertNil(releasedSidebar)
        weak var releasedPage: SidebarSpacePageViewController?
        autoreleasepool {
            let page = SidebarSpacePageViewController(state: state, style: .floating)
            releasedPage = page
            XCTAssertFalse(page.isViewLoaded)
        }
        XCTAssertNil(releasedPage)
    }

    func testMediaVisitHistoryKeepsAllLiveTabsWhileSwitcherStaysLimited() {
        let state = makeState(spaceId: "media-history")
        let tabs = (0..<12).map { index in
            Tab(guid: 100_000 + index, url: "https://example.test/\(index)",
                isActive: false, index: index, title: "Media \(index)")
        }
        state.tabs = tabs
        for tab in tabs { state.tabSwitchManager.recordActiveTab(tab) }
        XCTAssertEqual(state.tabSwitchManager.visitedTabIDs, tabs.reversed().map(\.guid),
                       "Unrelated visits must not erase older live media visit order")
        XCTAssertEqual(state.tabSwitchManager.recentTabIDs,
                       Array(tabs.reversed().prefix(TabSwitchMetrics.maxRecentTabs)).map(\.guid),
                       "The existing tab switcher must keep its five-item scope")
        state.tabSwitchManager.removeTab(tabID: tabs[4].guid)
        state.tabs.removeAll { $0.guid == tabs[0].guid || $0.guid == tabs[4].guid }
        state.tabSwitchManager.recordActiveTab(tabs[2])
        XCTAssertEqual(state.tabSwitchManager.visitedTabIDs.first, tabs[2].guid)
        XCTAssertFalse(state.tabSwitchManager.visitedTabIDs.contains(tabs[0].guid))
        XCTAssertFalse(state.tabSwitchManager.visitedTabIDs.contains(tabs[4].guid))
        XCTAssertEqual(state.tabSwitchManager.recentTabIDs.count, TabSwitchMetrics.maxRecentTabs)
    }

    func testMediaSwipeOwnsHorizontalAndMomentumButPassesVertical() {
        let host = SidebarMediaHostingView(rootView: Text(verbatim: "Media gesture test"))
        host.frame.size = NSSize(width: 400, height: 124)
        XCTAssertTrue(host.handleMediaSwipe(deltaX: 0, deltaY: 0, phase: .began, momentum: [], timestamp: 0))
        XCTAssertTrue(host.handleMediaSwipe(deltaX: -45, deltaY: 1, phase: .changed, momentum: [], timestamp: 0.1))
        host.cancelMediaSwipe()
        XCTAssertTrue(host.isMediaSwipeCancelled)
        XCTAssertTrue(host.handleMediaSwipe(deltaX: -45, deltaY: 0, phase: .changed, momentum: [], timestamp: 0.15),
                      "A cancelled physical swipe must not fall through to Space navigation")
        XCTAssertTrue(host.isMediaSwipeCancelled, "Changed events must not adopt a new card after cancellation")
        XCTAssertTrue(host.handleMediaSwipe(deltaX: 0, deltaY: 0, phase: .ended, momentum: [], timestamp: 0.2))
        XCTAssertFalse(host.isMediaSwipeCancelled)
        XCTAssertTrue(host.handleMediaSwipe(deltaX: -80, deltaY: 0, phase: [], momentum: .changed, timestamp: 0.3),
                      "Momentum must remain consumed rather than starting Space navigation")
        XCTAssertTrue(host.handleMediaSwipe(deltaX: 0, deltaY: 0, phase: .began, momentum: [], timestamp: 1))
        XCTAssertFalse(host.handleMediaSwipe(deltaX: 1, deltaY: -40, phase: .changed, momentum: [], timestamp: 1.1),
                       "Vertical card scrolling must pass through")
        XCTAssertTrue(host.handleMediaSwipe(deltaX: 0, deltaY: 0, phase: .began, momentum: [], timestamp: 2))
        XCTAssertTrue(host.handleMediaSwipe(deltaX: 45, deltaY: 1, phase: .changed, momentum: [], timestamp: 2.1),
                      "A rightward card gesture must also stay out of Space navigation")
    }

    func testColdAndWarmPresentationCannotChangeCollapsedShell() throws {
        try checkPresentation(collapsed: true)
    }

    func testColdAndWarmPresentationCannotChangeExpandedShell() throws {
        try checkPresentation(collapsed: false)
    }

    private func checkPresentation(collapsed: Bool) throws {
        let slot = makeSlot()
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarGeometry(width: 240, collapsed: collapsed)
        var changes: [Bool] = []
        split.sidebarCollapsedPublisher.sink { changes.append($0) }.store(in: &subscriptions)
        let first = makeSession(in: slot, spaceId: "first")
        let cold = makeSession(in: slot, spaceId: "cold")
        // A dormant session already reads the owner, before presentation or
        // Browser creation. There is no default collapse value to inherit.
        XCTAssertEqual(cold.browserState.sidebarCollapsed, collapsed)
        first.presentInShell(completing: false, deferringChromium: true)
        first.concealFromShell(removingView: false, deferringChromium: true)
        cold.presentInShell(installingView: false, completing: false, deferringChromium: true)
        cold.installPageTreeInShell()
        XCTAssertEqual(cold.browserState.sidebarCollapsed, collapsed)
        cold.installSessionViewInShell()
        first.removeSessionViewFromShell()
        cold.concealFromShell(removingView: false, deferringChromium: true)
        first.presentInShell(completing: false, deferringChromium: true)
        cold.removeSessionViewFromShell()
        XCTAssertEqual(split.isSidebarCollapsed, collapsed)
        XCTAssertEqual(first.browserState.sidebarWidth, split.sidebarWidth)
        XCTAssertEqual(cold.browserState.sidebarWidth, split.sidebarWidth)
        XCTAssertEqual(changes, [collapsed], "Session lifecycle must never write shell geometry")
    }

    func testSubscribersBeforeControllerAttachmentObserveTheSharedOwner() throws {
        let slot = makeSlot()
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarGeometry(width: 240, collapsed: true)
        let state = makeState(spaceId: "cold")
        var changes: [Bool] = []
        state.sidebarCollapsedPublisher.sink { changes.append($0) }.store(in: &subscriptions)
        let cold = makeSession(in: slot, state: state)
        XCTAssertTrue(try XCTUnwrap(changes.last))
        split.setSidebarCollapsed(false, animated: false)
        XCTAssertFalse(state.sidebarCollapsed)
        XCTAssertFalse(try XCTUnwrap(changes.last))
        // Observe while still dormant, and again while its tree is concealed.
        cold.presentInShell(completing: false, deferringChromium: true)
        cold.concealFromShell(deferringChromium: true)
        split.setSidebarCollapsed(true, animated: false)
        XCTAssertTrue(state.sidebarCollapsed)
        XCTAssertTrue(try XCTUnwrap(changes.last))
    }

    func testCommandsChangeOnlyTheirOwningShell() async throws {
        let firstSlot = makeSlot()
        let secondSlot = makeSlot()
        let first = makeSession(in: firstSlot, spaceId: "first")
        let second = makeSession(in: secondSlot, spaceId: "second")
        let firstSplit = try XCTUnwrap(firstSlot.shell?.split)
        let secondSplit = try XCTUnwrap(secondSlot.shell?.split)
        firstSplit.setSidebarGeometry(width: 240, collapsed: false)
        secondSplit.setSidebarGeometry(width: 320, collapsed: false)
        // The menu/header command reaches the window owner directly, even
        // before this session has a Browser or has been presented.
        first.browserState.toggleSidebar(true)
        await drainPresentationUpdates()
        XCTAssertTrue(firstSplit.isSidebarCollapsed)
        XCTAssertFalse(secondSplit.isSidebarCollapsed)
        XCTAssertEqual(first.browserState.sidebarWidth, 0)
        XCTAssertEqual(second.browserState.sidebarWidth, secondSplit.sidebarWidth)
    }

    func testStandaloneIncognitoAndKioskRemainIndependent() async throws {
        let slot = makeSlot()
        let hosted = makeSession(in: slot, spaceId: "hosted")
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarGeometry(width: 240, collapsed: false)
        let state = makeState(spaceId: "standalone")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = SpaceSessionWindowController(window: window, windowId: state.windowId,
            browserType: .incognito, profileId: state.profileId, account: store.account, browserState: state)
        defer { window.close(); withExtendedLifetime(controller) {} }
        var changes: [Bool] = []
        state.sidebarCollapsedPublisher.sink { changes.append($0) }.store(in: &subscriptions)
        state.toggleSidebar(true)
        await drainPresentationUpdates()
        XCTAssertTrue(state.sidebarCollapsed)
        XCTAssertTrue(try XCTUnwrap(changes.last))
        XCTAssertFalse(hosted.browserState.sidebarCollapsed)
        let standaloneHost = controller.mainSplitViewController.webContentContainerViewController.floatingSidebarHost
        XCTAssertFalse(standaloneHost === split.floatingSidebarHost)
        standaloneHost.showFloatingSidebar()
        XCTAssertTrue(standaloneHost.isVisible)
        XCTAssertFalse(split.floatingSidebarHost.isVisible)
        let kiosk = KioskBrowserState(windowId: 123456700, localStore: store, profileId: "Default", isIncognito: false)
        kiosk.toggleSidebar(false)
        XCTAssertTrue(kiosk.sidebarCollapsed)
        XCTAssertEqual(kiosk.sidebarWidth, 0)
    }

    func testClosingShellWithAthenaLoanHidesWithoutDestroyingTheSlot() throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "borrowed")
        slot.registerWindow(session, for: session.spaceId)
        slot.presentRequestedSession(session, activate: false)
        let tab = mountPage(in: session)
        tab.isLentToAthena = true
        XCTAssertTrue(slot.hasAthenaLentTab)

        XCTAssertFalse(slot.shellRequestedClose())
        XCTAssertFalse(try XCTUnwrap(slot.shell?.window).isVisible)
        XCTAssertTrue(slot.windowsBySpaceId[session.spaceId] === session)

        XCTAssertTrue(slot.revealBorrowedWindowOnReopen())
        XCTAssertTrue(try XCTUnwrap(slot.shell?.window).isVisible)
        XCTAssertTrue(slot.windowsBySpaceId[session.spaceId] === session)
    }

    func testFloatingPanelStaysOpenAcrossSpacesThatNeverOpenedIt() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let visited = makeSession(in: slot, spaceId: "visited-without-floating")
        let cold = makeSession(in: slot, spaceId: "cold")
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        split.setSidebarCollapsed(true, animated: false)
        // Visit the target without ever opening the floating sidebar there.
        visited.presentInShell(completing: false, deferringChromium: true)
        visited.concealFromShell(deferringChromium: true)
        first.presentInShell(completing: false, deferringChromium: true)
        host.showFloatingSidebar()
        let panel = try XCTUnwrap(host.floatingSidebarContainerView)
        XCTAssertTrue(host.isVisible)
        for target in [visited, cold, first] {
            target.presentInShell(completing: false, deferringChromium: true)
            for other in [first, visited, cold] where other !== target {
                other.concealFromShell(deferringChromium: true)
            }
            XCTAssertTrue(host.isVisible)
            XCTAssertTrue(host.floatingSidebarContainerView === panel)
            XCTAssertTrue(host.browserState === target.browserState)
            XCTAssertTrue(panel.window === slot.shell?.window)
            XCTAssertTrue(target.mainSplitViewController.webContentContainerViewController
                .floatingSidebarHost === host)
        }
        // A hidden panel must also stay hidden; a Space has no remembered
        // floating visibility to restore on return.
        host.hideFloatingSidebar(animated: false)
        visited.presentInShell(completing: false, deferringChromium: true)
        XCTAssertFalse(host.isVisible)
        XCTAssertTrue(host.floatingSidebarContainerView === panel)
        // The hidden panel keeps the presented Space's page hosted, and
        // its sidebar turns to that Space before the next hover shows it.
        let mounted = try XCTUnwrap(host.floatingSidebarViewController)
        XCTAssertTrue(host.browserState === visited.browserState)
        XCTAssertTrue(visited.mainSplitViewController.floatingSidebarPage.sidebar === mounted)
        host.showFloatingSidebar()
        XCTAssertTrue(host.isVisible)
        XCTAssertTrue(host.floatingSidebarViewController === mounted)
        XCTAssertTrue(mounted.state === visited.browserState)
        XCTAssertTrue(mounted.presentedPage === visited.mainSplitViewController.floatingSidebarPage)
        XCTAssertTrue(host.floatingSidebarContainerView === panel)
    }

    func testFloatingPanelShowsThePresentedSpaceWhenABackgroundSpaceMadeIt() throws {
        let slot = makeSlot()
        let presented = makeSession(in: slot, spaceId: "presented")
        let background = makeSession(in: slot, spaceId: "background")
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        // The presented Space shows before the panel exists; a background
        // Space warming up afterwards is what makes the panel's sidebar.
        presented.presentInShell(completing: false, deferringChromium: true)
        background.warmUpDormantTree()
        XCTAssertNotNil(host.floatingSidebarViewController)
        split.setSidebarCollapsed(true, animated: false)
        host.showFloatingSidebar()
        let mounted = try XCTUnwrap(host.floatingSidebarViewController)
        XCTAssertTrue(mounted.state === presented.browserState)
        XCTAssertTrue(mounted.presentedPage === presented.mainSplitViewController.floatingSidebarPage)
    }

    func testFloatingPanelShowsSpacePresentedBeforeItsQueuedWarmUpRuns() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let target = makeSession(in: slot, spaceId: "target")
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        first.presentInShell(completing: false, deferringChromium: true)

        // Background registration queues hosting one turn later. The target
        // can become the presented Space before that work runs.
        DispatchQueue.main.async { target.hostSidebarViewInShell() }
        first.concealFromShell(deferringChromium: true)
        target.presentInShell(completing: false, deferringChromium: true)
        XCTAssertNil(host.floatingSidebarViewController)
        await drainPresentationUpdates()
        let sidebar = try XCTUnwrap(host.floatingSidebarViewController)

        split.setSidebarCollapsed(true, animated: false)
        host.showFloatingSidebar()
        XCTAssertTrue(host.isVisible)
        XCTAssertTrue(sidebar.presentedPage === target.mainSplitViewController.floatingSidebarPage)
    }

    func testFloatingResidentSwitchPreservesGeometryAfterResize() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "resize-first")
        let next = makeSession(in: slot, spaceId: "resize-next")
        first.warmUpDormantTree()
        next.warmUpDormantTree()
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        split.setSidebarCollapsed(true, animated: false)
        first.presentInShell(completing: false, deferringChromium: true)
        host.showFloatingSidebar()
        let panel = try XCTUnwrap(host.floatingSidebarContainerView)
        let oldHeight = panel.frame.height
        let window = try XCTUnwrap(slot.shell?.window)
        window.setContentSize(NSSize(width: 1100, height: 820))
        split.view.layoutSubtreeIfNeeded()
        host.beginSpaceSwitch()
        host.present(next.browserState, retainingPrevious: true)
        let content = try XCTUnwrap(host.floatingSidebarViewController)
        XCTAssertTrue(host.isVisible)
        XCTAssertTrue(host.floatingSidebarContainerView === panel)
        XCTAssertNotEqual(panel.frame.height, oldHeight)
        XCTAssertEqual(panel.frame.height, host.view.bounds.height - 10, accuracy: 0.5)
        XCTAssertEqual(content.view.frame, try XCTUnwrap(content.view.superview).bounds)
        XCTAssertEqual(panel.frame.minX, 0, accuracy: 0.5)
        host.finishSpaceSwitch()
    }

    func testFirstPinDropBelowExtensionsKeepsGridAndAcceptsTab() async throws {
        try await checkFirstPinDrop(style: .docked, extensions: 2, gridHeight: 39)
    }

    func testFirstPinDropBelowTwoExtensionRowsInFloatingSidebar() async throws {
        try await checkFirstPinDrop(style: .floating, extensions: 7, gridHeight: 75)
    }

    func testFirstPinDropWithoutExtensionsStillOpensFromHeader() async throws {
        try await checkFirstPinDrop(style: .docked, extensions: 0, gridHeight: 0)
    }

    func testCrossWindowDragOverExtensionsDoesNotStartDestinationSession() async throws {
        let source = makeState(spaceId: "drag-source")
        let target = makeState(spaceId: "drag-target")
        let tab = Tab(guid: 902, url: "https://example.test/drag", isActive: true, index: 0)
        source.tabs = [tab]
        target.extensionManager.extensionChanged([["id": "ext", "name": "Extension", "isPinned": true]])
        target.extensionManager.shouldDisplayExtensionsWithinSidebar = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 39),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let controller = PinnedTabViewController(state: target)
        window.contentView = controller.view
        controller.setActive(true)
        defer { controller.setActive(false) }
        await drainPresentationUpdates()
        controller.view.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? ReorderingCollectionView }.first)
        let location = grid.convert(NSPoint(x: 96, y: 19), to: nil)
        let drag = SidebarTabDrop(window: window, location: location, tabID: tab.guid)
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingPasteboard.setString(String(source.windowId), forType: .sourceWindowId)

        source.tabDraggingSession.begin(draggingItem: tab, screenLocation: window.convertPoint(toScreen: location))
        XCTAssertEqual(grid.draggingEntered(drag), .move)
        XCTAssertEqual(grid.draggingUpdated(drag), .move)
        XCTAssertFalse(controller.isEmptyDropZoneRevealed)
        grid.draggingExited(drag)
        source.tabDraggingSession.cancel()
        grid.draggingEnded(drag)
        await drainPresentationUpdates()

        XCTAssertFalse(target.tabDraggingSession.snapshot.isDragging)
        XCTAssertFalse(target.isDraggingTab)
        XCTAssertEqual(controller.displayedHeight, 39)
    }

    private func checkFirstPinDrop(style: SidebarSpacePageViewController.Style,
                                   extensions: Int, gridHeight: CGFloat) async throws {
        let cacheKey = "Sidebar.pinnedTabsContainerHeight.v1"
        let previousHeight = UserDefaults.standard.object(forKey: cacheKey)
        defer { UserDefaults.standard.set(previousHeight, forKey: cacheKey) }
        UserDefaults.standard.removeObject(forKey: cacheKey)
        let state = makeState(spaceId: "first-pin")
        let tab = Tab(guid: 901, url: "https://example.test/first", isActive: true, index: 0)
        state.tabs = [tab]
        state.updateNormalTabs()
        state.extensionManager.extensionChanged((0..<extensions).map {
            ["id": "ext-\($0)", "name": "Extension \($0)", "isPinned": true, "pinnedIndex": $0]
        })
        state.extensionManager.shouldDisplayExtensionsWithinSidebar = extensions > 0
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let page = SidebarSpacePageViewController(state: state, style: style)
        page.view.frame = NSRect(x: 0, y: 0, width: 192, height: 500)
        window.contentView?.addSubview(page.view)
        page.setContentActive(true)
        defer { page.setContentActive(false) }
        let band = page.spaceSwitchPinnedStrip
        let grid = try XCTUnwrap(descendants(of: band).compactMap { $0 as? ReorderingCollectionView }.first)
        let root = try XCTUnwrap(grid.superview as? DragAwareView)
        let hint = try XCTUnwrap(root.subviews.compactMap { $0 as? DragAwareView }.first)
        func waitForHeight(_ height: CGFloat) async throws {
            let deadline = Date().addingTimeInterval(2)
            while band.frame.height != height && Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(band.frame.height, height)
        }

        try await waitForHeight(gridHeight)
        await drainPresentationUpdates()
        let originalGrid = grid.convert(grid.bounds, to: nil)
        let overGap = window.convertPoint(toScreen: NSPoint(x: originalGrid.midX, y: originalGrid.midY))
        let header = window.convertPoint(toScreen: NSPoint(x: 96, y: 550))
        let below = window.convertPoint(toScreen: NSPoint(x: originalGrid.midX, y: originalGrid.minY - 20))
        let session = state.tabDraggingSession
        session.begin(draggingItem: tab, screenLocation: below)
        session.update(screenLocation: below)
        XCTAssertTrue(hint.isHidden)
        session.update(screenLocation: extensions > 0 ? overGap : header)
        try await waitForHeight(gridHeight + 100)
        if extensions > 0 {
            XCTAssertFalse(grid.isHidden)
            XCTAssertEqual(grid.convert(grid.bounds, to: nil), originalGrid)
        }
        XCTAssertFalse(hint.isHidden)
        XCTAssertEqual(hint.convert(hint.bounds, to: nil).midY, band.convert(band.bounds, to: nil).minY + 50, accuracy: 1)
        XCTAssertEqual(UserDefaults.standard.double(forKey: cacheKey), style == .docked ? gridHeight : 0)
        session.cancel()
        try await waitForHeight(gridHeight)
        XCTAssertTrue(hint.isHidden)

        session.begin(draggingItem: tab, screenLocation: below)
        session.update(screenLocation: header)
        try await waitForHeight(gridHeight + 100)
        let location = NSPoint(x: originalGrid.midX, y: hint.convert(hint.bounds, to: nil).midY)
        var target = window.contentView?.hitTest(location)
        while let view = target, !view.registeredDraggedTypes.contains(.normalTab) {
            target = view.superview
        }
        XCTAssertTrue(target === root)
        let drag = SidebarTabDrop(window: window, location: location, tabID: tab.guid)
        defer { drag.draggingPasteboard.releaseGlobally() }
        XCTAssertEqual(root.draggingEntered(drag), .copy)
        XCTAssertTrue(root.prepareForDragOperation(drag))
        XCTAssertTrue(root.performDragOperation(drag))
        let pinnedHeight = extensions > 0 ? gridHeight + 8 + 45 : 5 + 45 + 6
        try await waitForHeight(pinnedHeight)
        XCTAssertEqual(state.pinnedTabs.first?.guidInLocalDB, try XCTUnwrap(tab.guidInLocalDB))
        XCTAssertEqual(grid.numberOfItems(inSection: 1), 1)
        XCTAssertTrue(hint.isHidden)
        XCTAssertEqual(UserDefaults.standard.double(forKey: cacheKey), style == .docked ? pinnedHeight : 0)

        session.begin(draggingItem: tab, screenLocation: below)
        session.update(screenLocation: header)
        XCTAssertTrue(hint.isHidden, "The grid already has a pinned tab")
        session.cancel()
    }

    func testPinnedPreparationReconcilesChangesBeforePublisherDelivery() throws {
        let state = makeState(spaceId: "pinned-prepare")
        let controller = PinnedTabViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = NSRect(x: 0, y: 0, width: 240, height: 300)
        controller.setActive(true)
        let collection = try XCTUnwrap(descendants(of: controller.view)
            .compactMap { $0 as? NSCollectionView }.first)
        let first = Tab(url: "https://example.test/first", isActive: false,
                        index: 0, customGuid: "prepare-first")
        let second = Tab(url: "https://example.test/second", isActive: false,
                         index: 1, customGuid: "prepare-second")
        state.pinnedTabs = [first]
        controller.formRestoredContentNow()
        XCTAssertEqual(collection.numberOfItems(inSection: 1), 1)
        let height = controller.contentHeight
        controller.formRestoredContentNow()
        XCTAssertEqual(collection.numberOfItems(inSection: 1), 1)
        XCTAssertEqual(controller.contentHeight, height)
        // No runloop drain: preparation must see changes even while the
        // Combine delivery is queued, including after an unchanged prepare.
        state.pinnedTabs = [second, first]
        controller.formRestoredContentNow()
        XCTAssertEqual(collection.numberOfItems(inSection: 1), 2)
        state.pinnedTabs = []
        controller.formRestoredContentNow()
        XCTAssertEqual(collection.numberOfItems(inSection: 1), 0)
        controller.setActive(false)
    }

    func testTheSidebarsAddressBarFollowsThePresentedSession() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        // Both pages become resident in the shell's one sidebar; `second`
        // is hosted last and `first` is the one presented.
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        XCTAssertTrue(slot.shell?.window.windowController === first)
        let sidebar = try XCTUnwrap(slot.shell?.split.sidebar)
        let bars = descendants(of: sidebar.view).compactMap { $0 as? SideAddressBar }
        XCTAssertEqual(bars.count, 1, "one sidebar, one address bar, however many Spaces")
        let bar = try XCTUnwrap(bars.first)
        XCTAssertTrue(bar.sessionBrowserStateForTesting === first.browserState)
        XCTAssertTrue(sidebar.presentedPage === first.mainSplitViewController.sidebarPage)
        XCTAssertFalse(first.mainSplitViewController.sidebarPage.view.isHidden)
        XCTAssertTrue(second.mainSplitViewController.sidebarPage.view.isHidden)

        first.concealFromShell(removingView: false, deferringChromium: true)
        second.presentInShell(completing: false, deferringChromium: true)
        XCTAssertTrue(bar.sessionBrowserStateForTesting === second.browserState)
        XCTAssertTrue(sidebar.presentedPage === second.mainSplitViewController.sidebarPage)
        XCTAssertTrue(first.mainSplitViewController.sidebarPage.view.isHidden)
        XCTAssertFalse(second.mainSplitViewController.sidebarPage.view.isHidden)
    }

    func testPresentedSessionRepublishesAndFollowsThePresentedTheme() {
        let first = makeState(spaceId: "presented-first")
        let second = makeState(spaceId: "presented-second")
        first.themeContext.mirrorsSharedAppearance = false
        second.themeContext.mirrorsSharedAppearance = false
        first.themeContext.setUserAppearanceChoice(.light)
        second.themeContext.setUserAppearanceChoice(.dark)

        let presented = PresentedSession(presenting: first)
        XCTAssertFalse(presented.themeContext === first.themeContext)
        XCTAssertEqual(presented.themeContext.userAppearanceChoice, .light)
        var spaceIds: [String] = []
        let subscription = presented.publisher { Just($0.spaceId) }.sink { spaceIds.append($0) }
        defer { subscription.cancel() }
        XCTAssertEqual(spaceIds, ["presented-first"])

        presented.present(second)
        XCTAssertTrue(presented.state === second)
        XCTAssertEqual(spaceIds, ["presented-first", "presented-second"])
        XCTAssertEqual(presented.themeContext.userAppearanceChoice, .dark)
        XCTAssertTrue(presented.themeContext.currentTheme === second.themeContext.currentTheme)

        // It keeps up with the Space it shows, and no longer with the one it left.
        second.themeContext.setUserAppearanceChoice(.light)
        XCTAssertEqual(presented.themeContext.userAppearanceChoice, .light)
        first.themeContext.setUserAppearanceChoice(.dark)
        XCTAssertEqual(presented.themeContext.userAppearanceChoice, .light)

        presented.present(second)
        XCTAssertEqual(spaceIds.count, 2, "presenting the same Space again publishes nothing")

        let fixed = PresentedSession(fixed: first)
        XCTAssertTrue(fixed.themeContext === first.themeContext)
    }

    func testCrashPagesBindToTheirOwnSession() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        // `second` was presented once, so its page tree stays resident in
        // the shell (hidden); `first` is the presented Space, so the shell's
        // windowController is `first`.
        second.presentInShell(completing: false, deferringChromium: true)
        second.concealFromShell(removingView: false, deferringChromium: true)
        first.presentInShell(completing: false, deferringChromium: true)
        second.removeSessionViewFromShell()
        XCTAssertTrue(slot.shell?.window.windowController === first)
        XCTAssertTrue(second.mainSplitViewController.view.isHidden)
        XCTAssertNotNil(second.mainSplitViewController.view.window)

        let tab = Tab(url: "https://example.com", isActive: true, index: 0)
        tab.crashState = CrashPageData(dictionary: ["title": "Aw, Snap!",
                                                    "buttonLabel": "Reload",
                                                    "helpLinkUrl": "https://example.com/help"])
        let page = WebContentViewController(state: second.browserState, tab: tab)
        let container = second.mainSplitViewController.webContentContainerViewController.view
        container.addSubview(page.view)
        page.view.frame = container.bounds
        page.updateAssociatedTab(tab)
        let crash = try XCTUnwrap(page.crashedPageControllerForTesting)
        XCTAssertTrue(crash.hostForTesting === second)
        XCTAssertFalse(crash.hostForTesting === first)
    }

    func testHostedPagesPaintNoBackdropOfTheirOwn() throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: UUID().uuidString)
        session.warmUpDormantTree()
        // The margins around a page's card must show the shell's page-area
        // backdrop, the one a Space switch ramps; a page painting its own
        // there keeps the leaving Space's color until the switch lands.
        let container = session.mainSplitViewController.webContentContainerViewController
        let tab = Tab(url: "https://example.com", isActive: true, index: 0)
        let page = try XCTUnwrap(container.splitPaneCompanionController(for: tab))
        let root = try XCTUnwrap(page.view as? BackdropContainerView)
        XCTAssertFalse(root.paintsBackdrop)
        XCTAssertNil(root.backdrop)
    }

    func testNativeFullscreenEscapePairsThePressWithReleaseOrCancellation() throws {
        // Deliver the native cancel action to the fixture's own window.
        // NSApp's key window can belong to the test host during startup.
        final class Button: NSButton {
            override func keyDown(with event: NSEvent) {
                window?.cancelOperation(self)
            }
        }

        final class Session: SpaceSessionWindowController {
            var presses = 0
            var releases = 0
            var postPasses = 0

            override func beginFullscreenEscape() -> (() -> Void)? {
                presses += 1
                return { [weak self] in self?.releases += 1 }
            }

            override func postHandleKeyEquivalent(_ event: NSEvent) -> PhiKeyEquivalentHandling {
                postPasses += 1
                return .unhandled
            }
        }

        let slot = makeSlot()
        let window = try XCTUnwrap(slot.shell?.window)
        let state = makeState(spaceId: "first")
        let session = Session(window: window, windowId: state.windowId,
            profileId: state.profileId, spaceId: state.spaceId, account: store.account,
            slot: slot, browserState: state, dormant: true)
        fixtureSessions.append(session)
        session.presentInShell(completing: false, deferringChromium: true)
        let button = Button(title: "Focus", target: nil, action: nil)
        window.contentView?.addSubview(button)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(button))
        state.toggleFullScreenMode(true)

        func escape(_ type: NSEvent.EventType, repeatKey: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: repeatKey, keyCode: 53))
            window.sendEvent(event)
        }

        try escape(.keyDown)
        try escape(.keyDown, repeatKey: true)
        XCTAssertEqual(session.presses, 1)
        XCTAssertEqual(session.postPasses, 0, "The accelerator pass must not start a second hold")
        try escape(.keyUp)
        XCTAssertEqual(session.releases, 1)
        XCTAssertTrue(window.firstResponder === button)

        state.toggleFullScreenMode(false)
        try escape(.keyDown)
        try escape(.keyUp)
        XCTAssertEqual(session.presses, 1, "Windowed Esc must keep its regular shortcut path")
        XCTAssertEqual(session.postPasses, 1)

        state.toggleFullScreenMode(true)
        try escape(.keyDown)
        window.resignKey()
        XCTAssertEqual(session.releases, 2, "The release can go to another window")
        try escape(.keyUp)
        XCTAssertEqual(session.releases, 2)
    }

    func testConcealingASessionDropsItsLiftedFullscreenPage() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        let shell = try XCTUnwrap(slot.shell)
        let tab = mountPage(in: first)
        let container = first.mainSplitViewController.webContentContainerViewController
        let page = try XCTUnwrap(container.children.compactMap { $0 as? WebContentViewController }.first)
        // A page going fullscreen is lifted under the shell's content view,
        // above every Space.
        tab.isInContentFullscreen = true
        await drainPresentationUpdates()
        let overlay = try XCTUnwrap(page.hostViewForTesting.superview)
        XCTAssertTrue(overlay.superview === shell.window.contentView)
        // The Space leaving the shell takes its page with it, before the
        // tree is hidden: what the next Space shows is its own.
        first.concealFromShell(removingView: false, deferringChromium: true)
        first.removeSessionViewFromShell()
        XCTAssertNil(overlay.superview)
        XCTAssertTrue(page.hostViewForTesting.isDescendant(of: page.view))
        XCTAssertTrue(first.mainSplitViewController.view.isHidden)
    }

    func testHostedCaptureComposesTheShellLayoutForABackgroundSession() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        let shell = try XCTUnwrap(slot.shell)
        let split = try XCTUnwrap(shell.split)
        split.setSidebarCollapsed(false, animated: false)
        let canvas = try XCTUnwrap(shell.window.contentView)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertFalse(second.isPresented)
        let sidebar = try XCTUnwrap(split.sidebar)
        let header = try XCTUnwrap(descendants(of: sidebar.view).first { $0 is SideAddressBar })
        // Mark the foreground address bar and the background tab list. The
        // first must never be drawn into the second session's bitmap.
        let address = SidebarCaptureProbe(frame: NSRect(x: 2, y: 2, width: 8, height: 8))
        header.addSubview(address)
        let rows = SidebarCaptureProbe(frame: address.frame)
        let target = second.mainSplitViewController.sidebarPage
        target.view.addSubview(rows)
        defer {
            address.removeFromSuperview()
            rows.removeFromSuperview()
        }
        XCTAssertNotNil(AgentSpaceRouter.renderWindow(of: first, webImage: nil))
        XCTAssertTrue(address.wasDrawn)
        address.wasDrawn = false
        rows.wasDrawn = false
        // The capture is the whole window the user would see — sidebar column
        // and page area — not the page tree alone.
        let rep = try XCTUnwrap(AgentSpaceRouter.renderWindow(of: second, webImage: nil))
        XCTAssertFalse(address.wasDrawn)
        XCTAssertTrue(rows.wasDrawn)
        XCTAssertTrue(target.view.isHidden)
        XCTAssertTrue(sidebar.presentedPage === first.mainSplitViewController.sidebarPage)
        XCTAssertEqual(rep.size, canvas.bounds.size)
        XCTAssertGreaterThan(split.sidebarWidth, 0)
        XCTAssertLessThan(second.mainSplitViewController.view.frame.width, canvas.bounds.width)
        XCTAssertEqual(second.mainSplitViewController.view.frame.width,
                       split.contentHost.view.frame.width)
    }

    /// `agentSpace.panelSize` for a background Space: the page area that
    /// instance renders at once presented, not the key window's.
    func testBackgroundSessionPageAreaIsTheSizeItPresentsAt() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        let shell = try XCTUnwrap(slot.shell)
        let split = try XCTUnwrap(shell.split)
        split.setSidebarCollapsed(false, animated: false)
        let canvas = try XCTUnwrap(shell.window.contentView)
        canvas.layoutSubtreeIfNeeded()
        mountPage(in: second)
        XCTAssertFalse(second.isPresented)
        // No page mounted: nothing to measure.
        XCTAssertNil(AgentSpaceRouter.pageAreaSize(of: first))

        // The sidebar column changes while the Space is in the background.
        split.setSidebarGeometry(width: 300, collapsed: false)
        canvas.layoutSubtreeIfNeeded()
        let background = try XCTUnwrap(AgentSpaceRouter.pageAreaSize(of: second))

        first.concealFromShell(removingView: false, deferringChromium: true)
        first.removeSessionViewFromShell()
        second.presentInShell(completing: false, deferringChromium: true)
        canvas.layoutSubtreeIfNeeded()
        XCTAssertTrue(second.isPresented)
        let presented = try XCTUnwrap(second.mainSplitViewController
            .webContentContainerViewController.currentWebPanelSize)
        // Precondition: a page area, not the window.
        XCTAssertLessThan(presented.width, canvas.bounds.width)
        XCTAssertEqual(background, presented)
        XCTAssertEqual(AgentSpaceRouter.pageAreaSize(of: second), presented)
    }

    /// A background Space never presented has no page mounted (its container
    /// mounts on first presentation): it answers for the window it lives in,
    /// through the Space presented there.
    func testBackgroundSessionWithNothingMountedAnswersForItsOwnWindow() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        // The slot presents its first registered session, as a shell's slot
        // knows which Space it shows.
        slot.registerWindow(first, for: first.spaceId)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        second.warmUpDormantTree()
        XCTAssertTrue(slot.visibleController === first)
        try XCTUnwrap(slot.shell?.window.contentView).layoutSubtreeIfNeeded()
        XCTAssertNil(AgentSpaceRouter.pageAreaSize(of: second), "nothing mounted anywhere")

        mountPage(in: first)

        let presented = try XCTUnwrap(first.mainSplitViewController
            .webContentContainerViewController.currentWebPanelSize)
        XCTAssertNil(second.mainSplitViewController.webContentContainerViewController.currentWebPanelSize)
        XCTAssertEqual(AgentSpaceRouter.pageAreaSize(of: second), presented)
    }

    /// The presented sibling's own chrome (its AI Chat panel) narrows its
    /// page area, not the background Space's.
    func testPresentedSiblingAIChatDoesNotChangeTheBackgroundPageArea() throws {
        let aiKey = PhiPreferences.AISettings.phiAIEnabled.rawValue
        let previousAI = UserDefaults.standard.object(forKey: aiKey)
        UserDefaults.standard.set(true, forKey: aiKey)
        defer { UserDefaults.standard.set(previousAI, forKey: aiKey) }
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        let shell = try XCTUnwrap(slot.shell)
        try XCTUnwrap(shell.split).setSidebarCollapsed(false, animated: false)
        let canvas = try XCTUnwrap(shell.window.contentView)
        canvas.layoutSubtreeIfNeeded()
        // The chat expands by animation, which runs for a window on screen.
        shell.window.orderFront(nil)
        first.browserState.aiChatTabCreationGateOverrideForTesting = false
        let siblingTab = mountPage(in: first)
        mountPage(in: second)
        let siblingContainer = first.mainSplitViewController.webContentContainerViewController
        let siblingBefore = try XCTUnwrap(siblingContainer.currentWebPanelSize)
        let before = try XCTUnwrap(AgentSpaceRouter.pageAreaSize(of: second))

        first.browserState.setAIChatCollapsed(for: siblingTab, collapsed: false)
        let deadline = Date().addingTimeInterval(2)
        while siblingContainer.currentWebPanelSize?.width == siblingBefore.width, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            canvas.layoutSubtreeIfNeeded()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        canvas.layoutSubtreeIfNeeded()

        // Precondition: the chat narrowed the sibling.
        let siblingAfter = try XCTUnwrap(siblingContainer.currentWebPanelSize)
        XCTAssertLessThan(siblingAfter.width, siblingBefore.width)
        XCTAssertEqual(AgentSpaceRouter.pageAreaSize(of: second), before)
    }

    /// The handler: a `windowId` names the Space instance to measure; without
    /// one, or for an instance with nothing mounted, the answer is the key
    /// window's presented instance, as before.
    func testPanelSizeAnswersTheNamedInstanceAndFallsBackToTheKeyWindow() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let second = makeSession(in: slot, spaceId: UUID().uuidString)
        first.warmUpDormantTree()
        second.warmUpDormantTree()
        first.presentInShell(completing: false, deferringChromium: true)
        try XCTUnwrap(slot.shell?.window.contentView).layoutSubtreeIfNeeded()
        mountPage(in: second)
        let keyWindowAnswer: String = {
            let slot = SpaceManager.shared.keySlot ?? SpaceManager.shared.slots.first
            guard let size = slot?.visibleController?.mainSplitViewController
                    .webContentContainerViewController.currentWebPanelSize,
                  size.width > 0, size.height > 0 else {
                return "{\"ok\":false,\"error\":\"no_visible_panel\"}"
            }
            return "{\"width\":\(Int(size.width)),\"height\":\(Int(size.height))}"
        }()
        func answer(_ payload: String) -> String? {
            AgentSpaceRouter.handlePanelSize(context: ExtensionMessageContext(
                type: "agentSpace.panelSize", payload: payload,
                requestId: "panel-size", senderId: "cdp"))
        }

        // The named instance is measured, in the background.
        let size = try XCTUnwrap(AgentSpaceRouter.pageAreaSize(of: second))
        XCTAssertEqual(answer("{\"windowId\":\(second.windowId)}"),
                       "{\"width\":\(Int(size.width)),\"height\":\(Int(size.height))}")
        // No id, an unknown id, and a presented instance with nothing mounted:
        // as before.
        XCTAssertEqual(answer("{}"), keyWindowAnswer)
        XCTAssertEqual(answer(""), keyWindowAnswer)
        XCTAssertEqual(answer("{\"windowId\":\(Int.max)}"), keyWindowAnswer)
        XCTAssertEqual(answer("{\"windowId\":\(first.windowId)}"), keyWindowAnswer)
    }

    func testFloatingBandSlideUsesSharedPanelForIncomingContent() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let cold = makeSession(in: slot, spaceId: "cold")
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        split.setSidebarCollapsed(true, animated: false)
        first.presentInShell(completing: false, deferringChromium: true)
        host.showFloatingSidebar()
        let panel = try XCTUnwrap(host.floatingSidebarContainerView)
        let leavingSurface = try XCTUnwrap(host.floatingSidebarViewController)
        // Keep the slide in flight across the main-queue drain. The test
        // explicitly settles it after checking both pages in the panel.
        let slide = SpaceWindowSlot.HostedBandSlide(
            slot: slot, leaving: first, enteringSpaceId: cold.spaceId, root: host.view,
            bandFrame: leavingSurface.spaceSwitchBandFrame,
            leavingBandViews: leavingSurface.spaceSwitchBandViews,
            leavingBandContainer: leavingSurface.spaceSwitchBandContainer,
            direction: .forward, duration: 10, restoreLeavingTheme: {})
        slide.start()
        first.concealFromShell(removingView: false, deferringChromium: true)
        cold.presentInShell(installingView: false, completing: false, deferringChromium: true)
        slide.attachEntering(cold)
        await drainPresentationUpdates()
        // One sidebar in the panel throughout; the two Spaces' pages pass
        // each other in it.
        let leavingPage = first.mainSplitViewController.floatingSidebarPage
        let enteringPage = cold.mainSplitViewController.floatingSidebarPage
        XCTAssertTrue(host.floatingSidebarViewController === leavingSurface)
        XCTAssertTrue(leavingSurface.parent === host)
        XCTAssertTrue(leavingSurface.presentedPage === leavingPage)
        XCTAssertTrue(enteringPage.sidebar === leavingSurface)
        XCTAssertFalse(enteringPage.view.isHidden)
        XCTAssertFalse(leavingPage.view.isHidden)
        XCTAssertTrue(host.isVisible)
        XCTAssertTrue(host.floatingSidebarContainerView === panel)
        XCTAssertTrue(enteringPage.spaceSwitchBandViews.contains {
            $0.layer?.animation(forKey: "phi.hostedBandSlide") != nil
        })
        slide.settle()
        XCTAssertTrue(host.isVisible)
        XCTAssertTrue(host.floatingSidebarContainerView === panel)
        XCTAssertTrue(host.floatingSidebarViewController === leavingSurface)
        XCTAssertTrue(leavingPage.view.isHidden)
        XCTAssertFalse(enteringPage.view.isHidden)
        XCTAssertTrue(leavingSurface.presentedPage === enteringPage)
        XCTAssertTrue(leavingSurface.state === cold.browserState)
        XCTAssertTrue(host.browserState === cold.browserState)
        XCTAssertTrue(split.isSidebarCollapsed)
    }

    func testFloatingContentStaysResidentAndUpdatesWhileConcealed() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let next = makeSession(in: slot, spaceId: "next")
        first.warmUpDormantTree()
        next.warmUpDormantTree()
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        let firstContent = first.mainSplitViewController.floatingSidebarPage
        let nextContent = next.mainSplitViewController.floatingSidebarPage
        let sidebar = try XCTUnwrap(host.floatingSidebarViewController)
        XCTAssertTrue(sidebar.parent === host)
        XCTAssertTrue(firstContent.sidebar === sidebar)
        XCTAssertTrue(nextContent.sidebar === sidebar)
        XCTAssertTrue(nextContent.view.isHidden)
        XCTAssertFalse(host.isVisible, "Warming content must not reveal the panel")
        first.presentInShell(completing: false, deferringChromium: true)
        split.setSidebarCollapsed(true, animated: false)
        host.showFloatingSidebar()
        let outline = try XCTUnwrap(descendants(of: firstContent.view)
            .compactMap { $0 as? NSOutlineView }.first)
        let originalRowCount = outline.numberOfRows
        XCTAssertGreaterThan(originalRowCount, 0)
        next.presentInShell(completing: false, deferringChromium: true)
        first.removeSessionViewFromShell()
        XCTAssertTrue(firstContent.sidebar === sidebar)
        XCTAssertTrue(firstContent.view.isHidden)
        XCTAssertEqual(outline.numberOfRows, originalRowCount,
                       "Switching away must not clear the resident outline")
        let backgroundTab = Tab(guid: 9010, url: "https://example.test",
            isActive: true, index: 0, title: "Updated while concealed")
        first.browserState.tabs = [backgroundTab]
        first.browserState.updateNormalTabs()
        await drainPresentationUpdates()
        XCTAssertTrue((0..<outline.numberOfRows).contains {
            (outline.item(atRow: $0) as? Tab)?.guid == backgroundTab.guid
        }, "Concealed content must keep receiving updates before the next click")
        host.host(first.browserState)
        XCTAssertTrue(firstContent.view.isHidden, "Hosting an existing tree must not present it")
        first.presentInShell(completing: false, deferringChromium: true)
        XCTAssertTrue(host.floatingSidebarViewController === sidebar)
        XCTAssertTrue(sidebar.presentedPage === firstContent)
        XCTAssertFalse(firstContent.view.isHidden)
        next.removeSessionViewFromShell(evictingSidebar: true)
        XCTAssertNil(nextContent.sidebar)
        XCTAssertNil(nextContent.view.superview)
    }

    func testFloatingPanelSurvivesPendingHideDuringSwitch() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let split = try XCTUnwrap(slot.shell?.split)
        let host = split.floatingSidebarHost
        split.setSidebarCollapsed(true, animated: false)
        first.presentInShell(completing: false, deferringChromium: true)
        host.showFloatingSidebar()
        host.hideFloatingSidebar(animated: true)
        host.beginSpaceSwitch()
        let animationDrained = expectation(description: "Old hide animation completed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { animationDrained.fulfill() }
        await fulfillment(of: [animationDrained], timeout: 2)
        XCTAssertTrue(host.isVisible, "An old hide completion must not dismiss the switching panel")
        host.finishSpaceSwitch()
        split.setSidebarCollapsed(false, animated: false)
        XCTAssertFalse(host.isVisible, "Expanding the docked sidebar still dismisses the floating panel")
    }

    func testFloatingOverlayDoesNotInterceptPageOutsidePanel() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let split = try XCTUnwrap(slot.shell?.split)
        first.presentInShell(completing: false, deferringChromium: true)
        split.view.layoutSubtreeIfNeeded()
        let host = split.floatingSidebarHost
        let point = NSPoint(x: host.view.frame.midX, y: host.view.frame.midY)
        XCTAssertNil(host.view.hitTest(point))
        split.setSidebarCollapsed(true, animated: false)
        host.showFloatingSidebar()
        XCTAssertNil(host.view.hitTest(point))
    }

    func testOmniBoxOpenedOverFloatingPanelDrawsAboveIt() throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "floating-omnibox")
        let split = try XCTUnwrap(slot.shell?.split)
        session.presentInShell(completing: false, deferringChromium: true)
        split.view.layoutSubtreeIfNeeded()
        split.setSidebarCollapsed(true, animated: false)
        let host = split.floatingSidebarHost
        host.showFloatingSidebar()
        let panel = try XCTUnwrap(host.floatingSidebarContainerView)
        XCTAssertFalse(panel.isHidden)

        // The panel's address bar opens the omnibox anchored inside the panel.
        session.toggleOmniBox(fromAddressBar: true, addressView: panel)
        XCTAssertEqual(session.omniBoxContainerViewController?.hasShown, true)
        let backdrop = session.omnibackgroundView
        XCTAssertTrue(backdrop.superview === host.view.superview,
                      "The in-window omnibox is a sibling of the floating sidebar host")
        let panelZ = try XCTUnwrap(host.view.layer?.zPosition)
        XCTAssertGreaterThan(try XCTUnwrap(backdrop.layer?.zPosition), panelZ,
                             "The omnibox must draw above the floating sidebar it opened from")
        XCTAssertGreaterThan(try XCTUnwrap(session.searchTabsBackgroundView.layer?.zPosition), panelZ,
                             "Tab search opened from the panel's button must draw above it too")
        session.omniBoxContainerViewController?.hideOmniBox()
    }

    func testTrafficLightsFollowTheLatestAnimatedSidebarToggle() async throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "sidebar-toggle")
        session.presentInShell(deferringChromium: true)
        let split = try XCTUnwrap(slot.shell?.split)
        split.floatingSidebarHost.prefersReducedMotion = { false }
        let window = try XCTUnwrap(slot.shell?.window)
        window.orderFront(nil)
        await drainPresentationUpdates()
        let buttons = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        func assertHidden(_ hidden: Bool, line: UInt = #line) {
            for button in buttons { XCTAssertEqual(button.isHidden, hidden, line: line) }
        }

        split.view.layoutSubtreeIfNeeded()
        split.setSidebarCollapsed(true, animated: false)
        session.refreshTrafficLightVisibility()
        assertHidden(true)

        split.toggleSidebar()
        session.refreshTrafficLightVisibility()
        assertHidden(true)
        split.toggleSidebar()
        try await Task.sleep(for: .seconds(SidebarToggleAnimation.duration * 2))
        assertHidden(true)

        split.setSidebarCollapsed(false, animated: false)
        session.refreshTrafficLightVisibility()
        assertHidden(false)
        split.toggleSidebar()
        session.refreshTrafficLightVisibility()
        assertHidden(true)

        // Reverse again while the first opening's reveal is still pending.
        split.toggleSidebar()
        XCTAssertFalse(split.isSidebarCollapsed)
        try await Task.sleep(for: .seconds(SidebarToggleAnimation.duration / 4))
        XCTAssertFalse(split.isSidebarCollapsed)
        split.toggleSidebar()
        XCTAssertTrue(split.isSidebarCollapsed)
        let column = split.sidebarHost.view
        var widthAtReveal: CGFloat?
        let observation = buttons[0].observe(\.isHidden, options: [.new]) { _, change in
            if change.newValue == false, widthAtReveal == nil { widthAtReveal = column.frame.width }
        }
        split.toggleSidebar()
        XCTAssertFalse(split.isSidebarCollapsed)
        session.refreshTrafficLightVisibility()
        assertHidden(true)
        try await Task.sleep(for: .seconds(SidebarToggleAnimation.duration * 2))
        observation.invalidate()
        XCTAssertFalse(split.isSidebarCollapsed)
        assertHidden(false)
        // Shown once the column has opened, never on the way.
        XCTAssertEqual(try XCTUnwrap(widthAtReveal), column.frame.width, accuracy: 0.5)
    }

    func testPresentedShellMatchesTrafficLightInsetsAcrossLayoutChanges() async throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "traffic-light-layouts")
        session.presentInShell(deferringChromium: true)
        let window = try XCTUnwrap(slot.shell?.window)
        let closeButton = try XCTUnwrap(window.standardWindowButton(.closeButton))

        for (layout, expectedCenter) in [(LayoutMode.performance, CGFloat(20)), (.balanced, 27.5), (.comfortable, 22)] {
            PhiPreferences.GeneralSettings.saveLayoutMode(layout)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            await drainPresentationUpdates()
            let frame = closeButton.convert(closeButton.bounds, to: nil)
            XCTAssertEqual(frame.midX, layout == .balanced ? 22 : expectedCenter, accuracy: 0.01, "\(layout)")
            XCTAssertEqual(window.frame.height - frame.midY, expectedCenter, accuracy: 0.01, "\(layout)")
        }
    }

    func testSidebarHeaderControlsFollowTrafficLightsWhenEdgeToEdgeChanges() async throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previousValue = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previousValue, forKey: key) }
        let identifiers = ["sidebarHeader.sidebarButton", "sidebarHeader.searchTabsButton",
            "sidebarHeader.upgradeButton", "sidebarHeader.backButton", "sidebarHeader.forwardButton",
            "sidebarHeader.refreshButton", "sidebarHeader.stopButton"]

        for mode in [LayoutMode.performance, .balanced] {
            PhiPreferences.GeneralSettings.saveLayoutMode(mode)
            for initiallyEnabled in [false, true] {
                UserDefaults.standard.set(initiallyEnabled, forKey: key)
                let slot = makeSlot()
                let session = makeSession(in: slot, spaceId: "header-edge-to-edge")
                let shell = try XCTUnwrap(slot.shell)
                shell.split.setSidebarGeometry(width: 260, collapsed: false)
                session.presentInShell(deferringChromium: true)
                session.browserState.exitPlaceholderMode()
                await drainPresentationUpdates()
                let header = try XCTUnwrap(descendants(of: shell.split.sidebarHost.view)
                    .compactMap { $0 as? SidebarHeaderView }.first)
                let controls = try identifiers.map { identifier in
                    try XCTUnwrap(descendants(of: header).first { $0.accessibilityIdentifier() == identifier })
                }
                let close = try XCTUnwrap(shell.window.standardWindowButton(.closeButton))
                var disabledHeaderHeight: CGFloat?

                for (enabled, docked) in [(initiallyEnabled, false), (false, false), (true, false), (true, true), (true, false), (false, false)] {
                    let container = session.mainSplitViewController.webContentContainerViewController
                    if docked {
                        container.attachTranscriptDock(AgentTranscriptDockView(edge: .right, content: NSView()), edge: .right)
                    } else {
                        container.detachTranscriptDock()
                    }
                    let effectiveEdgeToEdge = enabled && !docked
                    UserDefaults.standard.set(enabled, forKey: key)
                    NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                    await drainPresentationUpdates()
                    shell.split.view.layoutSubtreeIfNeeded()
                    let expectedCenter: CGFloat = mode == .balanced && !effectiveEdgeToEdge ? 27.5 : 20
                    let lightCenter = close.convert(close.bounds, to: nil).midY
                    XCTAssertEqual(shell.window.frame.height - lightCenter, expectedCenter, accuracy: 0.01)
                    for control in controls {
                        XCTAssertEqual(control.convert(control.bounds, to: nil).midY, lightCenter, accuracy: 0.01,
                            "\(mode), edge-to-edge \(enabled): \(control.accessibilityIdentifier() ?? "")")
                    }
                    if !effectiveEdgeToEdge { disabledHeaderHeight = header.bounds.height }
                    if let disabledHeaderHeight {
                        XCTAssertEqual(header.bounds.height,
                            disabledHeaderHeight - (mode == .balanced && effectiveEdgeToEdge ? 7.5 : 0), accuracy: 0.01,
                            "The header must reclaim the moved row's height without changing the gap below it")
                    }
                }
            }
        }
    }

    func testEdgeToEdgePageCardShadowIsOneShapeSplitAtTheSidebarEdge() async throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previousValue = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previousValue, forKey: key) }
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        UserDefaults.standard.set(true, forKey: key)
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "edge-shadow")
        let shell = try XCTUnwrap(slot.shell)
        shell.split.setSidebarGeometry(width: 260, collapsed: false)
        session.presentInShell(deferringChromium: true)
        session.browserState.exitPlaceholderMode()
        mountPage(in: session)
        await drainPresentationUpdates()
        shell.split.view.layoutSubtreeIfNeeded()

        let container = session.mainSplitViewController.webContentContainerViewController
        let card = try XCTUnwrap(container.currentPageCardView)
        let sidebarHalf = try XCTUnwrap(descendants(of: shell.split.sidebarHost.view)
            .compactMap { $0 as? PageCardEdgeShadowView }.first)
        let pageHalf = try XCTUnwrap(descendants(of: container.view)
            .compactMap { $0 as? PageCardEdgeShadowView }.first)
        XCTAssertEqual(sidebarHalf.cardPosition, .beyondTrailingEdge)
        XCTAssertEqual(pageHalf.cardPosition, .atLeadingEdge)
        func windowFrame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }

        // Both halves cast the card's own rounded left edge, in the same
        // place: the sidebar half ends where the card begins, the page half
        // covers the card, and their corners match the card's.
        XCTAssertFalse(sidebarHalf.isHidden)
        XCTAssertFalse(pageHalf.isHidden)
        XCTAssertEqual(windowFrame(sidebarHalf).maxX, windowFrame(card).minX, accuracy: 0.01)
        XCTAssertEqual(windowFrame(pageHalf), windowFrame(card))
        XCTAssertEqual(windowFrame(sidebarHalf).minY, windowFrame(card).minY, accuracy: 0.01)
        XCTAssertEqual(windowFrame(sidebarHalf).maxY, windowFrame(card).maxY, accuracy: 0.01)
        XCTAssertEqual(sidebarHalf.cornerRadius, card.layer?.cornerRadius)
        XCTAssertEqual(pageHalf.cornerRadius, card.layer?.cornerRadius)
        for half in [sidebarHalf, pageHalf] {
            let shadowLayer = try XCTUnwrap(half.layer?.sublayers?.first)
            XCTAssertEqual(shadowLayer.shadowOpacity, 1, "AppKit must not reset the shadow")
            XCTAssertEqual(shadowLayer.shadowColor?.alpha,
                           PageCardEdgeShadowView.shadowColor[half.currentAppearance].alpha,
                           "The shadow follows the appearance: denser on a dark sidebar")
            XCTAssertEqual(shadowLayer.shadowOffset, PageCardEdgeShadowView.shadowOffset)
            XCTAssertLessThan(shadowLayer.shadowOffset.width, 0, "The shadow is cast toward the sidebar")
            let shape = try XCTUnwrap(shadowLayer.shadowPath?.boundingBox)
            let cardMinX = half === sidebarHalf ? half.bounds.maxX : half.bounds.minX
            XCTAssertEqual(half.convert(NSPoint(x: shape.minX, y: shape.minY), to: nil),
                           half.convert(NSPoint(x: cardMinX, y: half.bounds.minY), to: nil))
            XCTAssertEqual(shape.height, half.bounds.height, accuracy: 0.01)
        }

        // The card is a transparent hole over the content surface, so the
        // page half may paint only in the gaps outside its rounded corners.
        XCTAssertNil(sidebarHalf.layer?.sublayers?.first?.mask)
        let cornerGapMask = try XCTUnwrap(pageHalf.layer?.sublayers?.first?.mask as? CAShapeLayer)
        let gaps = try XCTUnwrap(cornerGapMask.path)
        XCTAssertEqual(cornerGapMask.fillRule, .evenOdd)
        XCTAssertEqual(cornerGapMask.frame, pageHalf.bounds)
        let radius = try XCTUnwrap(card.layer?.cornerRadius)
        XCTAssertGreaterThan(radius, 0)
        let bounds = pageHalf.bounds
        XCTAssertTrue(gaps.contains(CGPoint(x: bounds.minX + 0.5, y: bounds.minY + 0.5), using: .evenOdd),
                      "The bottom-left corner gap keeps the shadow")
        XCTAssertTrue(gaps.contains(CGPoint(x: bounds.minX + 0.5, y: bounds.maxY - 0.5), using: .evenOdd),
                      "The top-left corner gap keeps the shadow")
        XCTAssertFalse(gaps.contains(CGPoint(x: bounds.minX + radius, y: bounds.midY), using: .evenOdd),
                       "The page itself must not be shaded")
        XCTAssertFalse(gaps.contains(CGPoint(x: bounds.minX + 0.5, y: bounds.midY), using: .evenOdd),
                       "The straight edge inside the card must not be shaded")

        let setEdgeToEdge = { (enabled: Bool) in
            UserDefaults.standard.set(enabled, forKey: key)
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
        }
        func assertShown(_ shown: Bool, _ message: String, line: UInt = #line) {
            XCTAssertEqual(!sidebarHalf.isHidden, shown, message, line: line)
            XCTAssertEqual(!pageHalf.isHidden, shown, message, line: line)
        }
        setEdgeToEdge(false)
        await drainPresentationUpdates()
        assertShown(false, "Inset pages keep their margin and need no edge shadow")
        setEdgeToEdge(true)
        await drainPresentationUpdates()
        assertShown(true, "Re-enabled")
        session.browserState.isInFullScreenMode = true
        await drainPresentationUpdates()
        assertShown(false, "Fullscreen squares the page and drops the shadow")
        session.browserState.isInFullScreenMode = false
        await drainPresentationUpdates()
        assertShown(true, "Fullscreen exit")
        container.attachTranscriptDock(AgentTranscriptDockView(edge: .right, content: NSView()), edge: .right)
        await drainPresentationUpdates()
        assertShown(false, "A docked transcript restores the inset page")
        container.detachTranscriptDock()
        await drainPresentationUpdates()
        assertShown(true, "Transcript undocked")
        container.setPeekBackgroundDeemphasized(true, animated: false)
        await drainPresentationUpdates()
        assertShown(false, "An open Peek fades the page behind it, which then casts no shadow on either side")
        container.setPeekBackgroundDeemphasized(false, animated: false)
        await drainPresentationUpdates()
        assertShown(true, "Peek closed")
        container.setPeekBackgroundDeemphasized(true, animated: false)
        await drainPresentationUpdates()
        assertShown(false, "Peek reopened")
        container.setPeekBackgroundDeemphasized(false, animated: true)
        await drainPresentationUpdates()
        assertShown(false, "The shadow waits for the page to scale back onto the sidebar edge")
        let settled = expectation(description: "Peek restore animation finished")
        DispatchQueue.main.asyncAfter(
            deadline: .now() + WebContentContainerViewController.peekBackgroundTransitionDuration + 0.1
        ) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 2)
        assertShown(true, "Peek closed, page settled")
    }

    func testSidebarHeaderClearsTrafficLightsAtMinimumAndUpdateThresholdWidths() async throws {
        let identifiers = ["sidebarHeader.sidebarButton", "sidebarHeader.searchTabsButton",
            "sidebarHeader.upgradeButton", "sidebarHeader.backButton", "sidebarHeader.forwardButton",
            "sidebarHeader.refreshButton", "sidebarHeader.stopButton"]

        for mode in [LayoutMode.performance, .balanced] {
            PhiPreferences.GeneralSettings.saveLayoutMode(mode)
            for width in [CGFloat(193), 225, 226, 260] {
                let slot = makeSlot()
                let session = makeSession(in: slot, spaceId: "header-clearance")
                let shell = try XCTUnwrap(slot.shell)
                shell.split.setSidebarGeometry(width: width, collapsed: false)
                session.presentInShell(deferringChromium: true)
                session.browserState.exitPlaceholderMode()
                await drainPresentationUpdates()
                let header = try XCTUnwrap(descendants(of: shell.split.sidebarHost.view)
                    .compactMap { $0 as? SidebarHeaderView }.first)
                let controls = try identifiers.map { identifier in
                    try XCTUnwrap(descendants(of: header).first { $0.accessibilityIdentifier() == identifier })
                }
                let green = try XCTUnwrap(shell.window.standardWindowButton(.zoomButton))

                func assertClearance() {
                    shell.split.view.layoutSubtreeIfNeeded()
                    XCTAssertEqual(header.bounds.width, width, accuracy: 0.5)
                    let greenFrame = green.convert(green.bounds, to: nil)
                    let visibleFrames = controls.filter { !$0.isHiddenOrHasHiddenAncestor }
                        .map { $0.convert($0.bounds, to: nil) }.sorted { $0.minX < $1.minX }
                    XCTAssertGreaterThanOrEqual(visibleFrames.count, mode == .performance ? 4 : 2,
                        "Clearance must be checked with the header actions visible")
                    for frame in visibleFrames {
                        XCTAssertGreaterThanOrEqual(frame.minX - greenFrame.maxX, 9.99,
                            "\(mode), width \(width): header control overlaps native traffic lights")
                    }
                    for pair in zip(visibleFrames, visibleFrames.dropFirst()) {
                        XCTAssertLessThanOrEqual(pair.0.maxX, pair.1.minX + 0.01,
                            "\(mode), width \(width): adjacent header controls overlap")
                    }
                    if mode == .performance {
                        let leading = controls[2].isHiddenOrHasHiddenAncestor ? controls[0] : controls[2]
                        let leadingFrame = leading.convert(leading.bounds, to: nil)
                        let backFrame = controls[3].convert(controls[3].bounds, to: nil)
                        print("[Header clearance] width=\(width), navigationGap=\(backFrame.minX - leadingFrame.maxX)")
                    }
                }

                // The open-source build has no Sparkle and no update control.
                #if !PHI_OSS_BUILD
                NotificationCenter.default.post(name: .sparkleDidSkipUpdate, object: nil)
                await drainPresentationUpdates()
                assertClearance()
                NotificationCenter.default.post(name: .sparkleDidDownloadUpdate, object: nil,
                    userInfo: ["displayVersion": "1.2.3"])
                #endif
                await drainPresentationUpdates()
                assertClearance()
                let update = controls[2]
                let hasRoom: Bool
                if mode == .performance {
                    let sidebar = controls[0].convert(controls[0].bounds, to: nil)
                    let back = controls[3].convert(controls[3].bounds, to: nil)
                    hasRoom = back.minX - sidebar.maxX >= update.bounds.width + 12
                } else {
                    hasRoom = width > 225
                }
                XCTAssertEqual(update.isHiddenOrHasHiddenAncestor, !hasRoom)
                if mode == .balanced && width > 225 {
                    let frame = update.convert(update.bounds, to: nil)
                    XCTAssertEqual(frame.minX - green.convert(green.bounds, to: nil).maxX, 10, accuracy: 0.01)
                }
            }
        }
        #if !PHI_OSS_BUILD
        NotificationCenter.default.post(name: .sparkleDidSkipUpdate, object: nil)
        #endif
    }

    func testComfortableSpacePickerTracksNativeTrafficLightsWithTenPointGap() throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "space-picker-clearance")
        let window = try XCTUnwrap(slot.shell?.window)
        let bar = TabStripBarController(browserState: session.browserState)
        bar.view.frame = NSRect(x: 0, y: window.frame.height - 42, width: 1000, height: 36)
        let picker = try XCTUnwrap(descendants(of: bar.view)
            .first { $0.accessibilityIdentifier() == "tabStrip.spacePicker" })
        window.contentView?.addSubview(bar.view)
        let green = try XCTUnwrap(window.standardWindowButton(.zoomButton))

        func assertGap() {
            bar.view.layoutSubtreeIfNeeded()
            let pickerFrame = picker.convert(picker.bounds, to: nil)
            let greenFrame = green.convert(green.bounds, to: nil)
            XCTAssertEqual(pickerFrame.minX - greenFrame.maxX, 10, accuracy: 0.01)
        }

        assertGap()
        let positioner = TrafficLightPositioner(window: window, centerFromWindowTop: 22)
        positioner.start()
        assertGap()
        positioner.stop(restoringPlacement: true)
        assertGap()
        bar.view.setFrameOrigin(NSPoint(x: 17, y: bar.view.frame.minY))
        assertGap()
        green.setFrameOrigin(NSPoint(x: green.frame.minX + 5, y: green.frame.minY))
        assertGap()
        bar.view.removeFromSuperview()
    }

    /// While the floating sidebar holds its own traffic lights, the window
    /// answers `standardWindowButton(_:)` with those; parked off screen, they
    /// would put the picker under the titlebar's.
    func testSpacePickerClearsTheTitlebarsLightsWhileTheSidebarHoldsItsOwn() throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "picker-sidebar-lights")
        let window = try XCTUnwrap(slot.shell?.window)
        // As while the floating sidebar shows its lights: the titlebar's hide.
        let titlebarLights = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .map { try XCTUnwrap(window.titlebarButton($0)) }
        titlebarLights.forEach { $0.isHidden = true }
        defer { titlebarLights.forEach { $0.isHidden = false } }
        let lights = SidebarTrafficLightsView(frame: NSRect(x: -300, y: window.frame.height - 40, width: 80, height: 30))
        window.contentView?.addSubview(lights)
        defer { lights.removeFromSuperview() }
        lights.isActive = true
        let sidebarZoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        XCTAssertTrue(sidebarZoom.superview === lights,
            "precondition: the window answers with the sidebar's zoom button")

        let bar = TabStripBarController(browserState: session.browserState)
        bar.view.frame = NSRect(x: 0, y: window.frame.height - 42, width: 1000, height: 36)
        let picker = try XCTUnwrap(descendants(of: bar.view)
            .first { $0.accessibilityIdentifier() == "tabStrip.spacePicker" })
        window.contentView?.addSubview(bar.view)
        defer { bar.view.removeFromSuperview() }
        bar.view.layoutSubtreeIfNeeded()

        let green = try XCTUnwrap(window.titlebarButton(.zoomButton))
        XCTAssertFalse(green.superview is SidebarTrafficLightsView)
        XCTAssertEqual(picker.convert(picker.bounds, to: nil).minX - green.convert(green.bounds, to: nil).maxX,
                       10, accuracy: 0.01, "the picker clears the titlebar's lights, not the sidebar's")
    }

    func testSpacePickerAlignmentIgnoresOtherViewsFrameChanges() {
        let window = ZoomButtonLookupCountingWindow()
        defer { window.close() }
        let bar = TabStripBarController(browserState: makeState(spaceId: "picker-other-frames"))
        bar.view.frame = NSRect(x: 0, y: window.frame.height - 42, width: 1000, height: 36)
        window.contentView?.addSubview(bar.view)
        defer { bar.view.removeFromSuperview() }
        let other = NSView()
        window.contentView?.addSubview(other)

        window.zoomButtonLookups = 0
        for width in 1...20 { other.setFrameSize(NSSize(width: CGFloat(width), height: 10)) }
        XCTAssertEqual(window.zoomButtonLookups, 0,
            "Another view's frame change must not reach the Space picker's alignment")
    }

    func testSidebarButtonAlignmentIgnoresOtherViewsFrameChanges() {
        let window = ZoomButtonLookupCountingWindow()
        defer { window.close() }
        let header = SidebarHeaderView(state: makeState(spaceId: "header-other-frames"))
        header.frame = NSRect(x: 0, y: window.frame.height - 100, width: 300, height: 100)
        window.contentView?.addSubview(header)
        defer { header.removeFromSuperview() }
        let other = NSView()
        window.contentView?.addSubview(other)

        window.zoomButtonLookups = 0
        for width in 1...20 { other.setFrameSize(NSSize(width: CGFloat(width), height: 10)) }
        XCTAssertEqual(window.zoomButtonLookups, 0,
            "Another view's frame change must not reach the sidebar button's alignment")
    }

    func testSpacePickerFollowsTheZoomButtonAcrossItsReplacement() throws {
        let slot = makeSlot()
        let session = makeSession(in: slot, spaceId: "picker-zoom-replacement")
        let window = ZoomButtonLookupCountingWindow()
        defer { window.close() }
        let bar = TabStripBarController(browserState: session.browserState)
        bar.view.frame = NSRect(x: 0, y: window.frame.height - 42, width: 1000, height: 36)
        let picker = try XCTUnwrap(descendants(of: bar.view)
            .first { $0.accessibilityIdentifier() == "tabStrip.spacePicker" })
        window.contentView?.addSubview(bar.view)
        defer { bar.view.removeFromSuperview() }

        func assertGap(_ message: String) throws {
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            bar.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(picker.convert(picker.bounds, to: nil).minX
                - zoom.convert(zoom.bounds, to: nil).maxX, 10, accuracy: 0.01, message)
        }

        try assertZoomButtonMovesAreFollowedAcrossReplacement(in: window, assertGap: assertGap)
    }

    func testSidebarButtonFollowsTheZoomButtonAcrossItsReplacement() throws {
        let window = ZoomButtonLookupCountingWindow()
        defer { window.close() }
        let header = SidebarHeaderView(state: makeState(spaceId: "header-zoom-replacement"))
        header.frame = NSRect(x: 0, y: window.frame.height - 100, width: 300, height: 100)
        window.contentView?.addSubview(header)
        defer { header.removeFromSuperview() }
        let sidebarButton = try XCTUnwrap(descendants(of: header)
            .first { $0.accessibilityIdentifier() == "sidebarHeader.sidebarButton" })

        func assertGap(_ message: String) throws {
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            header.layoutSubtreeIfNeeded()
            XCTAssertEqual(sidebarButton.convert(sidebarButton.bounds, to: nil).minX
                - zoom.convert(zoom.bounds, to: nil).maxX, 10, accuracy: 0.01, message)
        }

        try assertZoomButtonMovesAreFollowedAcrossReplacement(in: window, assertGap: assertGap)
    }

    /// Moves the zoom button, has AppKit replace it (toggling `.titled` swaps
    /// the window's frame view and its buttons), then moves the replacement.
    private func assertZoomButtonMovesAreFollowedAcrossReplacement(
        in window: NSWindow, assertGap: (String) throws -> Void
    ) throws {
        let original = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        try assertGap("on entering the window")
        original.setFrameOrigin(NSPoint(x: original.frame.minX + 5, y: original.frame.minY))
        try assertGap("after the zoom button moved")

        window.styleMask.remove(.titled)
        window.styleMask.insert(.titled)
        let replacement = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        XCTAssertFalse(replacement === original, "AppKit kept the zoom button; the replacement went untested")
        try assertGap("after AppKit replaced the zoom button")
        replacement.setFrameOrigin(NSPoint(x: replacement.frame.minX + 7, y: replacement.frame.minY))
        try assertGap("after the replacement zoom button moved")
    }

    func testHostedTitlebarGapsReachWindowWithoutDiscardingContentHits() throws {
        // This fixture exercises the titlebar gap provided by the page margin.
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(false, forKey: key)
        for mode: LayoutMode in [.performance, .balanced, .comfortable] {
            PhiPreferences.GeneralSettings.saveLayoutMode(mode)
            let slot = makeSlot()
            let session = makeSession(in: slot, spaceId: "first")
            let split = try XCTUnwrap(slot.shell?.split)
            session.presentInShell(completing: false, deferringChromium: true)
            split.view.layoutSubtreeIfNeeded()

            let pageRoot = session.mainSplitViewController.view
            let point = NSPoint(x: pageRoot.bounds.midX, y: pageRoot.bounds.maxY - 4)
            let shellPoint = pageRoot.convert(point, to: split.view.superview)
            XCTAssertGreaterThan(pageRoot.bounds.width, 0)
            XCTAssertNil(split.view.hitTest(shellPoint), "The \(mode) page gap must reach the window frame")

            // The same path must retain real controls and ordinary page views.
            let hitFrame = NSRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20)
            let button = NSButton(frame: hitFrame)
            pageRoot.addSubview(button)
            XCTAssertTrue(split.view.hitTest(shellPoint) === button, "The \(mode) control must keep its click")
            button.removeFromSuperview()

            let content = NSView(frame: hitFrame)
            pageRoot.addSubview(content)
            XCTAssertTrue(split.view.hitTest(shellPoint) === content, "The \(mode) page view must keep its click")
            content.removeFromSuperview()
        }
    }

    func testFloatingSlideBackdropStaysClearThroughThemeUpdates() async throws {
        guard #available(macOS 26, *) else { return }
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarCollapsed(true, animated: false)
        first.presentInShell(completing: false, deferringChromium: true)
        let host = split.floatingSidebarHost
        host.showFloatingSidebar()
        let surface = try XCTUnwrap(host.floatingSidebarViewController)
        surface.setSpaceSwitchBackdropHidden(true)
        first.browserState.themeContext.setTheme(first.browserState.themeContext.currentTheme)
        await drainPresentationUpdates()
        XCTAssertNil(surface.view.phiLayer?.backgroundColor,
                     "An incoming surface must not rebind its background during the theme ramp")
        XCTAssertNil(surface.view.layer?.backgroundColor)
        surface.setSpaceSwitchBackdropHidden(false)
        XCTAssertNotNil(surface.view.phiLayer?.backgroundColor)
    }

    func testFloatingAndDockedBandsUseTheSamePreparedMotion() async throws {
        for direction in [SpaceWindowSlot.SwapDirection.forward, .backward] {
            var motions: [[Double]] = []
            for floating in [false, true] {
                let slot = makeSlot()
                let first = makeSession(in: slot, spaceId: UUID().uuidString)
                let next = makeSession(in: slot, spaceId: UUID().uuidString)
                for (index, session) in [first, next].enumerated() {
                    session.browserState.tabs = [Tab(guid: 9000 + index, url: "https://example.test",
                        isActive: true, index: 0, title: "Space \(index)")]
                    session.browserState.updateNormalTabs()
                }
                let split = try XCTUnwrap(slot.shell?.split)
                let host = split.floatingSidebarHost
                first.hostSidebarViewInShell()
                next.hostSidebarViewInShell()
                first.presentInShell(completing: false, deferringChromium: true)
                split.setSidebarGeometry(width: 240, collapsed: false)
                split.view.layoutSubtreeIfNeeded()
                if floating {
                    split.setSidebarCollapsed(true, animated: false)
                    host.showFloatingSidebar()
                    host.host(next.browserState)
                    XCTAssertTrue(next.mainSplitViewController.floatingSidebarPage.view.isHidden)
                    XCTAssertTrue(next.mainSplitViewController.floatingSidebarPage.sidebar
                        === host.floatingSidebarViewController)
                }
                let source: any SpaceSwitchBandSurface = floating
                    ? first.mainSplitViewController.floatingSidebarPage
                    : first.mainSplitViewController.sidebarPage
                source.view.layoutSubtreeIfNeeded()
                next.mainSplitViewController.sidebarPage.view.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(source.spaceSwitchBandFrame.width, 190)
                XCTAssertGreaterThan(source.spaceSwitchBandFrame.height, 100)
                let preparedFrame = source.spaceSwitchBandFrame
                let slide = SpaceWindowSlot.HostedBandSlide(slot: slot, leaving: first, enteringSpaceId: next.spaceId,
                    root: floating ? host.view : split.sidebarHost.view,
                    bandFrame: source.spaceSwitchBandFrame,
                    leavingBandViews: source.spaceSwitchBandViews,
                    leavingBandContainer: source.spaceSwitchBandContainer,
                    direction: direction, duration: 10, restoreLeavingTheme: {})
                let timing = SpaceSwitchTiming(operation: "test_switch", event: nil)
                timing.sidebar = slot.timingSidebarMode
                timing.target = "regular"
                timing.preparation = "dormant"
                slide.timing = timing
                XCTAssertEqual(timing.sidebar, floating ? "floating" : "pinned")
                slide.start()
                next.presentInShell(installingView: false, completing: false, deferringChromium: true)
                slide.attachEntering(next)
                let target: any SpaceSwitchBandSurface = floating
                    ? next.mainSplitViewController.floatingSidebarPage
                    : next.mainSplitViewController.sidebarPage
                XCTAssertEqual(target.spaceSwitchBandFrame, preparedFrame,
                               "Incoming geometry must be formed before the slide starts")
                await drainPresentationUpdates()
                let outgoingLayer = try XCTUnwrap(source.spaceSwitchBandViews.last?.layer)
                let incomingLayer = try XCTUnwrap(target.spaceSwitchBandViews.last?.layer)
                let outgoing = try XCTUnwrap(outgoingLayer.animation(forKey: "phi.hostedBandSlide") as? CABasicAnimation)
                let incoming = try XCTUnwrap(incomingLayer.animation(forKey: "phi.hostedBandSlide") as? CABasicAnimation)
                XCTAssertEqual(outgoingLayer.convertTime(outgoing.beginTime, to: nil),
                               incomingLayer.convertTime(incoming.beginTime, to: nil), accuracy: 0.001)
                XCTAssertEqual(incoming.timingFunction, outgoing.timingFunction)
                let distance = Double(source.spaceSwitchBandFrame.width - 8)
                motions.append([incoming.duration, outgoing.duration,
                    try XCTUnwrap(incoming.fromValue as? Double) / distance,
                    try XCTUnwrap(outgoing.toValue as? Double) / distance])
                if floating {
                    let panelSidebar = try XCTUnwrap(host.floatingSidebarViewController)
                    XCTAssertFalse(next.mainSplitViewController.floatingSidebarPage.view.isHidden)
                    XCTAssertNil(panelSidebar.view.phiLayer?.backgroundColor)
                    if #available(macOS 26, *) {
                        let fillLayer = try XCTUnwrap(descendants(of: panelSidebar.view)
                            .compactMap(\.layer).flatMap { $0.sublayers ?? [] }
                            .first { $0 is NavigationPaletteLayer && $0.animation(forKey: "phi.fillRamp") != nil })
                        let fill = try XCTUnwrap(fillLayer.animation(forKey: "phi.fillRamp") as? CABasicAnimation)
                        XCTAssertEqual(fill.duration, incoming.duration)
                        XCTAssertEqual(fill.timingFunction, incoming.timingFunction)
                        XCTAssertEqual(fillLayer.convertTime(fill.beginTime, to: nil),
                                       incomingLayer.convertTime(incoming.beginTime, to: nil), accuracy: 0.001)
                    }
                }
                slide.settle()
                let names = timing.steps.map(\.name)
                let prepare = try XCTUnwrap(names.firstIndex(of: "sidebar.prepare.begin"))
                let rows = try XCTUnwrap(names.firstIndex(of: "rows.realize.end"))
                let display = try XCTUnwrap(names.firstIndex(of: "sidebar.display.end"))
                let commit = try XCTUnwrap(names.firstIndex(of: "animation.commit.begin"))
                let clock = try XCTUnwrap(names.firstIndex(of: "animation.clock_start"))
                let submitted = try XCTUnwrap(names.firstIndex(of: "animation.transaction_submitted"))
                let cleanup = try XCTUnwrap(names.firstIndex(of: "animation.cleanup.end"))
                XCTAssertLessThan(prepare, rows)
                XCTAssertLessThan(rows, display)
                XCTAssertLessThan(display, commit)
                XCTAssertLessThan(commit, clock, "The slide's clock starts with its commit, not ahead of it")
                XCTAssertLessThan(clock, submitted)
                XCTAssertLessThan(submitted, cleanup)
                XCTAssertEqual(timing.steps.map(\.milliseconds), timing.steps.map(\.milliseconds).sorted())
                timing.flush()
            }
            XCTAssertEqual(motions[0], motions[1], "Floating and docked motion must match in either direction")
        }
    }

    func testMotionStartsWithTheAttachAndThePageWaitsForTheLanding() throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: UUID().uuidString)
        let next = makeSession(in: slot, spaceId: UUID().uuidString)
        for (index, session) in [first, next].enumerated() {
            session.browserState.tabs = [Tab(guid: 9100 + index, url: "https://example.test",
                isActive: true, index: 0, title: "Space \(index)")]
            session.browserState.updateNormalTabs()
        }
        let split = try XCTUnwrap(slot.shell?.split)
        first.hostSidebarViewInShell()
        next.hostSidebarViewInShell()
        first.presentInShell(completing: false, deferringChromium: true)
        split.setSidebarGeometry(width: 240, collapsed: false)
        split.view.layoutSubtreeIfNeeded()
        let source = first.mainSplitViewController.sidebarPage
        source.view.layoutSubtreeIfNeeded()
        let slide = SpaceWindowSlot.HostedBandSlide(slot: slot, leaving: first, enteringSpaceId: next.spaceId,
            root: split.sidebarHost.view,
            bandFrame: source.spaceSwitchBandFrame,
            leavingBandViews: source.spaceSwitchBandViews,
            leavingBandContainer: source.spaceSwitchBandContainer,
            direction: .forward, duration: 0.25, restoreLeavingTheme: {})
        slide.start()
        next.presentInShell(installingView: false, completing: false, deferringChromium: true)
        slide.attachEntering(next)
        // The attach puts the bands in motion at once, ahead of the page
        // tree and of everything else the switch owes; the entering page
        // stays out of sight until the landing.
        let bandViews = next.mainSplitViewController.sidebarPage.spaceSwitchBandViews
        for view in bandViews {
            let layer = try XCTUnwrap(view.layer)
            XCTAssertNotNil(layer.animation(forKey: "phi.hostedBandSlide"))
            XCTAssertEqual(view.alphaValue, 1)
        }
        let page = try XCTUnwrap(next.mainSplitViewController.view.layer)
        XCTAssertEqual(page.opacity, 0)
        // Settled mid-flight: nothing may stay held.
        slide.settle()
        for view in bandViews {
            XCTAssertTrue(CATransform3DIsIdentity(try XCTUnwrap(view.layer).transform))
            XCTAssertEqual(view.alphaValue, 1)
        }
        XCTAssertEqual(page.opacity, 1)
    }

    func testSharedPinnedStripStaysPutWhileTheListSlides() async throws {
        for shared in [true, false] {
            let slot = makeSlot()
            let first = makeSession(in: slot, spaceId: UUID().uuidString)
            let next = makeSession(in: slot, spaceId: UUID().uuidString)
            for (index, session) in [first, next].enumerated() {
                session.browserState.tabs = [Tab(guid: 9200 + index, url: "https://example.test",
                    isActive: true, index: 0, title: "Space \(index)")]
                session.browserState.updateNormalTabs()
            }
            let split = try XCTUnwrap(slot.shell?.split)
            first.hostSidebarViewInShell()
            first.presentInShell(completing: false, deferringChromium: true)
            split.setSidebarGeometry(width: 240, collapsed: false)
            split.view.layoutSubtreeIfNeeded()
            // A hidden resident holds the column width at the time it is hosted.
            next.hostSidebarViewInShell()
            let source = first.mainSplitViewController.sidebarPage
            let target = next.mainSplitViewController.sidebarPage
            await drainPresentationUpdates()
            for (index, session) in [first, next].enumerated() {
                // Same physical row in both Spaces = one shared collection.
                let row = shared ? "pinned-row" : "pinned-row-\(index)"
                session.browserState.pinnedTabs = [Tab(guid: 9300 + index, url: "https://pinned.test",
                    isActive: false, index: 0, title: "Pinned", customGuid: row)]
            }
            source.prepareSpaceSwitchBand()
            target.prepareSpaceSwitchBand()
            let slide = SpaceWindowSlot.HostedBandSlide(slot: slot, leaving: first, enteringSpaceId: next.spaceId,
                root: split.sidebarHost.view,
                bandFrame: source.spaceSwitchBandFrame,
                leavingBandViews: source.spaceSwitchBandViews,
                leavingBandContainer: source.spaceSwitchBandContainer,
                leavingPinnedStrip: source.spaceSwitchPinnedStrip,
                direction: .forward, duration: 10, restoreLeavingTheme: {})
            slide.start()
            next.presentInShell(installingView: false, completing: false, deferringChromium: true)
            XCTAssertEqual(SpaceWindowSlot.HostedBandSlide.showSamePinnedTabs(first.browserState, next.browserState), shared)
            XCTAssertEqual(target.spaceSwitchPinnedStrip.bounds.size, source.spaceSwitchPinnedStrip.bounds.size)
            slide.attachEntering(next)
            await drainPresentationUpdates()
            let key = "phi.hostedBandSlide"
            let leavingPinned = try XCTUnwrap(source.spaceSwitchPinnedStrip.layer)
            let enteringPinned = target.spaceSwitchPinnedStrip
            XCTAssertNotNil(source.spaceSwitchBandViews.last?.layer?.animation(forKey: key),
                            "The tab list slides either way (shared=\(shared))")
            XCTAssertEqual(leavingPinned.animation(forKey: key) == nil, shared,
                           "Only a pinned strip of its own slides out (shared=\(shared))")
            XCTAssertEqual(enteringPinned.layer?.animation(forKey: key) == nil, shared,
                           "Only a pinned strip of its own slides in (shared=\(shared))")
            if shared {
                XCTAssertEqual(enteringPinned.alphaValue, 0, "The entering copy waits for the landing")
            }
            slide.settle()
            XCTAssertEqual(enteringPinned.alphaValue, 1)
        }
    }

    func testPageResidencyPreservesAttachmentAndHidesBeforeEviction() throws {
        final class VisibilityProbe: NSView {
            var windowMoves = 0
            var hides = 0
            override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); windowMoves += 1 }
            override func viewDidHide() { super.viewDidHide(); hides += 1 }
        }
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let next = makeSession(in: slot, spaceId: "next")
        first.warmUpDormantTree()
        next.warmUpDormantTree()
        let host = try XCTUnwrap(slot.shell?.split.contentHost)
        let page = first.mainSplitViewController.view
        let probe = VisibilityProbe(frame: .zero)
        page.addSubview(probe)
        XCTAssertTrue(page.isHidden)
        XCTAssertTrue(page.superview === host.view)
        first.installPageTreeInShell()
        let moves = probe.windowMoves
        next.installPageTreeInShell()
        first.removeSessionViewFromShell()
        XCTAssertTrue(probe.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(probe.hides, 0, "Chromium's viewDidHide must receive ancestor hiding")
        XCTAssertTrue(page.window === slot.shell?.window)
        host.view.setFrameSize(NSSize(width: 730, height: 600))
        first.installPageTreeInShell()
        XCTAssertEqual(page.frame, host.view.bounds)
        XCTAssertTrue(host.view.subviews.last === page)
        XCTAssertFalse(probe.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(probe.windowMoves, moves, "A return switch must not reattach the native page")
        first.removeSessionViewFromShell(evictingSidebar: true)
        XCTAssertNil(page.superview)
        XCTAssertNil(probe.window)
    }

    func testColdSlideWaitsForTargetAndRealizesNewTabBeforeMoving() async throws {
        for floating in [false, true] {
            let slot = makeSlot()
            let first = makeSession(in: slot, spaceId: UUID().uuidString)
            let cold = makeSession(in: slot, spaceId: UUID().uuidString)
            first.warmUpDormantTree()
            cold.warmUpDormantTree()
            let split = try XCTUnwrap(slot.shell?.split)
            first.presentInShell(completing: false, deferringChromium: true)
            split.setSidebarGeometry(width: 240, collapsed: false)
            split.view.layoutSubtreeIfNeeded()
            if floating {
                split.setSidebarCollapsed(true, animated: false)
                split.floatingSidebarHost.showFloatingSidebar()
            }
            let source: any SpaceSwitchBandSurface = floating
                ? first.mainSplitViewController.floatingSidebarPage
                : first.mainSplitViewController.sidebarPage
            let slide = SpaceWindowSlot.HostedBandSlide(slot: slot, leaving: first, enteringSpaceId: cold.spaceId,
                root: split.view, bandFrame: source.spaceSwitchBandFrame,
                leavingBandViews: source.spaceSwitchBandViews,
                leavingBandContainer: source.spaceSwitchBandContainer,
                direction: .forward, duration: 10, restoreLeavingTheme: {})
            slide.start()
            for view in source.spaceSwitchBandViews {
                XCTAssertNil(view.layer?.animation(forKey: "phi.hostedBandSlide"),
                             "Cold setup must not send the outgoing rows into an empty destination")
            }
            cold.presentInShell(installingView: false, completing: false, deferringChromium: true)
            slide.attachEntering(cold)
            let target: any SpaceSwitchBandSurface = floating
                ? cold.mainSplitViewController.floatingSidebarPage
                : cold.mainSplitViewController.sidebarPage
            let outline = try XCTUnwrap(descendants(of: target.view).compactMap { $0 as? NSOutlineView }.first)
            let newTabRow = try XCTUnwrap((0..<outline.numberOfRows).first {
                (outline.item(atRow: $0) as? SidebarItem)?.itemType == .newTabButton
            })
            let cell = try XCTUnwrap(outline.view(atColumn: 0, row: newTabRow, makeIfNecessary: false))
            XCTAssertTrue(cell is NewTabButtonCellView)
            XCTAssertFalse(cell.isHiddenOrHasHiddenAncestor)
            XCTAssertGreaterThan(cell.bounds.width, 100)
            // attachEntering queues the shared animation clock on the main queue.
            await drainPresentationUpdates()
            for view in target.spaceSwitchBandViews {
                XCTAssertEqual(view.alphaValue, 1)
                XCTAssertNotNil(view.layer?.animation(forKey: "phi.hostedBandSlide"))
            }
            XCTAssertTrue(cold.isDormant, "New Tab must exist without a Chromium Browser")
            slide.settle()
        }
    }

    func testIncognitoPrewarmIsInvisibleAndAdoptsTheSameNativeTree() async throws {
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        await drainPresentationUpdates()
        let slot = makeSlot()
        let windows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let spaceIds = manager.spaces.map(\.spaceId)
        let active = BrowserWindowControllersManager.shared.activeWindowController
        manager.prewarmIncognitoContent(windowId: 123456790, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let prepared = try XCTUnwrap(manager.prewarmedIncognitoContent)
        XCTAssertNil(prepared.state.windowController)
        XCTAssertNil(prepared.sidebarViewController, "the sidebar belongs to the shell it has not joined")
        XCTAssertNil(prepared.floatingSidebarPage.sidebar)
        XCTAssertNil(prepared.view.window)
        XCTAssertNil(prepared.sidebarPage.view.window)
        XCTAssertNil(prepared.floatingSidebarPage.view.window)
        XCTAssertFalse(prepared.webContentContainerViewController.children.contains {
            $0 is FloatingSidebarHostViewController
        }, "An unbound hosted tree must not build a second floating panel owner")
        XCTAssertTrue(prepared.state.isIncognito)
        XCTAssertTrue(prepared.state.isIncognitoSpace)
        XCTAssertTrue(prepared.state.tabs.isEmpty)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        XCTAssertEqual(manager.spaces.map(\.spaceId), spaceIds)
        XCTAssertTrue(BrowserWindowControllersManager.shared.activeWindowController === active)
        XCTAssertNil(BrowserWindowControllersManager.shared.controller(for: prepared.state.windowId))
        XCTAssertTrue(slot.dormantSessionsBySpaceId.isEmpty)
        XCTAssertTrue(slot.windowsBySpaceId.isEmpty)
        XCTAssertFalse(core.spaceIds.contains(prepared.state.spaceId))
        let timing = SpaceSwitchTiming(operation: "test_new_incognito", event: nil)
        let requestedId = manager.createIncognitoSpace(timing: timing)
        XCTAssertEqual(timing.preparation, "spare_hit")
        XCTAssertTrue(timing.steps.contains { $0.name == "incognito.space_list.publish.end" })
        XCTAssertTrue(timing.steps.contains { $0.name == "incognito.replacement.schedule.end" })
        XCTAssertEqual(requestedId, prepared.state.spaceId)
        XCTAssertNil(manager.prewarmedIncognitoContent)
        XCTAssertTrue(manager.spaces.contains { $0.spaceId == requestedId })
        manager.adoptPrewarmedIncognitoContent(spaceId: requestedId, in: slot)
        let adopted = try XCTUnwrap(slot.dormantSessionsBySpaceId[requestedId])
        XCTAssertTrue(adopted.mainSplitViewController === prepared)
        XCTAssertNotNil(prepared.sidebarViewController?.spacesStripRowView)
        XCTAssertTrue(prepared.sidebarPage.sidebar === slot.shell?.split.sidebar)
        XCTAssertNotNil(slot.shell?.split.floatingSidebarHost.floatingSidebarViewController?.spacesStripRowView)
        XCTAssertTrue(prepared.floatingSidebarPage.sidebar
            === slot.shell?.split.floatingSidebarHost.floatingSidebarViewController)
        XCTAssertTrue(adopted.browserState === prepared.state)
        XCTAssertTrue(adopted.isDormant)
        XCTAssertNil(adopted.hostedChromiumWindow)
        XCTAssertEqual(adopted.browserType, .incognitoSpace)
        XCTAssertTrue(slot.dormantSession(forWindowId: prepared.state.windowId) === adopted)
        // Refill once, with a fresh state/id. Repeated refill requests cannot
        // allocate several spares, and the published list stays unchanged.
        manager.prewarmIncognitoContent(windowId: 123456791, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let replacement = try XCTUnwrap(manager.prewarmedIncognitoContent)
        manager.prewarmIncognitoContent(windowId: 123456792, localStore: store,
            size: NSSize(width: 1000, height: 700))
        XCTAssertTrue(manager.prewarmedIncognitoContent === replacement)
        XCTAssertNotEqual(replacement.state.spaceId, requestedId)
        XCTAssertNotEqual(replacement.state.windowId, adopted.windowId)
        XCTAssertNil(replacement.state.windowController)
        XCTAssertFalse(manager.spaces.contains { $0.spaceId == replacement.state.spaceId })
        XCTAssertEqual(manager.createIncognitoSpace(), replacement.state.spaceId)
        manager.adoptPrewarmedIncognitoContent(spaceId: replacement.state.spaceId, in: slot)
        XCTAssertTrue(slot.dormantSessionsBySpaceId[requestedId] === adopted)
        XCTAssertTrue(slot.dormantSessionsBySpaceId[replacement.state.spaceId]?
            .mainSplitViewController === replacement)
    }

    func testIncognitoPrewarmCannotCrossAnAccountChange() async throws {
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        await drainPresentationUpdates()
        let slot = makeSlot()
        manager.prewarmIncognitoContent(windowId: 123456795, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let requestedId = manager.createIncognitoSpace()
        manager.prewarmIncognitoContent(windowId: 123456796, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let otherCore = try await CoreBackedStore.make()
        let otherAccount = otherCore.account
        manager.bind(to: otherAccount)
        await drainPresentationUpdates()
        XCTAssertNil(manager.prewarmedIncognitoContent)
        manager.adoptPrewarmedIncognitoContent(spaceId: requestedId, in: slot)
        XCTAssertTrue(slot.dormantSessionsBySpaceId.isEmpty)
        manager.prewarmIncognitoContent(windowId: 123456797, localStore: store,
            size: NSSize(width: 1000, height: 700))
        XCTAssertNil(manager.prewarmedIncognitoContent, "A stale store cannot refill the spare")
        manager.discardSpacePrewarm()
        await otherCore.close()
        if FileManager.default.fileExists(atPath: otherAccount.userDataStorage.path) {
            try FileManager.default.removeItem(at: otherAccount.userDataStorage)
        }
    }

    func testAgentSpareIsUnboundAndAdoptsTheRequestedProfileAndShell() async throws {
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        await drainPresentationUpdates()
        let firstSlot = makeSlot()
        let targetSlot = makeSlot()
        let windows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let spaceIds = manager.spaces.map(\.spaceId)
        let taskIds = Set(AgentSpaceManager.shared.tasksBySpaceId.keys)
        manager.prewarmAgentContent(windowId: 123456800, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let prepared = try XCTUnwrap(manager.prewarmedAgentContent)
        manager.prewarmAgentContent(windowId: 123456801, localStore: store,
            size: NSSize(width: 1000, height: 700))
        XCTAssertTrue(manager.prewarmedAgentContent === prepared, "There is only one agent spare")
        await drainPresentationUpdates()
        XCTAssertTrue(prepared.state.profileId.isEmpty)
        XCTAssertTrue(prepared.state.bookmarkManager.scope.profileId.isEmpty)
        XCTAssertFalse(prepared.state.bookmarkManager.didApplyFirstStoreDelivery)
        XCTAssertTrue(prepared.state.isAgentSpace)
        XCTAssertFalse(prepared.state.isIncognito)
        XCTAssertTrue(prepared.state.pinnedTabs.isEmpty)
        XCTAssertNil(prepared.state.windowController)
        XCTAssertNil(prepared.view.window)
        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), windows)
        XCTAssertEqual(manager.spaces.map(\.spaceId), spaceIds)
        XCTAssertEqual(Set(AgentSpaceManager.shared.tasksBySpaceId.keys), taskIds)
        XCTAssertNil(BrowserWindowControllersManager.shared.controller(for: prepared.state.windowId))
        XCTAssertFalse(core.spaceIds.contains(prepared.state.spaceId))
        let profile = "agent-prewarm-profile-\(UUID().uuidString)"
        let claimedId = try XCTUnwrap(manager.claimPrewarmedAgentContent(profileId: profile))
        XCTAssertNil(manager.prewarmedAgentContent)
        XCTAssertTrue(prepared.state.profileId.isEmpty, "Claiming does not access the profile's store")
        XCTAssertEqual(manager.createSpace(name: "R1", colorHex: AgentSpaceManager.spaceColorHex,
            iconName: AgentSpaceManager.spaceIconName, profileId: profile,
            makeDefaultActive: false, spaceId: claimedId), claimedId)
        let session = try XCTUnwrap(manager.adoptPrewarmedAgentContent(spaceId: claimedId, in: targetSlot))
        XCTAssertTrue(session.mainSplitViewController === prepared)
        XCTAssertTrue(session.browserState === prepared.state)
        XCTAssertEqual(session.profileId, profile)
        XCTAssertEqual(prepared.state.profileId, profile)
        XCTAssertEqual(prepared.state.bookmarkManager.scope.profileId, profile)
        XCTAssertTrue(session.window === targetSlot.shell?.window)
        XCTAssertTrue(firstSlot.dormantSessionsBySpaceId.isEmpty)
        XCTAssertTrue(session.isDormant)
        XCTAssertNil(session.hostedChromiumWindow)
        XCTAssertFalse(session.isPresented)
        XCTAssertEqual(session.browserType, .agentSpace)
        XCTAssertTrue(targetSlot.dormantSession(forWindowId: prepared.state.windowId) === session)
        XCTAssertFalse(prepared.state.bindPrewarmedAgentProfile("another-profile"))
        XCTAssertNil(manager.adoptPrewarmedAgentContent(spaceId: claimedId, in: firstSlot))
        manager.prewarmAgentContent(windowId: 123456802, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let replacement = try XCTUnwrap(manager.prewarmedAgentContent)
        XCTAssertFalse(replacement === prepared)
        XCTAssertTrue(replacement.state.profileId.isEmpty)
        XCTAssertNil(replacement.state.windowController)
        XCTAssertNotEqual(replacement.state.spaceId, claimedId)
    }

    func testAgentSpareRejectsDeniedProfilesAndChangedRequestBindings() async throws {
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        await drainPresentationUpdates()
        let profile = "agent-prewarm-denied-\(UUID().uuidString)"
        let previousDenied = PhiPreferences.AgentSpaces.disallowedAgentProfileIds
        defer { PhiPreferences.AgentSpaces.disallowedAgentProfileIds = previousDenied }
        PhiPreferences.AgentSpaces.disallowedAgentProfileIds.insert(profile)
        manager.prewarmAgentContent(windowId: 123456803, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let prepared = try XCTUnwrap(manager.prewarmedAgentContent)
        XCTAssertNil(manager.claimPrewarmedAgentContent(profileId: profile))
        XCTAssertTrue(manager.prewarmedAgentContent === prepared)
        PhiPreferences.AgentSpaces.disallowedAgentProfileIds.remove(profile)
        let claimedId = try XCTUnwrap(manager.claimPrewarmedAgentContent(profileId: profile))
        _ = manager.createSpace(name: "R1", colorHex: AgentSpaceManager.spaceColorHex,
            iconName: AgentSpaceManager.spaceIconName, profileId: "different-profile",
            makeDefaultActive: false, spaceId: claimedId)
        let slot = makeSlot()
        XCTAssertNil(manager.adoptPrewarmedAgentContent(spaceId: claimedId, in: slot))
        XCTAssertTrue(slot.dormantSessionsBySpaceId.isEmpty)
        XCTAssertTrue(prepared.state.profileId.isEmpty)
        manager.prewarmAgentContent(windowId: 123456804, localStore: store,
            size: NSSize(width: 1000, height: 700))
        manager.markTerminating()
        XCTAssertNil(manager.prewarmedAgentContent)
    }

    func testIncognitoPrewarmIsDiscardedOnTermination() async throws {
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        await drainPresentationUpdates()
        let slot = makeSlot()
        manager.prewarmIncognitoContent(windowId: 123456793, localStore: store,
            size: NSSize(width: 1000, height: 700))
        let requestedId = manager.createIncognitoSpace()
        manager.prewarmIncognitoContent(windowId: 123456794, localStore: store,
            size: NSSize(width: 1000, height: 700))
        manager.markTerminating()
        XCTAssertNil(manager.prewarmedIncognitoContent)
        manager.adoptPrewarmedIncognitoContent(spaceId: requestedId, in: slot)
        XCTAssertTrue(slot.dormantSessionsBySpaceId.isEmpty)
    }

    func testDormantCommandsReplayOnlyInTheirOriginatingSession() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let second = makeSession(in: slot, spaceId: "second")
        let shell = try XCTUnwrap(slot.shell?.window)
        let target = HostedCommandRecordingWindow()
        defer { target.close() }
        first.presentInShell(completing: false, deferringChromium: true)
        shell.commandDispatch(nil)
        second.presentInShell(completing: false, deferringChromium: true)
        shell.commandTargetWindow = target
        await drainPresentationUpdates()
        XCTAssertEqual(target.commandCount, 0, "A new Space must not inherit queued commands")

        first.presentInShell(completing: false, deferringChromium: true)
        shell.commandDispatch(nil)
        shell.commandTargetWindow = target
        await drainPresentationUpdates()
        XCTAssertEqual(target.commandCount, 1, "The original session can replay after attachment")
    }

    func testDeferredCommandReplayStopsAfterPresentationChanges() async throws {
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        let second = makeSession(in: slot, spaceId: "second")
        let shell = try XCTUnwrap(slot.shell?.window)
        let target = HostedCommandRecordingWindow()
        defer { target.close() }
        first.presentInShell(completing: false, deferringChromium: true)
        shell.commandDispatch(nil)
        shell.commandTargetWindow = target
        // Switch after the replay was posted, before it executes.
        second.presentInShell(completing: false, deferringChromium: true)
        shell.commandTargetWindow = target
        await drainPresentationUpdates()
        XCTAssertEqual(target.commandCount, 0)

        first.presentInShell(completing: false, deferringChromium: true)
        shell.commandDispatch(nil)
        shell.commandDispatch(nil)
        target.onCommand = {
            second.presentInShell(completing: false, deferringChromium: true)
        }
        shell.commandTargetWindow = target
        await drainPresentationUpdates()
        XCTAssertEqual(target.commandCount, 1, "A command that changes Space cancels the remaining replay")
        target.onCommand = nil
    }

    func testChromiumCreationFrameIsUsedOnlyForANewShell() throws {
        let slot = SpaceWindowSlot(manager: manager, initialSpaceId: "first")
        slots.append(slot)
        // Below the saved-frame repair threshold, but above the shell minimum.
        let requested = NSRect(x: 90, y: 120, width: 520, height: 420)
        let shell = slot.prepareShellForChromiumWindow(windowId: 123456810,
            frame: requested, waitsForShow: true)
        XCTAssertEqual(shell.window.frame, requested)
        XCTAssertFalse(shell.window.isVisible)
        let sameShell = slot.prepareShellForChromiumWindow(windowId: 123456811,
            frame: NSRect(x: 200, y: 240, width: 900, height: 700), waitsForShow: false)
        XCTAssertTrue(shell === sameShell)
        XCTAssertEqual(shell.window.frame, requested, "A sibling cannot overwrite shell geometry")
    }

    func testInactiveInitialShowDoesNotActivateOrRevealOtherSpaces() async throws {
        let slot = makeSlot()
        let shell = slot.prepareShellForChromiumWindow(windowId: 123456812,
            frame: .zero, waitsForShow: true)
        let first = makeSession(in: slot, spaceId: "first")
        slot.registerWindow(first, for: first.spaceId)
        XCTAssertFalse(shell.window.isVisible, "Registration must wait for Chromium's show intent")
        let otherWindow = HostedCommandRecordingWindow()
        defer { otherWindow.close() }
        NSApp.activate()
        otherWindow.makeKeyAndOrderFront(nil)
        await drainPresentationUpdates()
        let deadline = Date().addingTimeInterval(2)
        while !otherWindow.isKeyWindow, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try XCTSkipUnless(NSApp.isActive, "Checking inactive presentation requires a foreground test host")
        XCTAssertTrue(otherWindow.isKeyWindow, "The independent window must start out key")
        slot.presentRequestedSession(first, activate: false)
        await drainPresentationUpdates()
        XCTAssertTrue(shell.window.isVisible)
        XCTAssertTrue(otherWindow.isKeyWindow)
        XCTAssertFalse(shell.window.isKeyWindow)
        let second = makeSession(in: slot, spaceId: "second")
        slot.registerWindow(second, for: second.spaceId)
        slot.presentRequestedSession(second, activate: false)
        await drainPresentationUpdates()
        XCTAssertTrue(slot.visibleController === first)
        XCTAssertTrue(otherWindow.isKeyWindow)
    }

    func testChromiumShowDuringActivationDoesNotReenterTheSwitch() async throws {
        // Seeded through the core (step T): the core gives the Space its ID.
        let targetSpaceId = try await core.addSpace(name: "Second")
        manager.bind(to: store.account)
        try await CoreBackedStore.waitUntilShown([targetSpaceId], by: manager)
        await drainPresentationUpdates()
        XCTAssertTrue(manager.spaces.contains { $0.spaceId == targetSpaceId })
        let slot = makeSlot()
        let first = makeSession(in: slot, spaceId: "first")
        slot.registerWindow(first, for: first.spaceId)
        nextWindowId += 1
        let state = ReentrantSeedBrowserState(windowId: nextWindowId, localStore: store,
            profileId: LocalStore.defaultProfileId, spaceId: targetSpaceId)
        let target = makeSession(in: slot, state: state)
        slot.registerWindow(target, for: targetSpaceId)
        XCTAssertTrue(slot.visibleController === first)
        // Chromium answers the switch's seed tab with a synchronous show of
        // the same, not yet presented, window.
        state.onSeed = { slot.presentRequestedSession(target) }
        slot.presentRequestedSession(target)
        await drainPresentationUpdates()
        XCTAssertEqual(state.seedCount, 1, "A show answering the switch's own seed tab must not start another switch")
        XCTAssertTrue(slot.visibleController === target)
    }

    func testShowAheadOfRestoredTabsDoesNotSeedTheRebuiltWindow() async throws {
        let bridge = try await bindSpacesAndInstallBridge()
        defer { ChromiumLauncher.sharedInstance().bridge = bridge.forwardingBridge }
        for opensNewTabPage in [true, false] {
            bridge.placeholderRequests = 0
            let rebuilt = showAheadOfRestoredTabs(awaitingTabs: true, opensNewTabPage: opensNewTabPage)
            XCTAssertEqual(rebuilt.state.seedCount, 0, "opensNewTabPage=\(opensNewTabPage)")
            XCTAssertEqual(rebuilt.state.tabs.map(\.guid), [31, 32, 33])
            XCTAssertTrue(rebuilt.slot.visibleController === rebuilt.target)
            // The wait is checked ahead of the setting, so neither value is read.
            XCTAssertEqual(bridge.placeholderRequests, 0, "opensNewTabPage=\(opensNewTabPage)")

            let plain = showAheadOfRestoredTabs(awaitingTabs: false, opensNewTabPage: opensNewTabPage)
            XCTAssertEqual(plain.state.seedCount, 1, "opensNewTabPage=\(opensNewTabPage)")
            XCTAssertEqual(bridge.placeholderRequests, opensNewTabPage ? 0 : 1)
        }
        await drainPresentationUpdates()
    }

    func testRebuiltWindowEmptiedLaterIsSeededAgain() async throws {
        let bridge = try await bindSpacesAndInstallBridge()
        defer { ChromiumLauncher.sharedInstance().bridge = bridge.forwardingBridge }
        let rebuilt = showAheadOfRestoredTabs(awaitingTabs: true, opensNewTabPage: true)
        await drainPresentationUpdates()
        rebuilt.slot.activate(spaceId: "first", animated: false)
        rebuilt.state.tabs = []
        rebuilt.state.updateNormalTabs()
        let seedsBefore = rebuilt.state.seedCount
        rebuilt.slot.activate(spaceId: "second", animated: false)
        XCTAssertEqual(rebuilt.state.seedCount - seedsBefore, 1)
        XCTAssertTrue(rebuilt.slot.visibleController === rebuilt.target)
        await drainPresentationUpdates()
    }

    private func bindSpacesAndInstallBridge() async throws -> EmptyWindowBridgeStub {
        let context = try XCTUnwrap(store.getMainContext())
        context.insert(ProfileModel(profileId: LocalStore.defaultProfileId))
        for (order, spaceId) in ["first", "second"].enumerated() {
            context.insert(SpaceModel(spaceId: spaceId, profileId: LocalStore.defaultProfileId,
                name: spaceId, colorHex: "#AAAAAA", iconName: "target", sortOrder: order))
        }
        try context.save()
        manager.bind(to: store.account)
        await drainPresentationUpdates()
        XCTAssertEqual(Set(["first", "second"]).subtracting(manager.spaces.map(\.spaceId)), [])
        let bridge = EmptyWindowBridgeStub()
        bridge.forwardingBridge = ChromiumLauncher.sharedInstance().bridge
        class_addProtocol(EmptyWindowBridgeStub.self, try XCTUnwrap(objc_getProtocol("PhiChromiumBridgeProtocol")))
        ChromiumLauncher.sharedInstance().bridge = try XCTUnwrap(bridge as? PhiChromiumBridgeProtocol)
        return bridge
    }

    /// Chromium's order when it rebuilds a parked window: the window, a show,
    /// then the tabs in one batch. Never suspends: the setting is overridden
    /// for this process meanwhile, and settings sync reads the same defaults.
    private func showAheadOfRestoredTabs(awaitingTabs: Bool, opensNewTabPage: Bool)
        -> (slot: SpaceWindowSlot, target: SpaceSessionWindowController, state: ReentrantSeedBrowserState) {
        let setting = PhiPreferences.GeneralSettings.openNewTabPageOnCmdT
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        func replaceArguments(_ domain: [String: Any]) {
            UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
            UserDefaults.standard.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        }
        replaceArguments(arguments.merging([setting.rawValue: opensNewTabPage]) { $1 })
        defer { replaceArguments(arguments) }
        XCTAssertEqual(setting.loadValue(), opensNewTabPage)

        let slot = makeSlot()
        let sessions = ["first", "second"].map { spaceId in
            nextWindowId += 1
            let session = makeSession(in: slot, state: ReentrantSeedBrowserState(windowId: nextWindowId,
                localStore: store, profileId: LocalStore.defaultProfileId, spaceId: spaceId))
            slot.registerWindow(session, for: spaceId)
            return session
        }
        let target = sessions[1]
        let state = target.browserState as! ReentrantSeedBrowserState
        XCTAssertTrue(slot.visibleController === sessions[0])
        if awaitingTabs {
            manager.awaitRestoredTabs(windowId: target.windowId, spaceId: target.spaceId)
        }
        slot.presentRequestedSession(target)
        state.handleRestoredWindowSnapshot(.init(
            tabs: [31, 32, 33].map { guid in
                (Tab(guid: guid, url: "https://example.test/\(guid)", isActive: false, index: guid - 31),
                 NativeTabCreationContext(creationKind: .restore, insertAfterTabId: guid == 31 ? nil : guid - 1))
            },
            activeTabId: nil, splitActions: []))
        return (slot, target, state)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeSlot() -> SpaceWindowSlot {
        let slot = SpaceWindowSlot(manager: manager, initialSpaceId: "first")
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        slots.append(slot)
        return slot
    }

    private func makeState(spaceId: String) -> BrowserState {
        nextWindowId += 1
        return BrowserState(windowId: nextWindowId, localStore: store, profileId: "Default", spaceId: spaceId)
    }

    private func makeSession(in slot: SpaceWindowSlot, spaceId: String) -> SpaceSessionWindowController {
        makeSession(in: slot, state: makeState(spaceId: spaceId))
    }

    private func makeSession(in slot: SpaceWindowSlot, state: BrowserState) -> SpaceSessionWindowController {
        let session = SpaceSessionWindowController(window: slot.shell!.window, windowId: state.windowId,
            profileId: state.profileId, spaceId: state.spaceId, account: store.account,
            slot: slot, browserState: state, dormant: true)
        fixtureSessions.append(session)
        return session
    }

    /// Mounts a page in `session`'s page container, on a stand-in web view
    /// the fixture holds (a wrapper's `nativeView` is weak). Returns its tab.
    @discardableResult
    private func mountPage(in session: SpaceSessionWindowController) -> Tab {
        let webView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        webViews.append(webView)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://example.test/")
        wrapper.nativeView = webView
        let tab = Tab(guid: 900 + webViews.count, url: wrapper.urlString, isActive: true,
                      index: 0, webContentView: wrapper)
        let state = session.browserState
        state.tabs = [tab]
        state.updateNormalTabs()
        state.focusingTab = tab
        session.mainSplitViewController.webContentContainerViewController.mountActiveTabForRestore()
        return tab
    }

    private func drainPresentationUpdates() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

private final class SidebarTabDrop: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSourceOperationMask: NSDragOperation = [.move, .copy]
    let draggingSource: Any? = NSOutlineView()
    let draggingSequenceNumber = 1
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    @MainActor init(window: NSWindow, location: NSPoint, tabID: Int) {
        draggingDestinationWindow = window
        draggingLocation = location
        super.init()
        draggingPasteboard.setString(String(tabID), forType: .normalTab)
    }

    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

final class SidebarCaptureProbe: NSView {
    var wasDrawn = false

    override func draw(_ dirtyRect: NSRect) {
        wasDrawn = true
        NSColor.magenta.setFill()
        dirtyRect.fill()
    }
}

/// Answers the empty-window question as Chromium does for a strip that holds
/// tabs, counts how often it is asked, and forwards everything else.
private final class EmptyWindowBridgeStub: NSObject {
    var placeholderRequests = 0
    var forwardingBridge: PhiChromiumBridgeProtocol?

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || forwardingBridge?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { forwardingBridge }

    @objc(enterPlaceholderModeIfEmptyForWindowId:)
    func enterPlaceholderModeIfEmpty(forWindowId windowId: Int64) -> Bool {
        placeholderRequests += 1
        return false
    }
}

/// Stands in for the bridge's quick-lookup tab: counts seeds and runs
/// `onSeed` inline, as Chromium's show of the seeded window reaches the client
/// before the bridge call returns. Re-entry is capped so an unguarded switch
/// fails the count instead of overflowing the stack.
private final class ReentrantSeedBrowserState: BrowserState {
    var seedCount = 0
    var onSeed: (() -> Void)?

    override func createQuickLookupTab(customGuid: String? = nil) {
        seedCount += 1
        guard seedCount < 3 else { return }
        onSeed?()
    }
}

@MainActor
private final class HostedCommandRecordingWindow: NSWindow {
    var commandCount = 0
    var onCommand: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 100, y: 100, width: 500, height: 400),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
    }

    @objc func commandDispatch(_ sender: Any?) {
        commandCount += 1
        onCommand?()
    }
}

/// Counts zoom button lookups. A frame observer that filters every view's
/// frame change for the zoom button looks it up once per change anywhere in
/// the app; one that observes the button itself never has to.
@MainActor
private final class ZoomButtonLookupCountingWindow: NSWindow {
    var zoomButtonLookups = 0

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
    }

    override func standardWindowButton(_ b: NSWindow.ButtonType) -> NSButton? {
        if b == .zoomButton { zoomButtonLookups += 1 }
        return super.standardWindowButton(b)
    }
}
