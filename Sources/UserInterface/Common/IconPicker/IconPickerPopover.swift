// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit
import SwiftUI

/// The icon picker a context menu opens on the row it was opened from.
@MainActor
enum IconPickerPopover {
    private static var current: NSPopover?

    /// `anchorView` is ignored once it left `window`; the pointer's place is
    /// used then. `onChange` gets nil for Reset.
    @discardableResult
    static func show(selected: String?, in window: NSWindow, anchorView: NSView?,
                     onChange: @escaping (String?) -> Void) -> NSPopover? {
        guard let contentView = window.contentView else { return nil }
        let targetView = anchorView.flatMap { $0.window === window ? $0 : nil } ?? contentView
        let rect: NSRect
        if targetView === contentView {
            let point = contentView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            rect = NSRect(x: point.x, y: point.y, width: 1, height: 1)
        } else {
            rect = targetView.bounds
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 262, height: IconPicker.preferredHeight)
        popover.contentViewController = NSHostingController(rootView: IconPicker(
            selected: selected.flatMap { IconPickerSelection.fromStorageValue($0) },
            showsGroups: true,
            onReset: { [weak popover] in
                onChange(nil)
                popover?.performClose(nil)
            }
        ) { [weak popover] selection in
            onChange(selection.storageValue)
            popover?.performClose(nil)
        })
        current?.performClose(nil)
        current = popover
        RunLoop.main.perform(inModes: [.default]) { [weak targetView, weak popover] in
            guard let targetView, let popover, current === popover else { return }
            // Keeps the window under the picker from reacting to hover; see
            // `HoverShield`.
            if let window = targetView.window {
                HoverShield.cover(window, until: popover)
            }
            // Above the anchor, whichever way its coordinates run.
            popover.show(relativeTo: rect, of: targetView, preferredEdge: targetView.isFlipped ? .minY : .maxY)
        }
        return popover
    }
}

/// "Change Icon" for a pinned split or split bookmark: the icon of the whole
/// split, or of one of its pages.
@MainActor
enum SplitIconMenu {
    enum Target: Equatable {
        case split
        /// By slot, from the left or top.
        case pane(Int)

        init(tag: Int) {
            self = tag == 0 ? .split : .pane(tag - 1)
        }
    }

    /// The items carry a `Target` as their tag.
    static func makeItem(paneCount: Int, layout: SplitLayout, target: AnyObject, action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(
            title: NSLocalizedString("sidebar.splitContextMenu.changeIconSubmenu", value: "Change Icon",
                comment: "Pinned split and split bookmark context menu - Submenu to pick the icon of the whole split or of one page"),
            action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let split = NSMenuItem(
            title: NSLocalizedString("sidebar.splitContextMenu.changeWholeSplitIcon", value: "Whole Split…",
                comment: "Change Icon submenu of a split - Open the icon picker for the one icon that stands for the whole split"),
            action: action, keyEquivalent: "")
        split.target = target
        submenu.addItem(split)
        submenu.addItem(.separator())
        for slot in 0..<paneCount {
            let item = NSMenuItem(title: paneTitle(slot: slot, paneCount: paneCount, layout: layout),
                                  action: action, keyEquivalent: "")
            item.target = target
            item.tag = slot + 1
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    private static func paneTitle(slot: Int, paneCount: Int, layout: SplitLayout) -> String {
        guard paneCount == 2 else {
            return String(
                format: NSLocalizedString("sidebar.splitContextMenu.changePageIconAtPosition", value: "Page %d…",
                    comment: "Change Icon submenu of a split with three or four pages - Open the icon picker for one page; %d is its position from the left (or top when stacked), starting at 1"),
                slot + 1)
        }
        switch (layout == .horizontal, slot == 0) {
        case (true, true):
            return NSLocalizedString("sidebar.splitContextMenu.changeTopPageIcon", value: "Top Page…",
                comment: "Change Icon submenu of a stacked split - Open the icon picker for the top page")
        case (true, false):
            return NSLocalizedString("sidebar.splitContextMenu.changeBottomPageIcon", value: "Bottom Page…",
                comment: "Change Icon submenu of a stacked split - Open the icon picker for the bottom page")
        case (false, true):
            return NSLocalizedString("sidebar.splitContextMenu.changeLeftPageIcon", value: "Left Page…",
                comment: "Change Icon submenu of a side-by-side split - Open the icon picker for the left page")
        case (false, false):
            return NSLocalizedString("sidebar.splitContextMenu.changeRightPageIcon", value: "Right Page…",
                comment: "Change Icon submenu of a side-by-side split - Open the icon picker for the right page")
        }
    }
}
