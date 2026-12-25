// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import SwiftUI
import SwiftData

extension SpaceSessionWindowController {
    @IBAction func newBrowserTab(_ sender: Any?) {
        // While the agent controls this Space, the watching user can't add tabs
        // to its workspace. This is the choke point for every New Tab affordance
        // — the sidebar "+" cell and floating button, the horizontal strip, and
        // ⌘T's command path — so gating here covers them all. Taking control
        // re-enables it. The agent creates tabs over CDP, not through here.
        if MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentOwned(browserState.spaceId) }) {
            return
        }
        let openNewTabPage = PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue()
        let focusingTabText = browserState.focusingTab?.guid ?? -1
        AppLogDebug(
            "[NativeTab] mac newBrowserTab " +
            "windowId=\(browserState.windowId) " +
            "openNewTabPage=\(openNewTabPage) " +
            "focusingTab=\(focusingTabText)"
        )
        if openNewTabPage {
            if browserState.isIncognito {
                browserState.enqueueNativeNTP()
            }
            browserState.createQuickLookupTab()
        } else {
            toggleOmniBox(fromAddressBar: false)
        }
    }

    func handleCloseTab() -> Bool {
        if searchTabsContainerViewController?.hasShown ?? false {
            searchTabsContainerViewController?.hideSearchTabs()
            return true
        }
        if omniBoxContainerViewController?.hasShown ?? false {
            omniBoxContainerViewController?.hideOmniBox()
            return true
        }
        if closeLibraryForCloseTab() {
            return true
        }
        // In multi-select mode Cmd+W closes the whole selection instead of
        // letting Chromium close only the active tab.
        if browserState.multiSelection.isActive {
            browserState.closeMultiSelectedTabs()
            return true
        }
        return false
    }

    @IBAction func openLocationBar(_ sender: Any?) {
        var addressView = sender as? NSView
        if addressView == nil,
           PhiPreferences.GeneralSettings.loadLayoutMode() != .performance {
            addressView = mainSplitViewController.webContentContainerViewController.addressBarAnchorView
        }
        toggleOmniBox(fromAddressBar: true, addressView: addressView)
    }

    /// The omnibox that picks the pane of `BrowserState.pendingSplitPreview`.
    /// Without it nothing could end the preview, so it ends here instead.
    func presentSplitPreviewOmniBox() {
        if omniBoxContainerViewController?.hasShown == true {
            omniBoxContainerViewController?.representAsSplitPanePicker()
        } else {
            toggleOmniBox(fromAddressBar: false)
        }
        if omniBoxContainerViewController?.hasShown != true {
            browserState.endSplitPreview()
        }
    }

    @objc func toggleSearchTabs() {
        toggleSearchTabs(presentation: .centered)
    }

    func toggleSearchTabs(attachedTo anchorView: NSView) {
        toggleSearchTabs(presentation: .attached(anchorView: anchorView))
    }

    private func toggleSearchTabs(presentation: SearchTabsPresentation) {
        if searchTabsContainerViewController?.hasShown ?? false {
            searchTabsContainerViewController?.hideSearchTabs()
            return
        }

        if omniBoxContainerViewController?.hasShown ?? false {
            omniBoxContainerViewController?.hideOmniBox()
        }

        if searchTabsContainerViewController == nil {
            searchTabsContainerViewController = SearchTabsContainerViewController(
                browserState: browserState,
                superView: searchTabsBackgroundView
            )
        }

        // Include the shell's sidebar in anchor positioning and background clicks.
        // The session still owns the overlay and dismisses it in concealFromShell.
        let hostView = isHosted ? shellSplit?.view : contentViewController?.view
        guard let contentView = hostView else {
            return
        }

        contentView.addSubview(searchTabsBackgroundView)
        searchTabsBackgroundView.snp.remakeConstraints { make in
            make.edges.equalToSuperview()
        }

        if let containerView = searchTabsContainerViewController?.view,
           containerView.superview == nil {
            searchTabsBackgroundView.addSubview(containerView)
            containerView.snp.makeConstraints { make in
                make.edges.equalToSuperview()
            }
        }

        searchTabsContainerViewController?.showSearchTabs(presentation: presentation)
    }
}

extension BrowserState {
    func selectTabWithIndex(_ index: Int) {
        guard index >= 0 else {
            return
        }

        // A split takes one position in every section, as it takes one row in the sidebar.
        let pinnedUnits = pinnedTabUnits()
        let normalUnits = normalTabUnits()

        if index < pinnedUnits.count {
            openOrFocusPinnedTab(pinnedUnits[index])
            return
        }

        let afterPinned = index - pinnedUnits.count
        if afterPinned < visibleBookmarkTabs.count {
            openBookmark(visibleBookmarkTabs[afterPinned])
            return
        }

        let afterBookmarks = afterPinned - visibleBookmarkTabs.count
        if afterBookmarks < normalUnits.count, let wrapper = normalUnits[afterBookmarks].webContentWrapper {
            wrapper.setAsActiveTab()
        }
    }

    private func pinnedTabUnits() -> [Tab] {
        var units: [Tab] = []
        var consumedDBGuids = Set<String>()
        for tab in pinnedTabs {
            guard let dbGuid = tab.guidInLocalDB, !consumedDBGuids.contains(dbGuid) else { continue }
            units.append(tab)
            consumedDBGuids.formUnion(pinnedSplitDBGuids(forPinnedTab: tab) ?? [dbGuid])
        }
        return units
    }

    /// A split drawn as one cell is represented by its first pane in slot order.
    private func normalTabUnits() -> [Tab] {
        var units: [Tab] = []
        var consumedTabIds = Set<Int>()
        for tab in normalTabs where !consumedTabIds.contains(tab.guid) {
            guard let panes = mergedSplitPanes(containing: tab) else {
                units.append(tab)
                continue
            }
            consumedTabIds.formUnion(panes.map(\.guid))
            units.append(panes[0])
        }
        return units
    }

    /// The panes, in slot order, when the split of `tab` is drawn as one cell. Mirrors
    /// `TabStrip.normalSplitCollapseInfo` in Comfortable layout, and otherwise
    /// `TabSectionController.ungroupedPanes` / `TabGroupCellView.memberRows`.
    private func mergedSplitPanes(containing tab: Tab) -> [Tab]? {
        guard let group = splitGroup(forTabId: tab.guid), !group.isPinned else { return nil }
        let indices = group.tabIds.compactMap { id in normalTabs.firstIndex(where: { $0.guid == id }) }
        guard indices.count == group.paneCount, indices.count >= 2 else { return nil }
        let panes = indices.map { normalTabs[$0] }
        guard Set(panes.map(\.groupToken)).count == 1 else { return nil }
        if layoutMode.isTraditional {
            let isConsecutiveInSlotOrder = indices.enumerated().allSatisfy { $1 == indices[0] + $0 }
            return isConsecutiveInSlotOrder ? panes : nil
        }
        guard tab.groupToken != nil else { return panes }
        let sorted = indices.sorted()
        let isContiguous = zip(sorted, sorted.dropFirst()).allSatisfy { $1 == $0 + 1 }
        return isContiguous ? panes : nil
    }

    enum SwitchTabDirection {
        case back, forward, last
    }

    func swicthTab(_ dir: SwitchTabDirection) {
        guard let current = focusingTab, !tabs.isEmpty else {
            return
        }

        struct Candidate {
            let focus: () -> Void
            let matchesCurrent: (Tab) -> Bool
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(pinnedTabs.count + visibleBookmarkTabs.count + normalTabs.count)

        // 1) pinned (may open if not opened)
        for pinned in pinnedTabs {
            candidates.append(.init(
                focus: { [weak self] in self?.openOrFocusPinnedTab(pinned) },
                matchesCurrent: { current in
                    if pinned.guid == current.guid { return true }
                    if let a = pinned.guidInLocalDB, let b = current.guidInLocalDB, !a.isEmpty, a == b { return true }
                    return false
                }
            ))
        }

        // 2) visible bookmarks (opened or not) ordered by sidebar visibility
        for bookmark in visibleBookmarkTabs {
            // An opened split bookmark steps through its panes, like pinned and normal splits.
            if let splitId = splitBookmarkBindings[bookmark.guid],
               let group = splits.first(where: { $0.id == splitId }) {
                let panes = group.tabIds.compactMap { id in tabs.first(where: { $0.guid == id }) }
                if !panes.isEmpty {
                    for pane in panes {
                        candidates.append(.init(
                            focus: { [weak self] in
                                guard let self else { return }
                                MainActor.assumeIsolated { self.clearGroupOverview() }
                                self.localStore.bookmarkStore.submit(.markSeen(id: bookmark.guid, at: Date()))
                                pane.webContentWrapper?.setAsActiveTab()
                            },
                            matchesCurrent: { $0.guid == pane.guid }
                        ))
                    }
                    continue
                }
            }
            candidates.append(.init(
                focus: { [weak self] in self?.openBookmark(bookmark) },
                matchesCurrent: { current in
                    if self.bookmarkGuidBacking(current) == bookmark.guid { return true }
                    if bookmark.chromiumTabGuid != -1, bookmark.chromiumTabGuid == current.guid { return true }
                    return false
                }
            ))
        }

        // 3) normal open tabs
        for tab in normalTabs {
            candidates.append(.init(
                focus: { tab.webContentWrapper?.setAsActiveTab() },
                matchesCurrent: { current in
                    if tab.guid == current.guid { return true }
                    if let a = tab.guidInLocalDB, let b = current.guidInLocalDB, !a.isEmpty, a == b { return true }
                    return false
                }
            ))
        }

        guard !candidates.isEmpty else { return }

        guard let currentIndex = candidates.firstIndex(where: { $0.matchesCurrent(current) }) else {
            // If current isn't in our candidate list (rare), fall back to first.
            candidates.first?.focus()
            return
        }

        switch dir {
        case .last:
            // Like Cmd+1…8, the last position is a whole split.
            selectTabWithIndex(pinnedTabUnits().count + visibleBookmarkTabs.count + normalTabUnits().count - 1)
        case .forward:
            let next = (currentIndex + 1) % candidates.count
            candidates[next].focus()
        case .back:
            let prev = (currentIndex - 1 + candidates.count) % candidates.count
            candidates[prev].focus()
        }
    }
}

extension SpaceSessionWindowController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if BrowserWindowControllersManager.shared
            .isGuestTransitionInteractionBlocked {
            return false
        }
        if menuItem.action == #selector(closeOther(_:)) {
            guard let tab = menuItem.representedObject as? Tab,
                  browserState.isCurrentTabCloseAnchor(tab) else {
                return false
            }
            return !browserState.otherTabCloseCandidates(keeping: [tab.guid]).isEmpty
        }
        if menuItem.action == #selector(closeTabsInDirection(_:)) {
            guard let tab = menuItem.representedObject as? Tab,
                  browserState.isCurrentTabCloseAnchor(tab),
                  let direction = BrowserState.TabCloseDirection(rawValue: menuItem.tag) else { return false }
            return !browserState.directionalTabCloseCandidates(anchoredAt: [tab.guid], direction: direction).isEmpty
        }
        return true
    }

    @objc func myCopyLink(_ item: NSMenuItem) {
        guard let item = item.representedObject as? WebContentRepresentable, let url = item.url else {
            return
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(URLProcessor.phiBrandEnsuredUrlString(url), forType: .string)
    }

    @objc func closeTab(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab else {
            return
        }

        // Split cells render every pane as a single merged item, so Close on
        // that cell should dispose of all its live Chromium tabs (the split
        // dissolves as a side-effect). Pinned records stay in place, matching
        // Close-on-a-pinned-tab behavior.
        //   - Live path: menu fires off a live tab in a `SplitGroup` (pinned
        //     or not).
        //   - Persisted path: menu fires off a pinned record whose split is
        //     tracked persistently; any pane may be live.
        let liveTabs: [Tab]
        if let group = browserState.splitGroup(forTabId: tab.guid) {
            liveTabs = group.tabIds
                .compactMap { id in browserState.tabs.first(where: { $0.guid == id }) }
        } else if let dbGuid = tab.guidInLocalDB, !dbGuid.isEmpty,
                  let pinnedSelf = browserState.pinnedTabs.first(where: { $0.guidInLocalDB == dbGuid }),
                  let dbGuids = browserState.pinnedSplitDBGuids(forPinnedTab: pinnedSelf) {
            liveTabs = dbGuids
                .compactMap { db in browserState.tabs.first(where: { $0.guidInLocalDB == db }) }
        } else {
            liveTabs = []
        }

        if !liveTabs.isEmpty {
            browserState.expectUndoableClose(of: liveTabs)
            // Close inactive panes first so the IDC_CLOSE_TAB path in
            // `Tab.close()` lands on whichever pane is still focused.
            for pane in liveTabs where !pane.isActive {
                pane.close(recordingUndo: false)
            }
            for pane in liveTabs where pane.isActive {
                pane.close(recordingUndo: false)
            }
            return
        }

        tab.close()
    }

    @objc func closeOther(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab,
              browserState.isCurrentTabCloseAnchor(tab) else {
            return
        }
        browserState.closeTabs(keeping: [tab.guid])
    }

    @objc func closeTabsInDirection(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab,
              browserState.isCurrentTabCloseAnchor(tab),
              let direction = BrowserState.TabCloseDirection(rawValue: item.tag) else { return }
        browserState.closeTabs(browserState.directionalTabCloseCandidates(
            anchoredAt: [tab.guid], direction: direction))
    }

    @objc func togglePin(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab else {
            return
        }
        browserState.toggleTabPinStatus(tab.guid, guidInDB: tab.guidInLocalDB)
    }

    @objc func togglePinSplit(_ item: NSMenuItem) {
        guard let splitId = item.representedObject as? String else {
            return
        }
        browserState.toggleSplitPinStatus(splitId)
    }

    /// Closed-pinned-split unpin. `representedObject` is a `[leftDB, rightDB]`
    /// pair (the two persisted `guidInLocalDB`s of the pinned split). Used by
    /// the right-click menu on a pinned-split cell whose live `SplitGroup`
    /// hasn't been recreated yet (neither pane is currently open).
    @MainActor
    @objc func unpinClosedPinnedSplit(_ item: NSMenuItem) {
        guard let dbGuids = item.representedObject as? [String], dbGuids.count >= 2 else {
            return
        }
        browserState.unpinClosedPinnedSplit(dbGuids: dbGuids, insertionIndex: browserState.newTabPositionIndex)
    }

}
