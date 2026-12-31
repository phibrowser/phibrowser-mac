// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

final class TabAreaContextMenuHelper: NSObject {

    private weak var browserState: BrowserState?
    private let isHorizontalLayout: Bool
    /// Holds the button-visibility preferences the submenus toggle.
    private let defaults: UserDefaults

    init(browserState: BrowserState, isHorizontalLayout: Bool = false, defaults: UserDefaults = .standard) {
        self.browserState = browserState
        self.isHorizontalLayout = isHorizontalLayout
        self.defaults = defaults
    }

    func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(makeNewTabItem())

        menu.addItem(NSMenuItem(
            title: NSLocalizedString("common.tabAreaContextMenu.reopenClosedTabAction", value: "Reopen Closed Tab", comment: "Tab area context menu - Reopen the last closed tab"),
            action: canReopenClosedTab ? #selector(reopenClosedTab) : nil,
            keyEquivalent: "t"
        ).configured { $0.keyEquivalentModifierMask = [.command, .shift]; $0.target = self })

        // Bookmark writes are unavailable off-the-record, so incognito
        // windows skip the folder/bookmark block entirely.
        if browserState?.isIncognito != true {
            menu.addItem(.separator())

            menu.addItem(makeNewFolderItem())

            let hasBookmarkableTabs = browserState?.normalTabs.contains { !$0.isLocalPage } ?? false
            menu.addItem(NSMenuItem(
                title: NSLocalizedString("common.tabAreaContextMenu.bookmarkAllTabsAction", value: "Bookmark All Tabs", comment: "Tab area context menu - Bookmark all open tabs"),
                action: hasBookmarkableTabs ? #selector(bookmarkAllTabs) : nil,
                keyEquivalent: "d"
            ).configured { $0.keyEquivalentModifierMask = [.command, .shift]; $0.target = self })
        }

        menu.addItem(.separator())

        let layoutItem = NSMenuItem(
            title: NSLocalizedString("common.tabAreaContextMenu.layoutModeSubmenu", value: "Layout Mode", comment: "Tab area context menu - Switch layout mode"),
            action: nil,
            keyEquivalent: ""
        )
        layoutItem.submenu = buildLayoutSubmenu()
        menu.addItem(layoutItem)
        if !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            menu.addItem(NSMenuItem(
                title: SidebarPosition.isOnRight
                    ? NSLocalizedString("sidebar.contextMenu.moveLeft", value: "Move Sidebar to Left", comment: "Sidebar context menu - Move vertical tabs to the left window edge")
                    : NSLocalizedString("sidebar.contextMenu.moveRight", value: "Move Sidebar to Right", comment: "Sidebar context menu - Move vertical tabs to the right window edge"),
                action: #selector(moveSidebar), keyEquivalent: ""
            ).configured { $0.target = self })
        }

        appendActiveSpaceItems(to: menu, includesEditTheme: true)

        menu.addItem(.separator())
        if !isHorizontalLayout {
            let topButtonsItem = NSMenuItem(
                title: NSLocalizedString("common.tabAreaContextMenu.topButtonsSubmenu", value: "Top Buttons", comment: "Tab area context menu - Submenu to choose which buttons the sidebar header shows"),
                action: nil,
                keyEquivalent: ""
            )
            topButtonsItem.submenu = buildTopButtonsSubmenu()
            menu.addItem(topButtonsItem)
        }
        let buttonsItem = NSMenuItem(
            title: isHorizontalLayout
                ? NSLocalizedString("common.tabAreaContextMenu.toolbarButtonsSubmenu", value: "Toolbar Buttons", comment: "Tab strip context menu - Submenu to choose which buttons the top bar shows in the Comfortable layout")
                : NSLocalizedString("common.tabAreaContextMenu.bottomButtonsSubmenu", value: "Bottom Buttons", comment: "Tab area context menu - Submenu to choose which buttons the sidebar bottom bar shows"),
            action: nil,
            keyEquivalent: ""
        )
        buttonsItem.submenu = buildButtonsSubmenu()
        menu.addItem(buttonsItem)
    }

    /// The Space root row's "…" menu: the tab area menu without its reopen,
    /// bulk-bookmark, layout, theme and button entries.
    func populateSpaceRootMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(makeNewTabItem())
        if browserState?.isIncognito != true {
            menu.addItem(makeNewFolderItem())
        }
        appendActiveSpaceItems(to: menu, includesEditTheme: false)
    }

    private func makeNewTabItem() -> NSMenuItem {
        // Disable New Tab while the agent controls this Space: the user must not
        // add tabs to the agent's workspace until they take control. Nil action
        // greys it out via AppKit's automatic menu enabling.
        let agentLocked = MainActor.assumeIsolated {
            AgentSpaceManager.shared.isAgentOwned(browserState?.spaceId ?? "")
        }
        return NSMenuItem(
            title: NSLocalizedString("common.tabAreaContextMenu.newTabAction", value: "New Tab", comment: "Tab area context menu - Open a new browser tab"),
            action: agentLocked ? nil : #selector(newTab),
            keyEquivalent: "t"
        ).configured { $0.keyEquivalentModifierMask = .command; $0.target = agentLocked ? nil : self }
    }

    static let newFolderTitle = NSLocalizedString("common.tabAreaContextMenu.newBookmarkFolderAction", value: "New Folder", comment: "Tab area context menu - Create a new bookmark folder")

    private func makeNewFolderItem() -> NSMenuItem {
        NSMenuItem(
            title: Self.newFolderTitle,
            action: #selector(newFolder),
            keyEquivalent: ""
        ).configured { $0.target = self }
    }

    /// Active-Space controls, mirroring the Spaces menu / Space right-click.
    /// Only surface them while the Spaces feature is enabled and the window
    /// participates in Spaces — standalone incognito windows expose none;
    /// the Incognito Space's window does.
    private func appendActiveSpaceItems(to menu: NSMenu, includesEditTheme: Bool) {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              let browserState,
              browserState.participatesInSpaces == true else { return }
        menu.addItem(.separator())
        AppController.shared?.appendActiveSpaceMenuItems(
            to: menu,
            browserState: browserState,
            triggerScreenPoint: NSEvent.mouseLocation,
            includesEditTheme: includesEditTheme
        )
    }

    @objc private func moveSidebar() {
        PhiPreferences.GeneralSettings.saveSidebarPosition(SidebarPosition.isOnRight ? .left : .right)
    }

    @objc private func newTab() {
        browserState?.sessionWindowController?.newBrowserTab(nil)
    }

    /// Mirrors the menu bar's File > Reopen Closed Tab: enabled only while the
    /// window's profile has something to restore. Off-the-record profiles keep
    /// no restore history, so Chromium reports it disabled in incognito
    /// windows and the Incognito Space.
    private var canReopenClosedTab: Bool {
        guard let state = browserState else { return false }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.isCommandEnabled(_:windowId:))) else {
            // An older framework without the query: keep the item enabled.
            return true
        }
        return bridge.isCommandEnabled(Int32(CommandWrapper.IDC_RESTORE_TAB.rawValue),
                                       windowId: Int64(state.windowId))
    }

    @objc private func reopenClosedTab() {
        guard let state = browserState else { return }
        ChromiumLauncher.sharedInstance().bridge?.executeCommand(
            Int32(CommandWrapper.IDC_RESTORE_TAB.rawValue),
            windowId: Int64(state.windowId)
        )
    }

    @MainActor @objc private func newFolder() {
        guard let state = browserState else { return }
        if isHorizontalLayout {
            EditPinnedTabPresenter.presentModal(
                mode: .newFolder,
                from: state.windowController?.window
            ) { result in
                guard let folderName = result.title, !folderName.isEmpty else { return }
                state.bookmarkManager.addFolder(title: folderName)
            }
        } else {
            Self.newSidebarFolder(in: state)
        }
    }

    @MainActor static func newSidebarFolder(in state: BrowserState) {
        let untitledName = NSLocalizedString("common.bookmarkFolder.defaultName", value: "Untitled", comment: "Default name for new bookmark folder in root")
        state.bookmarkManager.addFolderWithEditing(title: untitledName, to: nil)
    }

    @objc private func bookmarkAllTabs() {
        guard let state = browserState else { return }
        let tabs = state.normalTabs
        guard !tabs.isEmpty else { return }
        for tab in tabs {
            if tab.isLocalPage { continue }
            let title = tab.title.isEmpty ? (tab.url ?? "") : tab.title
            let url = tab.url ?? ""
            guard !url.isEmpty else { continue }
            state.bookmarkManager.addBookmark(title: title,
                                              url: url,
                                              faviconData: tab.liveFaviconData ?? tab.cachedFaviconData,
                                              icon: tab.customIcon)
        }
    }

    @objc private func switchLayoutMode(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let mode = LayoutMode(rawValue: rawValue) else { return }
        PhiPreferences.GeneralSettings.saveLayoutMode(mode)
    }

    @objc private func toggleButtonVisibility(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let setting = PhiPreferences.GeneralSettings(rawValue: rawValue) else { return }
        defaults.set(!setting.loadValue(from: defaults), forKey: setting.rawValue)
    }

    // MARK: - Private

    /// The sidebar header's buttons. Search Tabs is listed only in the layout
    /// whose header shows it, and Back, Forward and Reload only in the one
    /// whose header holds them.
    private func buildTopButtonsSubmenu() -> NSMenu {
        typealias Setting = PhiPreferences.GeneralSettings
        var entries: [(Setting, String)] = []
        if browserState?.layoutMode == .performance {
            entries.append((.sidebarHeaderShowsBack,
                            NSLocalizedString("common.tabAreaContextMenu.topButtons.back", value: "Back", comment: "Tab area context menu - Top Buttons submenu item that shows or hides the sidebar header's Back button")))
            entries.append((.sidebarHeaderShowsForward,
                            NSLocalizedString("common.tabAreaContextMenu.topButtons.forward", value: "Forward", comment: "Tab area context menu - Top Buttons submenu item that shows or hides the sidebar header's Forward button")))
            entries.append((.sidebarHeaderShowsReload,
                            NSLocalizedString("common.tabAreaContextMenu.topButtons.reload", value: "Reload", comment: "Tab area context menu - Top Buttons submenu item that shows or hides the sidebar header's Reload button")))
        }
        if browserState?.layoutMode == .balanced {
            entries.append((.sidebarHeaderShowsSearchTabs,
                            NSLocalizedString("common.tabAreaContextMenu.topButtons.searchTabs", value: "Search Tabs", comment: "Tab area context menu - Top Buttons submenu item that shows or hides the sidebar header's Search Tabs button")))
        }
        entries.append((.sidebarHeaderShowsSidebarToggle,
                        NSLocalizedString("common.tabAreaContextMenu.topButtons.sidebarToggle", value: "Toggle Sidebar", comment: "Tab area context menu - Top Buttons submenu item that shows or hides the sidebar header's button that shows or hides the sidebar")))
        return buildToggleSubmenu(entries)
    }

    private func buildButtonsSubmenu() -> NSMenu {
        typealias Setting = PhiPreferences.GeneralSettings
        var entries: [(Setting, String)] = [
            (isHorizontalLayout ? Setting.topBarShowsProfile : .sidebarBottomBarShowsProfile,
             NSLocalizedString("common.tabAreaContextMenu.bottomButtons.profile", value: "Profile", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the profile button")),
        ]
        entries.append((isHorizontalLayout ? Setting.topBarShowsLibrary : .sidebarBottomBarShowsLibrary, LibraryViewModule.title))
        if browserState?.isIncognito != true {
            entries.append((isHorizontalLayout ? Setting.topBarShowsArchive : .sidebarBottomBarShowsArchive,
                            NSLocalizedString("common.tabAreaContextMenu.bottomButtons.archive", value: "Archive", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the button opening archived tabs")))
        }
        entries.append((isHorizontalLayout ? Setting.topBarShowsDownloads : .sidebarBottomBarShowsDownloads,
                        NSLocalizedString("common.tabAreaContextMenu.bottomButtons.downloads", value: "Downloads", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the downloads button")))
        let phiAIEnabled = UserDefaults.standard.bool(forKey: PhiPreferences.AISettings.phiAIEnabled.rawValue)
        if PhiPreferences.AISettings.memoryAvailable, browserState?.isIncognito != true {
            entries.append((isHorizontalLayout ? Setting.topBarShowsMemory : .sidebarBottomBarShowsMemory,
                            NSLocalizedString("common.tabAreaContextMenu.bottomButtons.memory", value: "Memory", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the AI memory button")))
        }
        if !ApplicationState.shared.isGuest {
            entries.append((isHorizontalLayout ? Setting.topBarShowsFeedback : .sidebarBottomBarShowsFeedback,
                            NSLocalizedString("common.tabAreaContextMenu.bottomButtons.feedback", value: "Feedback", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the feedback button")))
        }
        // Balanced shows Chat in the page's toolbar, not in the sidebar bottom bar.
        let barHostsChat = isHorizontalLayout || browserState?.layoutMode == .performance
        if phiAIEnabled, browserState?.isIncognito != true, barHostsChat {
            entries.append((isHorizontalLayout ? Setting.topBarShowsChat : .sidebarBottomBarShowsChat,
                            NSLocalizedString("common.tabAreaContextMenu.bottomButtons.chat", value: "Chat", comment: "Tab area context menu - Bottom Buttons submenu item that shows or hides the AI chat button")))
        }

        return buildToggleSubmenu(entries)
    }

    private func buildToggleSubmenu(_ entries: [(PhiPreferences.GeneralSettings, String)]) -> NSMenu {
        let submenu = NSMenu()
        for (setting, title) in entries {
            let item = NSMenuItem(
                title: title,
                action: #selector(toggleButtonVisibility(_:)),
                keyEquivalent: ""
            )
            item.representedObject = setting.rawValue
            item.target = self
            item.state = setting.loadValue(from: defaults) ? .on : .off
            item.image = buttonIcon(for: setting)
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
            submenu.addItem(item)
        }
        return submenu
    }

    private func buttonIcon(for setting: PhiPreferences.GeneralSettings) -> NSImage? {
        switch setting {
        case .sidebarHeaderShowsBack:
            return NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)
        case .sidebarHeaderShowsForward:
            return NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        case .sidebarHeaderShowsReload:
            return NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        case .sidebarHeaderShowsSearchTabs:
            return NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        case .sidebarHeaderShowsSidebarToggle:
            return NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
        case .topBarShowsProfile, .sidebarBottomBarShowsProfile:
            return NSImage(systemSymbolName: "person.crop.circle", accessibilityDescription: nil)
        case .topBarShowsLibrary, .sidebarBottomBarShowsLibrary:
            return NSImage(systemSymbolName: "gift", accessibilityDescription: nil)
        case .topBarShowsArchive, .sidebarBottomBarShowsArchive:
            return NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
        case .topBarShowsDownloads, .sidebarBottomBarShowsDownloads:
            return NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
        case .topBarShowsMemory, .sidebarBottomBarShowsMemory:
            return menuIcon(.memoryIcon, croppedTo: NSRect(x: 4, y: 4, width: 16, height: 16))
        case .topBarShowsFeedback, .sidebarBottomBarShowsFeedback:
            return menuIcon(.sidebarFeedback, croppedTo: NSRect(x: 0, y: 0, width: 16, height: 16))
        case .topBarShowsChat, .sidebarBottomBarShowsChat:
            return menuIcon(.sidebarChat, croppedTo: NSRect(x: 4.5, y: 4.5, width: 16.5, height: 16.5))
        default:
            return nil
        }
    }

    /// The button assets carry different padding; cropping it matches the icons to the menu's SF Symbols.
    /// They are drawn at 14 pt because the thin Memory outline blurs at 13 pt.
    private func menuIcon(_ resource: ImageResource, croppedTo sourceRect: NSRect) -> NSImage {
        let source = NSImage(resource: resource)
        let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            source.draw(in: rect.insetBy(dx: 1, dy: 1), from: sourceRect, operation: .sourceOver, fraction: 1)
            return true
        }
        icon.isTemplate = true
        return icon
    }

    private func buildLayoutSubmenu() -> NSMenu {
        let submenu = NSMenu()
        let currentMode = browserState?.layoutMode
        for mode in LayoutMode.allCases {
            let item = NSMenuItem(
                title: mode.displayName,
                action: #selector(switchLayoutMode(_:)),
                keyEquivalent: ""
            )
            item.representedObject = mode.rawValue
            item.target = self
            item.state = (mode == currentMode) ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }
}

private extension NSMenuItem {
    func configured(_ block: (NSMenuItem) -> Void) -> NSMenuItem {
        block(self)
        return self
    }
}

extension Tab {
    var isLocalPage: Bool {
        guard let url = url else { return false }
        return url.hasPrefix("chrome://") ||
        url.hasPrefix("phi://") ||
        url.hasPrefix("chrome-extension")
    }
}
