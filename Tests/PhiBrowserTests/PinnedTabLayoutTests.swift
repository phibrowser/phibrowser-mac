// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

/// Serves fixed item counts for the extensions and tabs sections.
private final class FixedCountDataSource: NSObject, NSCollectionViewDataSource {
    let extensionCount: Int
    let tabCount: Int

    init(extensionCount: Int, tabCount: Int) {
        self.extensionCount = extensionCount
        self.tabCount = tabCount
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 2 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        section == PinnedTabLayout.Section.extensions.rawValue ? extensionCount : tabCount
    }

    func collectionView(_ collectionView: NSCollectionView,
                        itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        NSCollectionViewItem()
    }
}

/// The sidebar band's height is the sum its sidebars rely on to keep 8 pt
/// around it: its insets plus the grid, with 28 pt extension rows, 45 pt tab
/// rows and 8 pt between sections. One row of each at this width.
@MainActor
final class PinnedTabLayoutTests: XCTestCase {
    private static let width: CGFloat = 259

    /// Lays the grid out once; the layout keeps the computed height and
    /// frames after the collection view it measured goes away.
    private func prepared(_ layout: PinnedTabLayout, extensions: Int, tabs: Int,
                          width: CGFloat = PinnedTabLayoutTests.width) -> PinnedTabLayout {
        let dataSource = FixedCountDataSource(extensionCount: extensions, tabCount: tabs)
        let collectionView = NSCollectionView(frame: NSRect(x: 0, y: 0, width: width, height: 200))
        collectionView.dataSource = dataSource
        collectionView.collectionViewLayout = layout
        collectionView.reloadData()
        layout.configure(parentWidth: width, tabCount: tabs, extensionCount: extensions)
        layout.prepare()
        return layout
    }

    func testSidebarBandWithOnlyExtensionsIsInsetPlusOneRow() {
        let layout = prepared(PinnedTabLayout(topInset: 5, bottomInset: 6), extensions: 3, tabs: 0)
        XCTAssertEqual(layout.contentHeight, 5 + 28 + 6)
    }

    func testSidebarBandWithOnlyTabsStartsItsFirstRowAtTheTopInset() {
        let layout = prepared(PinnedTabLayout(topInset: 5, bottomInset: 6), extensions: 0, tabs: 2)
        XCTAssertEqual(layout.contentHeight, 5 + 45 + 6)
        let firstTab = layout.layoutAttributesForItem(
            at: IndexPath(item: 0, section: PinnedTabLayout.Section.tabs.rawValue))
        XCTAssertEqual(firstTab?.frame.minY, 5,
                       "The top inset leaves room for a corner badge overhanging the first row")
    }

    func testSidebarBandWithBothSectionsSpacesThemBySectionSpacing() {
        let layout = prepared(PinnedTabLayout(topInset: 5, bottomInset: 6), extensions: 3, tabs: 2)
        XCTAssertEqual(layout.contentHeight, 5 + 28 + 8 + 45 + 6)
    }

    func testEmptyBandCollapsesToZero() {
        let layout = prepared(PinnedTabLayout(topInset: 5, bottomInset: 6), extensions: 0, tabs: 0)
        XCTAssertEqual(layout.contentHeight, 0)
    }

    func testDefaultInsetsAreEightOnBothSides() {
        let layout = prepared(PinnedTabLayout(), extensions: 0, tabs: 2)
        XCTAssertEqual(layout.contentHeight, 8 + 45 + 8)
    }

    private func tabInfo(_ style: PinnedTabGridStyle, tabs: Int, width: CGFloat) -> (columns: Int, rows: Int, itemSize: NSSize) {
        let layout = PinnedTabLayout()
        layout.style = style
        return prepared(layout, extensions: 0, tabs: tabs, width: width).tabLayoutInfo
    }

    func testStandardGridKeepsItsColumns() {
        for (width, columns) in [(193.0, 3), (252, 4), (313, 5), (374, 6)] {
            XCTAssertEqual(tabInfo(.standard, tabs: 12, width: width).columns, columns)
        }
        XCTAssertEqual(tabInfo(.standard, tabs: 1, width: 193).itemSize, NSSize(width: 177, height: 45))
    }

    func testTilesKeepTheirSpacingAndFillTheWidth() throws {
        func check(_ style: PinnedTabGridStyle, _ section: PinnedTabLayout.Section, spacing: CGFloat, line: UInt = #line) throws {
            let layout = PinnedTabLayout()
            layout.style = style
            let isTabs = section == .tabs
            _ = prepared(layout, extensions: isTabs ? 0 : 24, tabs: isTabs ? 24 : 0)
            let frames = try (0..<24).map {
                try XCTUnwrap(layout.layoutAttributesForItem(at: IndexPath(item: $0, section: section.rawValue))).frame
            }
            let nextRow = try XCTUnwrap(frames.first { $0.minY > frames[0].minY }, line: line)
            XCTAssertEqual(frames[1].minX - frames[0].maxX, spacing, accuracy: 0.01, line: line)
            XCTAssertEqual(nextRow.minY - frames[0].maxY, spacing, accuracy: 0.01, line: line)
            XCTAssertEqual(frames.map(\.maxX).max() ?? 0, Self.width - 8, accuracy: 0.01, line: line)
            XCTAssertEqual(frames[23].maxY + 8, layout.contentHeight, accuracy: 0.01, line: line)
        }
        try check(.standard, .tabs, spacing: 8)
        try check(PinnedTabGridStyle(columns: 4), .tabs, spacing: 8)
        try check(PinnedTabGridStyle(isCompact: true), .tabs, spacing: 4)
        try check(PinnedTabGridStyle(columns: 4, isCompact: true), .tabs, spacing: 4)
        try check(.standard, .extensions, spacing: 8)
    }

    func testChosenColumnsKeepTheirWidthHoweverFewTabs() {
        let full = tabInfo(PinnedTabGridStyle(columns: 4), tabs: 8, width: 259)
        XCTAssertEqual(full.columns, 4)
        XCTAssertEqual(full.rows, 2)
        XCTAssertEqual(tabInfo(PinnedTabGridStyle(columns: 4), tabs: 1, width: 259).itemSize, full.itemSize)
    }

    func testChosenColumnsGiveWayInANarrowSidebar() {
        let style = PinnedTabGridStyle(columns: 6)
        let narrow = tabInfo(style, tabs: 6, width: 193)
        XCTAssertEqual(narrow.columns, 4)
        XCTAssertGreaterThanOrEqual(narrow.itemSize.width, PinnedTabGridStyle.narrowestTabWidth)
        XCTAssertEqual(tabInfo(style, tabs: 6, width: 300).columns, 6)
    }

    func testEightColumnsFitInAWideSidebar() {
        let style = PinnedTabGridStyle(columns: 8)
        XCTAssertEqual(tabInfo(style, tabs: 10, width: 360).columns, 8)
        XCTAssertEqual(tabInfo(style, tabs: 10, width: 359).columns, 7)
        XCTAssertEqual(tabInfo(PinnedTabGridStyle(columns: 8, isCompact: true), tabs: 10, width: 332).columns, 8)
    }

    func testCompactGridFitsMoreColumns() {
        let style = PinnedTabGridStyle(isCompact: true)
        for (width, columns) in [(193.0, 4), (212, 5), (252, 6), (500, 6)] {
            let info = tabInfo(style, tabs: 12, width: width)
            XCTAssertEqual(info.columns, columns)
            XCTAssertEqual(info.itemSize.height, 36)
        }
    }

    func testCompactLeavesTheExtensionShelfAlone() {
        let standard = prepared(PinnedTabLayout(), extensions: 9, tabs: 1)
        let compact = PinnedTabLayout()
        compact.style = PinnedTabGridStyle(isCompact: true)
        _ = prepared(compact, extensions: 9, tabs: 1)
        for item in 0..<9 {
            let path = IndexPath(item: item, section: PinnedTabLayout.Section.extensions.rawValue)
            XCTAssertEqual(compact.layoutAttributesForItem(at: path)?.frame,
                           standard.layoutAttributesForItem(at: path)?.frame)
        }
        let tab = IndexPath(item: 0, section: PinnedTabLayout.Section.tabs.rawValue)
        XCTAssertEqual(compact.layoutAttributesForItem(at: tab)?.frame.minY,
                       standard.layoutAttributesForItem(at: tab)?.frame.minY)
    }

    func testNarrowSplitTileShowsTwoPanes() {
        let item = PinnedSplitItem()
        item.view.frame = NSRect(x: 0, y: 0, width: 60, height: 45)
        let panes = (1...3).map {
            Tab(guid: $0, url: "https://pane\($0).example", isActive: false, index: $0, customGuid: "pane\($0)")
        }
        item.configure(panes: panes, themeProvider: ThemeManager.shared)
        func shownIcons(in view: NSView) -> [NSView] {
            view.subviews.flatMap { subview in
                subview is TabFaviconImageView ? (subview.isHidden ? [] : [subview]) : shownIcons(in: subview)
            }
        }
        item.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(shownIcons(in: item.view).count, 3)
        item.view.setFrameSize(NSSize(width: 38, height: 45))
        item.view.layoutSubtreeIfNeeded()
        let narrow = shownIcons(in: item.view)
        XCTAssertEqual(narrow.count, 2)
        XCTAssertTrue(narrow.allSatisfy { icon in icon.superview?.bounds.contains(icon.frame) == true })
        item.view.setFrameSize(NSSize(width: 60, height: 45))
        item.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(shownIcons(in: item.view).count, 3)
    }

    func testPinnedTabCardBackgroundsPreventWindowDragging() throws {
        let items: [NSCollectionViewItem] = [PinnedTabItem(), PinnedSplitItem()]
        for item in items {
            let view = item.view
            view.frame = NSRect(x: 0, y: 0, width: 54, height: 45)
            view.layoutSubtreeIfNeeded()

            let hit = try XCTUnwrap(view.hitTest(NSPoint(x: 2, y: view.bounds.midY)))
            XCTAssertTrue(hit is HoverableView)
            XCTAssertFalse(hit.mouseDownCanMoveWindow)
        }
    }

    func testPinnedExtensionCardPreventsWindowDraggingOnAndBesideIcon() throws {
        let item = PinnedExtensionItem()
        let view = item.view
        view.frame = NSRect(x: 0, y: 0, width: 54, height: 28)
        view.layoutSubtreeIfNeeded()

        for x in [2, view.bounds.midX, view.bounds.maxX - 2] {
            let hit = try XCTUnwrap(view.hitTest(NSPoint(x: x, y: view.bounds.midY)))
            XCTAssertFalse(hit.mouseDownCanMoveWindow, "Hit \(type(of: hit)) at x = \(x)")
        }
    }

    func testPinnedSplitShowsThePaneIconSavedOnItsRecord() {
        let item = PinnedSplitItem()
        item.view.frame = NSRect(x: 0, y: 0, width: 54, height: 45)
        let left = Tab(guid: 1, url: "https://left.example", isActive: false, index: 0, customGuid: "left")
        left.customIcon = IconPickerSelection.phiIcon(id: "phi-icon-star").storageValue
        let right = Tab(guid: 2, url: "https://right.example", isActive: false, index: 1, customGuid: "right")

        item.configure(panes: [left, right], themeProvider: ThemeManager.shared)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        func iconViews(in view: NSView) -> [TabFaviconImageView] {
            view.subviews.flatMap { subview in
                (subview as? TabFaviconImageView).map { [$0] } ?? iconViews(in: subview)
            }
        }
        XCTAssertEqual(iconViews(in: item.view).filter { $0.image?.name() == "phi-icon-star" }.count, 1)
    }
}
