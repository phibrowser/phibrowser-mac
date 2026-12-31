// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

private typealias BookmarkOriginNavigationContext = (
    currentURL: String,
    originalURL: String,
    wrapper: WebContentWrapper & NSObject
)

/// The bookmark row fields for a split's panes in slot order: the first two
/// are the row's URLs, any others its extra panes. A pane's title is dropped
/// when it only repeats the first pane's (common for panes of the same page),
/// so the bookmark bar label stays compact.
struct SplitBookmarkFields {
    let url: String
    let title: String
    let secondaryUrl: String
    let secondaryTitle: String?
    let extraPanes: [SplitBookmarkExtraPane]

    /// Nil unless there are two to four panes and each has a URL.
    init?(panes: [(url: String?, title: String)]) {
        guard (2...SplitGroup.maxPaneCount).contains(panes.count) else { return nil }
        let urls = panes.compactMap { $0.url?.isEmpty == false ? $0.url : nil }
        guard urls.count == panes.count else { return nil }
        let primaryTitle = panes[0].title
        func displayTitle(_ title: String) -> String? {
            title == primaryTitle || title.isEmpty ? nil : title
        }
        url = URLProcessor.processUserInput(urls[0])
        title = primaryTitle.isEmpty ? urls[0] : primaryTitle
        secondaryUrl = URLProcessor.processUserInput(urls[1])
        secondaryTitle = displayTitle(panes[1].title)
        extraPanes = zip(urls, panes).dropFirst(2).map { url, pane in
            SplitBookmarkExtraPane(url: URLProcessor.processUserInput(url),
                                   title: displayTitle(pane.title))
        }
    }
}

extension BrowserState {
    private func syncBookmarkBinding(_ bookmark: Bookmark, with tab: Tab?, focusingTabGuid: Int?) {
        if let tab {
            if !bookmark.isOpened {
                bookmark.isOpened = true
            }
            if bookmark.chromiumTabGuid != tab.guid {
                bookmark.chromiumTabGuid = tab.guid
            }
            bookmark.setWebContentWrapper(tab.webContentWrapper)

            let isActive = (tab.guid == focusingTabGuid)
            if bookmark.isActive != isActive {
                bookmark.isActive = isActive
            }
        } else {
            if bookmark.isOpened {
                bookmark.isOpened = false
            }
            if bookmark.chromiumTabGuid != -1 {
                bookmark.chromiumTabGuid = -1
            }
            bookmark.setWebContentWrapper(nil)
            if bookmark.isActive {
                bookmark.isActive = false
            }
        }
    }

    @MainActor
    func displayNewFolderDialog(_ name: String? = nil, placeholder: String? = nil, isFolder: Bool) async -> String? {
        let alert = NSAlert()
        alert.messageText = (name?.isEmpty == true || isFolder) ? NSLocalizedString("app.bookmarkFolderDialog.createTitle", value: "New Folder", comment: "New folder dialog title")
        : NSLocalizedString("app.bookmarkFolderDialog.renameTitle", value: "Rename", comment: "Rename folder or bookmark dialog title")
        alert.alertStyle = .informational


        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        inputField.placeholderString = placeholder ?? NSLocalizedString("app.bookmarkFolderDialog.nameField.placeholder", value: "Folder Name", comment: "New folder dialog input placeholder")
        inputField.stringValue = name ?? ""
        alert.accessoryView = inputField

        alert.addButton(withTitle: NSLocalizedString("app.newBookmarkFolderDialog.confirmButton", value: "Confirm", comment: "New folder dialog confirm button title"))
        alert.addButton(withTitle: NSLocalizedString("app.newBookmarkFolderDialog.cancelButton", value: "Cancel", comment: "New folder dialog cancel button title"))

        let response: NSApplication.ModalResponse
        if let window = self.windowController?.window  {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        if response == .alertFirstButtonReturn {
            let name = inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return name
        } else {
            return nil
        }
    }

    @MainActor
    func displayRenameBookmarkDialog(initialName: String) async -> String? {
        return await displayNewFolderDialog(initialName, placeholder: "", isFolder: false)
    }

    @MainActor
    func displayRenameBookmarkFolderDialog(initialName: String) async -> String? {
        return await displayNewFolderDialog(initialName, placeholder: "", isFolder: true)
    }
    
    /// The owner of this window's bookmark tree.
    var bookmarkOwner: BookmarkOwner { BookmarkOwner(profileId: profileId, spaceId: spaceId) }

    /// Where a write into a folder of this window's tree lands; nil and the
    /// tree's root placeholder are the root.
    func bookmarkDestination(forParentGuid guid: String?) -> BookmarkDestination {
        BookmarkDestination(owner: bookmarkOwner, parent: bookmarkManager.parent(forGuid: guid))
    }

    func createDirectory(title: String,
                         parentId: String?,
                         index: Int? = nil) {
        localStore.bookmarkStore.submit(.createFolder(title: title, at: bookmarkDestination(forParentGuid: parentId),
                                                      index: nil))
    }

    func addBookmark(url: String, title: String, parentId: String) {
        localStore.bookmarkStore.submit(.createBookmark(BookmarkContent(url: url, title: title),
                                                        at: bookmarkDestination(forParentGuid: parentId),
                                                        index: nil))
    }

    /// The split-view bookmark that saves the split `tab` belongs to: from
    /// the live split, or from an unopened pinned split's records. Nil when
    /// `tab` is in no split or a pane has no URL.
    private func splitBookmarkContent(for tab: Tab) -> (content: BookmarkContent, liveGroup: SplitGroup?)? {
        // Pinned-split cells render synthetic-`guid` records; their `guid`
        // doesn't match the live SplitGroup's tab ids. Fall back to a
        // `guidInLocalDB` lookup so the context-menu actions can pass the
        // record-tab directly without each caller having to resolve.
        let resolvedTab: Tab? = {
            if splitGroup(forTabId: tab.guid) != nil { return tab }
            guard let dbGuid = tab.guidInLocalDB, !dbGuid.isEmpty else { return nil }
            return tabs.first(where: { $0.guidInLocalDB == dbGuid })
        }()
        if let resolvedTab,
           let group = splitGroup(forTabId: resolvedTab.guid) {
            let panes = group.tabIds.compactMap { tabId in tabs.first(where: { $0.guid == tabId }) }
            guard panes.count == group.paneCount,
                  let fields = SplitBookmarkFields(panes: panes.map { (url: $0.url, title: $0.title) }) else {
                return nil
            }
            return (BookmarkContent(url: fields.url, title: fields.title, secondaryUrl: fields.secondaryUrl,
                                    secondaryTitle: fields.secondaryTitle, extraPanes: fields.extraPanes,
                                    layout: group.layout.rawValue,
                                    favicon: panes[0].liveFaviconData ?? panes[0].cachedFaviconData,
                                    icons: BookmarkIcons(panes: panes.map(\.customIcon), split: group.icon)),
                    group)
        }
        // Unopened pinned split: no live SplitGroup, but the panes are
        // persisted as linked records in `pinnedTabs`. Build the bookmark
        // from each pinned record's persisted URL/title so the right-click
        // "Add Split to Bookmark / Folder" works on a cell whose panes
        // haven't been opened in this session yet.
        if let myDB = tab.guidInLocalDB, !myDB.isEmpty,
           let pinnedSelf = pinnedTabs.first(where: { $0.guidInLocalDB == myDB }),
           let dbGuids = pinnedSplitDBGuids(forPinnedTab: pinnedSelf) {
            let records = dbGuids.compactMap { db in pinnedTabs.first(where: { $0.guidInLocalDB == db }) }
            guard records.count == dbGuids.count,
                  let fields = SplitBookmarkFields(panes: records.map { (url: $0.url, title: $0.title) }) else {
                return nil
            }
            return (BookmarkContent(url: fields.url, title: fields.title, secondaryUrl: fields.secondaryUrl,
                                    secondaryTitle: fields.secondaryTitle, extraPanes: fields.extraPanes,
                                    layout: pinnedSplitLayout(dbGuids: dbGuids).rawValue,
                                    favicon: records[0].liveFaviconData ?? records[0].cachedFaviconData,
                                    icons: BookmarkIcons(panes: records.map(\.customIcon),
                                                         split: pinnedSplitIcon(dbGuids: dbGuids))),
                    nil)
        }
        return nil
    }

    /// If `tab` belongs to a split, save the whole split as one split-view
    /// bookmark and return true. Otherwise return false so the caller can fall
    /// back to a single-URL bookmark path.
    ///
    /// `bindLiveSplit` selects between two save semantics:
    /// - `true` (drag-to-bookmark): the live split is bound to the new bookmark
    ///   via `splitBookmarkBindings`, hiding the live panes from the normal tab
    ///   list so the bookmark cell becomes the split's opened representation —
    ///   a move (mirrors single-tab drag through `moveNormalTab`).
    /// - `false` (menu "Add Split to Bookmark/Folder" and Cmd+D): the bookmark
    ///   is an independent *copy* and the on-screen split stays open and
    ///   unbound, mirroring the single-tab menu/Cmd+D bookmark path which also
    ///   leaves the live tab in place.
    @discardableResult
    func addSplitBookmarkFromTab(_ tab: Tab,
                                 toFolder parent: Bookmark? = nil,
                                 toFolderGuid: String? = nil,
                                 targetIndex: Int? = nil,
                                 bindLiveSplit: Bool = true) -> Bool {
        guard let split = splitBookmarkContent(for: tab) else { return false }
        let parentGuid = toFolderGuid ?? parent?.guid
        // The store answers the bookmark's ID at once, so the binding below is
        // in place before the bookmark publisher republishes the tree.
        let ticket = localStore.bookmarkStore.submit(.createBookmark(
            split.content, at: bookmarkDestination(forParentGuid: parentGuid), index: targetIndex))
        guard let newBookmarkGuid = ticket.ids.first else { return true }
        let liveGroup = split.liveGroup
        let movesLiveSplit = bindLiveSplit && liveGroup?.isPinned == false
        if !bindLiveSplit {
            bookmarkManager.recordAddition(guid: newBookmarkGuid, parentGuid: parentGuid,
                                           index: targetIndex, isFolder: false)
        } else if movesLiveSplit, let liveGroup {
            undoGesture(TabMoveActionName.moveToBookmarks) {
                bookmarkManager.recordAddition(guid: newBookmarkGuid, parentGuid: parentGuid,
                                               index: targetIndex, isFolder: false)
                MainActor.assumeIsolated {
                    recordSplitBinding(liveGroup, from: .tabList(index: tabListIndexForUndo(of: liveGroup.tabIds[0])),
                                       to: .bookmark(guid: newBookmarkGuid))
                }
            }
        }
        guard let group = liveGroup else { return true }
        // Drag binds the live split so it becomes the bookmark's opened
        // representation (a move); menu/Cmd+D leaves the split open as an
        // independent copy. Pinned splits never bind from this path — the
        // live pinned split must stay pinned and unbound (the
        // drag-from-pinned-split path `savePinnedSplitAsBookmark` handles
        // the unpin+bind case).
        if movesLiveSplit {
            splitBookmarkBindings[newBookmarkGuid] = group.id
        }
        updateNormalTabs()
        return true
    }

    /// Saves the split `tab` belongs to as one bookmark inside a new folder
    /// at the root, folder and bookmark in one write (the menu's "New
    /// Folder…" for a split). The split stays open and unbound. Without a
    /// split to save the folder is created empty, as before.
    func addSplitBookmarkInNewFolder(_ tab: Tab, folderTitle: String) {
        let split = splitBookmarkContent(for: tab)
        localStore.bookmarkStore.submit(.createFolderWithBookmarks(
            title: folderTitle, at: BookmarkDestination(owner: bookmarkOwner, parent: .root), index: nil,
            bookmarks: split.map { [$0.content] } ?? []))
        if split?.liveGroup != nil { updateNormalTabs() }
    }

    /// Activates the existing tab for a bookmark or creates a new tab when needed.
    /// Split bookmarks consult `splitBookmarkBindings` to find the split that
    /// was opened from this bookmark — if it still exists its first pane is
    /// re-activated; otherwise a fresh split is opened and registered.
    /// `pageURL` opens that page in the bookmark's tab instead of the bookmark URL.
    func openBookmark(_ bookmark: Bookmark, pageURL: String? = nil) {
        guard !bookmark.isFolder, let bookmarkURL = bookmark.url else { return }
        let url = pageURL ?? bookmarkURL
        // Bookmark activation is dispatched from UI/menu paths on the main thread.
        MainActor.assumeIsolated {
            clearGroupOverview()
            clearMultiSelection()
        }

        localStore.bookmarkStore.submit(.markSeen(id: bookmark.guid, at: Date()))
        if bookmark.secondaryUrl?.isEmpty == false {
            if layoutMode.isTraditional {
                detachBookmarkTabsForComfortableLayout(bookmarkGuids: [bookmark.guid])
                openURLsAsSplit(bookmark.splitPaneURLs,
                                layout: bookmark.layout ?? .vertical)
                return
            }
            if let splitId = splitBookmarkBindings[bookmark.guid],
               let group = splits.first(where: { $0.id == splitId }),
               let primaryTab = tabs.first(where: { $0.guid == group.firstTabId }),
               let wrapper = primaryTab.webContentWrapper {
                wrapper.setAsActiveTab()
                MainActor.assumeIsolated {
                    focuseTab(primaryTab)
                }
            } else {
                openURLsAsSplit(bookmark.splitPaneURLs,
                                bookmarkGuid: bookmark.guid,
                                layout: bookmark.layout ?? .vertical)
            }
            return
        }

        guard let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            createTab(url, customGuid: nil, focusAfterCreate: true, fromPinOrBookmark: true)
            return
        }

        if layoutMode.isTraditional {
            detachBookmarkTabsForComfortableLayout(bookmarkGuids: [realBookmark.guid])
            createTab(URLProcessor.processUserInput(url), customGuid: nil, focusAfterCreate: true,
                      fromPinOrBookmark: true)
            return
        }

        // Verify the binding from BOTH directions before activating: the
        // bookmark side (isOpened/webContentWrapper) must agree with the
        // tab side (a live tab whose `guidInLocalDB` still points back at
        // this bookmark, and which isn't currently a pane of a split).
        // When the tab side has been cleared (e.g. a normal-tab drop onto
        // the bookmark's pane formed a split and detached the pane) the
        // bookmark-side check alone would activate the now-split pane —
        // falling through to `createTab` here opens a fresh bookmark
        // tab, which `handleBookmarkTabOpened` rebinds cleanly.
        if realBookmark.isOpened,
           let boundTab = tabs.first(where: { $0.guidInLocalDB == realBookmark.guid }),
           let wrapper = boundTab.webContentWrapper,
           splitGroup(forTabId: boundTab.guid) == nil {
            if let pageURL {
                wrapper.navigateInPlace(toURL: pageURL)
            }
            wrapper.setAsActiveTab()
            MainActor.assumeIsolated {
                focuseTab(boundTab)
            }
        } else {
            createTab(URLProcessor.processUserInput(url), customGuid: realBookmark.guid, focusAfterCreate: true,
                      fromPinOrBookmark: true)
        }
    }

    func updateBookmarkSplitLayout(bookmarkGuid: String, layout: SplitLayout) {
        bookmarkManager.updateSplitLayout(guid: bookmarkGuid, layout: layout)
        guard let splitId = splitBookmarkBindings[bookmarkGuid],
              splits.contains(where: { $0.id == splitId }) else {
            return
        }
        updateSplitLayout(splitId, layout: layout)
    }

    /// Returns one live bookmark pane to the URL stored by its bookmark.
    /// The load stays in the tab even when the return is cross-domain, and
    /// the tab's binding is not touched.
    func navigateBookmarkTabToOriginalURL(_ tab: Tab, bookmark: Bookmark) {
        guard let context = bookmarkOriginNavigationContext(for: tab, bookmark: bookmark) else {
            return
        }
        performBookmarkOriginNavigation(context)
    }

    /// Preserves a bookmark pane's current page as a normal background tab,
    /// then returns the bookmark pane to its stored URL. The page's load
    /// stays in this Space even when a URL rule matches it.
    func separateBookmarkTabFromCurrentURL(_ tab: Tab, bookmark: Bookmark) {
        guard let context = bookmarkOriginNavigationContext(for: tab, bookmark: bookmark) else {
            return
        }
        openBackgroundTabBypassingSpaceRouting(context.currentURL)
        performBookmarkOriginNavigation(context)
    }

    private func bookmarkOriginNavigationContext(
        for tab: Tab,
        bookmark: Bookmark
    ) -> BookmarkOriginNavigationContext? {
        guard tabs.contains(where: { $0 === tab }),
              let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            return nil
        }

        let originalURL: String?
        if let splitId = splitBookmarkBindings[realBookmark.guid],
           let group = splits.first(where: { $0.id == splitId }) {
            // The bookmark stores the URLs of slots 0 and 1; any further
            // pane of the bound split has no stored origin.
            switch group.slot(of: tab.guid) {
            case 0:
                originalURL = realBookmark.url
            case 1:
                originalURL = realBookmark.secondaryUrl
            default:
                return nil
            }
        } else {
            guard realBookmark.isOpened,
                  tab.guidInLocalDB == realBookmark.guid,
                  splitGroup(forTabId: tab.guid) == nil else {
                return nil
            }
            originalURL = realBookmark.url
        }

        guard let originalURL,
              !originalURL.isEmpty,
              let currentURL = tab.url,
              !currentURL.isEmpty,
              !URLProcessor.areEquivalentForOriginNavigation(currentURL, originalURL),
              let wrapper = tab.webContentWrapper else {
            return nil
        }

        return (
            currentURL: currentURL,
            originalURL: originalURL,
            wrapper: wrapper
        )
    }

    private func performBookmarkOriginNavigation(_ context: BookmarkOriginNavigationContext) {
        DispatchQueue.main.async {
            context.wrapper.navigateInPlace(toURL: context.originalURL)
        }
    }

    /// Mirror the split-bookmark binding state onto the bookmark's published
    /// flags so the sidebar/bookmark-bar cell reads "opened"/"active" the
    /// same way a normal bookmark does. Call after mutating
    /// `splitBookmarkBindings` or after the focused tab changes.
    func syncSplitBookmarkOpenedState(bookmarkGuid: String) {
        guard let bookmark = bookmarkManager.bookmark(withGuid: bookmarkGuid) else { return }
        let isOpened = splitBookmarkBindings[bookmarkGuid] != nil
        if bookmark.isOpened != isOpened { bookmark.isOpened = isOpened }
        // Split bookmarks don't bind a single `webContentWrapper`; clear it
        // and reset chromiumTabGuid so the normal-bookmark code paths (e.g.
        // `closeBookmark`'s wrapper lookup) don't accidentally pick a stale
        // tab. The split-aware activate/close paths read
        // `splitBookmarkBindings` directly.
        if bookmark.chromiumTabGuid != -1 { bookmark.chromiumTabGuid = -1 }
        bookmark.setWebContentWrapper(nil)
        if let splitId = splitBookmarkBindings[bookmarkGuid],
           let group = splits.first(where: { $0.id == splitId }),
           let primaryTab = tabs.first(where: { $0.guid == group.firstTabId }) {
            bookmark.setCanonicalFaviconSource(primaryTab.webContentWrapper)
        } else {
            bookmark.clearCanonicalFaviconSource()
        }
        let isActive: Bool = {
            guard let splitId = splitBookmarkBindings[bookmarkGuid],
                  let group = splits.first(where: { $0.id == splitId }),
                  let focusedId = focusingTab?.guid else { return false }
            return group.contains(tabId: focusedId)
        }()
        if bookmark.isActive != isActive { bookmark.isActive = isActive }
    }
    
    /// The open tab or split of a bookmark shows the bookmark's icons. Page
    /// icons wait until every saved pane is open: until then the slots of
    /// the live split may not be the saved ones.
    func applyBookmarkIconsToOpenTabs(_ bookmark: Bookmark) {
        func apply(_ icon: String?, to tab: Tab?) {
            guard let tab, tab.customIcon != icon else { return }
            tab.customIcon = icon
        }
        guard let splitId = splitBookmarkBindings[bookmark.guid] else {
            guard bookmark.splitPanes.isEmpty else { return }
            apply(bookmark.icons.pane(0), to: tabs.first(where: { $0.guidInLocalDB == bookmark.guid }))
            return
        }
        guard let group = splits.first(where: { $0.id == splitId }) else { return }
        if group.icon != bookmark.icons.split {
            applySplitIcon(bookmark.icons.split, to: splitId)
        }
        guard group.paneCount == bookmark.splitPanes.count else { return }
        for (slot, tabId) in group.tabIds.enumerated() {
            apply(bookmark.icons.pane(slot), to: tabs.first(where: { $0.guid == tabId }))
        }
    }

    /// Closes the currently open tab(s) associated with a bookmark. For split
    /// bookmarks every pane of the bound split is closed via the binding map.
    func closeBookmark(_ bookmark: Bookmark) {
        guard let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            return
        }

        if let splitId = splitBookmarkBindings[realBookmark.guid],
           let group = splits.first(where: { $0.id == splitId }) {
            // Snapshot the tabs before closing — closing a pane can dissolve
            // the split and clear the binding, so a later lookup against
            // `group` would race with state cleanup.
            let panes = group.tabIds
                .compactMap { id in tabs.first(where: { $0.guid == id }) }
            noteBookmarkSplitClosing(group)
            panes.forEach { $0.close(recordingUndo: false) }
            return
        }

        if realBookmark.isOpened, realBookmark.chromiumTabGuid != -1 {
            if let tab = tabs.first(where: { $0.guid == realBookmark.chromiumTabGuid }) {
                tab.close(recordingUndo: false)
            }
        }
    }
    
    /// Marks a bookmark as opened when a tab is created for its local guid.
    func handleBookmarkTabOpened(_ tab: Tab) {
        guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty else {
            return
        }
        
        if let bookmark = bookmarkManager.bookmark(withGuid: localGuid) {
            localStore.bookmarkStore.submit(.markSeen(id: localGuid, at: Date()))
            syncBookmarkBinding(bookmark, with: tab, focusingTabGuid: focusingTab?.guid)
            applyBookmarkIconsToOpenTabs(bookmark)
        }
    }
    
    /// Clears bookmark-open state when its linked tab closes.
    func handleBookmarkTabClosed(_ tab: Tab) {
        guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty else {
            return
        }

        if let bookmark = bookmarkManager.bookmark(withGuid: localGuid) {
            syncBookmarkBinding(bookmark, with: nil, focusingTabGuid: focusingTab?.guid)
        }
    }
    
    /// Recomputes open-state flags for all bookmarks from the current tab list.
    func syncAllBookmarksOpenedState() {
        guard !isIncognito else { return }
        let allBookmarks = bookmarkManager.getAllBookmarks()
        let focusingTabGuid = focusingTab?.guid

        for bookmark in allBookmarks {
            guard !bookmark.isFolder else { continue }

            // Split-view bookmarks bind to a live split via
            // `splitBookmarkBindings` rather than `guidInLocalDB`; route
            // them through the split-aware sync so isOpened/isActive
            // reflect the bound split.
            if splitBookmarkBindings[bookmark.guid] != nil {
                syncSplitBookmarkOpenedState(bookmarkGuid: bookmark.guid)
                applyBookmarkIconsToOpenTabs(bookmark)
                continue
            }

            if let matchedTab = tabs.first(where: { $0.guidInLocalDB == bookmark.guid }) {
                syncBookmarkBinding(bookmark, with: matchedTab, focusingTabGuid: focusingTabGuid)
                applyBookmarkIconsToOpenTabs(bookmark)
            } else {
                syncBookmarkBinding(bookmark, with: nil, focusingTabGuid: focusingTabGuid)
            }
        }

        updateNormalTabs()
    }
}

@MainActor
extension BrowserState {
    func replacementPageForBookmark(guid: String) -> SavedPageReplacement? {
        guard !isIncognito,
              let bookmark = bookmarkManager.bookmark(withGuid: guid),
              !bookmark.isFolder, (bookmark.secondaryUrl ?? "").isEmpty,
              bookmark.isOpened,
              let tab = tabs.first(where: { $0.guid == bookmark.chromiumTabGuid && $0.guidInLocalDB == guid }),
              splitGroup(forTabId: tab.guid) == nil,
              let page = tab.webContentWrapper,
              let current = page.urlString, !current.isEmpty,
              let url = localStore.normalizedURL(from: current),
              url.absoluteString != bookmark.url else { return nil }
        return .init(url: url, title: page.title, savedTitle: bookmark.title)
    }

    /// Adds a copy right below a bookmark, taking each open page's URL and
    /// title when the bookmark (or its split) is open. A folder is copied with
    /// everything in it as saved. Focus stays where it is.
    func duplicateBookmark(guid: String) {
        guard let bookmark = bookmarkManager.bookmark(withGuid: guid) else { return }
        let parent = bookmark.parent ?? bookmarkManager.rootFolder
        let index = parent.children.firstIndex(where: { $0.guid == guid }).map { $0 + 1 }

        if bookmark.isFolder {
            // One copy of the folder with every row in it, all or nothing; the
            // store plans the copies' IDs at submission, the folder's first.
            let store = localStore.bookmarkStore
            let rows = store.tree(of: bookmarkOwner).cloneRows(for: [guid])
            let ticket = store.submit(.copy(rows: rows, from: bookmarkOwner,
                                            to: bookmarkDestination(forParentGuid: parent.guid), index: index))
            guard let newFolderGuid = ticket.ids.first else {
                AppLogError("[BookmarkDuplicate] Failed to duplicate folder \(guid)")
                return
            }
            bookmarkManager.recordAddition(guid: newFolderGuid, parentGuid: parent.guid, index: index,
                                           isFolder: true, childCount: bookmark.children.count)
            return
        }

        guard let savedURL = bookmark.url, !savedURL.isEmpty else { return }
        func latest(_ live: String?, or saved: String) -> String {
            guard let live, !live.isEmpty else { return saved }
            return live
        }

        guard let secondaryURL = bookmark.secondaryUrl, !secondaryURL.isEmpty else {
            let page = bookmark.isOpened
                ? tabs.first(where: { $0.guid == bookmark.chromiumTabGuid && $0.guidInLocalDB == guid })?.webContentWrapper
                : nil
            bookmarkManager.addBookmark(title: latest(page?.title, or: bookmark.title),
                                        url: latest(page?.urlString, or: savedURL),
                                        to: parent,
                                        targetIndex: index,
                                        icon: bookmark.icons.pane(0))
            return
        }

        let savedPanes: [(url: String, title: String)] = [(savedURL, bookmark.title),
                                                           (secondaryURL, bookmark.secondaryTitle ?? "")]
            + bookmark.splitExtraPanes.map { ($0.url, $0.title ?? "") }
        let group = splitBookmarkBindings[guid].flatMap { splitId in splits.first(where: { $0.id == splitId }) }
        let liveTabs: [Tab?] = group?.tabIds.map { tabId in tabs.first(where: { $0.guid == tabId }) } ?? []
        // Slots line up only when the live split still has the saved pane
        // count; a split that gained or lost panes is copied as it is now.
        let panes: [(url: String?, title: String)]
        var icons = bookmark.icons
        if liveTabs.count == savedPanes.count {
            panes = zip(liveTabs, savedPanes).map { tab, saved in
                let page = tab?.webContentWrapper
                return (latest(page?.urlString, or: saved.url), latest(page?.title, or: saved.title))
            }
        } else if !liveTabs.isEmpty, liveTabs.allSatisfy({ $0 != nil }) {
            panes = liveTabs.compactMap { $0 }.map { tab in
                let page = tab.webContentWrapper
                return (latest(page?.urlString, or: tab.url ?? ""), latest(page?.title, or: tab.title))
            }
            icons = BookmarkIcons(panes: liveTabs.map { $0?.customIcon }, split: icons.split)
        } else {
            panes = savedPanes.map { ($0.url, $0.title) }
        }
        guard let fields = SplitBookmarkFields(panes: panes) else { return }
        let content = BookmarkContent(
            url: fields.url, title: fields.title,
            secondaryUrl: fields.secondaryUrl, secondaryTitle: fields.secondaryTitle,
            extraPanes: fields.extraPanes,
            layout: (group?.layout ?? bookmark.layout ?? .vertical).rawValue,
            favicon: liveTabs.first?.flatMap { $0.liveFaviconData ?? $0.cachedFaviconData } ?? bookmark.cachedFaviconData,
            icons: icons)
        // The store answers the new row's ID at once; Undo records it.
        let ticket = localStore.bookmarkStore.submit(.createBookmark(
            content, at: bookmarkDestination(forParentGuid: parent.guid), index: index))
        guard let newBookmarkGuid = ticket.ids.first else { return }
        bookmarkManager.recordAddition(guid: newBookmarkGuid, parentGuid: parent.guid,
                                       index: index, isFolder: false)
    }

    func replaceSavedURLForBookmark(guid: String, includingTitle: Bool = false) async {
        guard let page = replacementPageForBookmark(guid: guid) else { return }
        await ReplaceSavedPageUndoCommand.replace(.bookmark, guid: guid, page: page, includingTitle: includingTitle, in: self)
    }
}

// MARK: - Split bookmark bindings across a relaunch

/// A split bound to a split-view bookmark comes back from a session restore
/// under the same split id, with nothing on its panes that names the
/// bookmark. The bindings are therefore saved with the account as
/// [split id: bookmark guid], and a restored split takes its bookmark back by
/// id. A saved binding is settled the first time its split shows up again:
/// a restore that brings the split back binds it, and the binding stays
/// saved; a split that arrives any other way, or that the restore declines to
/// bind, is a normal split and the saved binding is dropped. One whose split
/// never shows up lives at most until the end of the run after the one that
/// wrote it.
extension BrowserState {
    static let savedSplitBookmarkBindingsKey = "splitBookmarkBindingsBySplitId"

    /// What the previous run saved, by account id, taken out of the account
    /// defaults on first use so that only this run's bindings are saved from
    /// then on. A crash before a window is restored loses that window's
    /// bindings: its split comes back as a normal split.
    private static var splitBookmarkBindingsFromPreviousRun: [String: [String: String]] = [:]

    /// The saved bindings, as [split id: bookmark guid].
    private var savedSplitBookmarkBindings: [String: String] {
        get {
            localStore.account.userDefaults
                .object(forKey: Self.savedSplitBookmarkBindingsKey) as? [String: String] ?? [:]
        }
        set {
            localStore.account.userDefaults.set(newValue.isEmpty ? nil : newValue,
                                                forKey: Self.savedSplitBookmarkBindingsKey)
        }
    }

    /// Runs when a window is restored, whether or not it holds a split, so
    /// a binding whose split does not come back is not kept for another run.
    func takeSplitBookmarkBindingsFromPreviousRunIfNeeded() {
        let account = localStore.account
        guard !isIncognito,
              Self.splitBookmarkBindingsFromPreviousRun[account.userID] == nil else { return }
        let saved = savedSplitBookmarkBindings
        Self.splitBookmarkBindingsFromPreviousRun[account.userID] = saved
        if !saved.isEmpty { savedSplitBookmarkBindings = [:] }
    }

    /// Saves the bindings ([bookmark guid: split id]) of the window that this
    /// one replaces, before its splits are replayed, which binds them again
    /// (`bindRestoredSplitToItsBookmark`).
    func takeOverSplitBookmarkBindings(_ bindings: [String: String]) {
        guard !isIncognito, !bindings.isEmpty else { return }
        takeSplitBookmarkBindingsFromPreviousRunIfNeeded()
        for (bookmarkGuid, splitId) in bindings {
            savedSplitBookmarkBindings[splitId] = bookmarkGuid
        }
    }

    /// Saves what changed in `splitBookmarkBindings` since `old`.
    func saveSplitBookmarkBindings(since old: [String: String]) {
        guard !isIncognito, old != splitBookmarkBindings else { return }
        takeSplitBookmarkBindingsFromPreviousRunIfNeeded()
        var saved = savedSplitBookmarkBindings
        // A binding that ends while its split is still up was ended on
        // purpose, and the split would otherwise take the bookmark back at
        // the next launch. One that ends because its split is gone is kept:
        // quit and a closing window take every split apart before the
        // session is saved, and nothing tells those apart from the user
        // closing the split. Whichever it was, the binding is settled when
        // the split next shows up (`bindRestoredSplitToItsBookmark`,
        // `dropSavedSplitBookmarkBindingIfUnbound`).
        for (bookmarkGuid, splitId) in old
        where splitBookmarkBindings[bookmarkGuid] != splitId
            && saved[splitId] == bookmarkGuid
            && splits.contains(where: { $0.id == splitId }) {
            saved.removeValue(forKey: splitId)
        }
        for (bookmarkGuid, splitId) in splitBookmarkBindings where old[bookmarkGuid] != splitId {
            saved[splitId] = bookmarkGuid
        }
        savedSplitBookmarkBindings = saved
    }

    /// Binds a split a session restore is bringing back to the bookmark it
    /// was bound to: when the previous run ended, or, for a window closed and
    /// reopened without a quit, when that window closed. A split restored in
    /// the comfortable layout, whose bookmark is gone, or whose bookmark
    /// already holds another split in this window, stays a normal split;
    /// `handleSplitCreated` then drops its saved binding.
    func bindRestoredSplitToItsBookmark(splitId: String) {
        guard !isIncognito else { return }
        let fromPreviousRun = Self.splitBookmarkBindingsFromPreviousRun[localStore.account.userID]?
            .removeValue(forKey: splitId)
        // This run's binding is the newer one when both runs saved one.
        guard let bookmarkGuid = savedSplitBookmarkBindings[splitId] ?? fromPreviousRun else { return }
        let isBookmarkGone = bookmarkManager.didApplyFirstStoreDelivery
            && bookmarkManager.bookmark(withGuid: bookmarkGuid) == nil
        guard !layoutMode.isTraditional, !isBookmarkGone,
              splitBookmarkBindings[bookmarkGuid] == nil else { return }
        if !bookmarkManager.didApplyFirstStoreDelivery {
            // The bookmarks are not loaded yet: bind now so the panes never
            // show as rows, and check once they are
            // (`unbindRestoredSplitsWhoseBookmarkIsGone`).
            restoredSplitBookmarkGuidsAwaitingStore.insert(bookmarkGuid)
        }
        splitBookmarkBindings[bookmarkGuid] = splitId
    }

    /// A split that has arrived without a bookmark is a normal split: a
    /// binding saved for it must not bind it at a later restore. Covers a
    /// split that comes back under its id outside a restore (reopened after
    /// closing) and one a restore declined to bind. No-op for a bound split.
    func dropSavedSplitBookmarkBindingIfUnbound(splitId: String) {
        guard !isIncognito, !splitBookmarkBindings.values.contains(splitId) else { return }
        Self.splitBookmarkBindingsFromPreviousRun[localStore.account.userID]?
            .removeValue(forKey: splitId)
        if savedSplitBookmarkBindings[splitId] != nil {
            savedSplitBookmarkBindings.removeValue(forKey: splitId)
        }
    }

    /// Called when the bookmark store delivers, before the bookmarks' open
    /// state is recomputed.
    func unbindRestoredSplitsWhoseBookmarkIsGone() {
        guard !restoredSplitBookmarkGuidsAwaitingStore.isEmpty else { return }
        for bookmarkGuid in restoredSplitBookmarkGuidsAwaitingStore
        where bookmarkManager.bookmark(withGuid: bookmarkGuid) == nil {
            splitBookmarkBindings.removeValue(forKey: bookmarkGuid)
        }
        restoredSplitBookmarkGuidsAwaitingStore.removeAll()
    }
}
