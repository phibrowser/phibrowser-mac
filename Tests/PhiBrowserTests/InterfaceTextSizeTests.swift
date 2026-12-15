// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

final class InterfaceTextSizeTests: XCTestCase {
    func testStandardKeepsBaseValues() {
        let size = InterfaceTextSize.standard
        for base: CGFloat in [9, 10, 11, 12, 13, 16] {
            XCTAssertEqual(size.fontSize(base), base)
        }
        XCTAssertEqual(size.rowHeight(36), 36)
        XCTAssertEqual(size.rowHeight(44, lines: 2), 44)
        XCTAssertEqual(size.lineHeight(13), 16)
    }

    func testFontSizes() {
        XCTAssertEqual([13, 12, 11, 10, 16].map(InterfaceTextSize.large.fontSize), [15, 14, 13, 12, 18])
        XCTAssertEqual([13, 12, 11, 10, 16].map(InterfaceTextSize.larger.fontSize), [17, 16, 14, 13, 21])
    }

    func testOmniboxInputFontSizes() {
        XCTAssertEqual(InterfaceTextSize.allCases.map(\.omniboxInputFontSize), [14, 17, 19])
    }

    func testRowsGrowByTitleLineGrowthPerLine() {
        XCTAssertEqual(InterfaceTextSize.large.rowHeight(36), 38)
        XCTAssertEqual(InterfaceTextSize.larger.rowHeight(36), 42)
        XCTAssertEqual(InterfaceTextSize.large.rowHeight(44, lines: 2), 48)
        XCTAssertEqual(InterfaceTextSize.larger.rowHeight(44, lines: 2), 56)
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
}
