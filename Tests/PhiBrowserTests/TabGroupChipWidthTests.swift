// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import XCTest
@testable import Phi

final class TabGroupChipWidthTests: XCTestCase {

    func test_named_expanded_includesCountBadge() {
        let width = TabGroupChipView.chipWidth(
            forTitle: "Work",
            hasUserSetTitle: true,
            memberCount: 5,
            isCollapsed: false
        )
        // leadingPad(6) + dot(16) + dotGap(6) + label("Work"@13pt~38) + safety(4)
        //   + countToLabelGap(6) + countBadge(~22) + rightPad(6)
        // ≈ 104. Allow ±20pt range for font measurement variance.
        XCTAssertGreaterThan(width, 84)
        XCTAssertLessThan(width, 125)
    }

    func test_named_collapsed_includesMosaicInsteadOfCount() {
        let expanded = TabGroupChipView.chipWidth(
            forTitle: "Work",
            hasUserSetTitle: true,
            memberCount: 5,
            isCollapsed: false
        )
        let collapsed = TabGroupChipView.chipWidth(
            forTitle: "Work",
            hasUserSetTitle: true,
            memberCount: 5,
            isCollapsed: true
        )
        let countWidth = ceil(("5" as NSString).size(withAttributes: [.font: TabGroupChipView.countFont]).width)
            + 2 * TabGroupChipView.countHorizontalPadding
        XCTAssertEqual(collapsed - expanded, TabGroupChipMosaicView.mosaicSize - countWidth, accuracy: 0.01)
    }

    func test_unnamed_expanded_skipsBadge() {
        let withBadge = TabGroupChipView.chipWidth(
            forTitle: "Blue · 5 tabs",
            hasUserSetTitle: true,
            memberCount: 5,
            isCollapsed: false
        )
        let withoutBadge = TabGroupChipView.chipWidth(
            forTitle: "Blue · 5 tabs",
            hasUserSetTitle: false,
            memberCount: 5,
            isCollapsed: false
        )
        XCTAssertGreaterThan(withBadge, withoutBadge,
            "User-named chip should be wider — it includes the count badge.")
    }

    func test_unnamed_collapsed_widensVersusExpanded() {
        // Unnamed group: expanded has no badge, collapsed has mosaic
        // → collapse widens the chip by mosaic + countToLabelGap.
        let expanded = TabGroupChipView.chipWidth(
            forTitle: "Blue · 5 tabs",
            hasUserSetTitle: false,
            memberCount: 5,
            isCollapsed: false
        )
        let collapsed = TabGroupChipView.chipWidth(
            forTitle: "Blue · 5 tabs",
            hasUserSetTitle: false,
            memberCount: 5,
            isCollapsed: true
        )
        let delta = collapsed - expanded
        // Mosaic 28 + gap 6 = 34. Allow ±3.
        XCTAssertEqual(delta, 34, accuracy: 3,
            "Collapsing an unnamed group should widen the chip by mosaic + gap.")
    }

    func test_collapsed_widthDoesNotDependOnMemberCount() {
        // Mosaic is fixed-size regardless of whether overflow shows
        // (overflow lives inside slot 3, not as separate text width
        // budget).
        let smallGroup = TabGroupChipView.chipWidth(
            forTitle: "Work",
            hasUserSetTitle: true,
            memberCount: 2,
            isCollapsed: true
        )
        let bigGroup = TabGroupChipView.chipWidth(
            forTitle: "Work",
            hasUserSetTitle: true,
            memberCount: 100,
            isCollapsed: true
        )
        XCTAssertEqual(smallGroup, bigGroup, accuracy: 0.5,
            "Collapsed chip width should be invariant to memberCount.")
    }

    func test_hitTestUsesParentCoordinates() {
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 240, height: 80))
        let chip = TabGroupChipView()
        chip.frame = CGRect(x: 48, y: 16, width: 120, height: TabGroupChipView.height)
        parent.addSubview(chip)

        let hit = parent.hitTest(CGPoint(x: 60, y: 24))

        XCTAssertTrue(hit === chip)
    }

    func test_clickingCollapsedMosaicTogglesCollapse() {
        let title = "Work"
        let width = TabGroupChipView.chipWidth(
            forTitle: title,
            hasUserSetTitle: true,
            memberCount: 5,
            isCollapsed: true
        )
        let chip = TabGroupChipView()
        chip.frame = CGRect(x: 0, y: 0, width: width, height: TabGroupChipView.height)
        chip.configure(
            token: "group-1",
            color: .blue,
            displayTitle: title,
            memberCount: 5,
            hasUserSetTitle: true,
            isCollapsed: true,
            memberFavicons: [nil, nil, nil, nil]
        )
        chip.layout()

        let collapseX = width - TabGroupChipView.labelRightPadding - TabGroupChipView.collapseControlSize
        let trailingX = collapseX - TabGroupChipView.collapseControlGap
        let mosaicX = trailingX - TabGroupChipMosaicView.mosaicSize
        let mosaicCenter = CGPoint(
            x: mosaicX + TabGroupChipMosaicView.mosaicSize / 2,
            y: TabGroupChipView.height / 2
        )

        var toggledToken: String?
        var clickedToken: String?
        chip.onCollapseToggle = { toggledToken = $0 }
        chip.onClick = { clickedToken = $0 }

        chip.mouseDown(with: mouseEvent(type: .leftMouseDown, location: mosaicCenter))
        chip.mouseUp(with: mouseEvent(type: .leftMouseUp, location: mosaicCenter))

        XCTAssertEqual(toggledToken, "group-1")
        XCTAssertNil(clickedToken)
    }

    private func mouseEvent(type: NSEvent.EventType, location: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
    }
}
