// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import SwiftUI
import SwiftData

extension SpaceSessionController {
    @IBAction func newBrowserTab(_ sender: Any?) {
        guard (browserState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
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
    
    /// Omnibox "New tab behavior": a window with nothing in it gets no
    /// auto-created tab — Chromium puts it in placeholder mode instead, whether
    /// the last tab just closed, a Space was opened empty, or ⌘N opened a new
    /// window — and this opens the omnibox over the placeholder, as ⌘T would.
    /// Under New Tab Page nothing happens here: those windows get a tab.
    /// A window not yet on screen (a spawn before its reveal) owes the open
    /// until `completePresentationInShell` or the first key-window pass.
    func openOmniBoxForEmptyWindowIfConfigured() {
        guard browserState.isInPlaceholderMode,
              !PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue(),
              !MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentOwned(browserState.spaceId) }) else {
            omniBoxOwedForEmptyWindow = false
            return
        }
        guard isPresentedOrLegacy, window?.isVisible == true else {
            omniBoxOwedForEmptyWindow = true
            return
        }
        omniBoxOwedForEmptyWindow = false
        // One turn later: placeholder entry is delivered inside Chromium's
        // strip mutation (or the spawn's synchronous bridge call), and the
        // omnibox must not mount mid-callback.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.browserState.isInPlaceholderMode, self.isPresentedOrLegacy,
                  self.omniBoxContainerViewController?.hasShown != true else { return }
            self.toggleOmniBox(fromAddressBar: false)
        }
    }

    func handleCloseTab() -> Bool {
        if dismissLibraryIfVisible() { return true }
        if searchTabsContainerViewController?.hasShown ?? false {
            searchTabsContainerViewController?.hideSearchTabs()
            return true
        }
        if omniBoxContainerViewController?.hasShown ?? false {
            omniBoxContainerViewController?.hideOmniBox()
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
    
    @IBAction func sharePage(_ sender: Any?) {
        guard let url = PageSharingPresenter.shareableURL(for: browserState.pageCommandTarget),
              let contentView = window?.contentView else {
            return
        }
        // The header's address bar anchor only exists in layouts that show
        // navigation at the top. The performance layout has no header, and
        // an anchor left over from a previous layout is off-window — the
        // picker would silently not appear — so drop down from the top of
        // the content view there instead.
        let headerAnchor = mainSplitViewController.webContentContainerViewController.addressBarAnchorView
        let headerAnchorUsable = PhiPreferences.GeneralSettings.loadLayoutMode().showsNavigationAtTop
            && headerAnchor?.window === window
        if headerAnchorUsable, let headerAnchor {
            PageSharingPresenter.share(url: url, anchorView: headerAnchor)
        } else {
            // A 1×1 rect just inside the top edge: a rect outside the view's
            // bounds is not a valid popover anchor.
            let topCenter = NSRect(x: contentView.bounds.midX - 0.5, y: contentView.bounds.maxY - 1, width: 1, height: 1)
            PageSharingPresenter.share(url: url, anchorView: contentView, relativeTo: topCenter)
        }
    }

    @IBAction func openLocationBar(_ sender: Any?) {
        guard (browserState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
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

    @IBAction func selectTabWithIndex(_ index: Int) {
        browserState.selectTabWithIndex(index)
    }
    
    @objc func toggleOmniBox(fromAddressBar: Bool, addressView: NSView? = nil) {
        guard (browserState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
        if searchTabsContainerViewController?.hasShown ?? false {
            searchTabsContainerViewController?.hideSearchTabs()
        }

        if omniBoxContainerViewController?.hasShown ?? false == false {
            if omniBoxContainerViewController == nil {
                omniBoxContainerViewController = OmniBoxContainerViewController(
                    browserState: browserState,
                    superView: omnibackgroundView,
                    centeredHorizontalInset: centeredOmniBoxHorizontalInset
                )
            }
            omniBoxContainerViewController?.omniBoxController?.beginOpenTrace(
                trigger: fromAddressBar ? "address-bar" : "omnibox",
                addressViewPresent: addressView != nil
            )
            
            // The omnibox lives in the window's own tree, like tab search and
            // the Peek and Reader overlays it can open above. Its backdrop
            // owns nothing but the box: a click anywhere else lands on the
            // real control and dismisses the omnibox at the same time.
            omnibackgroundView.clickThroughOutside = { [weak self] in
                self?.omniBoxContainerViewController?.omniBoxController?.view
            }
            omnibackgroundView.clickedThroughOutside = { [weak self] in
                // One turn later: the click is mid-dispatch to the view
                // beneath, and the overlay must not leave the hierarchy
                // under it.
                DispatchQueue.main.async {
                    guard let container = self?.omniBoxContainerViewController,
                          container.hasShown else { return }
                    container.hideOmniBox()
                }
            }
            guard let hostView = isHosted ? shellSplit?.view : contentViewController?.view else {
                AppLogWarn("[Omnibox] cannot present without a host for window \(windowId)")
                return
            }
            // Resolve the shell and address-bar geometry before mounting
            // the overlay or asking its text field to become first responder.
            hostView.layoutSubtreeIfNeeded()
            omnibackgroundView.frame = hostView.bounds
            hostView.addSubview(omnibackgroundView)
            omnibackgroundView.snp.remakeConstraints { make in
                make.edges.equalToSuperview()
            }

            // Add omniBox container to background view
            if let containerView = omniBoxContainerViewController?.view {
                containerView.frame = omnibackgroundView.bounds
                omnibackgroundView.addSubview(containerView)
                containerView.snp.remakeConstraints { make in
                    make.edges.equalToSuperview()
                }
            }
            hostView.layoutSubtreeIfNeeded()
            if fromAddressBar {
                if browserState.groupOverviewState != nil {
                    omniBoxContainerViewController?.omniBoxController?
                        .updateStatusForGroupOverview()
                } else if let tab = browserState.pageCommandTarget {
                    // The page in front of the user — the peek when one is
                    // up, else the focused tab: Cmd+L shows, selects and
                    // copies its URL, and a submission navigates it.
                    omniBoxContainerViewController?.omniBoxController?.updateStatus(
                        with: tab,
                        suppressAutomaticSearch: true
                    )
                }
            }
            omniBoxContainerViewController?.showOmniBox(fromAddressBar: fromAddressBar, addressView: addressView)
        } else if omniBoxContainerViewController?.omniBoxController?.openningFromCurrenTab == false,
                  fromAddressBar,
                  addressView == nil {
            // `Cmd+L` while already open should refill the current tab state.
            omniBoxContainerViewController?.omniBoxController?.beginOpenTrace(
                trigger: "address-bar-refill",
                addressViewPresent: false
            )
            if browserState.groupOverviewState != nil {
                omniBoxContainerViewController?.omniBoxController?
                    .updateStatusForGroupOverview()
                omniBoxContainerViewController?.omniBoxController?.requestAtonce(source: .manualRefresh)
            } else if let tab = browserState.pageCommandTarget {
                omniBoxContainerViewController?.omniBoxController?.updateStatus(
                    with: tab,
                    suppressAutomaticSearch: true
                )
                omniBoxContainerViewController?.omniBoxController?.requestAtonce(source: .manualRefresh)
            }
        } else {
            // Already showing, just hide it
            omniBoxContainerViewController?.hideOmniBox(fromAddressBar: fromAddressBar)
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
    
    @IBAction func toggleBookmark(_ sender: Any?) {
        let state = browserState
        
        guard state.isIncognito == false else { return }
        
        // The peek in front of the focused tab when one is up — the page the
        // user is looking at, not the opener behind the panel.
        guard let tab = state.pageCommandTarget,
              let url = tab.url, !url.isEmpty else { return }

        // When the focused tab is a pane of a split, bookmark the whole split
        // (matching the right-click "Add Split to Bookmark"), keyed off the
        // split's first pane so the toggle round-trips with `openBookmark`.
        //
        // Saving never blocks the page: the result is a non-modal toast whose
        // Edit button opens the editor on demand. A repeat press finds the
        // existing bookmark, so it never creates a duplicate.
        if let group = state.splitGroup(forTabId: tab.guid),
           let primaryTab = state.tabs.first(where: { $0.guid == group.firstTabId }),
           let primaryURL = primaryTab.url, !primaryURL.isEmpty {
            let alreadyBookmarked = state.bookmarkManager.findSplitBookmark(byPrimaryURL: primaryURL) != nil
            guard alreadyBookmarked || state.addSplitBookmarkFromTab(tab, bindLiveSplit: false) else { return }
            showBookmarkSavedToast(alreadyBookmarked: alreadyBookmarked) { manager in
                manager.findSplitBookmark(byPrimaryURL: primaryURL)
            }
            return
        }

        let alreadyBookmarked = state.bookmarkManager.findBookmark(byURL: url) != nil
        if !alreadyBookmarked {
            state.bookmarkManager.addBookmark(title: tab.title,
                                              url: url,
                                              faviconData: tab.liveFaviconData ?? tab.cachedFaviconData)
        }
        showBookmarkSavedToast(alreadyBookmarked: alreadyBookmarked) { manager in
            manager.findBookmark(byURL: url)
        }
    }

    /// Resolves the bookmark when Edit is clicked rather than up front: a new
    /// bookmark reaches the tree asynchronously, and it may be gone by then.
    private func showBookmarkSavedToast(alreadyBookmarked: Bool,
                                        resolveBookmark: @escaping (BookmarkManager) -> Bookmark?) {
        OverlayToastCenter.shared.showBookmarkSavedConfirmation(
            alreadyBookmarked: alreadyBookmarked,
            in: browserState
        ) { [weak self] in
            guard let self,
                  let bookmark = resolveBookmark(self.browserState.bookmarkManager) else { return }
            self.presentBookmarkEditor(for: bookmark)
        }
    }
    
    @IBAction func reload(_ sender: Any) {
        browserState.pageCommandTarget?.reload()
    }
    
    /// will be called by PhiApplication.sendEvent
    @IBAction func goBack(_ sender: Any?) {
        guard !AgentAnimationManager.shared.isActive(for: browserState.focusingTab?.guid ?? 0) else {
            return
        }
        if browserState.closePeekForBackForwardNavigation() { return }
        if browserState.closeReaderOverlayForBackForwardNavigation() { return }
        browserState.focusingTab?.goBack()
    }

    @IBAction func goForward(_ sender: Any?) {
        guard !AgentAnimationManager.shared.isActive(for: browserState.focusingTab?.guid ?? 0) else {
            return
        }
        if browserState.closePeekForBackForwardNavigation() { return }
        if browserState.closeReaderOverlayForBackForwardNavigation() { return }
        browserState.focusingTab?.goForward()
    }

    private func presentBookmarkEditor(for bookmark: Bookmark) {
        let state = browserState
        let bookmarkGuid = bookmark.guid
        let originalParentGuid = bookmark.parent?.guid
        // Pass the existing secondary URL and title into the editor so a split
        // bookmark shows the Left/Right name + URL fields and preserves the
        // values when those rows are left untouched.
        let initialSecondaryUrl = bookmark.secondaryUrl
        let initialSecondaryTitle = bookmark.secondaryTitle

        EditPinnedTabPresenter.presentModal(
            mode: .editOrMoveBookmark,
            title: bookmark.title,
            urlString: bookmark.url ?? "",
            secondaryUrlString: initialSecondaryUrl,
            secondaryTitleString: initialSecondaryTitle,
            extraPanes: bookmark.splitExtraPanes,
            modelContainer: state.localStore.container,
            profileId: state.profileId,
            spaceId: state.spaceId,
            initialFolderGuid: originalParentGuid,
            from: window,
            onRemove: {
                state.bookmarkManager.removeBookmark(bookmark)
            },
            onCreateFolder: { folderName in
                let guid = UUID().uuidString
                state.localStore.createDirectory(
                    title: folderName, profileId: state.profileId,
                    parentId: nil, guid: guid, spaceId: state.spaceId
                )
                return guid
            },
            onSave: { result in
                // Use double-optional for the split fields: `.none` leaves them
                // alone (non-split bookmark untouched), `.some(value)` writes —
                // including `.some("")` to clear.
                let secondaryUrlUpdate: String?? = (initialSecondaryUrl == nil) ? nil : .some(result.secondaryUrl ?? "")
                let secondaryTitleUpdate: String?? = (initialSecondaryUrl == nil) ? nil : .some(result.secondaryTitle ?? "")
                state.undoGesture(BookmarkEditUndoCommand.editActionName) {
                    state.bookmarkManager.updateBookmark(
                        guid: bookmarkGuid,
                        title: result.title,
                        url: result.url,
                        secondaryUrl: secondaryUrlUpdate,
                        secondaryTitle: secondaryTitleUpdate,
                        splitExtraPanes: result.extraPanes
                    )
                    if let newParentGuid = result.parentFolderGuid,
                       newParentGuid != originalParentGuid {
                        if let targetFolder = state.bookmarkManager.bookmark(withGuid: newParentGuid) {
                            state.bookmarkManager.moveBookmark(bookmark, to: targetFolder)
                        } else {
                            state.localStore.moveBookmark(
                                bookmarkGuid, profileId: state.profileId,
                                to: newParentGuid, newIndex: Int.max
                            )
                        }
                    }
                }
            }
        )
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
                                self.localStore.updateLastSeen(bookmark.guid)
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

extension SpaceSessionController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if SpaceSessionControllersManager.shared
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

    @objc func renameTab(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab,
              browserState.canRenameTitle(tab) else { return }
        browserState.beginTitleEditing(for: tab)
    }

    @objc func restoreTabName(_ item: NSMenuItem) {
        guard let tab = item.representedObject as? Tab,
              browserState.canRenameTitle(tab) else { return }
        browserState.renameTab(tab, to: "")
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
    
    
    @discardableResult
    func showFeedbackWindow(
        crashContextTab: Tab? = nil,
        previousSessionCrash: PreviousSessionCrashContext? = nil
    ) -> Bool {
        let identifier = NSUserInterfaceItemIdentifier("Phi Feedback Window")
        // Check if about window already exists
        if let existingWindow = NSApp.windows.first(where: { $0.identifier == identifier }) {
            // The feedback window is app-global; rebind it to the window now
            // reopening it so the report's window-scoped context (Chromium system
            // logs, focusingTab fallback) follows the current window, then refresh
            // the crash context (else it keeps the previously-shown tab's url/title).
            if let fvc = existingWindow.contentViewController as? FeedbackViewController {
                if let previousSessionCrash {
                    guard !existingWindow.isVisible, !existingWindow.isMiniaturized,
                          fvc.setPreviousSessionCrash(previousSessionCrash) else { return false }
                }
                fvc.rebindHost(self)
                fvc.setCrashContextTab(crashContextTab)
            }
            existingWindow.makeKeyAndOrderFront(nil)
            return true
        }

        let vc = FeedbackViewController(host: self)
        if let previousSessionCrash {
            vc.setPreviousSessionCrash(previousSessionCrash)
        }
        vc.setCrashContextTab(crashContextTab)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 580),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = identifier
        window.center()
        window.isReleasedWhenClosed = false
        window.title = NSLocalizedString("app.feedback.windowTitle", value: "Send Feedback to Phi", comment: "Feedback window - Window title for feedback submission")
        window.contentViewController = vc
        window.delegate = vc
        window.makeKeyAndOrderFront(nil)
        return true
    }
    
    /// The import window is a singleton and is not released when it closes, so
    /// this identifier is how its re-invocation path finds it again.
    static let importWindowIdentifier =
        NSUserInterfaceItemIdentifier("Phi Import Data Window")

    /// The import window is on screen, or an import it started is still going
    /// with the window closed. Read by `BrowserDataActivity`, which greys the
    /// Migration menu item out for as long as it is true. A miniaturised
    /// window reports itself invisible but is still the user's open window, so
    /// neither test answers this on its own.
    @MainActor
    static var importIsInFlight: Bool {
        guard let window = NSApp.windows.first(where: {
            $0.identifier == importWindowIdentifier
        }) else { return false }
        return window.isVisible || window.isMiniaturized
            || (window.contentViewController
                as? ImportFromOtherBrowserViewController)?.isImporting == true
    }

    /// Stable key for associating the long-lived import view controller with its
    /// window, so a re-invocation can retarget it (see `objc_setAssociatedObject`).
    private static var importVCAssociationKey: UInt8 = 0

    /// Shown when "Import from Another Browser..." is invoked from an
    /// off-the-record window: import writes into a Space's profile, which
    /// neither a standalone incognito window nor the Incognito Space has.
    func presentImportUnavailableInIncognitoAlert() {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("app.importBrowserData.unavailableInIncognito.title", value: "Can't Import Browser Data",
            comment: "Import browser data - Alert title when import is invoked from an incognito window or the Incognito Space"
        )
        alert.informativeText = NSLocalizedString("app.importBrowserData.unavailableInIncognito.message", value: "Browser data can't be imported into Incognito. Switch to a regular Space or window, then try again.",
            comment: "Import browser data - Alert body explaining import is unavailable off-the-record"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: NSLocalizedString("app.importBrowserData.unavailableInIncognito.dismissButton", value: "OK", comment: "Import browser data - Unavailable-in-Incognito alert dismiss button"))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    func showImportDataWindow() {
        let identifier = Self.importWindowIdentifier
        BrowserImportAnalytics().captureMenuPresentation()
        // The import window is a singleton. Re-invoking import from another Space
        // retargets the existing window to the current context — unless an import
        // is already running, in which case it is only brought forward so the
        // in-flight import keeps its destination — rather than opening a second
        // window, which would let two imports race over shared bookmark staging.
        if let existingWindow = NSApp.windows.first(where: { $0.identifier == identifier }) {
            if let vc = objc_getAssociatedObject(existingWindow, &SpaceSessionController.importVCAssociationKey) as? ImportFromOtherBrowserViewController {
                // Reopening a CLOSED singleton reuses the same VC; clear the previous
                // import's stale selection/status so it starts fresh. A MINIATURIZED
                // window also reports isVisible == false but is a restore, not a reopen,
                // so preserve its in-progress work and just deminiaturize it below.
                // (resetForReuse also no-ops internally while an import is in flight.)
                if !existingWindow.isVisible && !existingWindow.isMiniaturized {
                    vc.resetForReuse()
                }
                vc.rebindTarget(
                    profileId: browserState.profileId,
                    spaceId: browserState.spaceId,
                    windowId: browserState.windowId
                )
            }
            if existingWindow.isMiniaturized {
                existingWindow.deminiaturize(nil)
            }
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }
        
        let vc = ImportFromOtherBrowserViewController(
            displayMode: .normal,
            targetProfileId: browserState.profileId,
            targetSpaceId: browserState.spaceId,
            targetWindowId: browserState.windowId
        )
        vc.onCompletion = { [weak vc] in
            vc?.view.window?.close()
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 760),
            styleMask: [.titled,.closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = identifier
        window.center()
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentViewController = vc
        window.makeKeyAndOrderFront(nil)

        // Keep vc alive and discoverable for the window's lifetime: the singleton
        // re-invocation path looks it up via this associated object to rebindTarget.
        objc_setAssociatedObject(window, &SpaceSessionController.importVCAssociationKey, vc, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
