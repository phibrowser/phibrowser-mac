// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// Every hosting view in a window makes moving any other in or out of it
/// slower, and each Space keeps its own pins there. A pin must only carry the
/// decorations it shows.
@MainActor
final class PinnedItemDecorationTests: XCTestCase {
    func testIdlePinsCarryNoHostingViews() {
        let solo = makeItem(tab: makeTab(guid: 910_001))
        let split = makeSplit(panes: [makeTab(guid: 910_002), makeTab(guid: 910_003)])

        XCTAssertEqual(hosts(in: solo.view).count, 0)
        XCTAssertEqual(hosts(in: split.view).count, 0)
    }

    func testOpenPinShowsItsIndicatorAndHidesItOnReuse() throws {
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://example.com")
        let tab = makeTab(guid: 910_004)
        tab.setWebContentsWrapper(wrapper: wrapper)
        let item = makeItem(tab: tab)

        let indicator = try XCTUnwrap(hosts(in: item.view).first)
        XCTAssertFalse(indicator.isHidden)
        XCTAssertEqual(indicator.frame.width, TabOpenIndicatorMetrics.diameter)

        item.prepareForReuse()
        XCTAssertTrue(indicator.isHidden)

        configure(item, with: tab)
        XCTAssertFalse(indicator.isHidden)
        XCTAssertEqual(hosts(in: item.view).count, 1)
    }

    func testOpenSplitShowsItsIndicator() {
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://example.com")
        let left = makeTab(guid: 910_005)
        left.setWebContentsWrapper(wrapper: wrapper)
        let item = makeSplit(panes: [left, makeTab(guid: 910_006)])

        XCTAssertEqual(hosts(in: item.view).filter { !$0.isHidden }.count, 1)
    }

    func testPinDiscardedAfterConfigurationGetsItsOutline() {
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://example.com")
        let tab = makeTab(guid: 910_007)
        tab.setWebContentsWrapper(wrapper: wrapper)
        let solo = makeItem(tab: tab)
        let split = makeSplit(panes: [tab, makeTab(guid: 910_008)])
        let soloOutline = TabCornerBadgeMetrics.discardedOutlineSize(for: 18, cornerRadius: 4)
        let splitOutline = TabCornerBadgeMetrics.discardedOutlineSize(for: 16, cornerRadius: 3)
        XCTAssertFalse(hosts(in: solo.view).contains { $0.frame.width == soloOutline }, "Precondition.")

        wrapper.isDiscarded = true
        settle(solo.view, split.view)

        let shows = TabFaviconPresentation.showsDashedOutline(isDiscarded: true, isUnloaded: false)
        XCTAssertEqual(hosts(in: solo.view).contains { $0.frame.width == soloOutline }, shows)
        XCTAssertEqual(hosts(in: split.view).contains { $0.frame.width == splitOutline }, shows)
    }

    func testAgentStatusStartingAfterConfigurationAddsTheCornerBadge() {
        let guid = 910_009
        defer { AgentAnimationManager.shared.setActive(false, for: guid) }
        let solo = makeItem(tab: makeTab(guid: guid))
        let split = makeSplit(panes: [makeTab(guid: guid), makeTab(guid: 910_010)])
        XCTAssertEqual(hosts(in: solo.view).count + hosts(in: split.view).count, 0, "Precondition.")

        AgentAnimationManager.shared.setActive(true, for: guid)
        settle(solo.view, split.view)

        for view in [solo.view, split.view] {
            XCTAssertEqual(hosts(in: view).filter { $0.frame.width == TabCornerBadgeMetrics.visualSize }.count, 1)
        }
    }

    func testCaptureDotAppearsWhileCapturingAndHidesAfterwards() {
        let tab = makeTab(guid: 910_011)
        let solo = makeItem(tab: tab)
        let split = makeSplit(panes: [tab, makeTab(guid: 910_012)])

        tab.setCaptureStateForTesting(video: true)
        settle(solo.view, split.view)
        for view in [solo.view, split.view] {
            XCTAssertEqual(captureHosts(in: view).map(\.isHidden), [false])
        }

        tab.setCaptureStateForTesting(video: false)
        settle(solo.view, split.view)
        for view in [solo.view, split.view] {
            XCTAssertEqual(captureHosts(in: view).map(\.isHidden), [true])
        }
    }

    func testFaviconChangeAfterConfigurationReachesTheCell() throws {
        let tab = makeTab(guid: 910_013)
        let solo = makeItem(tab: tab)
        let split = makeSplit(panes: [tab, makeTab(guid: 910_014)])

        tab.customIcon = IconPickerSelection.phiIcon(id: "phi-icon-star").storageValue
        settle(solo.view, split.view)

        for view in [solo.view, split.view] {
            let icons = descendants(of: view).compactMap { ($0 as? TabFaviconImageView)?.image?.name() }
            XCTAssertTrue(icons.contains("phi-icon-star"))
        }
    }

    // MARK: Helpers

    private func makeTab(guid: Int) -> Tab {
        Tab(guid: guid, url: "https://example.com/\(guid)", isActive: false, index: 0, customGuid: "pin-\(guid)")
    }

    private func makeItem(tab: Tab) -> PinnedTabItem {
        let item = PinnedTabItem()
        item.view.frame = NSRect(x: 0, y: 0, width: 54, height: 45)
        configure(item, with: tab)
        return item
    }

    private func configure(_ item: PinnedTabItem, with tab: Tab) {
        item.configure(with: tab, browserState: nil, themeProvider: ThemeManager.shared)
        settle(item.view)
    }

    private func makeSplit(panes: [Tab]) -> PinnedSplitItem {
        let item = PinnedSplitItem()
        item.view.frame = NSRect(x: 0, y: 0, width: 54, height: 45)
        item.configure(panes: panes, themeProvider: ThemeManager.shared)
        settle(item.view)
        return item
    }

    private func settle(_ views: NSView...) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        views.forEach { $0.layoutSubtreeIfNeeded() }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func hosts(in view: NSView) -> [NSView] {
        descendants(of: view).filter { $0 is TabDecorativeHostingView || $0 is TabRecordingIconHostingView }
    }

    private func captureHosts(in view: NSView) -> [TabRecordingIconHostingView] {
        descendants(of: view).compactMap { $0 as? TabRecordingIconHostingView }
    }
}
