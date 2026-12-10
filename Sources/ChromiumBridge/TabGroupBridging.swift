// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The tab-group operations `BrowserState` hands Chromium when it groups a
/// tab opened from a link, edits a group, or replays a group change for
/// Undo. Other group code still calls the bridge directly.
protocol TabGroupBridging {
    /// Creates a tab group from `tabIds` in the window `windowId`, named
    /// `title` in `color` (nil keeps Chromium's default). Returns the
    /// group's token, or nil when Chromium refused the batch.
    func createGroup(tabIds: [Int], title: String?, color: GroupColor?, windowId: Int) -> String?
    /// Adds `tabIds` to the group `token` in the window `windowId`.
    func addTabs(_ tabIds: [Int], toGroup token: String, windowId: Int)
    /// Takes `tabIds` out of their groups; a group whose last tab leaves closes.
    func removeTabsFromGroups(_ tabIds: [Int], windowId: Int)
    func setTitle(_ title: String, ofGroup token: String, windowId: Int)
    func setColor(_ color: GroupColor, ofGroup token: String, windowId: Int)
}

/// Forwards to the live Chromium bridge.
struct LiveTabGroupBridge: TabGroupBridging {
    private var bridge: PhiChromiumBridgeProtocol? { ChromiumLauncher.sharedInstance().bridge }

    func createGroup(tabIds: [Int], title: String?, color: GroupColor?, windowId: Int) -> String? {
        guard let bridge else { return nil }
        let token = bridge.createGroupFromTabs(withWindowId: Int64(windowId),
                                               tabIds: tabIds.map { NSNumber(value: Int64($0)) },
                                               title: title,
                                               color: color?.rawValue)
        return token.isEmpty ? nil : token
    }

    func addTabs(_ tabIds: [Int], toGroup token: String, windowId: Int) {
        bridge?.addTabsToGroup(withWindowId: Int64(windowId),
                               tabIds: tabIds.map { NSNumber(value: Int64($0)) },
                               tokenHex: token)
    }

    func removeTabsFromGroups(_ tabIds: [Int], windowId: Int) {
        bridge?.removeTabsFromGroup(withWindowId: Int64(windowId),
                                    tabIds: tabIds.map { NSNumber(value: Int64($0)) })
    }

    func setTitle(_ title: String, ofGroup token: String, windowId: Int) {
        bridge?.updateTabGroupTitle(withWindowId: Int64(windowId), tokenHex: token, title: title)
    }

    func setColor(_ color: GroupColor, ofGroup token: String, windowId: Int) {
        bridge?.updateTabGroupColor(withWindowId: Int64(windowId), tokenHex: token, color: color.rawValue)
    }
}
