// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

final class SidebarSpacePaginationTests: XCTestCase {
    private typealias Layout = SidebarSpacePagination

    func testShowsIconsOnceEverySpaceFitsAtTheMinimumSlotWidth() {
        // 10 × 24 = 240 fits a 260pt row (240pt viewport) exactly.
        XCTAssertEqual(Layout.mode(count: 10, rowWidth: 260), .icons)
        XCTAssertEqual(Layout.mode(count: 10, rowWidth: 259), .dots)
        XCTAssertEqual(Layout.mode(count: 11, rowWidth: 260), .dots)
    }

    func testIconSlotsGrowWithTheRowUpToTheMaximum() {
        XCTAssertEqual(Layout.iconSlotWidth(count: 10, rowWidth: 260), 24)
        XCTAssertEqual(Layout.iconSlotWidth(count: 10, rowWidth: 300), 28)
        XCTAssertEqual(Layout.iconSlotWidth(count: 10, rowWidth: 305), 28)
        XCTAssertEqual(Layout.iconSlotWidth(count: 10, rowWidth: 600), Layout.maxIconSlotWidth)
    }

    func testBackgroundsShrinkWithNarrowSlots() {
        XCTAssertEqual(Layout.backgroundSize(forSlotWidth: 32), CGSize(width: 30, height: 26))
        XCTAssertEqual(Layout.backgroundSize(forSlotWidth: 24), CGSize(width: 22, height: 22))
    }

    func testHoveredSpaceTakesTheIconSlotFromTheActiveOne() {
        XCTAssertEqual(Layout.expandedIndex(hovered: nil, active: 2), 2)
        XCTAssertEqual(Layout.expandedIndex(hovered: 0, active: 2), 0)
        XCTAssertNil(Layout.expandedIndex(hovered: nil, active: nil))
    }

    func testDotCentersUseTheAvailableWidthAndLeaveRoomForEitherEndIcon() {
        let row = Layout(count: 4, rowWidth: 100)
        XCTAssertEqual(row.step, 58.0 / 3, accuracy: 0.001)
        XCTAssertEqual(row.frame(at: 0, scrollOffset: 0, height: 32).minX, 0)
        XCTAssertEqual(row.frame(at: 3, scrollOffset: 0, height: 32).maxX, 80, accuracy: 0.001)
        XCTAssertEqual(row.maxScrollOffset, 0)
    }

    func testDotSlotsStopAtTheirMinimumAndScroll() {
        let row = Layout(count: 20, rowWidth: 100)
        XCTAssertEqual(row.step, Layout.minDotSlotWidth)
        XCTAssertEqual(row.maxScrollOffset, 208)
        XCTAssertEqual(row.frame(at: 19, scrollOffset: row.maxScrollOffset, height: 32).maxX, 80)
    }

    func testDotSlotsWideEnoughForAnIconStayEven() {
        XCTAssertEqual(Layout(count: 10, rowWidth: 250).step, 23)
    }

    func testSwitchingModesKeepsTheRowWidth() {
        let dots = Layout(count: 10, rowWidth: 259)
        let icons = Layout(count: 10, rowWidth: 260)
        XCTAssertEqual(dots.frame(at: 9, scrollOffset: 0, height: 32).maxX, 239, accuracy: 0.001)
        XCTAssertEqual(icons.frame(at: 9, scrollOffset: 0, height: 32).maxX, 240)
    }

    func testFittingIconRowIsCenteredWithEqualSlots() {
        let row = Layout(count: 3, rowWidth: 400)
        XCTAssertEqual(row.step, Layout.maxIconSlotWidth)
        XCTAssertEqual(row.frame(at: 1, scrollOffset: 0, height: 32).midX, 190)
        XCTAssertNil(row.index(at: 10, scrollOffset: 0))
        XCTAssertNil(row.index(at: 370, scrollOffset: 0))
        XCTAssertEqual(row.scrollOffset(revealing: 1, current: 40), 0)
    }

    func testOverlappingIconFramesHitTheNearestDotAfterScrolling() {
        let row = Layout(count: 20, rowWidth: 100)
        // At offset 28 the third and fourth centers are at 11 and 25.
        XCTAssertEqual(row.index(at: 17.9, scrollOffset: 28), 2)
        XCTAssertEqual(row.index(at: 18, scrollOffset: 28), 3)
        XCTAssertEqual(row.index(at: 0, scrollOffset: 0), 0)
        XCTAssertEqual(row.index(at: 79.9, scrollOffset: row.maxScrollOffset), 19)
        XCTAssertNil(Layout(count: 0, rowWidth: 100).index(at: 40, scrollOffset: 0))
    }

    func testOverflowingRowScrollsJustEnoughToRevealTheActiveSpace() {
        let row = Layout(count: 20, rowWidth: 260)
        var offset: CGFloat = 0
        for index in [0, 8, 4, 15, 0] {
            offset = row.scrollOffset(revealing: index, current: offset)
            XCTAssertEqual(offset, 0)
            XCTAssertEqual(row.frame(at: 4, scrollOffset: offset, height: 32).midX, 67)
        }
        offset = row.scrollOffset(revealing: 16, current: offset)
        XCTAssertEqual(offset, 6)
        XCTAssertEqual(row.scrollOffset(revealing: 8, current: offset), 6)
        XCTAssertEqual(row.scrollOffset(revealing: 0, current: offset), 0)
    }

    func testViewportKeepsEqualEdgeInsets() {
        XCTAssertEqual(Layout.viewportWidth(for: 148), 128)
        XCTAssertEqual(Layout.viewportWidth(for: 15), 0)
    }
}
