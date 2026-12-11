// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

extension BrowserState {
    /// Puts ungrouped tabs that share a site into one tab group per site.
    ///
    /// Only plain tabs take part: pinned tabs, tabs already in a group, split
    /// panes and new-tab pages are left alone. A site needs at least
    /// `minimumTabsPerGroup` such tabs to get a group. Returns how many groups
    /// were created.
    @MainActor
    @discardableResult
    func groupTabsBySite(minimumTabsPerGroup: Int = 2) -> Int {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return 0 }

        var tabsBySite: [String: [Tab]] = [:]
        var siteOrder: [String] = []
        for tab in normalTabs where !tab.isPinned
            && tab.groupToken == nil
            && !tab.isNTP
            && splitGroup(forTabId: tab.guid) == nil {
            guard let site = Self.siteKey(forURLString: tab.url) else { continue }
            if tabsBySite[site] == nil { siteOrder.append(site) }
            tabsBySite[site, default: []].append(tab)
        }

        var created = 0
        for site in siteOrder {
            guard let tabs = tabsBySite[site], tabs.count >= minimumTabsPerGroup else { continue }
            let token = bridge.createGroupFromTabs(withWindowId: Int64(windowId),
                                                   tabIds: tabs.map { NSNumber(value: Int64($0.guid)) },
                                                   title: Self.groupTitle(forSite: site),
                                                   color: nil)
            guard !token.isEmpty else { continue }
            applyOptimisticGroupMembership(updates: tabs.map { (tabId: $0.guid, newToken: token) })
            created += 1
        }
        return created
    }

    /// The registrable-looking part of a page's host ("mail.google.com" ->
    /// "google.com", "bbc.co.uk" stays whole), or nil for a URL that is not a
    /// web page. A short public-suffix heuristic is enough here: a wrong guess
    /// only changes how two tabs are grouped.
    static func siteKey(forURLString urlString: String?) -> String? {
        guard let urlString,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let labels = host.split(separator: ".").map(String.init)
        // An IP address or a single-label host such as "localhost" is its own site.
        guard labels.count > 2, labels.contains(where: { Int($0) == nil }) else { return host }
        let last = labels[labels.count - 1]
        let secondLast = labels[labels.count - 2]
        // "co.uk", "com.au", "org.in": a two-letter country code behind a short generic label.
        let keep = (last.count == 2 && secondLast.count <= 3) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// "google.com" -> "Google".
    static func groupTitle(forSite site: String) -> String {
        let labels = site.split(separator: ".")
        let name = labels.count > 1 ? String(labels[labels.count - (labels.last?.count == 2 && labels.count > 2 ? 3 : 2)]) : site
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}
