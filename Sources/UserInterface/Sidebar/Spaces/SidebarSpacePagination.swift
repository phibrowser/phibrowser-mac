// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CoreGraphics
import Foundation

enum SidebarSpaceStripPosition: String {
    case top
    case bottom
}

/// Bottom switcher geometry depends only on the row width and Space count.
/// In dot mode the hovered or active icon replaces a dot at its fixed center.
struct SidebarSpacePagination {
    enum Mode: Equatable {
        case dots
        case icons
    }

    static let edgeInset: CGFloat = 10
    static let minDotSlotWidth: CGFloat = 14
    static let expandedSlotWidth: CGFloat = 22
    static let minIconSlotWidth: CGFloat = 24
    static let maxIconSlotWidth: CGFloat = 32

    static func viewportWidth(for rowWidth: CGFloat) -> CGFloat {
        guard rowWidth.isFinite else { return 0 }
        return max(0, rowWidth - 2 * edgeInset)
    }

    static func mode(count: Int, rowWidth: CGFloat) -> Mode {
        CGFloat(count) * minIconSlotWidth <= viewportWidth(for: rowWidth) ? .icons : .dots
    }

    /// Whole points, so icons stay on the pixel grid.
    static func iconSlotWidth(count: Int, rowWidth: CGFloat) -> CGFloat {
        guard count > 0 else { return maxIconSlotWidth }
        return min(maxIconSlotWidth, floor(viewportWidth(for: rowWidth) / CGFloat(count)))
    }

    /// Hover and selection backgrounds keep a 1pt gap inside their slot.
    static func backgroundSize(forSlotWidth slotWidth: CGFloat) -> CGSize {
        let width = min(30, slotWidth - 2)
        return CGSize(width: width, height: min(26, width))
    }

    /// The Space whose icon a dot row shows: the hovered one, else the active one.
    static func expandedIndex(hovered: Int?, active: Int?) -> Int? {
        hovered ?? active
    }

    private let count: Int
    private let leading: CGFloat
    private let width: CGFloat
    let viewport: CGFloat
    let mode: Mode
    let step: CGFloat
    let maxScrollOffset: CGFloat

    init(count: Int, rowWidth: CGFloat) {
        self.count = count
        viewport = Self.viewportWidth(for: rowWidth)
        let contentWidth: CGFloat
        mode = Self.mode(count: count, rowWidth: rowWidth)
        switch mode {
        case .icons:
            width = Self.iconSlotWidth(count: count, rowWidth: rowWidth)
            step = width
            contentWidth = width * CGFloat(count)
        case .dots:
            // Reserve room for the icon at either end. The other centers
            // share the remaining width, with the same minimum spacing as before.
            width = max(Self.expandedSlotWidth, viewport / CGFloat(count))
            let gaps = CGFloat(count - 1)
            contentWidth = max(viewport, width + gaps * Self.minDotSlotWidth)
            step = gaps > 0 ? (contentWidth - width) / gaps : width
        }
        leading = max(0, (viewport - contentWidth) / 2)
        maxScrollOffset = max(0, contentWidth - viewport)
    }

    /// The full icon footprint, including the room needed when a dot becomes an icon.
    func frame(at index: Int, scrollOffset: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: leading + CGFloat(index) * step - scrollOffset, y: 0, width: width, height: height)
    }

    /// Adjacent icon footprints can overlap. Split their hit areas at the midpoint.
    func index(at x: CGFloat, scrollOffset: CGFloat) -> Int? {
        guard x >= 0, x < viewport else { return nil }
        let local = x + scrollOffset - leading
        guard count > 0, local >= 0, local < CGFloat(count - 1) * step + width else { return nil }
        let nearest = floor((local - width / 2) / step + 0.5)
        return min(count - 1, max(0, Int(nearest)))
    }

    /// Move only far enough to reveal the active icon, including at the row ends.
    func scrollOffset(revealing index: Int?, current: CGFloat) -> CGFloat {
        guard let index, (0..<count).contains(index) else { return min(max(0, current), maxScrollOffset) }
        let icon = frame(at: index, scrollOffset: 0, height: 0)
        let offset = min(icon.minX, max(current, icon.maxX - viewport))
        return min(max(0, offset), maxScrollOffset)
    }
}
