// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
extension Bookmark: SidebarItem {
    var isBookmark: Bool { true }
    
    var id: AnyHashable { return guid }
    
    var iconName: String? {
        return isFolder ? "folder" : "globe"
    }
    
    var isExpandable: Bool {
        return isFolder
    }
    
    var childrenItems: [SidebarItem] {
        return children
    }
    
    var itemType: SidebarItemType {
        return isFolder ? .bookmarkFolder : .bookmark
    }
    
    func performAction(with owner: SidebarTabListItemOwner?) {
        if let _ = url, !isFolder {
            // Open bookmark in new tab or current tab
            owner?.bookmarkClicked(self)
        } else if isFolder {
            owner?.toggleItemExpanded(self)
        }
    }
    
    var isSelectable: Bool {
        return !isFolder
    }
}

enum BookmarkMenuSource {
    case sidebar
    case bookmarkBar
}

// menu
extension Bookmark: ContextMenuRepresentable {
    /// The Space this tab's (or bookmark's) context-menu actions run against:
    /// the one the menu was opened from, else the active one.
    private var contextMenuState: BrowserState? {
        contextMenuOwnerState ?? BrowserWindowControllersManager.shared.activeWindowController?.browserState
    }

    @MainActor private var contextMenuWindowController: BrowserWindowController? {
        contextMenuState?.windowController
            ?? BrowserWindowControllersManager.shared.activeWindowController
    }

    @MainActor
    func makeContextMenu(on menu: NSMenu) {
        self.makeContextMenu(on: menu, source: .sidebar)
    }

    @MainActor
    func makeContextMenu(on menu: NSMenu, source: BookmarkMenuSource) {
        menu.removeAllItems()
        contextMenuOwnerState = BrowserWindowControllersManager.shared
            .controllerUnderContextClick()?.browserState
        if !isFolder {
            // Split-view bookmarks expose each URL on its own item — copying
            // both at once isn't useful in practice and matches how the edit
            // dialog separates them. `myCopyLink` reads
            // `WebContentRepresentable.url` (primary only), so the split
            // case needs a dedicated handler routed via the menu item's tag.
            let hasSecondary = !(secondaryUrl ?? "").isEmpty
            if hasSecondary {
                let isStacked = (layout ?? .vertical) == .horizontal
                let copyPrimaryTitle = isStacked
                    ? NSLocalizedString("sidebar.bookmarkContextMenu.copyTopPrimaryUrl", value: "Copy Top URL", comment: "Bookmark context menu - Copy the top (primary) URL of a stacked split-view bookmark")
                    : NSLocalizedString("sidebar.bookmarkContextMenu.copyLeftPrimaryUrl", value: "Copy Left URL", comment: "Bookmark context menu - Copy the left (primary) URL of a side-by-side split-view bookmark")
                let copySecondaryTitle = isStacked
                    ? NSLocalizedString("sidebar.bookmarkContextMenu.copyBottomSecondaryUrl", value: "Copy Bottom URL", comment: "Bookmark context menu - Copy the bottom (secondary) URL of a stacked split-view bookmark")
                    : NSLocalizedString("sidebar.bookmarkContextMenu.copyRightSecondaryUrl", value: "Copy Right URL", comment: "Bookmark context menu - Copy the right (secondary) URL of a side-by-side split-view bookmark")

                let copyPrimary = NSMenuItem(title: copyPrimaryTitle,
                                             action: #selector(copySplitLink(_:)),
                                             keyEquivalent: "")
                copyPrimary.target = self
                copyPrimary.tag = 0
                menu.addItem(copyPrimary)

                let copySecondary = NSMenuItem(title: copySecondaryTitle,
                                               action: #selector(copySplitLink(_:)),
                                               keyEquivalent: "")
                copySecondary.target = self
                copySecondary.tag = 1
                menu.addItem(copySecondary)
            } else {
                let copyUrlItem = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.copyLinkAction", value: "Copy Link", comment: "Bookmark Copy Link menu item"),
                                             action: #selector(SpaceSessionWindowController.myCopyLink(_:)),
                                             keyEquivalent: "")
                copyUrlItem.representedObject = self
                menu.addItem(copyUrlItem)
            }
        }
        
        switch source {
        case .sidebar:
            // Split-view bookmarks have two URLs + two titles, which inline
            // rename can't express — route those through Edit... only.
            let isSplit = !(secondaryUrl ?? "").isEmpty
            if !isSplit {
                let rename = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.renameAction", value: "Rename...", comment: "Bookmark Rename menu item"),
                                        action: #selector(renameBookmark),
                                        keyEquivalent: "")
                rename.target = self
                menu.addItem(rename)

                if isFolder {
                    let editAppearance = NSMenuItem(
                        title: NSLocalizedString(
                            "sidebar.bookmarkContextMenu.editFolderAppearanceAction",
                            value: "Edit Appearance...",
                            comment: "Bookmark folder context menu - Opens the folder icon and color picker"
                        ),
                        action: #selector(editFolderAppearance),
                        keyEquivalent: ""
                    )
                    editAppearance.target = self
                    menu.addItem(editAppearance)
                    menu.addItem(.separator())
                }
            }
        case .bookmarkBar:
            if isFolder {
                let rename = NSMenuItem(title: NSLocalizedString("bookmarkBar.folderContextMenu.renameAction", value: "Rename...", comment: "Bookmark Rename menu item"),
                                        action: #selector(renameBookmarkFolderModal),
                                        keyEquivalent: "")
                rename.target = self
                menu.addItem(rename)
            }
        }
        
        if !isFolder {
            menu.addItem(makeChangeIconItem())
        }

        let duplicate = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.duplicateAction", value: "Duplicate", comment: "Bookmark context menu - Adds a copy of the bookmark or folder right below it"),
                                   action: #selector(duplicateBookmark),
                                   keyEquivalent: "")
        duplicate.target = self
        if isFolder {
            let newFolder = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.newNestedFolderAction", value: "New Nested Folder...", comment: "Bookmark New Folder menu item"), action: #selector(newFolder), keyEquivalent: "")
            newFolder.target = self
            menu.addItem(newFolder)
            menu.addItem(duplicate)
        } else {
            let editURL =  NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.editAction", value: "Edit...", comment: "Edit bookmark url menu item title"), action: #selector(edit), keyEquivalent: "")
            editURL.target = self
            if source == .sidebar && (secondaryUrl ?? "").isEmpty {
                let parent = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.editSubmenu", value: "Edit Bookmark", comment: "Bookmark context menu - Submenu for editing the saved bookmark"), action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                submenu.addItem(editURL)
                let page = contextMenuState?.replacementPageForBookmark(guid: guid)
                let replace = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.replaceSavedURL", value: "Replace URL with Current Page", comment: "Bookmark context menu - Save the open page URL as the bookmark URL"), action: #selector(replaceSavedBookmarkURL), keyEquivalent: "")
                replace.target = self
                replace.isEnabled = page != nil
                submenu.addItem(replace)
                if page?.replacementTitle != nil {
                    let replaceBoth = NSMenuItem(
                        title: NSLocalizedString("sidebar.bookmarkContextMenu.replaceSavedURLAndTitle", value: "Replace URL and Title with Current Page", comment: "Bookmark context menu - Save both the address and title of the open page"),
                        action: #selector(replaceSavedBookmarkURLAndTitle),
                        keyEquivalent: ""
                    )
                    replaceBoth.target = self
                    submenu.addItem(replaceBoth)
                }
                parent.submenu = submenu
                menu.addItem(parent)
            } else {
                menu.addItem(editURL)
            }

            menu.addItem(duplicate)

            // Route split-view bookmarks through a dedicated action that
            // opens a fresh duplicate split without touching the existing
            // bookmark→split binding. The menu title stays "Open in New Tab"
            // for consistency with normal bookmarks.
            let isSplit = !(secondaryUrl ?? "").isEmpty
            let openInNewTab = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.openInNewTabAction", value: "Open in New Tab", comment: "Open in New Tab menu item"),
                                          action: isSplit ? #selector(openSplitInNewTab) : #selector(openInNewTab),
                                          keyEquivalent: "")
            openInNewTab.target = self
            menu.addItem(openInNewTab)

            // A split-view bookmark already opens as a split on click, so the
            // explicit "Open as Split" entry would just duplicate the click.
            if !isSplit {
                let openInSplit = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.openAsSplitAction", value: "Open as Split", comment: "Bookmark context menu - Open this bookmark as a new tab paired with the current tab in a split"),
                                             action: #selector(openInSplitView),
                                             keyEquivalent: "")
                openInSplit.target = self
                menu.addItem(openInSplit)
            } else {
                let splitLayout = layout ?? .vertical
                let convertLayout = NSMenuItem(
                    title: splitLayout == .vertical
                        ? NSLocalizedString("sidebar.tabContextMenu.convertToVerticalSplit", value: "Convert to Vertical Split", comment: "Split context menu - Switch a side-by-side split to a stacked split")
                        : NSLocalizedString("sidebar.tabContextMenu.convertToHorizontalSplit", value: "Convert to Horizontal Split", comment: "Split context menu - Switch a stacked split to a side-by-side split"),
                    action: #selector(convertSplitLayout),
                    keyEquivalent: "")
                convertLayout.target = self
                menu.addItem(convertLayout)
            }
        }

        if source == .sidebar, !isFolder, let state = contextMenuState,
           isOpened || state.splitBookmarkBindings[guid] != nil {
            // Same action as the row's hover-only "minus" button, which touch
            // can only reach after a reveal tap.
            let close = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.closeOpenTabAction", value: "Close Tab", comment: "Sidebar bookmark context menu - Closes the tab currently open from this bookmark; the bookmark itself stays"),
                                   action: #selector(closeOpenTab),
                                   keyEquivalent: "")
            close.target = self
            menu.addItem(close)
        }

        if let state = contextMenuState,
           appendSpaceTransferMenuItems(to: menu,
                                        browserState: state,
                                        spaces: SpaceManager.shared.spaces) {
            menu.addItem(.separator())
        }
        
        let delete = NSMenuItem(title: NSLocalizedString("sidebar.bookmarkContextMenu.deleteAction", value: "Delete", comment: "Delete bookmark menu item"), action: #selector(myDelete(_:)), keyEquivalent: "")
        delete.target = self
        menu.addItem(delete)
        
    }

    @discardableResult
    @MainActor
    func appendSpaceTransferMenuItems(to menu: NSMenu,
                                      browserState: BrowserState,
                                      spaces: [Space]) -> Bool {
        let moveTargets = spaces.filter { browserState.canMoveBookmark(self, to: $0) }
        let cloneTargets = spaces.filter { browserState.canCloneBookmark(self, to: $0) }
        guard !moveTargets.isEmpty || !cloneTargets.isEmpty else { return false }

        if !menu.items.isEmpty, menu.items.last?.isSeparatorItem != true {
            menu.addItem(.separator())
        }

        if !moveTargets.isEmpty {
            let parent = NSMenuItem(
                title: NSLocalizedString("sidebar.bookmarkContextMenu.moveToSpaceSubmenu", value: "Move to Space",
                    comment: "Bookmark context menu - Submenu to move this bookmark or folder to another Space"),
                action: nil,
                keyEquivalent: "")
            let submenu = NSMenu()
            for space in moveTargets {
                let entry = NSMenuItem(title: space.name,
                                       action: #selector(moveToSpace(_:)),
                                       keyEquivalent: "")
                entry.target = self
                entry.image = SpaceIconView.menuImage(for: space.iconName)
                entry.representedObject = space.spaceId
                submenu.addItem(entry)
            }
            parent.submenu = submenu
            menu.addItem(parent)
        }

        if !cloneTargets.isEmpty {
            let parent = NSMenuItem(
                title: NSLocalizedString("sidebar.bookmarkContextMenu.cloneToSpaceSubmenu", value: "Clone to Space",
                    comment: "Bookmark context menu - Submenu to clone this bookmark or folder to another Space"),
                action: nil,
                keyEquivalent: "")
            let submenu = NSMenu()
            for space in cloneTargets {
                let entry = NSMenuItem(title: space.name,
                                       action: #selector(cloneToSpace(_:)),
                                       keyEquivalent: "")
                entry.target = self
                entry.image = SpaceIconView.menuImage(for: space.iconName)
                entry.representedObject = space.spaceId
                submenu.addItem(entry)
            }
            parent.submenu = submenu
            menu.addItem(parent)
        }

        return true
    }
    
    @MainActor
    @objc private func myDelete(_ item: NSMenuItem) {
        guard let controller = contextMenuWindowController,
              let bookmark = controller.browserState.bookmarkManager.bookmark(withGuid: guid) else { return }
        let manager = controller.browserState.bookmarkManager

        if bookmark.isFolder && !bookmark.children.isEmpty {
            let configuration = PhiAlertAppKitConfiguration(
                title: String(format: NSLocalizedString(
                    "common.bookmarkDeletion.nonEmptyFolderTitle",
                    value: "Delete %@?",
                    comment: "Bookmark folder deletion - Confirmation title when the folder contains items; %@ is the folder name"
                ), bookmark.title),
                message: NSLocalizedString(
                    "common.bookmarkDeletion.nonEmptyFolderMessage",
                    value: "The folder and its contents will be deleted.",
                    comment: "Bookmark folder deletion - Confirmation message when deleting a single folder containing items"
                ),
                style: .critical,
                secondaryAction: PhiAlertAppKitAction(
                    NSLocalizedString("common.bookmarkDeletion.cancelButton", value: "Cancel", comment: "Cancel button"),
                    response: .alertSecondButtonReturn
                ),
                primaryAction: PhiAlertAppKitAction(
                    NSLocalizedString("common.bookmarkDeletion.deleteButton", value: "Delete", comment: "Destructive button"),
                    role: .primary,
                    response: .alertFirstButtonReturn
                )
            )
            guard NSApp.runPhiAlert(configuration, relativeTo: controller.window) == .alertFirstButtonReturn else { return }
        }

        guard let current = manager.bookmark(withGuid: guid) else { return }
        manager.removeBookmark(current)
    }

    @MainActor
    @objc private func moveToSpace(_ sender: NSMenuItem) {
        guard let targetSpaceId = sender.representedObject as? String else { return }
        contextMenuState?
            .moveBookmark(self, toSpaceId: targetSpaceId)
    }

    @MainActor
    @objc private func cloneToSpace(_ sender: NSMenuItem) {
        guard let targetSpaceId = sender.representedObject as? String else { return }
        contextMenuState?
            .cloneBookmark(self, toSpaceId: targetSpaceId)
    }
    
    @MainActor
    @objc private func closeOpenTab() {
        contextMenuState?.closeBookmark(self)
    }

    @MainActor
    @objc private func duplicateBookmark() {
        contextMenuState?.duplicateBookmark(guid: guid)
    }

    @objc private func openInNewTab() {
        guard let _ = url else { return }
        // Open through the bookmark flow so the Chromium tab stays associated.
        contextMenuState?.createTab(url, fromPinOrBookmark: true)
    }

    /// Opens a fresh duplicate split for a split-view bookmark. Intentionally
    /// passes no `bookmarkGuid` so the existing bookmark→split binding (if
    /// any) is preserved and a future click on the bookmark still re-activates
    /// the originally-tracked split rather than this duplicate.
    @MainActor
    @objc private func openSplitInNewTab() {
        guard let state = contextMenuState else { return }
        state.openURLsAsSplit(splitPaneURLs, layout: layout ?? .vertical)
    }

    @MainActor
    @objc private func convertSplitLayout() {
        guard secondaryUrl?.isEmpty == false,
              let state = contextMenuState else {
            return
        }
        state.updateBookmarkSplitLayout(bookmarkGuid: guid,
                                        layout: (layout ?? .vertical).toggled)
    }

    /// Copies one URL of a split-view bookmark to the pasteboard. The menu
    /// item's `tag` selects which side: 0 = primary, 1 = secondary.
    @objc private func copySplitLink(_ item: NSMenuItem) {
        let raw: String?
        switch item.tag {
        case 0: raw = url
        case 1: raw = secondaryUrl
        default: raw = nil
        }
        guard let raw, !raw.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(URLProcessor.phiBrandEnsuredUrlString(raw), forType: .string)
    }

    /// Mirrors `openInSplitView` for Option-click, minus its two-fresh-tabs
    /// fallback: with no eligible focused partner the click falls back to the
    /// caller's normal open behavior instead. Split bookmarks (two URLs) keep
    /// their click-to-restore semantics.
    @MainActor
    func performSplitAction(in state: BrowserState) -> Bool {
        guard !isFolder,
              let url, !url.isEmpty,
              (secondaryUrl ?? "").isEmpty,
              let focusedTab = state.focusingTab,
              state.tabs.contains(where: { $0.guid == focusedTab.guid }),
              state.splitGroup(forTabId: focusedTab.guid) == nil else {
            return false
        }
        return state.formSplitFromBookmark(bookmarkGuid: guid,
                                           partnerTabId: focusedTab.guid,
                                           newTabSlot: .right)
    }

    @MainActor
    @objc private func openInSplitView() {
        guard let url, !url.isEmpty,
              let state = contextMenuState else { return }
        // Pair the bookmark with the focused tab — same path as drag-to-split
        // from the sidebar. If the bookmark already has an attached opened
        // tab, `formSplitFromBookmark` detaches it into the normal list and
        // uses that tab as one pane instead of opening a fresh duplicate.
        // Fall back to the two-fresh-tabs `openURLAsSplit` when there is no
        // valid partner (no focused tab, or the focused tab already lives
        // inside a split — splits can't nest).
        if let partnerTabId = state.focusingTab?.guid,
           state.splitGroup(forTabId: partnerTabId) == nil {
            state.formSplitFromBookmark(bookmarkGuid: guid,
                                        partnerTabId: partnerTabId,
                                        newTabSlot: .right)
            return
        }
        state.openURLAsSplit(url: url)
    }
    
    @objc private func renameBookmark() {
        let state = contextMenuState
        // Enter inline edit mode directly instead of showing a dialog.
        state?.bookmarkManager.triggerRename(for: self)
    }

    @MainActor
    private func makeChangeIconItem() -> NSMenuItem {
        if !splitPanes.isEmpty {
            return SplitIconMenu.makeItem(paneCount: splitPanes.count, layout: layout ?? .vertical,
                                          target: self, action: #selector(changeIcon(_:)))
        }
        let item = NSMenuItem(
            title: NSLocalizedString("sidebar.bookmarkContextMenu.changeIcon", value: "Change Icon…",
                comment: "Bookmark context menu - Open the emoji and icon picker for a bookmark"),
            action: #selector(changeIcon(_:)), keyEquivalent: "")
        item.target = self
        item.tag = 1
        return item
    }

    /// The tag is a `SplitIconMenu.Target`; a single bookmark is its first page.
    @MainActor
    @objc private func changeIcon(_ sender: NSMenuItem) {
        guard let window = contextMenuWindowController?.window,
              let manager = contextMenuState?.bookmarkManager else { return }
        let target = SplitIconMenu.Target(tag: sender.tag)
        let selected: String?
        switch target {
        case .split: selected = icons.split
        case .pane(let slot): selected = icons.pane(slot)
        }
        IconPickerPopover.show(
            selected: selected, in: window, anchorView: contextMenuAnchorView
        ) { [weak self, weak manager] icon in
            guard let self, let manager, let bookmark = manager.bookmark(withGuid: self.guid) else { return }
            var icons = bookmark.icons
            switch target {
            case .split: icons.split = icon
            case .pane(let slot): icons.setPane(slot, to: icon)
            }
            manager.updateIcons(guid: bookmark.guid, to: icons)
        }
    }

    @MainActor
    @objc private func editFolderAppearance() {
        guard isFolder else { return }
        // Defer until the context menu has dismissed so AppKit does not
        // compete with the SwiftUI popover for transient-window ownership.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: .bookmarkFolderAppearancePickerRequested, object: self)
        }
    }

    @MainActor
    @objc private func renameBookmarkFolderModal() {
        guard isFolder else { return }
        contextMenuState?.bookmarkManager.endInlineFolderNaming()
        edit()
    }
    
    @MainActor
    @objc private func newFolder() {
        guard let windowController = contextMenuWindowController else {
            return
        }
        let state = windowController.browserState
        if state.layoutMode != .comfortable {
            // Create an untitled folder and immediately enter inline edit mode.
            let untitledName = NSLocalizedString("sidebar.bookmarkFolder.defaultName", value: "Untitled", comment: "Default name for new bookmark folder")
            state.bookmarkManager.addFolderWithEditing(title: untitledName, to: self)
        } else {
            EditPinnedTabPresenter.presentModal(
                mode: .newFolder,
                from: windowController.window
            ) { [weak self] result in
                guard let self, let folderName = result.title, !folderName.isEmpty else { return }
                state.bookmarkManager.addFolder(title: folderName, to: self)
            }
        }
    }
    
    @MainActor
    @objc private func replaceSavedBookmarkURL() {
        Task { [contextMenuState, guid] in await contextMenuState?.replaceSavedURLForBookmark(guid: guid) }
    }

    @MainActor
    @objc private func replaceSavedBookmarkURLAndTitle() {
        Task { [contextMenuState, guid] in await contextMenuState?.replaceSavedURLForBookmark(guid: guid, includingTitle: true) }
    }

    @MainActor
    @objc private func edit() {
        guard let windowController = contextMenuWindowController else {
            return
        }
        let state = windowController.browserState
        let bookmarkGuid = self.guid
        let originalParentGuid = self.parent?.guid
        // Pass the existing secondary URL and title into the editor so the
        // split-view case shows the second name + URL fields and preserves the
        // values when those rows are left untouched.
        let initialSecondaryUrl = self.secondaryUrl
        let initialSecondaryTitle = self.secondaryTitle
        // A three- or four-pane split bookmark edits its further panes too.
        let initialExtraPanes = self.splitExtraPanes
        EditPinnedTabPresenter.presentModal(
            mode: isFolder ? .folder : .bookmark,
            title: title,
            urlString: url ?? "",
            secondaryUrlString: initialSecondaryUrl,
            secondaryTitleString: initialSecondaryTitle,
            extraPanes: initialExtraPanes,
            folderSource: state.bookmarkManager.editorFolderSource(),
            profileId: state.profileId,
            spaceId: state.spaceId,
            initialFolderGuid: originalParentGuid,
            from: windowController.window,
            onCreateFolder: { folderName in
                // The store answers the new folder's ID before the folder exists;
                // the move below waits for the folder's answer.
                state.bookmarkManager.addFolder(title: folderName)?.ids.first
            }
        ) { result in
            // Use double-optional for the split fields: `.none` leaves them
            // alone (non-split bookmark untouched), `.some(value)` writes —
            // including `.some("")` to clear. Clearing the secondary URL also
            // clears the secondary title at the persistence layer.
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
                        if let bookmark = state.bookmarkManager.bookmark(withGuid: bookmarkGuid) {
                            state.bookmarkManager.moveBookmark(bookmark, to: targetFolder)
                        }
                    } else {
                        state.bookmarkManager.moveBookmark(guid: bookmarkGuid, toFolderGuid: newParentGuid)
                    }
                }
            }
        }
    }
}
