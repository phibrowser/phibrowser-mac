// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import SnapKit

/// The trailing "+" tile of the pinned grid. Clicking it pins the focused
/// tab, so an empty grid always has a visible way to start a shortcut.
class PinnedAddItem: NSCollectionViewItem {
    static var reuseIdentifier: NSUserInterfaceItemIdentifier { .init(rawValue: "\(Self.self)") }

    var itemClicked: (() -> Void)?

    private var backgroundView: HoverableView!

    override func loadView() {
        view = PinnedGridItemView()
        view.wantsLayer = true

        backgroundView = HoverableView()
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = 6
        backgroundView.backgroundColor = .sidebarTabHovered
        backgroundView.hoveredColor = .sidebarTabHoveredColorEmphasized
        backgroundView.enableClickAnimation = true
        backgroundView.clickAction = { [weak self] in
            self?.itemClicked?()
        }

        let iconImageView = NSImageView()
        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.image = NSImage(
            systemSymbolName: "plus",
            accessibilityDescription: NSLocalizedString(
                "sidebar.pinnedTabs.addTile.accessibility",
                value: "Pin current tab",
                comment: "Accessibility label of the plus tile in the sidebar's pinned tab grid"
            )
        )
        iconImageView.contentTintColor = .secondaryLabelColor

        view.toolTip = NSLocalizedString(
            "sidebar.pinnedTabs.addTile.tooltip",
            value: "Pin current tab",
            comment: "Tooltip of the plus tile in the sidebar's pinned tab grid"
        )

        view.addSubview(backgroundView)
        backgroundView.addSubview(iconImageView)
        backgroundView.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        iconImageView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.size.equalTo(CGSize(width: 16, height: 16))
        }
    }
}
