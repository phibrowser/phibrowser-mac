// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

/// The Spaces strip row's geometry: how many pips a row shows, where its
/// sliding window sits, and where the pip row lands in the header's control
/// row.
final class SpacesStripRowLayoutTests: XCTestCase {
    private typealias Layout = SpacesStripRowLayout

    /// Six pips 24pt wide, 4pt apart.
    private let pipsWidth: CGFloat = 6 * 24 + 5 * 4
    private func center(ofPip index: Int) -> CGFloat { CGFloat(index) * 28 + 12 }

    private func offset(_ viewportWidth: CGFloat, active index: Int) -> CGFloat {
        Layout.controlRowOffset(pipsWidth: pipsWidth, viewportWidth: viewportWidth,
                                activeCenter: center(ofPip: index))
    }

    // MARK: - Control row

    func testARowThatFitsSitsFlushRight() {
        XCTAssertEqual(offset(pipsWidth + 40, active: 0), 40)
        XCTAssertEqual(offset(pipsWidth, active: 3), 0)
    }

    func testANarrowerRowCentersTheActivePip() {
        let width: CGFloat = 100
        let x = offset(width, active: 3)
        XCTAssertEqual(x + center(ofPip: 3), width / 2, accuracy: 0.001, "the active pip sits mid-row")
    }

    func testTheRowNeverSlidesPastItsEnds() {
        XCTAssertEqual(offset(100, active: 0), 0, "the first pip keeps the row against its leading end")
        XCTAssertEqual(offset(100, active: 5), 100 - pipsWidth, "the last pip keeps it against its trailing end")
    }

    func testTheRowMovesContinuouslyAsTheSidebarNarrows() {
        for active in 0..<6 {
            var width = pipsWidth + 60
            var previous = offset(width, active: active)
            while width > 30 {
                width -= 0.5
                let next = offset(width, active: active)
                XCTAssertLessThanOrEqual(abs(next - previous), 0.5 + 0.0001,
                    "pip \(active) jumped at width \(width)")
                previous = next
            }
        }
    }

    func testTheControlRowFadesOnlyTheEdgesPipsRunPast() {
        // 17 pips in a 204pt row: the viewport is 176pt wide.
        let leading = Layout.viewport(rowWidth: 204, pipCount: 17, start: 0, sitsInControlRow: true)
        XCTAssertEqual(leading.contentX, 0)
        XCTAssertEqual(leading.leadingFade, 0)
        XCTAssertEqual(leading.trailingFade, Layout.peek)
        XCTAssertEqual(leading.wholePips.lowerBound, 0)

        let trailing = Layout.viewport(rowWidth: 204, pipCount: 17, start: 12, sitsInControlRow: true)
        XCTAssertEqual(trailing.contentX, 176 - Layout.pipRowWidth(17))
        XCTAssertEqual(trailing.leadingFade, Layout.peek)
        XCTAssertEqual(trailing.trailingFade, 0)
        XCTAssertEqual(trailing.wholePips.upperBound, 17)
    }

    // MARK: - Fit

    func testARowShowsEveryPipWhileTheyFitBesideTheAddButton() {
        // 220pt fits 7 pips with "+" trailing; an 8th makes the row slide.
        XCTAssertTrue(Layout.allPipsFit(count: 7, availableWidth: 220))
        XCTAssertFalse(Layout.allPipsFit(count: 8, availableWidth: 220))
        XCTAssertEqual(Layout.visiblePipCount(pipCount: 7, availableWidth: 220), 7)

        let fitting = Layout.viewport(rowWidth: 220, pipCount: 7, start: 0, sitsInControlRow: false)
        XCTAssertFalse(fitting.hasOverflow)
        XCTAssertEqual(fitting.width, Layout.pipRowWidth(7))
        XCTAssertEqual(fitting.contentX, 0)
        XCTAssertEqual(fitting.wholePips, 0..<7)
    }

    func testAnOverflowingRowReservesBothPeeksWhereverItsWindowSits() {
        // 192pt left of the trailing slot, less 32pt for the two peeks: 5 pips.
        let count = Layout.visiblePipCount(pipCount: 17, availableWidth: 220)
        XCTAssertEqual(count, 5)
        for start in 0...12 {
            let viewport = Layout.viewport(rowWidth: 220, pipCount: 17, start: start, sitsInControlRow: false)
            XCTAssertTrue(viewport.hasOverflow)
            XCTAssertEqual(viewport.width, 192)
            XCTAssertEqual(viewport.wholePips, start..<(start + count), "the count must not change at \(start)")
        }
    }

    // MARK: - Sliding window

    func testSwitchesMoveOnlyFarEnoughToRevealTheSelection() {
        var start = 4
        for (index, expected) in [(6, 4), (7, 4), (8, 4), (7, 4), (4, 4), (3, 3),
                                  (8, 4), (9, 5), (16, 12), (0, 0)] {
            start = Layout.start(revealing: index, from: start, pipCount: 17,
                                 rowWidth: 220, sitsInControlRow: false)
            XCTAssertEqual(start, expected, "Switching to pip \(index)")
        }
    }

    func testResizeKeepsTheWindowUntilItMustMove() {
        // The row shows five, four, then six whole pips.
        func start(_ current: Int, width: CGFloat) -> Int {
            Layout.start(revealing: 8, from: current, pipCount: 10,
                         rowWidth: width, sitsInControlRow: false)
        }
        XCTAssertEqual(start(4, width: 220), 4)
        XCTAssertEqual(start(4, width: 168), 5)
        XCTAssertEqual(start(5, width: 224), 4)
        XCTAssertEqual(start(4, width: 320), 0)
    }

    func testControlRowKeepsAnExtraWholePipInPlace() {
        let row = Layout.viewport(rowWidth: 168, pipCount: 10, start: 2, sitsInControlRow: true)
        XCTAssertEqual(row.wholePips, 2..<7)
        XCTAssertEqual(Layout.start(revealing: 6, from: 2, pipCount: 10,
                                    rowWidth: 168, sitsInControlRow: true), 2)
        XCTAssertEqual(Layout.start(revealing: 7, from: 2, pipCount: 10,
                                    rowWidth: 168, sitsInControlRow: true), 3)
    }

    func testAWindowPastTheFirstPipShowsHalfOfThePipBeforeIt() {
        let atStart = Layout.viewport(rowWidth: 220, pipCount: 17, start: 0, sitsInControlRow: false)
        XCTAssertEqual(atStart.contentX, 0)
        XCTAssertEqual(atStart.leadingFade, 0)
        XCTAssertGreaterThan(atStart.trailingFade, 0)

        let middle = Layout.viewport(rowWidth: 220, pipCount: 17, start: 6, sitsInControlRow: false)
        // Pip 6 starts one peek in; pip 5 shows its trailing half before it.
        XCTAssertEqual(middle.contentX + 6 * Layout.step, Layout.peek)
        XCTAssertEqual(middle.contentX + 5 * Layout.step + Layout.itemWidth, Layout.itemWidth / 2)
        XCTAssertEqual(middle.leadingFade, Layout.peek)
        XCTAssertEqual(middle.trailingFade, 192 - Layout.peek - Layout.pipRowWidth(5))

        let atEnd = Layout.viewport(rowWidth: 220, pipCount: 17, start: 12, sitsInControlRow: false)
        XCTAssertEqual(atEnd.leadingFade, Layout.peek)
        XCTAssertEqual(atEnd.trailingFade, 0)
    }

    func testAWindowPastTheEndIsPulledBack() {
        let viewport = Layout.viewport(rowWidth: 220, pipCount: 17, start: 40, sitsInControlRow: false)
        XCTAssertEqual(viewport.wholePips, 12..<17)
    }

    func testASwipeBlendsTheWindowTowardItsTarget() {
        func viewport(_ progress: CGFloat) -> Layout.Viewport {
            Layout.viewport(rowWidth: 220, pipCount: 17, start: 0, target: 1, progress: progress,
                            sitsInControlRow: false)
        }
        XCTAssertEqual(viewport(0), Layout.viewport(rowWidth: 220, pipCount: 17, start: 0, sitsInControlRow: false))
        XCTAssertEqual(viewport(0.5).contentX, -0.5 * Layout.step + Layout.peek / 2)
        XCTAssertEqual(viewport(0.5).leadingFade, Layout.peek / 2)
        XCTAssertEqual(viewport(1).contentX,
                       Layout.viewport(rowWidth: 220, pipCount: 17, start: 1, sitsInControlRow: false).contentX)
    }
}
