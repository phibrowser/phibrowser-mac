// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// `ContentSurfaceHosting` tells the content surface (chromium ADR 0014)
/// where each web view is and the part of it that shows, as views tells
/// `NativeViewHostMac` upstream: the surface does not see AppKit move a web
/// view's ancestors, nor clip it to them.
@MainActor
final class ContentSurfaceHostingTests: XCTestCase {

    private var tempDirectories: [URL] = []
    private var windows: [NSWindow] = []

    override func tearDownWithError() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = nil
        windows.forEach { $0.close() }
        windows.removeAll()
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
    }

    /// In the window from its top left, as Chromium keeps a view's bounds in
    /// its window, and whole while all of it shows.
    func testAWebViewIsToldItsRectInTheWindowFromTheTopLeft() throws {
        let fixture = try makeFixture()

        let sent = try XCTUnwrap(fixture.lastSent(), "the page was told nothing")

        let inWindow = fixture.webView.convert(fixture.webView.bounds, to: nil)
        XCTAssertEqual(sent.frame, fixture.flipped(inWindow))
        XCTAssertEqual(sent.clip, sent.frame, "the whole page shows")
    }

    func testEdgeToEdgeFullscreenUpdatesChromiumClippingAndRestoresCorners() throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        let previousMode = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        defer {
            UserDefaults.standard.set(previous, forKey: key)
            UserDefaults.standard.set(previousMode, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        }
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        UserDefaults.standard.set(false, forKey: key)
        let fixture = try makeFixture()
        let initial = try XCTUnwrap(fixture.lastSent())
        XCTAssertGreaterThan(initial.bottomLeft, 0)
        UserDefaults.standard.set(true, forKey: key)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let edgeToEdge = try XCTUnwrap(fixture.lastSent())
        XCTAssertGreaterThan(edgeToEdge.frame.height, initial.frame.height)
        XCTAssertGreaterThan(edgeToEdge.bottomLeft, 0)
        fixture.state.isInFullScreenMode = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let fullscreen = try XCTUnwrap(fixture.lastSent())
        XCTAssertEqual([fullscreen.topLeft, fullscreen.topRight, fullscreen.bottomLeft, fullscreen.bottomRight], [0, 0, 0, 0])
        fixture.state.isInFullScreenMode = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(try XCTUnwrap(fixture.lastSent()).bottomLeft, edgeToEdge.bottomLeft)
        UserDefaults.standard.set(false, forKey: key)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(try XCTUnwrap(fixture.lastSent()).frame, initial.frame)
    }

    func testTranscriptDockKeepsPageAndTranscriptPaddedInEveryLayout() throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        let previousMode = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        defer {
            UserDefaults.standard.set(previous, forKey: key)
            UserDefaults.standard.set(previousMode, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        }
        let fixture = try makeFixture()
        for mode in LayoutMode.allCases {
            PhiPreferences.GeneralSettings.saveLayoutMode(mode)
            for edge in [AgentTranscriptDockEdge.right, .bottom] {
                let content = NSView()
                let dock = AgentTranscriptDockView(edge: edge, content: content)
                fixture.container.attachTranscriptDock(dock, edge: edge)
                for (enabled, fullscreen) in [(false, false), (true, false), (true, true), (false, true), (true, false), (false, false)] {
                    UserDefaults.standard.set(enabled, forKey: key)
                    fixture.state.isInFullScreenMode = fullscreen
                    NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                    fixture.container.view.layoutSubtreeIfNeeded()
                    let page = try XCTUnwrap(fixture.container.currentPageCardView)
                    let card = try XCTUnwrap(content.superview)
                    let pageFrame = page.convert(page.bounds, to: nil)
                    let cardFrame = card.convert(card.bounds, to: nil)
                    let outerFrame = fixture.container.view.convert(fixture.container.view.bounds, to: nil)
                    let margin: CGFloat = 8
                    if edge == .right {
                        XCTAssertEqual(cardFrame.minX - pageFrame.maxX, 8, accuracy: 0.01)
                        XCTAssertEqual(cardFrame.maxY, pageFrame.maxY, accuracy: 0.01)
                    } else {
                        XCTAssertEqual(pageFrame.minY - cardFrame.maxY, 8, accuracy: 0.01)
                        XCTAssertEqual(cardFrame.minX, pageFrame.minX, accuracy: 0.01)
                    }
                    XCTAssertEqual(outerFrame.maxX - cardFrame.maxX, margin, accuracy: 0.01)
                    XCTAssertEqual(cardFrame.minY - outerFrame.minY, margin, accuracy: 0.01)
                    XCTAssertEqual(card.layer?.cornerRadius, page.layer?.cornerRadius)
                    XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)
                    XCTAssertEqual(UserDefaults.standard.bool(forKey: key), enabled)
                }
                fixture.container.detachTranscriptDock()
            }
        }
    }

    func testMovingTranscriptRestoresEdgeToEdgeOnlyInItsPreviousWindow() throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        let first = try makeFixture()
        let second = try makeFixture()
        first.state.isInFullScreenMode = true
        second.state.isInFullScreenMode = true
        let dock = AgentTranscriptDockView(edge: .right, content: NSView())

        func assertPage(_ fixture: Fixture, margin: CGFloat) throws {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            fixture.container.view.layoutSubtreeIfNeeded()
            let page = try XCTUnwrap(fixture.container.currentPageCardView)
            let frame = page.convert(page.bounds, to: fixture.container.view)
            XCTAssertEqual(frame.minY, margin, accuracy: 0.01)
            if margin == 0 {
                XCTAssertEqual(frame.maxX, fixture.container.view.bounds.maxX, accuracy: 0.01)
                XCTAssertEqual(page.layer?.cornerRadius, 0)
            } else {
                XCTAssertGreaterThan(page.layer?.cornerRadius ?? 0, 0)
            }
            XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
        }

        first.container.attachTranscriptDock(dock, edge: .right)
        try assertPage(first, margin: 8)
        try assertPage(second, margin: 0)
        first.container.detachTranscriptDock()
        second.container.attachTranscriptDock(dock, edge: .right)
        try assertPage(first, margin: 0)
        try assertPage(second, margin: 8)
        second.container.detachTranscriptDock()
        try assertPage(second, margin: 0)
    }

    func testTranscriptRetainsEightPointGapFromExtensionPanelFrame() throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        WebContentContainerViewController.panelSlideDurationForTesting = 0.05
        let fixture = try makeFixture()
        fixture.state.updateExtensionSidePanel(fixture.sidePanelState)
        waitUntil { !fixture.hosting.isHeld }
        let content = NSView()
        fixture.container.attachTranscriptDock(AgentTranscriptDockView(edge: .right, content: content), edge: .right)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        fixture.container.view.layoutSubtreeIfNeeded()
        let panel = try XCTUnwrap(fixture.container.extensionSidePanelViewForTesting)
        let card = try XCTUnwrap(content.superview)
        let panelFrame = panel.convert(panel.bounds, to: nil)
        let cardFrame = card.convert(card.bounds, to: nil)
        XCTAssertEqual(cardFrame.minX - panelFrame.maxX - CGFloat(WebContentConstant.contentEdgeSpacing), 8, accuracy: 0.01)
        fixture.container.detachTranscriptDock()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        fixture.container.view.layoutSubtreeIfNeeded()
        let restoredPanelFrame = panel.convert(panel.bounds, to: fixture.container.view)
        XCTAssertEqual(fixture.container.view.bounds.maxX - restoredPanelFrame.maxX,
            CGFloat(WebContentConstant.contentEdgeSpacing), accuracy: 0.01)
    }

    func testAgentMaskAndLightRingFollowFullscreenCornersAndRestore() throws {
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        let fixture = try makeFixture()
        let tabId = try XCTUnwrap(fixture.state.focusingTab).guid
        let wasActive = AgentAnimationManager.shared.isActive(for: tabId)
        defer {
            AgentAnimationManager.shared.setActive(wasActive, for: tabId)
            UserDefaults.standard.set(previous, forKey: key)
        }
        AgentAnimationManager.shared.setActive(true, for: tabId)
        for (enabled, fullscreen, docked) in [(false, false, false), (true, false, false), (true, true, false), (true, true, true), (true, true, false), (false, true, false), (true, false, false)] {
            if docked {
                fixture.container.attachTranscriptDock(AgentTranscriptDockView(edge: .right, content: NSView()), edge: .right)
            } else {
                fixture.container.detachTranscriptDock()
            }
            UserDefaults.standard.set(enabled, forKey: key)
            fixture.state.isInFullScreenMode = fullscreen
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            fixture.container.view.layoutSubtreeIfNeeded()
            let overlay = try XCTUnwrap(descendantViews(fixture.container.view).compactMap { $0 as? EdgeFogOverlayView }.first)
            overlay.layoutSubtreeIfNeeded()
            let root = try XCTUnwrap(overlay.layer)
            // A transcript dock restores the framed window in fullscreen.
            // The page still fills that frame and shares its outer corner.
            let expectedRadius: CGFloat = enabled && fullscreen && !docked
                ? 0 : LiquidGlassCompatible.webContentContainerCornerRadius
            XCTAssertEqual(root.cornerRadius, expectedRadius)
            let glow = try XCTUnwrap(root.sublayers?.first { $0.borderWidth == 1 })
            let ringMask = try XCTUnwrap(root.sublayers?.compactMap(\.mask).first)
            if enabled && fullscreen && !docked {
                XCTAssertEqual(root.cornerRadius, 0)
                XCTAssertEqual(glow.cornerRadius, 0)
                XCTAssertEqual(ringMask.cornerRadius, 0)
            } else {
                XCTAssertGreaterThan(root.cornerRadius, 0)
                XCTAssertGreaterThan(glow.cornerRadius, 0)
                XCTAssertGreaterThan(ringMask.cornerRadius, 0)
            }
        }
    }

    func testVisibleSplitReplacementHintsFollowFullscreenCorners() throws {
        guard #available(macOS 26.0, *) else { return }
        let key = PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let fixture = try makeFixture()
        fixture.state.splits = [SplitGroup(id: "edge-hint-split", tabIds: [2400, 2401],
            layout: .vertical, fractions: [0.5, 0.5])]
        fixture.state.tabs.append(Tab(guid: 2402, url: "https://dragged.example/", isActive: false, index: 2))
        fixture.state.updateNormalTabs()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let dropContainer = fixture.container.splitTabDropContainer
        // Pane mode covers only the pane under the pointer: the left one here.
        fixture.container.view.layoutSubtreeIfNeeded()
        let window = try XCTUnwrap(dropContainer.window)
        let paneCenter = NSPoint(x: dropContainer.bounds.width * 0.25, y: dropContainer.bounds.midY)
        let pointer = window.convertPoint(toScreen: dropContainer.convert(paneCenter, to: nil))
        dropContainer.showSplitDropHints(draggedTabId: 2402, at: pointer)
        defer { dropContainer.hideSplitDropHints() }
        for (enabled, fullscreen, docked) in [(false, false, false), (true, false, false), (true, true, false), (true, true, true), (true, true, false), (false, true, false), (true, false, false)] {
            if docked {
                fixture.container.attachTranscriptDock(AgentTranscriptDockView(edge: .right, content: NSView()), edge: .right)
            } else {
                fixture.container.detachTranscriptDock()
            }
            UserDefaults.standard.set(enabled, forKey: key)
            fixture.state.isInFullScreenMode = fullscreen
            NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            fixture.container.view.layoutSubtreeIfNeeded()
            let cards = descendantViews(dropContainer).compactMap { $0 as? NSGlassEffectView }
                .filter { !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(cards.count, 1)
            for card in cards {
                let expected: CGFloat = enabled && fullscreen && !docked ? 0 : LiquidGlassCompatible.webContentInnerComponentsCornerRadius
                XCTAssertEqual(card.cornerRadius, expected)
                XCTAssertEqual(card.layer?.cornerRadius, expected)
            }
        }
    }

    private func descendantViews(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendantViews)
    }

    func testReconciliationDoesNotReadBackgroundNativeViewsWith200Tabs() throws {
        let fixture = try makeFixture()
        let backgroundPages = (2..<200).map { index in
            let wrapper = PageColorTestWebContentWrapper(urlString: "https://background.example/\(index)")
            fixture.state.tabs.append(Tab(guid: 2400 + index, url: wrapper.urlString,
                                          isActive: false, index: index, webContentView: wrapper))
            return wrapper
        }
        let backgroundChat = PageColorTestWebContentWrapper(urlString: "https://chat.example/")
        fixture.state.aiChatTabs["background"] = Tab(
            guid: 3000, url: backgroundChat.urlString, isActive: false, index: 0,
            webContentView: backgroundChat)
        fixture.state.updateNormalTabs()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(fixture.state.tabs.count, 200)
        let wrappers = backgroundPages + [backgroundChat]
        let reads = wrappers.map(\.nativeViewReadCount)
        let visibleReads = fixture.page.nativeViewReadCount
        let previousFrame = try XCTUnwrap(fixture.lastSent()).frame

        fixture.window.setContentSize(NSSize(width: 1300, height: 800))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(wrappers.map(\.nativeViewReadCount), reads)
        XCTAssertGreaterThan(fixture.page.nativeViewReadCount, visibleReads)
        XCTAssertNotEqual(try XCTUnwrap(fixture.lastSent()).frame, previousFrame,
                          "the visible page must still receive placement updates")
    }

    func testUnfocusedSplitPaneAndItsDevToolsReceivePlacementUpdates() throws {
        let fixture = try makeFixture()
        let partnerView = NSView(frame: fixture.webView.frame)
        let partner = PageColorTestWebContentWrapper(urlString: "https://partner.example/")
        partner.nativeView = partnerView
        let partnerTab = Tab(guid: 2401, url: partner.urlString, isActive: false, index: 1,
                             webContentView: partner)
        fixture.state.tabs[1] = partnerTab
        fixture.state.updateNormalTabs()
        fixture.state.splits = [SplitGroup(id: "hosting-split", tabIds: [2400, 2401],
                                           layout: .vertical, fractions: [0.5, 0.5])]
        waitUntil { partnerView.window != nil }
        XCTAssertTrue(partnerView.window === fixture.window)
        XCTAssertFalse(partnerTab.isActive)

        // The bridge supplies docked DevTools separately from the page wrapper.
        let devTools = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        partnerTab.devToolsView = devTools
        try XCTUnwrap(partnerView.superview).addSubview(devTools)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let previous = try XCTUnwrap(fixture.sends.last { $0.address === partner }).hosting
        XCTAssertNotNil(fixture.sends.last { $0.address === devTools })

        fixture.window.setContentSize(NSSize(width: 1300, height: 800))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let updated = try XCTUnwrap(fixture.sends.last { $0.address === partner }).hosting
        XCTAssertNotEqual(updated.frame, previous.frame)
        XCTAssertNotNil(fixture.lastSent(), "the focused pane must also remain hosted")
    }

    func testSplitPartnerRemainsACandidateUntilDissolvedHostIsRemoved() throws {
        let (fixture, controller, partner, partnerView) = try makeSplitFixture()
        let split = fixture.state.splits

        fixture.state.splits = []
        // The subscription mounts asynchronously; the old tree still needs placement.
        XCTAssertTrue(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertTrue(controller.contentSurfaceTabs.contains { $0 === partner })

        waitUntil { !partnerView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertFalse(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertFalse(controller.contentSurfaceTabs.contains { $0 === partner })

        fixture.state.splits = split
        waitUntil { partnerView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertTrue(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertTrue(controller.contentSurfaceTabs.contains { $0 === partner })
    }

    func testSplitPartnerRemainsACandidateUntilContentFullscreenUnmountsIt() throws {
        let (fixture, controller, partner, partnerView) = try makeSplitFixture()
        let tab = try XCTUnwrap(fixture.state.focusingTab)
        tab.isInContentFullscreen = true
        XCTAssertTrue(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertTrue(controller.contentSurfaceTabs.contains { $0 === partner })

        waitUntil { !partnerView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertFalse(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertFalse(controller.contentSurfaceTabs.contains { $0 === partner })

        tab.isInContentFullscreen = false
        waitUntil { partnerView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertTrue(partnerView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertTrue(controller.contentSurfaceTabs.contains { $0 === partner })
    }

    func testSplitCandidatesFollowReplacementAndSingleViewFallback() throws {
        let (fixture, controller, partner, partnerView) = try makeSplitFixture()
        let replacementView = NSView(frame: partnerView.frame)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://replacement.example/")
        wrapper.nativeView = replacementView
        let replacement = Tab(guid: 2402, url: wrapper.urlString, isActive: false,
                              index: 2, webContentView: wrapper)
        fixture.state.tabs.append(replacement)
        fixture.state.updateNormalTabs()
        fixture.state.splits = [SplitGroup(id: "replacement", tabIds: [2400, 2402],
                                           layout: .vertical, fractions: [0.5, 0.5])]
        waitUntil { replacementView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertTrue(replacementView.isDescendant(of: controller.hostViewForTesting))
        XCTAssertTrue(controller.contentSurfaceTabs.contains { $0 === replacement })
        XCTAssertFalse(controller.contentSurfaceTabs.contains { $0 === partner })

        // A pane without a native view must fall back to single content, clearing
        // the partner recorded by the previous successful mount.
        let unavailable = Tab(guid: 2403, url: "https://unavailable.example/",
                              isActive: false, index: 3)
        fixture.state.tabs.append(unavailable)
        fixture.state.updateNormalTabs()
        fixture.state.splits = [SplitGroup(id: "unavailable", tabIds: [2400, 2403],
                                           layout: .vertical, fractions: [0.5, 0.5])]
        waitUntil { fixture.webView.superview === controller.hostViewForTesting }
        XCTAssertTrue(fixture.webView.superview === controller.hostViewForTesting)
        XCTAssertFalse(controller.contentSurfaceTabs.contains { $0 === replacement })
        XCTAssertFalse(controller.contentSurfaceTabs.contains { $0 === unavailable })
    }

    private func makeSplitFixture() throws -> (Fixture, WebContentViewController, Tab, NSView) {
        let fixture = try makeFixture()
        let partnerView = NSView(frame: fixture.webView.frame)
        let wrapper = PageColorTestWebContentWrapper(urlString: "https://partner.example/")
        wrapper.nativeView = partnerView
        let partner = Tab(guid: 2401, url: wrapper.urlString, isActive: false, index: 1,
                          webContentView: wrapper)
        fixture.state.tabs[1] = partner
        fixture.state.updateNormalTabs()
        fixture.state.splits = [SplitGroup(id: "hosting-split", tabIds: [2400, 2401],
                                           layout: .vertical, fractions: [0.5, 0.5])]
        let controller = try XCTUnwrap(
            fixture.container.children.compactMap { $0 as? WebContentViewController }.first)
        waitUntil { partnerView.isDescendant(of: controller.hostViewForTesting) }
        XCTAssertTrue(partnerView.isDescendant(of: controller.hostViewForTesting))
        return (fixture, controller, partner, partnerView)
    }

    func testOnlyTheLentPageLeavesSurfacePlacementAndReturnsAtCurrentSize() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
        XCTAssertTrue(lease.matches(page))
        XCTAssertNil(host.beginRemotePresentation(of: page))
        XCTAssertFalse(host.isFrameSyncPaused)
        let count = fixture.sends.count
        let original = page.frame
        page.isHidden = true
        fixture.resizeWindow(to: NSSize(width: 1330, height: 820))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(fixture.toldPage(since: count).isEmpty)
        XCTAssertEqual(page.frame, original)
        XCTAssertFalse(fixture.hosting.pageClips().keys.contains(ObjectIdentifier(fixture.page)))

        XCTAssertTrue(lease.finish(restore: true) {
            page.removeFromSuperview()
            return true
        })
        XCTAssertTrue(page.superview === host)
        XCTAssertFalse(page.isHidden)
        XCTAssertEqual(page.frame, host.contentFrame)
        XCTAssertFalse(lease.matches(page))
        XCTAssertFalse(lease.finish(restore: true) { XCTFail("detach cannot repeat"); return true })
        waitUntil { !fixture.toldPage(since: count).isEmpty }
        XCTAssertFalse(fixture.toldPage(since: count).isEmpty)
    }

    func testFastReturnResendsPlacementEvenWithoutGeometryChange() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        let count = fixture.sends.count
        let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
        XCTAssertTrue(lease.finish(restore: true))
        waitUntil { !fixture.toldPage(since: count).isEmpty }
        XCTAssertFalse(fixture.toldPage(since: count).isEmpty)
    }

    func testRevocationClearsOnlyTheLentPagesHide() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
        page.isHidden = true
        page.removeFromSuperview()
        let native = NSView()
        native.isHidden = true
        host.addSubview(native)
        XCTAssertFalse(lease.finish(restore: false))
        XCTAssertNil(page.superview)
        XCTAssertTrue(native.superview === host && native.isHidden)
        native.removeFromSuperview()
        host.addSubview(page)
        XCTAssertFalse(page.isHidden)
    }

    func testInspectorClosesOnParkAndDisconnectAfterReleasingThePage() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        for connected in [true, false] {
            let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
            page.isHidden = true
            let inspector = InspectionTestPanel()
            inspector.isReleasedWhenClosed = false
            inspector.onClose = {
                XCTAssertFalse(WebContentHostView.isRemotelyPresented(page))
                XCTAssertFalse(page.isHidden)
            }
            XCTAssertTrue(WebContentHostView.trackRemoteInspector(inspector, for: page))
            XCTAssertEqual(lease.finish(restore: connected) { connected }, connected)
            XCTAssertFalse(lease.finish(restore: true))
            XCTAssertEqual(inspector.closeCount, 1)
            XCTAssertFalse(WebContentHostView.trackRemoteInspector(inspector, for: page))
        }
    }

    func testStaleReturnCannotReplaceANewlyMountedPage() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
        page.removeFromSuperview()
        let replacement = NSView()
        host.addSubview(replacement)
        host.layout()
        XCTAssertEqual(replacement.frame, host.contentFrame)
        XCTAssertFalse(lease.matches(page))
        XCTAssertFalse(lease.matches(replacement))
        var detached = false
        XCTAssertFalse(lease.finish(restore: true) { detached = true; return true })
        XCTAssertTrue(detached)
        XCTAssertNil(page.superview)
        XCTAssertTrue(replacement.superview === host)
    }

    func testAReparentedPageCannotIssueASecondLease() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let original = try XCTUnwrap(page.superview as? WebContentHostView)
        let lease = try XCTUnwrap(original.beginRemotePresentation(of: page))
        let replacement = WebContentHostView(frame: original.bounds)
        original.addSubview(replacement)
        replacement.addSubview(page)
        page.isHidden = true
        XCTAssertFalse(lease.matches(page))
        XCTAssertTrue(WebContentHostView.isRemotelyPresented(page))
        XCTAssertNil(replacement.beginRemotePresentation(of: page))
        XCTAssertFalse(lease.finish(restore: true))
        XCTAssertTrue(page.superview === replacement)
        XCTAssertTrue(page.isHidden)
        XCTAssertFalse(WebContentHostView.isRemotelyPresented(page))
    }

    func testLeaseRefusesAmbiguousHostsAndDoesNotUndoDevTools() throws {
        let fixture = try makeFixture()
        let page = fixture.webView
        let host = try XCTUnwrap(page.superview as? WebContentHostView)
        let sibling = NSView()
        host.addSubview(sibling)
        XCTAssertNil(host.beginRemotePresentation(of: page))
        sibling.removeFromSuperview()
        let lease = try XCTUnwrap(host.beginRemotePresentation(of: page))
        host.isFrameSyncPaused = true
        XCTAssertFalse(lease.matches(page))
        XCTAssertFalse(lease.finish(restore: true))
        XCTAssertTrue(host.isFrameSyncPaused)
        XCTAssertNil(host.beginRemotePresentation(of: page))
    }

    /// A page laid out wider than its host shows only the part inside it.
    func testAPageWiderThanItsHostIsClippedToTheHost() throws {
        let fixture = try makeFixture()
        let page = try XCTUnwrap(
            fixture.container.children.compactMap { $0 as? WebContentViewController }.first)
        try XCTUnwrap(page.hostViewForTesting as? WebContentHostView).isFrameSyncPaused = true

        fixture.webView.setFrameSize(NSSize(width: fixture.webView.frame.width + 200,
                                            height: fixture.webView.frame.height))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let sent = try XCTUnwrap(fixture.lastSent())
        let host = page.hostViewForTesting
        let inWindow = fixture.webView.convert(fixture.webView.bounds, to: nil)
        XCTAssertEqual(sent.frame, fixture.flipped(inWindow))
        XCTAssertEqual(sent.clip,
                       fixture.flipped(inWindow.intersection(host.convert(host.bounds, to: nil))))
        XCTAssertLessThan(sent.clip.width, sent.frame.width, "precondition: the page overruns its host")
    }

    /// The surface rounds the part of a page that shows, so a page that
    /// overruns its host keeps the corners its host shows there, as AppKit's
    /// rounded clip gives a page drawing itself.
    func testAPageWiderThanItsHostKeepsItsHostsCorners() throws {
        let fixture = try makeFixture()
        let settled = try XCTUnwrap(fixture.lastSent())
        XCTAssertGreaterThan(settled.bottomRight, 0, "precondition: the page's bottom right is rounded")
        let page = try XCTUnwrap(
            fixture.container.children.compactMap { $0 as? WebContentViewController }.first)
        try XCTUnwrap(page.hostViewForTesting as? WebContentHostView).isFrameSyncPaused = true

        fixture.webView.setFrameSize(NSSize(width: fixture.webView.frame.width + 200,
                                            height: fixture.webView.frame.height))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let sent = try XCTUnwrap(fixture.lastSent())
        XCTAssertLessThan(sent.clip.width, sent.frame.width, "precondition: the page overruns its host")
        XCTAssertEqual(sent.topLeft, settled.topLeft)
        XCTAssertEqual(sent.topRight, settled.topRight)
        XCTAssertEqual(sent.bottomRight, settled.bottomRight)
        XCTAssertEqual(sent.bottomLeft, settled.bottomLeft)
    }

    /// A framework without the rect and clip takes only the radii and the z
    /// order, so a move, which leaves those alone, sends it nothing.
    func testAFrameworkThatTakesNoPlacementIsNotToldAMove() throws {
        let fixture = try makeFixture()
        fixture.hosting.takesPlacement = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(fixture.lastSent()?.frame, .zero, "precondition: the page was told it has no rect")
        let rect = fixture.webView.convert(fixture.webView.bounds, to: nil)
        let sendCount = fixture.sends.count

        fixture.window.setContentSize(NSSize(width: 1300, height: 800))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertNotEqual(fixture.webView.convert(fixture.webView.bounds, to: nil), rect,
                          "precondition: the resize moved the page")
        XCTAssertEqual(fixture.sends.count, sendCount)
    }

    // MARK: - Surface view

    /// Until Chromium draws a layout the surface shows its last frame at its
    /// old size, so its view covers the page panel alone and clips to it: a
    /// frame from a larger window must not run over the panel's margins.
    func testTheSurfaceViewCoversThePagePanelAndClipsToIt() throws {
        let fixture = try makeFixture()

        XCTAssertNotEqual(try fixture.pagePanelRect(),
                          fixture.container.view.convert(fixture.container.view.bounds, to: nil),
                          "precondition: the page panel has margins")
        XCTAssertEqual(fixture.surfaceRect(), try fixture.pagePanelRect())
        XCTAssertTrue(fixture.surfaceView.clipsToBounds)

        fixture.window.setContentSize(NSSize(width: 900, height: 600))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(fixture.surfaceRect(), try fixture.pagePanelRect())
    }

    /// A late frame from a differently shaped page area would fill the
    /// card's corners square until Chromium draws its own rounded one, as
    /// when the sidebar is pinned or unpinned, so the clip follows the card's
    /// corners too.
    func testTheSurfaceViewClipsToTheCardsRoundedCorners() throws {
        let fixture = try makeFixture()
        let layer = try XCTUnwrap(fixture.surfaceView.layer)

        XCTAssertTrue(layer.masksToBounds)
        XCTAssertEqual(layer.cornerRadius, WebContentLayout(browserState: fixture.container.browserState).containerCornerRadius)
        XCTAssertGreaterThan(layer.cornerRadius, 0, "precondition: the card has rounded corners")
        XCTAssertEqual(layer.cornerCurve, .circular)
    }

    /// Lent to content fullscreen the view fills the screen, where the
    /// card's rounded corners would show the Space's backdrop.
    func testTheSurfaceViewIsSquareWhileLentToContentFullscreen() throws {
        let fixture = try makeFixture()
        let layer = try XCTUnwrap(fixture.surfaceView.layer)
        let cardRadius = layer.cornerRadius
        XCTAssertGreaterThan(cardRadius, 0, "precondition: the card has rounded corners")

        let overlay = NSView(frame: fixture.container.view.bounds)
        fixture.container.view.addSubview(overlay)
        fixture.container.lendContentSurface(to: overlay)
        XCTAssertEqual(layer.cornerRadius, 0)

        fixture.container.reclaimContentSurface()
        XCTAssertEqual(layer.cornerRadius, cardRadius)
    }

    func testTheSurfaceViewCoversThePagePanelAgainAfterASidePanelSlide() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.05
        let fixture = try makeFixture()

        fixture.slideInSidePanel()
        XCTAssertTrue(fixture.hosting.isHeld, "precondition: the slide holds")
        waitUntil { !fixture.hosting.isHeld }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(fixture.surfaceRect(), try fixture.pagePanelRect())
    }

    // MARK: - Extension side panel slide

    /// The extension side panel slides in by a Core Animation group, which
    /// puts the views around the page at their end frame at once while the
    /// page follows its card on every frame. The surface's view keeps its
    /// frame, and the page is told each frame what shows, rounded, not the
    /// part the end frame leaves.
    func testASidePanelSlideInTellsThePageWhatShowsOnEveryFrame() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.5
        let fixture = try makeFixture()
        let surfaceFrame = fixture.surfaceView.frame
        let sendCount = fixture.sends.count

        // Through the model, which separates the page card as on device.
        fixture.state.updateExtensionSidePanel(fixture.sidePanelState)
        XCTAssertTrue(fixture.hosting.isHeld, "precondition: the slide holds")
        var surfaceMoved = false
        waitUntil({ !fixture.hosting.isHeld }) {
            surfaceMoved = surfaceMoved || fixture.surfaceView.frame != surfaceFrame
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(fixture.hosting.isHeld, "the slide never ended")
        XCTAssertFalse(surfaceMoved, "the surface's view moved during the slide")
        let told = fixture.toldPage(since: sendCount)
        let widths = told.map(\.clip.width)
        let settled = try XCTUnwrap(told.last)
        XCTAssertGreaterThan(Set(widths).count, 3, "the page was not told the slide: \(widths)")
        XCTAssertGreaterThan(widths.max() ?? 0, settled.clip.width + 100,
                             "the page was cut to its end frame: \(widths)")
        assertWholeAndRounded(told)
    }

    /// Sliding out, the page grows with its card on every frame and keeps
    /// its bottom right corner rounded.
    func testASidePanelSlideOutTellsThePageWhatShowsOnEveryFrame() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.05
        let fixture = try makeFixture()
        // Through the model, which separates the page card as on device.
        fixture.state.updateExtensionSidePanel(fixture.sidePanelState)
        waitUntil { !fixture.hosting.isHeld }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let sendCount = fixture.sends.count

        WebContentContainerViewController.panelSlideDurationForTesting = 0.5
        fixture.state.updateExtensionSidePanel(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))

        let told = fixture.toldPage(since: sendCount)
        let widths = told.map(\.clip.width)
        XCTAssertGreaterThan(Set(widths).count, 3, "the page was not told the slide: \(widths)")
        XCTAssertGreaterThan(widths.last ?? 0, (widths.first ?? 0) + 100, "the page did not grow")
        assertWholeAndRounded(told)
    }

    /// A web view that leaves the window and comes back is told again, even
    /// what it was told before: the surface attaches it again square and on
    /// top.
    func testAWebViewMountedAgainIsToldAgain() throws {
        let fixture = try makeFixture()
        let told = try XCTUnwrap(fixture.lastSent())
        let tab = try XCTUnwrap(fixture.state.focusingTab)
        fixture.state.focusingTab = fixture.otherTab
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(fixture.webView.window, "precondition: the page left the window")
        let sendCount = fixture.sends.count

        fixture.state.focusingTab = tab
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertNotNil(fixture.webView.window, "precondition: the page is back")
        XCTAssertEqual(fixture.toldPage(since: sendCount).last, told)
    }

    /// A web view moved to another host between two passes is told again,
    /// even when it ends up where it was: on joining the window its views
    /// report their bounds at that moment, before the new host is laid out,
    /// and the surface places the page there. The shared AI Chat panel moves
    /// this way between the two panes of a split.
    func testAWebViewMovedToAnotherHostWithinATurnIsToldAgain() throws {
        let fixture = try makeFixture()
        let told = try XCTUnwrap(fixture.lastSent())
        let oldHost = try XCTUnwrap(fixture.webView.superview)
        let rectInWindow = fixture.webView.convert(fixture.webView.bounds, to: nil)
        let sendCount = fixture.sends.count

        let newHost = NSView(frame: oldHost.bounds)
        fixture.webView.removeFromSuperview()
        oldHost.addSubview(newHost)
        newHost.addSubview(fixture.webView)
        fixture.webView.translatesAutoresizingMaskIntoConstraints = true
        fixture.webView.frame = newHost.convert(rectInWindow, from: nil)
        XCTAssertEqual(fixture.webView.convert(fixture.webView.bounds, to: nil), rectInWindow,
                       "precondition: the page ends up where it was")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(fixture.toldPage(since: sendCount).last, told)
    }

    func testTheSlideEndReleasesTheHold() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.05
        let fixture = try makeFixture()
        let sendCount = fixture.sends.count

        fixture.slideInSidePanel()
        XCTAssertTrue(fixture.hosting.isHeld, "precondition: the slide holds")
        let deadline = Date().addingTimeInterval(2)
        while fixture.hosting.isHeld, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(fixture.hosting.isHeld)
        XCTAssertFalse(fixture.surfaceView.translatesAutoresizingMaskIntoConstraints)
        XCTAssertGreaterThan(fixture.sends.count, sendCount, "the settled page was not told")
    }

    func testATabSwitchReleasesTheHold() throws {
        try assertCuttingTheSlideShortReleasesTheHold { $0.state.focusingTab = $0.otherTab }
    }

    func testClosingTheCurrentTabReleasesTheHold() throws {
        try assertCuttingTheSlideShortReleasesTheHold { fixture in
            fixture.state.tabs = [fixture.otherTab]
            fixture.state.updateNormalTabs()
        }
    }

    func testClosingTheSidePanelReleasesTheHold() throws {
        try assertCuttingTheSlideShortReleasesTheHold { $0.container.detachExtensionSidePanel() }
    }

    func testContentFullscreenReleasesTheHold() throws {
        try assertCuttingTheSlideShortReleasesTheHold { fixture in
            let overlay = NSView(frame: fixture.container.view.bounds)
            fixture.container.view.addSubview(overlay)
            fixture.container.lendContentSurface(to: overlay)
        }
    }

    // MARK: - Page / AI Chat split across a cut-short slide

    /// The split follows its host by autoresizing, which a slide animates.
    /// Closing the panel mid-slide resizes the host again: the split must
    /// go back with it, never wider than its card, and end at its width.
    func testClosingTheSidePanelMidSlideLeavesTheSplitAtItsHostWidth() throws {
        try assertClosingTheSlideShortKeepsTheSplitInItsHost(after: 0.1)
    }

    /// The same before the slide's first frame, while the split still has
    /// its host's old width but is on its way to the narrowed one.
    func testClosingTheSidePanelBeforeItsSlideStartsLeavesTheSplitAtItsHostWidth() throws {
        try assertClosingTheSlideShortKeepsTheSplitInItsHost(after: 0)
    }

    /// Reopening the panel while it slides out: the split narrows with its
    /// host, never narrower than its card, and ends at its width.
    func testReopeningTheSidePanelMidSlideOutLeavesTheSplitAtItsHostWidth() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.05
        let fixture = try makeFixture()
        let (split, superview) = try fixture.contentSplit()
        fixture.slideInSidePanel()
        waitUntil { !fixture.hosting.isHeld }
        WebContentContainerViewController.panelSlideDurationForTesting = 60
        fixture.container.detachExtensionSidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertLessThan(split.frame.width, superview.bounds.width - 100,
                          "precondition: the slide-out is still running")

        WebContentContainerViewController.panelSlideDurationForTesting = 0.2
        fixture.slideInSidePanel()
        var narrowest = CGFloat.infinity
        waitUntil({ !fixture.hosting.isHeld }) {
            narrowest = min(narrowest, split.frame.width - superview.bounds.width)
        }

        XCTAssertFalse(fixture.hosting.isHeld, "the slide-in never ended")
        XCTAssertGreaterThanOrEqual(narrowest, -0.5, "the split went narrower than its card")
        XCTAssertEqual(split.frame.width, superview.bounds.width, accuracy: 0.5)
    }

    /// A window resize mid-slide, outside the slide's group, is put right
    /// when the slide ends.
    func testResizingTheWindowMidSlideLeavesTheSplitAtItsHostWidth() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.5
        let fixture = try makeFixture()
        let (split, superview) = try fixture.contentSplit()
        fixture.slideInSidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(fixture.hosting.isHeld, "precondition: the slide is still running")

        fixture.window.setContentSize(NSSize(width: 1300, height: 800))
        waitUntil { !fixture.hosting.isHeld }

        XCTAssertFalse(fixture.hosting.isHeld, "the slide never ended")
        XCTAssertEqual(split.frame.width, superview.bounds.width, accuracy: 0.5)
    }

    /// Another tab's slide never moves this tab's split, so it must not
    /// cancel the alignment this tab's own slide owes it: a window resize
    /// mid-slide, then a switch to the other tab and a panel close there,
    /// all before the slide ends.
    func testAnotherTabsSlideLeavesTheFirstTabsSplitAtItsHostWidth() throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 0.5
        let fixture = try makeFixture()
        let tab = try XCTUnwrap(fixture.state.focusingTab)
        let (split, superview) = try fixture.contentSplit()
        fixture.slideInSidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        fixture.window.setContentSize(NSSize(width: 1300, height: 800))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        fixture.state.focusingTab = fixture.otherTab
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(split.window, "precondition: the first tab is unmounted")
        XCTAssertNotNil(fixture.container.extensionSidePanelViewForTesting,
                        "precondition: the panel is still open")
        // The slide's completion puts the split on its superview, so a split
        // still off it means that slide has not ended.
        XCTAssertGreaterThan(abs(split.frame.width - superview.bounds.width), 1,
                             "precondition: the first tab's slide is still running")
        WebContentContainerViewController.panelSlideDurationForTesting = 0.2
        fixture.container.detachExtensionSidePanel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        fixture.state.focusingTab = tab
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(split.frame.width, superview.bounds.width, accuracy: 0.5)
    }

    // MARK: - Helpers

    /// Closes the panel `delay` into a slide long enough that only the
    /// close ends it, and follows the slide-out to its end.
    private func assertClosingTheSlideShortKeepsTheSplitInItsHost(
        after delay: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 60
        let fixture = try makeFixture()
        let (split, superview) = try fixture.contentSplit()
        fixture.slideInSidePanel()
        let panel = try XCTUnwrap(fixture.container.extensionSidePanelViewForTesting,
                                  file: file, line: line)
        if delay > 0 {
            RunLoop.main.run(until: Date().addingTimeInterval(delay))
        }

        WebContentContainerViewController.panelSlideDurationForTesting = 0.2
        fixture.container.detachExtensionSidePanel()
        var widest = -CGFloat.infinity
        waitUntil({ panel.superview == nil }) {
            widest = max(widest, split.frame.width - superview.bounds.width)
        }

        XCTAssertNil(panel.superview, "the slide-out never ended", file: file, line: line)
        XCTAssertLessThanOrEqual(widest, 0.5, "the split went wider than its card",
                                 file: file, line: line)
        XCTAssertEqual(split.frame.width, superview.bounds.width, accuracy: 0.5,
                       file: file, line: line)
    }

    /// Every send shows the whole page, which follows its card, never cut to
    /// a container's end frame nor past the card; its bottom corners are the
    /// card's, or the frame's while the card still fills it.
    private func assertWholeAndRounded(_ told: [ContentSurfaceHosting.Hosting],
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        let radii: Set<CGFloat> = [LiquidGlassCompatible.webContentInnerComponentsCornerRadius,
                                   LiquidGlassCompatible.webContentContainerCornerRadius]
        for hosting in told {
            // Within a point: on the slide's first frame the frame's layer
            // starts moving before the split does, as AppKit's own clip shows.
            let edges = [hosting.clip.minX - hosting.frame.minX, hosting.clip.maxX - hosting.frame.maxX,
                         hosting.clip.minY - hosting.frame.minY, hosting.clip.maxY - hosting.frame.maxY]
            XCTAssertTrue(edges.allSatisfy { abs($0) < 1 },
                          "clip \(hosting.clip) of page \(hosting.frame)", file: file, line: line)
            XCTAssertTrue(radii.contains(hosting.bottomLeft) && radii.contains(hosting.bottomRight),
                          "bottom radii \(hosting.bottomLeft) / \(hosting.bottomRight)",
                          file: file, line: line)
        }
    }

    // MARK: - Full screen transitions

    /// AppKit snapshots the window for its full screen animation in the pass
    /// that resizes it, before the run loop turns and before Chromium draws
    /// the page at its new size: the surface is masked to the page's new card
    /// by then, so its old, larger frame shows nowhere past the card.
    func testAsTheWindowStartsOutOfFullScreenThePageIsMasked() throws {
        let fixture = try makeFixture()
        XCTAssertNil(fixture.surfaceMask(), "precondition: no mask outside a transition")
        let drawn = fixture.fromWindowTop(fixture.webView)

        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 900, height: 600))

        let mask = try XCTUnwrap(fixture.surfaceMask(), "the page is not masked before the run loop turns")
        let card = fixture.fromWindowTop(fixture.webView)
        XCTAssertGreaterThan(drawn.width, card.width, "precondition: the card shrank")
        assertRect(mask.boundingBoxOfPath, equals: fixture.inSurface(fromWindowTop: card.intersection(drawn)))
    }

    /// The page's old frame, smaller than its new card, shows where it
    /// lies; the rest of the card is left to the backdrop.
    func testAsTheWindowStartsIntoFullScreenThePageIsMaskedToItsOldFrame() throws {
        let fixture = try makeFixture()
        let drawn = fixture.fromWindowTop(fixture.webView)

        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 1400, height: 900))

        let mask = try XCTUnwrap(fixture.surfaceMask(), "the page is not masked before the run loop turns")
        let card = fixture.fromWindowTop(fixture.webView)
        XCTAssertGreaterThan(card.width, drawn.width, "precondition: the card grew")
        assertRect(mask.boundingBoxOfPath, equals: fixture.inSurface(fromWindowTop: card.intersection(drawn)))
    }

    /// The mask rounds the corners the surface rounds.
    func testTheMaskKeepsThePageCorners() throws {
        let fixture = try makeFixture()
        let corners = try XCTUnwrap(fixture.lastSent())
        XCTAssertGreaterThan(corners.bottomRight, 0, "precondition: the page's bottom right is rounded")

        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 900, height: 600))

        let mask = try XCTUnwrap(fixture.surfaceMask())
        let page = fixture.rectInSurface(of: fixture.webView)
        let bottom = fixture.surfaceView.isFlipped ? page.maxY - 1 : page.minY + 1
        XCTAssertFalse(mask.contains(CGPoint(x: page.maxX - 1, y: bottom)), "the bottom right corner is square")
        XCTAssertTrue(mask.contains(CGPoint(x: page.midX, y: page.midY)))
    }

    /// Each pane of a split shows only where its own old frame lies. The
    /// left page's old frame runs on into the right pane's new card, which
    /// leaves that part to the backdrop rather than show the left page.
    func testEachPaneOfASplitShowsOnlyItsOwnOldFrame() throws {
        let (fixture, _, _, partnerView) = try makeSplitFixture()
        fixture.window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let drawnRight = fixture.fromWindowTop(partnerView)

        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 900, height: 600))

        let mask = try XCTUnwrap(fixture.surfaceMask())
        let left = fixture.rectInSurface(of: fixture.webView)
        XCTAssertTrue(mask.contains(CGPoint(x: left.midX, y: left.midY)), "the left pane is masked away")
        let right = fixture.fromWindowTop(partnerView)
        XCTAssertGreaterThan(drawnRight.minX, right.minX, "precondition: the right pane moved left")
        let y = right.intersection(drawnRight).midY
        let underLeftPage = NSRect(x: (right.minX + drawnRight.minX) / 2, y: y, width: 0, height: 0)
        let underRightPage = NSRect(x: (drawnRight.minX + right.maxX) / 2, y: y, width: 0, height: 0)
        XCTAssertFalse(mask.contains(fixture.inSurface(fromWindowTop: underLeftPage).origin),
                       "the right pane shows the left page's old frame")
        XCTAssertTrue(mask.contains(fixture.inSurface(fromWindowTop: underRightPage).origin),
                      "the right pane hides its own old frame")
    }

    /// Once the animation ends the live window, laid out anew, shows.
    func testTheMaskGoesOnceTheWindowIsOutOfFullScreen() throws {
        let fixture = try makeFixture()
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 900, height: 600))
        XCTAssertNotNil(fixture.surfaceMask(), "precondition: the page is masked")

        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: fixture.window)

        XCTAssertNil(fixture.surfaceMask())
    }

    func testTheMaskGoesOnceTheWindowIsInFullScreen() throws {
        let fixture = try makeFixture()
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: fixture.window)
        fixture.resizeWindow(to: NSSize(width: 1400, height: 900))
        XCTAssertNotNil(fixture.surfaceMask(), "precondition: the page is masked")

        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: fixture.window)

        XCTAssertNil(fixture.surfaceMask())
    }

    /// A transition AppKit fails posts no did-notification.
    func testTheMaskGoesOnItsOwnWhenTheTransitionNeverEnds() throws {
        WebContentContainerViewController.fullScreenTransitionMaskTimeoutForTesting = 0.1
        defer { WebContentContainerViewController.fullScreenTransitionMaskTimeoutForTesting = nil }
        let fixture = try makeFixture()
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: fixture.window)
        XCTAssertNotNil(fixture.surfaceMask(), "precondition: the page is masked")

        waitUntil { fixture.surfaceMask() == nil }

        XCTAssertNil(fixture.surfaceMask())
    }

    /// A resize outside a full screen transition, and another window's
    /// transition, leave the surface whole.
    func testOnlyThisWindowsFullScreenTransitionMasksThePages() throws {
        let fixture = try makeFixture()
        fixture.resizeWindow(to: NSSize(width: 900, height: 600))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(fixture.surfaceMask(), "a plain resize masks the pages")

        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                             styleMask: [.titled], backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        windows.append(other)
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: other)
        fixture.resizeWindow(to: NSSize(width: 1000, height: 700))
        XCTAssertNil(fixture.surfaceMask(), "another window's transition masks the pages")
    }

    /// Its top is `minY` in a flipped view and `maxY` otherwise.
    func testARoundedPathRoundsItsOnScreenCorners() {
        var corners = ContentSurfaceHosting.Hosting()
        corners.bottomRight = 20
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)

        let flipped = ContentSurfaceHosting.roundedPath(rect, corners: corners, flipped: true)
        XCTAssertFalse(flipped.contains(CGPoint(x: 99, y: 99)), "the bottom right of a flipped rect is cut")
        XCTAssertTrue(flipped.contains(CGPoint(x: 99, y: 1)))

        let unflipped = ContentSurfaceHosting.roundedPath(rect, corners: corners, flipped: false)
        XCTAssertFalse(unflipped.contains(CGPoint(x: 99, y: 1)), "the bottom right of an unflipped rect is cut")
        XCTAssertTrue(unflipped.contains(CGPoint(x: 99, y: 99)))
    }

    private func assertRect(_ rect: CGRect, equals expected: CGRect,
                            file: StaticString = #filePath, line: UInt = #line) {
        for (value, wanted) in [(rect.minX, expected.minX), (rect.minY, expected.minY),
                                (rect.width, expected.width), (rect.height, expected.height)] {
            XCTAssertEqual(value, wanted, accuracy: 0.5, "\(rect) is not \(expected)", file: file, line: line)
        }
    }

    /// Runs the main run loop until `done` or two seconds pass, calling
    /// `sample` on every turn.
    private func waitUntil(_ done: () -> Bool, sampling sample: () -> Void = {}) {
        let deadline = Date().addingTimeInterval(2)
        while !done(), Date() < deadline {
            sample()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }

    /// The slide is long enough that only `interrupt` can end it.
    private func assertCuttingTheSlideShortReleasesTheHold(
        _ interrupt: (Fixture) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        WebContentContainerViewController.panelSlideDurationForTesting = 60
        let fixture = try makeFixture()
        fixture.slideInSidePanel()
        XCTAssertTrue(fixture.hosting.isHeld, "precondition: the slide holds", file: file, line: line)

        interrupt(fixture)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(fixture.hosting.isHeld, file: file, line: line)
        XCTAssertFalse(fixture.surfaceView.translatesAutoresizingMaskIntoConstraints,
                       "the surface's view is not back on its constraints", file: file, line: line)
    }

    @MainActor
    private final class Fixture {
        let state: BrowserState
        let container: WebContentContainerViewController
        let window: NSWindow
        let page: PageColorTestWebContentWrapper
        /// Held here: a wrapper's `nativeView` is weak.
        let webView: NSView
        /// A second tab, not shown.
        let otherTab: Tab
        let surfaceView: NSView
        let hosting: ContentSurfaceHosting
        private let sidePanel = PageColorTestWebContentWrapper(urlString: "chrome-extension://panel/")
        private let sidePanelView = NSView()
        var sends: [(address: NSObject, hosting: ContentSurfaceHosting.Hosting)] = []

        init(state: BrowserState, container: WebContentContainerViewController, window: NSWindow,
             page: PageColorTestWebContentWrapper, webView: NSView, otherTab: Tab,
             surfaceView: NSView, hosting: ContentSurfaceHosting) {
            self.state = state
            self.container = container
            self.window = window
            self.page = page
            self.webView = webView
            self.otherTab = otherTab
            self.surfaceView = surfaceView
            self.hosting = hosting
            sidePanel.nativeView = sidePanelView
        }

        /// The surface's mask: the cards, while the window moves into or
        /// out of full screen.
        func surfaceMask() -> CGPath? {
            (surfaceView.layer?.mask as? CAShapeLayer)?.path
        }

        /// `view`'s bounds in the surface's view.
        func rectInSurface(of view: NSView) -> NSRect {
            surfaceView.convert(view.convert(view.bounds, to: nil), from: nil)
        }

        /// `view`'s bounds in the window measured from its top left, where
        /// the surface keeps drawing its last frame until Chromium draws
        /// again.
        func fromWindowTop(_ view: NSView) -> NSRect {
            let rect = view.convert(view.bounds, to: nil)
            return NSRect(x: rect.minX, y: window.frame.height - rect.maxY,
                          width: rect.width, height: rect.height)
        }

        /// `rect`, in the window measured from its top left, in the surface's
        /// view.
        func inSurface(fromWindowTop rect: NSRect) -> NSRect {
            let inWindow = NSRect(x: rect.minX, y: window.frame.height - rect.maxY,
                                  width: rect.width, height: rect.height)
            return surfaceView.convert(inWindow, from: nil)
        }

        /// Resizes the window and lays it out, as AppKit does before it
        /// snapshots the window for a full screen animation.
        func resizeWindow(to size: NSSize) {
            window.setContentSize(size)
            window.layoutIfNeeded()
        }

        func lastSent() -> ContentSurfaceHosting.Hosting? {
            sends.last { $0.address === page }?.hosting
        }

        /// What the page was told after the first `count` sends.
        func toldPage(since count: Int) -> [ContentSurfaceHosting.Hosting] {
            sends.dropFirst(count).filter { $0.address === page }.map(\.hosting)
        }

        /// `rect`, in window coordinates, with its origin at the window's top left.
        func flipped(_ rect: NSRect) -> NSRect {
            NSRect(x: rect.minX, y: window.frame.height - rect.maxY,
                   width: rect.width, height: rect.height)
        }

        var sidePanelState: BrowserState.ExtensionSidePanelState {
            BrowserState.ExtensionSidePanelState(
                extensionId: "test-extension", displayName: "Test Extension", iconPNG: nil,
                wrapper: sidePanel)
        }

        /// Opens an extension side panel, which slides in, the window being on screen.
        func slideInSidePanel() {
            container.attachExtensionSidePanel(sidePanelState)
        }

        func surfaceRect() -> NSRect {
            surfaceView.convert(surfaceView.bounds, to: nil)
        }

        func pagePanelRect() throws -> NSRect {
            let page = try XCTUnwrap(
                container.children.compactMap { $0 as? WebContentViewController }.first)
            return page.pageCardView.convert(page.pageCardView.bounds, to: nil)
        }

        /// The page / AI Chat split and the view it fills.
        func contentSplit() throws -> (split: NSSplitView, superview: NSView) {
            let page = try XCTUnwrap(
                container.children.compactMap { $0 as? WebContentViewController }.first)
            let split = page.contentSplitViewForTesting
            return (split, try XCTUnwrap(split.superview))
        }
    }

    /// One tab, mounted in a visible window over a content surface, with
    /// every send recorded.
    private func makeFixture() throws -> Fixture {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let store = LocalStore(account: Account(userID: UUID().uuidString),
                               storeDirectoryURL: directory)
        let state = BrowserState(windowId: 24, localStore: store, profileId: "Default")

        let webView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let page = PageColorTestWebContentWrapper(urlString: "https://page.example/")
        page.nativeView = webView
        let tab = Tab(guid: 2400, url: page.urlString, isActive: true, index: 0, webContentView: page)
        let otherTab = Tab(guid: 2401, url: "https://other.example/", isActive: false, index: 1)
        state.tabs = [tab, otherTab]
        state.updateNormalTabs()
        state.focusingTab = tab

        let container = WebContentContainerViewController(state: state)
        container.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .resizable],
                              backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        window.contentViewController = container
        window.orderFront(nil)
        container.mountActiveTabForRestore()
        let deadline = Date().addingTimeInterval(2)
        while webView.window == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        _ = try XCTUnwrap(webView.window, "the page was never mounted")

        let surfaceView = NSView()
        state.adoptContentSurface(surfaceView)
        let hosting = try XCTUnwrap(container.contentSurfaceHostingForTesting)
        let fixture = Fixture(state: state, container: container, window: window, page: page,
                              webView: webView, otherTab: otherTab, surfaceView: surfaceView,
                              hosting: hosting)
        hosting.sendForTesting = { [weak fixture] in fixture?.sends.append(($0, $1)) }
        // Whatever framework the host links.
        hosting.takesPlacement = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return fixture
    }
}

@MainActor
private final class InspectionTestPanel: NSPanel {
    var onClose: (() -> Void)?
    private(set) var closeCount = 0

    override func close() {
        closeCount += 1
        onClose?()
        super.close()
    }
}
