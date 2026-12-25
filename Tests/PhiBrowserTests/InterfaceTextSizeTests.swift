// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

final class InterfaceTextSizeTests: XCTestCase {
    private let size15 = InterfaceTextSize(titleSize: 15)
    private let size17 = InterfaceTextSize(titleSize: 17)
    private let size20 = InterfaceTextSize(titleSize: 20)

    func testStandardKeepsBaseValues() {
        let size = InterfaceTextSize.standard
        for base: CGFloat in [9, 10, 11, 12, 13, 16] {
            XCTAssertEqual(size.fontSize(base), base)
        }
        XCTAssertEqual([14, 16, 20].map(size.faviconSize), [14, 16, 20])
        XCTAssertEqual(size.rowHeight(36), 36)
        XCTAssertEqual(size.rowHeight(44, lines: 2), 44)
        XCTAssertEqual(size.lineHeight(13), 16)
        XCTAssertEqual(size.omniboxInputFontSize, 14)
    }

    func testTitleSizeIsClampedToRange() {
        XCTAssertEqual(InterfaceTextSize(titleSize: 10), .standard)
        XCTAssertEqual(InterfaceTextSize(titleSize: 30).titleSize, 20)
        XCTAssertNil(InterfaceTextSize(rawValue: 21))
        XCTAssertEqual(InterfaceTextSize.allCases.map(\.titleSize), Array(13...20))
    }

    func testFontSizes() {
        XCTAssertEqual([13, 12, 11, 10, 9, 16].map(size15.fontSize), [15, 14, 13, 12, 10, 18])
        XCTAssertEqual([13, 12, 11, 10, 9, 16].map(size17.fontSize), [17, 16, 14, 13, 12, 21])
        XCTAssertEqual([13, 12, 11, 10, 9].map(size20.fontSize), [20, 18, 17, 15, 14])
    }

    func testOmniboxInputFontSizes() {
        XCTAssertEqual([size15, size17, size20].map(\.omniboxInputFontSize), [17, 19, 23])
    }

    func testFaviconsScaleToEvenSizes() {
        XCTAssertEqual(InterfaceTextSize.allCases.map { $0.faviconSize(16) }, [16, 18, 18, 20, 20, 22, 24, 24])
        XCTAssertEqual(size20.faviconSize(14), 22)
    }

    func testRowsGrowByTitleLineGrowthPerLine() {
        XCTAssertEqual(size15.rowHeight(36), 38)
        XCTAssertEqual(size17.rowHeight(36), 42)
        XCTAssertEqual(size20.rowHeight(36), 44)
        XCTAssertEqual(size15.rowHeight(44, lines: 2), 48)
        XCTAssertEqual(size17.rowHeight(44, lines: 2), 56)
    }

    func testRowGrowthCoversTitleLineGrowth() {
        let standardLine = InterfaceTextSize.standard.lineHeight(InterfaceTextSize.Base.Font.title)
        for size in InterfaceTextSize.allCases {
            let growth = size.lineHeight(InterfaceTextSize.Base.Font.title) - standardLine
            XCTAssertGreaterThanOrEqual(size.rowGrowth, growth)
            XCTAssertLessThan(size.rowGrowth - growth, 2)
            XCTAssertEqual(size.rowGrowth.truncatingRemainder(dividingBy: 2), 0)
        }
    }

    func testRowsFitScaledFavicons() {
        for size in InterfaceTextSize.allCases {
            let row = size.rowHeight(InterfaceTextSize.Base.Height.sidebarRow)
            XCTAssertGreaterThanOrEqual(row - size.faviconSize(16), 20)
        }
    }
}
