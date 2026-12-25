// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Geometry of the sidebar Spaces strip row: uniform pips on a fixed grid,
/// a viewport that slides along them, and one trailing slot for "+" or "…".
/// All x values are measured from the row's leading edge, inside its
/// horizontal padding.
enum SpacesStripRowLayout {
    static let itemWidth: CGFloat = 24
    static let itemHeight: CGFloat = 24
    static let spacing: CGFloat = 4
    static let step = itemWidth + spacing
    /// Half an icon plus the gap: what an overflowing row shows of the pip
    /// just outside its window, and how wide an edge fade is.
    static let peek = itemWidth / 2 + spacing

    static func pipRowWidth(_ count: Int) -> CGFloat {
        count <= 0 ? 0 : CGFloat(count) * itemWidth + CGFloat(count - 1) * spacing
    }

    /// Whether `count` pips all fit with "+" trailing. The row then shows
    /// every pip and never slides.
    static func allPipsFit(count: Int, availableWidth: CGFloat) -> Bool {
        pipRowWidth(count) <= availableWidth - itemWidth - spacing
    }

    /// Whole pips the row shows. An overflowing row reserves both edge peeks
    /// wherever its window sits, so the count never changes while it slides.
    static func visiblePipCount(pipCount: Int, availableWidth: CGFloat) -> Int {
        guard pipCount > 0 else { return 0 }
        if allPipsFit(count: pipCount, availableWidth: availableWidth) { return pipCount }
        let budget = availableWidth - itemWidth - spacing
        let peekAllowance = itemWidth + 2 * spacing
        var count = pipCount - 1
        while count > 1, pipRowWidth(count) + peekAllowance > budget { count -= 1 }
        return count
    }

    /// Keep the row still until the selected pip or creation slot needs revealing.
    static func start(revealing index: Int, from current: Int, pipCount: Int,
                      rowWidth: CGFloat, sitsInControlRow: Bool) -> Int {
        let visibleCount = visiblePipCount(pipCount: pipCount, availableWidth: rowWidth)
        guard visibleCount > 0, visibleCount < pipCount else { return 0 }
        let start = min(current, pipCount - visibleCount)
        var next = max(min(start, index), index - visibleCount + 1)
        guard sitsInControlRow else { return next }

        // The control row can fit extra whole pips in the space reserved for
        // peeks. Back off any unnecessary steps toward the current window.
        while next != start {
            let closer = next + (next > start ? -1 : 1)
            let window = viewport(rowWidth: rowWidth, pipCount: pipCount, start: closer, sitsInControlRow: true)
            guard window.wholePips.contains(index) else { break }
            next = closer
        }
        return next
    }

    /// The pip row's leading edge, from the viewport's, in the header's
    /// control row: flush right while every pip fits, otherwise centered on
    /// `activeCenter` but never past either end of the row.
    static func controlRowOffset(pipsWidth: CGFloat, viewportWidth: CGFloat, activeCenter: CGFloat) -> CGFloat {
        guard pipsWidth > viewportWidth else { return viewportWidth - pipsWidth }
        return min(0, max(viewportWidth - pipsWidth, viewportWidth / 2 - activeCenter))
    }

    struct Viewport: Equatable {
        var width: CGFloat
        /// The pip row's leading edge, from the viewport's.
        var contentX: CGFloat
        var leadingFade: CGFloat
        var trailingFade: CGFloat
        /// Pips run past the row: "…" takes the trailing slot.
        var hasOverflow: Bool
        /// Pips the row shows in full.
        var wholePips: Range<Int>
    }

    /// Where the viewport and the pip row sit for a window starting at
    /// `start`. `target` and `progress` blend toward another window while a
    /// swipe previews its Space.
    static func viewport(rowWidth: CGFloat, pipCount: Int, start: Int, target: Int? = nil,
                         progress: CGFloat = 0, sitsInControlRow: Bool) -> Viewport {
        let visibleCount = visiblePipCount(pipCount: pipCount, availableWidth: rowWidth)
        let hasOverflow = visibleCount < pipCount
        let start = min(start, max(0, pipCount - visibleCount))
        let target = target.map { min($0, max(0, pipCount - visibleCount)) } ?? start
        let position = CGFloat(start) + CGFloat(target - start) * progress
        let flexibleWidth = max(0, rowWidth - itemWidth - spacing)

        if sitsInControlRow {
            let pipsWidth = pipRowWidth(pipCount)
            let centeredPip = position + CGFloat(visibleCount / 2)
            let x = controlRowOffset(pipsWidth: pipsWidth, viewportWidth: flexibleWidth,
                                     activeCenter: centeredPip * step + itemWidth / 2)
            let first = max(0, Int(((-x - 0.5) / step).rounded(.up)))
            let last = min(pipCount - 1, Int(((flexibleWidth + 0.5 - itemWidth - x) / step).rounded(.down)))
            return Viewport(width: flexibleWidth, contentX: x,
                            leadingFade: x < -0.5 ? peek : 0,
                            trailingFade: x + pipsWidth > flexibleWidth + 0.5 ? peek : 0,
                            hasOverflow: hasOverflow,
                            wholePips: first <= last ? first..<(last + 1) : 0..<0)
        }

        func blended(_ a: Bool, _ b: Bool) -> CGFloat {
            (a ? peek : 0) * (1 - progress) + (b ? peek : 0) * progress
        }
        let leadingPeek = blended(start > 0, target > 0)
        let trailingPeek = blended(start + visibleCount < pipCount, target + visibleCount < pipCount)
        let width = hasOverflow ? flexibleWidth : pipRowWidth(visibleCount)
        return Viewport(width: width, contentX: -position * step + leadingPeek,
                        leadingFade: leadingPeek,
                        trailingFade: trailingPeek > 0 ? max(0, width - leadingPeek - pipRowWidth(visibleCount)) : 0,
                        hasOverflow: hasOverflow,
                        wholePips: start..<min(start + visibleCount, pipCount))
    }
}
