// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

@MainActor
final class TinkerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUpWithError() throws {
        suiteName = "tinker-tests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func layout(_ mode: LayoutMode, fullScreen: Bool = false, docked: Bool = false) -> WebContentLayout {
        var layout = WebContentLayout(isFullScreen: fullScreen, isTranscriptDocked: docked, defaults: defaults)
        layout.layoutMode = mode
        return layout
    }

    private func setEdgeToEdge(_ enabled: Bool) {
        defaults.set(enabled, forKey: PhiPreferences.GeneralSettings.edgeToEdgeWebContent.rawValue)
    }

    // MARK: Stored values

    func testNothingIsStoredByDefault() {
        XCTAssertNil(Tinker.pageMargin(from: defaults))
        XCTAssertNil(Tinker.pageCornerRadius(from: defaults))
        XCTAssertNil(Tinker.sidebarTextSize(from: defaults))
        XCTAssertNil(Tinker.addressBarTextSize(from: defaults))
        XCTAssertNil(Tinker.omniboxTextSize(from: defaults))
        XCTAssertFalse(Tinker.fullScreenWithoutMargin(from: defaults))
        XCTAssertFalse(Tinker.compactTabStrip(from: defaults))
        XCTAssertEqual(Tinker.pinnedTabGridStyle(from: defaults), .standard)
        XCTAssertEqual(Tinker.headerArrangement(in: .balanced, from: defaults), .standard(in: .balanced))
        XCTAssertEqual(Tinker.headerArrangement(in: .comfortable, from: defaults), HeaderArrangement(hidden: [.archive]))
        XCTAssertEqual(Tinker.headerArrangement(in: .performance, from: defaults), HeaderArrangement())
        XCTAssertEqual(Tinker.summary(from: defaults), "")
    }

    func testOutOfRangeValuesAreClamped() {
        Tinker.set(99, for: .pageMargin, in: defaults)
        Tinker.set(-4, for: .pageCornerRadius, in: defaults)
        Tinker.set(40, for: .sidebarTextSize, in: defaults)
        Tinker.set(1, for: .pinnedTabColumns, in: defaults)
        XCTAssertEqual(Tinker.pageMargin(from: defaults), 16)
        XCTAssertEqual(Tinker.pageCornerRadius(from: defaults), 0)
        XCTAssertEqual(Tinker.sidebarTextSize(from: defaults)?.titleSize, 20)
        XCTAssertEqual(Tinker.pinnedTabGridStyle(from: defaults).columns, 3)
    }

    func testResetAllClearsOnlyTinkerValues() {
        setEdgeToEdge(true)
        Tinker.set(4, for: .pageMargin, in: defaults)
        Tinker.set(HeaderButtons([.back, .chat]).rawValue, for: .hiddenBalancedHeaderItems, in: defaults)
        XCTAssertEqual(Tinker.summary(from: defaults), "pageMargin=4, hiddenBalancedHeaderItems=back+chat")
        Tinker.set(HeaderButtons().rawValue, for: .hiddenBalancedHeaderItems, in: defaults)
        Tinker.set("chat,back", for: .balancedHeaderOrder, in: defaults)
        XCTAssertEqual(Tinker.summary(from: defaults), "pageMargin=4, hiddenBalancedHeaderItems=none, balancedHeaderOrder="
            + "chat+back")

        Tinker.resetAll(in: defaults)

        XCTAssertEqual(Tinker.summary(from: defaults), "")
        XCTAssertTrue(PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue(from: defaults))
    }

    func testASeeThroughBackdropFillsItsHostAndTakesTheFillBack() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        let content = try XCTUnwrap(window.contentView)
        let host = NSView(frame: content.bounds)
        let backdrop = ColoredVisualEffectView(frame: NSRect(x: 100, y: 0, width: 300, height: 300))
        backdrop.setStaticFill(.red, paletteColors: [NSColor.red.withAlphaComponent(0.8)])
        content.addSubview(host)
        content.addSubview(backdrop)
        let subviews = backdrop.subviews

        backdrop.seeThrough(fillingInstead: host, opacity: 0.3)
        XCTAssertNotNil(backdrop.maskImage, "the material is hidden")
        XCTAssertEqual(host.subviews.map(\.frame), [host.bounds])
        XCTAssertEqual(try XCTUnwrap(backdrop.presentedFillColor).alpha, 0.3, accuracy: 0.001)
        backdrop.seeThrough(fillingInstead: host)
        XCTAssertEqual(try XCTUnwrap(backdrop.presentedFillColor).alpha, 0.8, accuracy: 0.001, "the theme's own")
        backdrop.removeFromSuperview()
        content.addSubview(backdrop)
        XCTAssertEqual(host.subviews.count, 1, "moving the backdrop leaves its fill there")

        backdrop.endSeeThrough()
        XCTAssertNil(backdrop.maskImage)
        XCTAssertTrue(host.subviews.isEmpty)
        XCTAssertEqual(backdrop.subviews, subviews)
        XCTAssertEqual(try XCTUnwrap(backdrop.presentedFillColor).alpha, 0.8, accuracy: 0.001)
    }

    func testThePanelScrollsWhereItDoesNotFit() throws {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 800)
        XCTAssertEqual(TinkerPanelPresenter.fitting(NSRect(x: 900, y: -120, width: 460, height: 896), in: screen),
                       NSRect(x: 900, y: 0, width: 460, height: 776))
        let fits = NSRect(x: 900, y: 100, width: 460, height: 500)
        XCTAssertEqual(TinkerPanelPresenter.fitting(fits, in: screen), fits)

        let panel = TinkerPanelPresenter.shared.makePanel()
        panel.alphaValue = 0
        panel.orderFront(nil)
        defer { panel.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let full = panel.frame.size
        XCTAssertEqual(full.width, 460)
        XCTAssertGreaterThan(full.height, 700, "opens showing everything")
        panel.setContentSize(NSSize(width: 600, height: full.height + 300))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(panel.frame.size, full, "no wider, and no taller than its content")
        panel.setContentSize(NSSize(width: 460, height: 420))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(panel.frame.height, 420)
    }

    func testWindowGlass() {
        Tinker.set(30, for: .glassWindowThemeOpacity, in: defaults)
        Tinker.set("regular", for: .glassWindowStyle, in: defaults)
        XCTAssertNil(Tinker.windowGlass(from: defaults), "only with the switch on")
        Tinker.set(true, for: .glassWindow, in: defaults)
        XCTAssertEqual(Tinker.windowGlass(from: defaults), .init(style: .regular, themeOpacity: 0.3))
        Tinker.set(nil, for: .glassWindowThemeOpacity, in: defaults)
        Tinker.set(nil, for: .glassWindowStyle, in: defaults)
        XCTAssertEqual(Tinker.windowGlass(from: defaults), .init(style: .clear, themeOpacity: nil))
        Tinker.set(0, for: .glassWindowThemeOpacity, in: defaults)
        XCTAssertEqual(Tinker.windowGlass(from: defaults)?.themeOpacity, 0, "no color is not the default")

        let fill = [NSColor.red.withAlphaComponent(0.8), NSColor.blue.withAlphaComponent(0.4)]
        let alphas = ColoredVisualEffectView.glassFill(fill, opacity: 0.3).map(\.alphaComponent)
        XCTAssertEqual(alphas[0], 0.3, accuracy: 0.001)
        XCTAssertEqual(alphas[1], 0.15, accuracy: 0.001, "the accent stays half as strong")
    }

    func testTextSizeChangesPostTheSharedNotification() {
        let posted = expectation(forNotification: InterfaceTextSize.didChangeNotification, object: nil)
        posted.expectedFulfillmentCount = 3
        Tinker.set(18, for: .omniboxTextSize, in: defaults)
        Tinker.set(4, for: .pageMargin, in: defaults)
        Tinker.set(16, for: .addressBarTextSize, in: defaults)
        Tinker.set(nil, for: .omniboxTextSize, in: defaults)
        wait(for: [posted], timeout: 1)
    }

    func testResetAllPostsTheTextSizeNotificationOnce() {
        Tinker.set(18, for: .omniboxTextSize, in: defaults)
        Tinker.set(16, for: .sidebarTextSize, in: defaults)
        let posted = expectation(forNotification: InterfaceTextSize.didChangeNotification, object: nil)
        posted.assertForOverFulfill = true
        Tinker.resetAll(in: defaults)
        Tinker.resetAll(in: defaults)
        wait(for: [posted], timeout: 1)
    }

    func testTextSizesAreSetApart() {
        Tinker.set(18, for: .addressBarTextSize, in: defaults)
        XCTAssertEqual(Tinker.addressBarTextSize(from: defaults)?.titleSize, 18)
        XCTAssertNil(Tinker.sidebarTextSize(from: defaults))
        XCTAssertNil(Tinker.omniboxTextSize(from: defaults))
    }

    // MARK: Page layout

    func testUnsetValuesFollowTheSetting() {
        for mode in LayoutMode.allCases {
            setEdgeToEdge(false)
            var expected = WebContentLayout(edgeToEdgeEnabled: false, chromeEdgeToEdgeEnabled: false)
            expected.layoutMode = mode
            XCTAssertEqual(layout(mode), expected)
            setEdgeToEdge(true)
            expected.edgeToEdgeEnabled = true
            expected.chromeEdgeToEdgeEnabled = true
            XCTAssertEqual(layout(mode), expected)
        }
    }

    func testPageMarginOverridesEdgeToEdge() {
        setEdgeToEdge(true)
        Tinker.set(12, for: .pageMargin, in: defaults)
        XCTAssertFalse(layout(.balanced).edgeToEdgeEnabled)
        XCTAssertEqual(layout(.balanced).edgeSpacing, 12)
        XCTAssertEqual(layout(.performance).topEdgeSpacing, 12)
        XCTAssertEqual(layout(.comfortable).edgeSpacing, 12)
        XCTAssertEqual(layout(.comfortable).topEdgeSpacing, 8, "The tab strip keeps its place")

        setEdgeToEdge(false)
        Tinker.set(0, for: .pageMargin, in: defaults)
        XCTAssertTrue(layout(.balanced).edgeToEdgeEnabled)
        XCTAssertEqual(layout(.balanced).edgeSpacing, 0)
        XCTAssertFalse(layout(.balanced, docked: true).edgeToEdgeEnabled)
        XCTAssertEqual(layout(.balanced, docked: true).edgeSpacing, 8)
    }

    func testFullScreenWithoutMarginAppliesOnlyInFullScreen() {
        setEdgeToEdge(false)
        Tinker.set(true, for: .fullScreenWithoutMargin, in: defaults)
        Tinker.set(20, for: .pageCornerRadius, in: defaults)
        for mode in LayoutMode.allCases {
            XCTAssertEqual(layout(mode).edgeSpacing, 8)
            XCTAssertEqual(layout(mode).containerCornerRadius, 20)
            XCTAssertEqual(layout(mode, fullScreen: true).edgeSpacing, 0)
            XCTAssertEqual(layout(mode, fullScreen: true).topEdgeSpacing, 0)
            XCTAssertEqual(layout(mode, fullScreen: true).containerCornerRadius, 0)
        }
    }

    func testInnerCornersStayConcentricAndNeverNegative() {
        let difference = LiquidGlassCompatible.webContentContainerCornerRadius
            - LiquidGlassCompatible.webContentInnerComponentsCornerRadius
        Tinker.set(20, for: .pageCornerRadius, in: defaults)
        XCTAssertEqual(layout(.balanced).innerCornerRadius, 20 - difference)
        Tinker.set(0, for: .pageCornerRadius, in: defaults)
        XCTAssertEqual(layout(.balanced).innerCornerRadius, 0)
    }

    func testPerformanceKeepsAPlaceToDragTheWindowFrom() {
        XCTAssertFalse(layout(.performance).usesHoverDragNotch)
        for margin in [0, 3, 7] {
            Tinker.set(margin, for: .pageMargin, in: defaults)
            XCTAssertTrue(layout(.performance).usesHoverDragNotch)
            XCTAssertFalse(layout(.balanced).usesHoverDragNotch)
            XCTAssertFalse(layout(.performance, fullScreen: true).usesHoverDragNotch)
        }
        Tinker.set(16, for: .pageMargin, in: defaults)
        XCTAssertFalse(layout(.performance).usesHoverDragNotch)
        XCTAssertEqual(layout(.performance).titleAwareAreaHeight, 16)
    }

    func testSidebarHeaderAndTrafficLightsFollowOnlyTheSetting() {
        for edgeToEdge in [false, true] {
            setEdgeToEdge(edgeToEdge)
            Tinker.set(true, for: .fullScreenWithoutMargin, in: defaults)
            for margin in [0, 4, 16] {
                Tinker.set(margin, for: .pageMargin, in: defaults)
                XCTAssertEqual(layout(.balanced).chromeEdgeToEdgeEnabled, edgeToEdge)
                XCTAssertEqual(layout(.balanced, fullScreen: true).chromeEdgeToEdgeEnabled, edgeToEdge)
            }
            XCTAssertFalse(layout(.balanced, docked: true).chromeEdgeToEdgeEnabled)
        }
    }

    func testPageAdjustmentsLeaveTheTrafficLightsInPlace() {
        setEdgeToEdge(false)
        let before = layout(.balanced)
        Tinker.set(0, for: .pageMargin, in: defaults)
        Tinker.set(4, for: .pageCornerRadius, in: defaults)
        XCTAssertNotEqual(layout(.balanced), before)
        XCTAssertTrue(layout(.balanced).placesTrafficLights(like: before))
        XCTAssertFalse(layout(.performance).placesTrafficLights(like: before))
        XCTAssertFalse(before.placesTrafficLights(like: nil))
        setEdgeToEdge(true)
        XCTAssertFalse(layout(.balanced).placesTrafficLights(like: before))
    }

    func testTheCompactTabStripMovesTheTrafficLights() {
        let before = layout(.comfortable)
        Tinker.set(true, for: .compactTabStrip, in: defaults)
        XCTAssertNotEqual(layout(.comfortable), before)
        XCTAssertFalse(layout(.comfortable).placesTrafficLights(like: before))
    }

    // MARK: Page header

    func testHidingExtensionsFreesTheirRoom() {
        func fit(showExtensions: Bool) -> HeaderTrailingArea.WidthFit {
            HeaderTrailingArea.widthFit(availableWidth: 64, pinnedCount: 3, showExtensions: showExtensions,
                                        showDownload: true, showMemory: false, showLibrary: false,
                                        showArchive: false, showFeedback: false, showChat: false)
        }
        XCTAssertEqual(fit(showExtensions: false).visiblePinnedCount, 0)
        XCTAssertTrue(fit(showExtensions: false).showDownload)
    }

    // MARK: Page header

    private typealias Setting = PhiPreferences.GeneralSettings

    func testLayoutsKeepTheirHeadersApart() {
        let balanced = HeaderArrangement(hidden: [.back, .chat], order: HeaderArrangement.standard(in: .balanced).order.reversed())
        let comfortable = HeaderArrangement(hidden: [.reload, .copyURL], order: HeaderItem.order(from: "addressBar,back"),
                                            addressBarOrder: [.copyURL, .text, .menu, .reader, .siteMemories, .adaptiveTint])
        Tinker.setHeaderArrangement(balanced, in: .balanced, defaults: defaults)
        Tinker.setHeaderArrangement(comfortable, in: .comfortable, defaults: defaults)
        XCTAssertEqual(Tinker.headerArrangement(in: .balanced, from: defaults), balanced)
        XCTAssertEqual(Tinker.headerArrangement(in: .comfortable, from: defaults), comfortable)
        XCTAssertEqual(Tinker.headerArrangement(in: .performance, from: defaults), HeaderArrangement())

        for layout in Tinker.headerLayouts {
            Tinker.setHeaderArrangement(.standard(in: layout), in: layout, defaults: defaults)
        }
        XCTAssertEqual(Tinker.summary(from: defaults), "", "Back at the default nothing stays stored")
    }

    func testComfortableSharesTheToolbarButtonSettings() {
        var header = HeaderArrangement.standard(in: .comfortable)
        header.hidden.insert(.downloads)
        header.hidden.remove(.archive)
        Tinker.setHeaderArrangement(header, in: .comfortable, defaults: defaults)
        XCTAssertFalse(Setting.topBarShowsDownloads.loadValue(from: defaults))
        XCTAssertTrue(Setting.topBarShowsArchive.loadValue(from: defaults))
        XCTAssertTrue(Setting.topBarShowsChat.loadValue(from: defaults))
        XCTAssertEqual(Tinker.summary(from: defaults), "", "Tinker keeps no copy of a shared setting")

        defaults.set(true, forKey: Setting.topBarShowsDownloads.rawValue)
        defaults.set(false, forKey: Setting.topBarShowsChat.rawValue)
        XCTAssertEqual(Tinker.headerArrangement(in: .comfortable, from: defaults).hidden, [.chat])

        Tinker.resetAll(in: defaults)
        XCTAssertEqual(Tinker.headerArrangement(in: .comfortable, from: defaults), .standard(in: .comfortable))
    }

    func testBalancedLeavesTheSidebarsButtonsOut() {
        Tinker.set("archive,chat,back,forward,reload,addressBar,extensions,memory,library,downloads,feedback", for: .balancedHeaderOrder, in: defaults)
        XCTAssertEqual(Tinker.headerArrangement(in: .balanced, from: defaults).order,
                       [.chat, .back, .forward, .reload, .addressBar, .extensions])
        XCTAssertEqual(HeaderArrangement.standard(in: .balanced).completeOrder, HeaderItem.allCases,
                       "A collapsed sidebar lends its buttons to the header in their usual places")
    }

    func testBalancedLeavesTheToolbarButtonSettingsAlone() {
        Tinker.setHeaderArrangement(HeaderArrangement(hidden: [.downloads, .chat]), in: .balanced, defaults: defaults)
        XCTAssertTrue(Setting.topBarShowsDownloads.loadValue(from: defaults))
        XCTAssertTrue(Setting.topBarShowsChat.loadValue(from: defaults))
    }

    private func geometry(_ arrangement: HeaderArrangement = HeaderArrangement()) -> TinkerHeaderGeometry {
        TinkerHeaderGeometry(arrangement: arrangement, width: 396)
    }

    func testMiniatureHeaderFillsItsWidthAndFindsItsButtons() {
        let geometry = geometry()
        XCTAssertEqual(geometry.header.itemWidth(.addressBar), 156)
        XCTAssertEqual(geometry.addressBar.itemWidth(.text), 30)
        XCTAssertEqual(geometry.minX(of: .header(.chat)) + geometry.header.buttonWidth, 396)
        XCTAssertEqual(geometry.target(at: 12), .header(.back))
        XCTAssertNil(geometry.target(at: 400))
        let start = geometry.minX(of: .header(.addressBar)) + TinkerHeaderGeometry.addressBarInset
        for item in AddressBarItem.allCases where item != .text {
            XCTAssertEqual(geometry.target(at: start + geometry.addressBar.minX(of: item) + 1), .addressBar(item))
        }
    }

    func testTheAddressBarsTextAndBlankTakeHoldOfAllOfIt() {
        let geometry = geometry()
        let start = geometry.minX(of: .header(.addressBar))
        for x in [start + 1, start + 15, start + 155] {
            XCTAssertEqual(geometry.target(at: x), .header(.addressBar))
        }
        XCTAssertNil(TinkerHeaderTarget.header(.addressBar).button, "The address bar cannot be hidden")
        XCTAssertNil(TinkerHeaderTarget.addressBar(.menu).button)
    }

    func testDraggingPushesNeighborsAsideAndSettles() {
        for layout in Tinker.headerLayouts {
            let standard = HeaderArrangement.standard(in: layout)
            let targets = standard.order.map(TinkerHeaderTarget.header)
                + standard.addressBarOrder.filter { $0 != .text }.map(TinkerHeaderTarget.addressBar)
            for target in targets {
                var current = geometry(standard)
                let travel = Array(stride(from: CGFloat(0), through: current.maxMinX(of: target), by: 1))
                for minX in travel + travel.reversed() {
                    let arrangement = current.arrangement(dragging: target, to: minX)
                    current = geometry(arrangement)
                    XCTAssertEqual(current.arrangement(dragging: target, to: minX), arrangement, "\(target) flickers at \(minX)")
                    switch target {
                    case .header(let item):
                        if minX == travel.last { XCTAssertEqual(arrangement.order.last, item) }
                        XCTAssertEqual(arrangement.addressBarOrder, standard.addressBarOrder)
                    case .addressBar(let item):
                        if minX == travel.last { XCTAssertEqual(arrangement.addressBarOrder.last, item) }
                        XCTAssertEqual(arrangement.order, standard.order)
                    }
                }
                XCTAssertEqual(current.minX(of: target), 0)
            }
        }
    }
}
