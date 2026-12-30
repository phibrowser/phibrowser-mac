// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// The Peek panel insets itself inside the focused tab's page card. A tab that
/// closes takes its card with it, so the panel coming back over the next tab
/// can be laid out before that tab's card is mounted. It has to re-fit once the
/// card arrives, or it keeps the larger size of the container around the card.
@MainActor
final class PeekPanelSizeTests: XCTestCase {
    private var store: LocalStore!
    private var core: CoreBackedStore!
    /// The test's Space keys and the IDs that the core gave them.
    private var spaceIdsByKey: [String: String] = [:]
    private var directory: URL!
    private var accountDirectory: URL!
    private var previousLayout: Any?
    private var previousEdgeToEdge: Any?
    private var previousPeekSize: Any?
    private var slots: [SpaceWindowSlot] = []
    private let manager = SpaceManager(observeAccountChanges: false)
    private var nextId = 123461100
    /// Held here: a wrapper's `nativeView` is weak.
    private var webViews: [NSView] = []
    private var wrappers: [PageColorTestWebContentWrapper] = []

    /// The ID that the core gave the Space of `key`; a key that was not seeded
    /// stands for itself (a Space the manager does not know).
    private func sid(_ key: String) -> String { spaceIdsByKey[key] ?? key }

    override func setUp() async throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        previousEdgeToEdge = UserDefaults.standard.object(forKey: "edgeToEdgeWebContent")
        UserDefaults.standard.set(false, forKey: "edgeToEdgeWebContent")
        previousPeekSize = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.peekPanelSizeKey)
        UserDefaults.standard.removeObject(forKey: PhiPreferences.GeneralSettings.peekPanelSizeKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        core = try await CoreBackedStore.make()
        store = core.store
        accountDirectory = core.account.userDataStorage
        // Seeded through the core (step T): the core gives each Space its ID.
        spaceIdsByKey = try await core.seedSpaces(["first"])
        manager.bind(to: core.account)
        try await CoreBackedStore.waitUntilShown(spaceIdsByKey.values, by: manager)
        await drainMainQueue()
    }

    override func tearDown() async throws {
        manager.discardSpacePrewarm()
        for slot in slots { slot.closeShellIfPresent() }
        slots.removeAll()
        webViews.removeAll()
        wrappers.removeAll()
        await drainMainQueue()
        await core?.close()
        store = nil
        for url in [directory, accountDirectory].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        UserDefaults.standard.set(previousEdgeToEdge, forKey: "edgeToEdgeWebContent")
        UserDefaults.standard.set(previousPeekSize, forKey: PhiPreferences.GeneralSettings.peekPanelSizeKey)
        try await super.tearDown()
    }

    /// The close leaves no page card behind, unlike a plain tab switch.
    func testThePeekKeepsItsSizeWhenAnotherTabClosesAndFocusReturnsToItsOpener() throws {
        let fixture = try makeSessionWithPeek()
        let originalFrame = screenFrame(of: fixture.panel.pageCardView)
        XCTAssertLessThan(originalFrame.height, fixture.containerHeight,
                          "precondition: the card the peek sits in is shorter than the container")

        let (closing, closingView) = makeTab()
        fixture.state.tabs = [fixture.opener, closing]
        fixture.state.updateNormalTabs()
        fixture.state.focusingTab = closing
        waitUntilMounted(closingView)
        XCTAssertTrue(fixture.panel.pageCardView.isHiddenOrHasHiddenAncestor,
                      "precondition: the peek hides while its opener is not focused")

        fixture.state.applyTabsRemoved([closing.guid])
        settle()
        XCTAssertNil(fixture.container.currentPageCardView,
                     "precondition: the closed tab took its card with it")

        fixture.state.handleChromiumActiveTabChanged(fixture.opener.guid)
        settle()

        XCTAssertFalse(fixture.panel.pageCardView.isHiddenOrHasHiddenAncestor)
        assertEqual(screenFrame(of: fixture.panel.pageCardView), originalFrame)
    }

    func testThePeekKeepsItsSizeWhenSwitchingBackToItsOpener() throws {
        let fixture = try makeSessionWithPeek()
        let originalFrame = screenFrame(of: fixture.panel.pageCardView)

        let (other, otherView) = makeTab()
        fixture.state.tabs = [fixture.opener, other]
        fixture.state.updateNormalTabs()
        fixture.state.focusingTab = other
        waitUntilMounted(otherView)

        fixture.state.focusingTab = fixture.opener
        settle()

        XCTAssertFalse(fixture.panel.pageCardView.isHiddenOrHasHiddenAncestor)
        assertEqual(screenFrame(of: fixture.panel.pageCardView), originalFrame)
    }

    /// Mounting a page while the peek is hidden must not bring the peek back.
    func testMountingAnotherTabLeavesTheHiddenPeekHidden() throws {
        let fixture = try makeSessionWithPeek()

        let (first, firstView) = makeTab()
        let (second, secondView) = makeTab()
        fixture.state.tabs = [fixture.opener, first, second]
        fixture.state.updateNormalTabs()
        fixture.state.focusingTab = first
        waitUntilMounted(firstView)

        fixture.state.focusingTab = second
        waitUntilMounted(secondView)

        XCTAssertTrue(fixture.panel.pageCardView.isHiddenOrHasHiddenAncestor)
    }

    /// Balanced shows the header row inside the page card. The peek and its
    /// controls start below it, so the row's extensions and navigation stay
    /// reachable while the peek is up.
    func testThePeekLeavesTheBalancedHeaderRowUncovered() throws {
        let fixture = try makeSessionWithPeek()
        let header = try XCTUnwrap(fixture.container.currentHeaderRowView)
        XCTAssertTrue(WebContentContainerViewController.isHeaderRowShown(header),
                      "precondition: Balanced shows the header row")
        let headerFrame = screenFrame(of: header)

        XCTAssertLessThan(screenFrame(of: fixture.panel.pageCardView).maxY, headerFrame.minY)
        for overlay in overlays(in: fixture) {
            XCTAssertLessThanOrEqual(overlay.screenFrame.maxY, headerFrame.minY,
                                     "the control column stays off the header row too")
        }
    }

    /// Performance keeps navigation in the sidebar: with no header row in the
    /// card, the peek keeps the card's full height, and follows the row as a
    /// layout change shows it.
    func testThePeekFollowsTheHeaderRowAcrossLayoutModes() throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        let fixture = try makeSessionWithPeek()
        let page = try XCTUnwrap(fixture.container.currentPageCardView)
        let header = try XCTUnwrap(fixture.container.currentHeaderRowView)
        XCTAssertFalse(WebContentContainerViewController.isHeaderRowShown(header),
                       "precondition: Performance hides the header row")
        XCTAssertEqual(screenFrame(of: fixture.panel.pageCardView).maxY,
                       screenFrame(of: page).maxY, accuracy: 0.5)

        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        settle()
        fixture.container.view.layoutSubtreeIfNeeded()
        settle()
        XCTAssertTrue(WebContentContainerViewController.isHeaderRowShown(header))
        XCTAssertLessThan(screenFrame(of: fixture.panel.pageCardView).maxY,
                          screenFrame(of: header).minY)
    }

    /// The card's side margin is a share of the page width, which for most
    /// window widths is a fraction of a point. Chromium sizes the page in
    /// whole points, so a fractional card left the card's own background
    /// showing as a hairline down its right edge (PHI-1991). Whatever the
    /// window width, the card sits on whole points.
    func testThePeekCardSitsOnWholePointsAtAnyWindowWidth() throws {
        let fixture = try makeSessionWithPeek()
        let window = try XCTUnwrap(fixture.session.window)
        for width in [1213.0, 1337.0, 1099.0, 1250.0] {
            var frame = window.frame
            frame.size.width = width
            window.setFrame(frame, display: true)
            settle()
            fixture.container.view.layoutSubtreeIfNeeded()
            fixture.panel.relayoutIfVisible()
            fixture.panel.pageCardView.superview?.layoutSubtreeIfNeeded()
            let card = screenFrame(of: fixture.panel.pageCardView)
            XCTAssertEqual(card.minX, card.minX.rounded(), "minX at window width \(width)")
            XCTAssertEqual(card.width, card.width.rounded(), "width at window width \(width)")
            XCTAssertEqual(card.minY, card.minY.rounded(), "minY at window width \(width)")
            XCTAssertEqual(card.height, card.height.rounded(), "height at window width \(width)")
        }
    }

    /// Large is the size the panel always had: a 4% margin on each side.
    func testLargePanelKeepsTheOriginalMargin() {
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 1000, size: .large), 40, accuracy: 0.001)
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 400, size: .large), 24, accuracy: 0.001,
                       "the minimum margin still applies")
    }

    func testSmallerSizesWidenTheMargins() {
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 1500, size: .medium), 150, accuracy: 0.001)
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 1500, size: .small), 240, accuracy: 0.001)
    }

    /// On a narrow window a smaller size gives up its margins before the
    /// panel drops below its minimum width, and never goes under the minimum
    /// margin.
    func testSmallerSizesKeepAUsablePanelOnANarrowWindow() {
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 800, size: .small), 128, accuracy: 0.001,
                       "800pt card: the proportional margin still fits")
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 650, size: .small), 85, accuracy: 0.001,
                       "650pt card: the panel stays 480pt wide")
        XCTAssertEqual(PeekPanelController.paneInsetX(cardWidth: 500, size: .small), 24, accuracy: 0.001)
    }

    /// Settings › Navigations resizes an open panel in place.
    func testChangingThePanelSizeResizesAnOpenPeek() throws {
        let fixture = try makeSessionWithPeek()
        let page = try XCTUnwrap(fixture.container.currentPageCardView)
        let large = screenFrame(of: fixture.panel.pageCardView)

        UserDefaults.standard.set(PeekPanelSize.small.rawValue,
                                  forKey: PhiPreferences.GeneralSettings.peekPanelSizeKey)
        settle()
        fixture.panel.pageCardView.superview?.layoutSubtreeIfNeeded()
        let small = screenFrame(of: fixture.panel.pageCardView)
        let pageFrame = screenFrame(of: page)
        XCTAssertLessThan(small.width, large.width)
        XCTAssertEqual(small.height, large.height, accuracy: 0.5, "only the width changes")
        XCTAssertEqual(small.midX, pageFrame.midX, accuracy: 1, "the panel stays centred on the page")

        UserDefaults.standard.set(PeekPanelSize.large.rawValue,
                                  forKey: PhiPreferences.GeneralSettings.peekPanelSizeKey)
        settle()
        fixture.panel.pageCardView.superview?.layoutSubtreeIfNeeded()
        assertEqual(screenFrame(of: fixture.panel.pageCardView), large)
    }

    // MARK: - Helpers

    func testEdgeToEdgeSettingRelayoutsAnOpenPeekAndRestoresItsFrame() throws {
        let fixture = try makeSessionWithPeek()
        let page = try XCTUnwrap(fixture.container.currentPageCardView)
        let originalPage = screenFrame(of: page)
        let originalPeek = screenFrame(of: fixture.panel.pageCardView)
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        settle()
        fixture.container.view.layoutSubtreeIfNeeded()
        fixture.panel.relayoutIfVisible()
        let expandedPage = screenFrame(of: page)
        XCTAssertEqual(expandedPage.maxX, originalPage.maxX + 8, accuracy: 0.5)
        XCTAssertEqual(expandedPage.minY, originalPage.minY - 8, accuracy: 0.5)
        XCTAssertEqual(expandedPage.maxY, originalPage.maxY + 8, accuracy: 0.5)
        XCTAssertGreaterThan(screenFrame(of: fixture.panel.pageCardView).height, originalPeek.height)
        XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)

        fixture.state.isInFullScreenMode = true
        settle()
        XCTAssertEqual(page.layer?.cornerRadius, 0)
        fixture.state.isInFullScreenMode = false
        settle()
        XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)

        UserDefaults.standard.set(false, forKey: "edgeToEdgeWebContent")
        settle()
        fixture.container.view.layoutSubtreeIfNeeded()
        fixture.panel.relayoutIfVisible()
        assertEqual(screenFrame(of: page), originalPage)
        assertEqual(screenFrame(of: fixture.panel.pageCardView), originalPeek)
    }

    func testComfortableRemovesThreeMarginsAndPreservesTopThroughFullscreenRestore() throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        let fixture = try makeSessionWithPeek()
        let page = try XCTUnwrap(fixture.container.currentPageCardView)
        let bar = try XCTUnwrap(fixture.container.children.compactMap { $0 as? TabStripBarController }.first).view
        let originalPage = screenFrame(of: page)
        let originalBar = screenFrame(of: bar)
        let originalPeek = screenFrame(of: fixture.panel.pageCardView)
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        settle()
        fixture.container.view.layoutSubtreeIfNeeded()
        fixture.panel.relayoutIfVisible()
        let expandedPage = screenFrame(of: page)
        XCTAssertEqual(expandedPage.minX, originalPage.minX - 8, accuracy: 0.5)
        XCTAssertEqual(expandedPage.maxX, originalPage.maxX + 8, accuracy: 0.5)
        XCTAssertEqual(expandedPage.minY, originalPage.minY - 8, accuracy: 0.5)
        XCTAssertEqual(expandedPage.maxY, originalPage.maxY, accuracy: 0.5)
        assertEqual(screenFrame(of: bar), originalBar)
        XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)
        let expandedPeek = screenFrame(of: fixture.panel.pageCardView)
        XCTAssertGreaterThan(expandedPeek.width, originalPeek.width)
        XCTAssertGreaterThan(expandedPeek.height, originalPeek.height)

        fixture.state.isInFullScreenMode = true
        settle()
        XCTAssertEqual(page.layer?.cornerRadius, 0)
        XCTAssertEqual(screenFrame(of: page).maxY, expandedPage.maxY + 6, accuracy: 0.5)
        fixture.state.isInFullScreenMode = false
        settle()
        assertEqual(screenFrame(of: page), expandedPage)
        assertEqual(screenFrame(of: bar), originalBar)
        XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)

        UserDefaults.standard.set(false, forKey: "edgeToEdgeWebContent")
        settle()
        fixture.panel.relayoutIfVisible()
        assertEqual(screenFrame(of: page), originalPage)
        assertEqual(screenFrame(of: fixture.panel.pageCardView), originalPeek)
    }

    func testGeometryChangeWhileExpansionAwaitsMountDropsOnlyTheStaleSnapshot() throws {
        let fixture = try makeSessionWithPeek()
        let peek = try XCTUnwrap(fixture.state.peekState.peek(forOpener: fixture.opener.guid))
        fixture.panel.prepareToExpand(tabId: peek.guid)
        XCTAssertEqual(overlays(in: fixture).count, 2, "live Peek plus its painted cover")
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        settle()
        XCTAssertEqual(overlays(in: fixture).count, 1, "discard only the stale snapshot before adoption")
        adopt(peek, in: fixture)
        settle()
        XCTAssertTrue(overlays(in: fixture).isEmpty, "the pending mount still removes the live Peek")
        XCTAssertNotNil(peek.webContentView?.window)
    }

    func testComfortableFullscreenExpansionSquaresItsSnapshotAndResizeCancelsTheFlight() throws {
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        try assertFullscreenExpansionAndResize()
    }

    func testFullscreenExpansionSquaresItsSnapshotAndResizeCancelsTheFlight() throws {
        try assertFullscreenExpansionAndResize()
    }

    private func assertFullscreenExpansionAndResize() throws {
        let fixture = try makeSessionWithPeek()
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        fixture.state.isInFullScreenMode = true
        settle()
        let peek = try XCTUnwrap(fixture.state.peekState.peek(forOpener: fixture.opener.guid))
        attachImage(of: fixture.container.view, named: "Fullscreen Peek before expansion")
        fixture.panel.prepareToExpand(tabId: peek.guid)
        XCTAssertEqual(overlays(in: fixture).count, 2)
        adopt(peek, in: fixture)
        let deadline = Date().addingTimeInterval(1)
        var flying: PageOverlayView?
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            flying = overlays(in: fixture).first { $0.layer?.animation(forKey: "phiPeekExpandIntoTab") != nil }
        } while flying == nil && Date() < deadline
        let snapshot = try XCTUnwrap(flying, "expansion must exercise the real CA flight")
        let card = try XCTUnwrap(snapshot.subviews.first)
        let image = try XCTUnwrap(card.subviews.first)
        XCTAssertEqual(card.layer?.cornerRadius, 0)
        XCTAssertEqual(image.layer?.cornerRadius, 0)
        XCTAssertNotNil(image.layer?.animation(forKey: "phiPeekExpandCorners"))
        attachImage(of: fixture.container.view, named: "Fullscreen Peek expansion")
        let window = try XCTUnwrap(fixture.container.view.window)
        window.setContentSize(NSSize(width: 1100, height: 760))
        settle()
        XCTAssertNil(snapshot.superview, "a resize must drop the old destination frame")
        XCTAssertTrue(overlays(in: fixture).isEmpty)
        XCTAssertEqual(fixture.container.currentPageCardView?.layer?.cornerRadius, 0)
    }

    func testClosingThenReopeningPeekLeavesNoAnimationCover() throws {
        let fixture = try makeSessionWithPeek()
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        settle()
        for _ in 0..<2 {
            let peek = try XCTUnwrap(fixture.state.peekState.peek(forOpener: fixture.opener.guid))
            fixture.panel.prepareToClose(tabId: peek.guid)
            XCTAssertEqual(overlays(in: fixture).count, 2)
            fixture.state.peekState.removePeek(forOpener: fixture.opener.guid)
            let (replacement, view) = makeTab()
            fixture.state.peekState.present(replacement, openerTabId: fixture.opener.guid)
            waitUntilMounted(view)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertEqual(overlays(in: fixture).count, 1)
            XCTAssertTrue(fixture.panel.isHosting(replacement))
            XCTAssertGreaterThan(fixture.panel.pageCardView.layer?.cornerRadius ?? 0, 0)
        }
    }

    func testTrafficLightsFollowBalancedPageHeaderWhenEdgeToEdgeChanges() throws {
        let fixture = try makeSessionWithPeek()
        fixture.state.peekState.removePeek(forOpener: fixture.opener.guid)
        settle()
        let window = try XCTUnwrap(fixture.container.view.window)
        let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
        func centerFromTop() -> CGFloat {
            window.frame.height - close.convert(close.bounds, to: nil).midY
        }
        XCTAssertEqual(centerFromTop(), 27.5, accuracy: 0.01)
        UserDefaults.standard.set(true, forKey: "edgeToEdgeWebContent")
        settle()
        fixture.container.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let header = try XCTUnwrap(descendants(fixture.container.view).compactMap { $0 as? WebContentHeader }.first)
        XCTAssertEqual(close.convert(close.bounds, to: nil).midY,
                       header.convert(header.bounds, to: nil).midY, accuracy: 0.5)
        XCTAssertEqual(centerFromTop(), 20, accuracy: 0.01)
        XCTAssertEqual(close.convert(close.bounds, to: nil).midX, 22, accuracy: 0.01)

        fixture.state.isInFullScreenMode = true
        settle()
        fixture.state.isInFullScreenMode = false
        settle()
        XCTAssertEqual(centerFromTop(), 20, accuracy: 0.01)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        settle()
        XCTAssertEqual(centerFromTop(), 20, accuracy: 0.01)
        PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        settle()
        XCTAssertEqual(centerFromTop(), 22, accuracy: 0.01)
        PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        settle()
        XCTAssertEqual(centerFromTop(), 20, accuracy: 0.01)
        UserDefaults.standard.set(false, forKey: "edgeToEdgeWebContent")
        settle()
        XCTAssertEqual(centerFromTop(), 27.5, accuracy: 0.01)
    }

    private func overlays(in fixture: Fixture) -> [PageOverlayView] {
        fixture.container.view.subviews.compactMap { $0 as? PageOverlayView }
    }

    private func adopt(_ peek: Tab, in fixture: Fixture) {
        fixture.state.tabs.append(peek)
        fixture.state.updateNormalTabs()
        fixture.state.focusingTab = peek
        fixture.state.peekState.removePeek(forOpener: fixture.opener.guid)
    }

    private func attachImage(of view: NSView, named name: String) {
        guard let image = WebContentSnapshotter.captureOnScreen(view, resolution: .bestResolution) else { return }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct Fixture {
        let state: BrowserState
        let session: SpaceSessionWindowController
        let container: WebContentContainerViewController
        let panel: PeekPanelController
        let opener: Tab
        let containerHeight: CGFloat
    }

    /// A shell presenting one Space whose focused tab carries a peek on screen.
    private func makeSessionWithPeek() throws -> Fixture {
        let slot = SpaceWindowSlot(manager: manager, initialSpaceId: sid("first"))
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        slots.append(slot)
        nextId += 1
        let state = UnseededBrowserState(windowId: nextId, localStore: store,
            profileId: LocalStore.defaultProfileId, spaceId: sid("first"))
        let (opener, openerView) = makeTab()
        state.tabs = [opener]
        state.updateNormalTabs()
        state.focusingTab = opener
        let session = SpaceSessionWindowController(window: slot.shell!.window, windowId: state.windowId,
            profileId: state.profileId, spaceId: sid("first"), account: store.account,
            slot: slot, browserState: state, dormant: true)
        slot.registerWindow(session, for: sid("first"))
        XCTAssertTrue(session.isPresented, "precondition: the Space is presented")
        slot.shell?.window.orderFront(nil)
        waitUntilMounted(openerView)

        let (peek, peekView) = makeTab()
        state.peekState.present(peek, openerTabId: opener.guid)
        waitUntilMounted(peekView)
        let panel = try XCTUnwrap(session.peekPanelControllerIfLoaded)
        let container = session.mainSplitViewController.webContentContainerViewController
        return Fixture(state: state, session: session, container: container, panel: panel,
                       opener: opener, containerHeight: container.view.bounds.height)
    }

    private func makeTab() -> (Tab, NSView) {
        nextId += 1
        let webView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        webViews.append(webView)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://e\(nextId).example/")
        wrapper.nativeView = webView
        wrappers.append(wrapper)
        return (Tab(guid: nextId, url: wrapper.urlString, isActive: false, index: 0,
                    webContentView: wrapper), webView)
    }

    private func screenFrame(of view: NSView) -> NSRect {
        view.window?.convertToScreen(view.convert(view.bounds, to: nil)) ?? .zero
    }

    private func assertEqual(_ actual: NSRect, _ expected: NSRect,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.5, "minX", file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.5, "minY", file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 0.5, "width", file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 0.5, "height", file: file, line: line)
    }

    private func waitUntilMounted(_ webView: NSView, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(2)
        while webView.window == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(webView.window, "precondition: the page is mounted", file: file, line: line)
        settle()
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func drainMainQueue() async {
        let drained = expectation(description: "Main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}

/// These Browsers have their tabs already, and must never seed one.
private final class UnseededBrowserState: BrowserState {
    override func createQuickLookupTab(customGuid: String? = nil) {}
}
