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
        XCTAssertEqual(Tinker.pinnedTabGridStyle(from: defaults), .standard)
        XCTAssertEqual(Tinker.hiddenBalancedHeaderItems(from: defaults), [.library, .archive])
        XCTAssertEqual(Tinker.balancedHeaderOrder(from: defaults), HeaderItem.allCases)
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
        Tinker.set(BalancedHeaderItems([.back, .chat]).rawValue, for: .hiddenBalancedHeaderItems, in: defaults)
        XCTAssertEqual(Tinker.summary(from: defaults), "pageMargin=4, hiddenBalancedHeaderItems=back+chat")
        Tinker.set(BalancedHeaderItems().rawValue, for: .hiddenBalancedHeaderItems, in: defaults)
        Tinker.set("chat,back", for: .balancedHeaderOrder, in: defaults)
        XCTAssertEqual(Tinker.summary(from: defaults), "pageMargin=4, hiddenBalancedHeaderItems=none, balancedHeaderOrder="
            + "chat+back+forward+reload+addressBar+extensions+memory+library+archive+downloads+feedback")

        Tinker.resetAll(in: defaults)

        XCTAssertEqual(Tinker.summary(from: defaults), "")
        XCTAssertTrue(PhiPreferences.GeneralSettings.edgeToEdgeWebContent.loadValue(from: defaults))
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

    private func strip(_ order: [HeaderItem] = HeaderItem.allCases) -> TinkerHeaderStrip {
        TinkerHeaderStrip(order: order, width: 356)
    }

    func testMiniatureHeaderFillsItsWidthAndFindsItsButtons() {
        let strip = strip()
        XCTAssertEqual(strip.itemWidth(.addressBar), 116)
        XCTAssertEqual(strip.minX(of: .chat) + TinkerHeaderStrip.buttonWidth, 356)
        XCTAssertEqual(strip.button(at: 12), .back)
        XCTAssertNil(strip.button(at: strip.minX(of: .addressBar) + 20), "The address bar cannot be hidden")
        let end = strip.minX(of: .extensions) - 2 * TinkerHeaderStrip.addressBarInset
        XCTAssertEqual(strip.button(at: end - 1), .copyURL)
        XCTAssertEqual(strip.button(at: end - 23), .siteMemories)
        XCTAssertEqual(strip.button(at: end - 45), .reader)
        XCTAssertNil(strip.button(at: 400))
    }

    func testDraggingPushesNeighborsAsideAndSettles() {
        for item in HeaderItem.allCases {
            var current = strip()
            let travel = Array(stride(from: CGFloat(0), through: 356 - current.itemWidth(item), by: 1))
            for minX in travel + travel.reversed() {
                let order = current.order(dragging: item, to: minX)
                current = strip(order)
                XCTAssertEqual(current.order(dragging: item, to: minX), order, "\(item) flickers at \(minX)")
                if minX == travel.last { XCTAssertEqual(order.last, item) }
            }
            XCTAssertEqual(current.order.first, item)
            XCTAssertEqual(current.order.filter { $0 != item }, HeaderItem.allCases.filter { $0 != item })
        }
    }
}
