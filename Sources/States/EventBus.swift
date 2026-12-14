// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
/// Routes bridge events to the owning window-scoped state.
enum EventScope {
    case window(browserId: Int)
    case profile(profileId: Int)
    case global
}

protocol AppEvent {
    var scope: EventScope { get }
}

protocol WindowEvent: AppEvent {
    var browserId: Int? { get }
}

struct TabEvent: WindowEvent {
    var browserId: Int?
    var scope: EventScope {
        if let browserId {
            return .window(browserId: browserId)
        } else {
            return .global
        }
    }
    let action: TabAction

    enum TabAction {
        case newTab(_ tab: Tab)
        case newTabWithContext(_ tab: Tab, context: NativeTabCreationContext)
        case closeTab(_ tabId: Int)
        case tabsRemoved(_ tabIds: [Int], indices: [Int: Int], activeTabId: Int?, restoreEntryIds: [Int: Int],
                         movedIds: Set<Int>)
        case tabsInserted(_ snapshot: BrowserState.RestoredWindowSnapshot)
        case focusTab(_ tab: Tab)
        case focusTabWithTabId(_ tabId: Int)
        case createTab(_ url: String)
        case openTab(_ url: String)
        case updateTabTitle(tabId: Int, newTitle: String, sentAt: UInt64)
        case updateTabIndex(_ indexesMap: [Int: Int])
        case updateTabRelationships(_ snapshot: NativeTabRelationshipSnapshot)
        case move(tab: Tab, toNewIndex: Int, selectAfterMove: Bool)

        /// Chromium produced the first non-empty paint for the tab.
        case tabReadyToDisplay(_ tabId: Int)

        /// Right-click "Open in Reading Mode" on the page. A request rather
        /// than a state change, so nothing buffers or replays it.
        case openReaderView(tabId: Int)

        /// "Open in Phi Chat" succeeded from the AI Chat panel that is the tab
        /// `chatTabId`: collapse that panel. A request rather than a state
        /// change, so nothing buffers or replays it.
        case collapseAIChat(chatTabId: Int)

        /// Right-click "Open Link in Peek View" on a link. A request rather
        /// than a state change, so nothing buffers or replays it.
        case openLinkAsPeek(sourceTabId: Int, url: String)

        /// Content-fullscreen entered/exited on a tab (HTML5 requestFullscreen).
        case tabContentFullscreenChanged(tabId: Int, isFullscreen: Bool)
    }
}

struct OmniEvent: WindowEvent {
    var browserId: Int?
    var scope: EventScope {
        if let browserId {
            return .window(browserId: browserId)
        } else {
            return .global
        }
    }
    
    let action: OmniAction
    
    enum OmniAction {
        case searchSuggestionResultChanged(suggestions: [[String: Any]], originalInput: String)
    }
}

struct TabGroupEvent: WindowEvent {
    var browserId: Int?
    var scope: EventScope {
        if let browserId {
            return .window(browserId: browserId)
        } else {
            return .global
        }
    }
    let action: TabGroupAction

    enum TabGroupAction {
        case groupCreated(token: String,
                          title: String,
                          color: GroupColor,
                          isCollapsed: Bool,
                          initialTabIds: [Int])
        case groupVisualDataChanged(token: String,
                                    title: String,
                                    color: GroupColor,
                                    isCollapsed: Bool)
        case groupClosed(token: String)
        case tabJoinedGroup(tabId: Int, token: String)
        case tabLeftGroup(tabId: Int, token: String)
    }
}

struct ExtensionEvent: WindowEvent {
    var browserId: Int?
    var scope: EventScope {
        if let browserId {
            return .window(browserId: browserId)
        } else {
            return .global
        }
    }
    let action: ExtensionAction

    enum ExtensionAction {
        case extensionChanged(info: [[AnyHashable : Any]])
        case badgeChanged(info: [AnyHashable: Any])
        case iconChanged(info: [AnyHashable: Any])
    }
}

struct SplitEvent: WindowEvent {
    var browserId: Int?
    var scope: EventScope {
        if let browserId {
            return .window(browserId: browserId)
        } else {
            return .global
        }
    }
    let action: SplitAction

    enum SplitAction {
        /// `tabIds` are the panes in slot order (two to four); `fractions`
        /// each pane's share of the split axis in the same order.
        /// `title` and `icon` are the split's name and icon, nil when it has
        /// none.
        case created(splitId: String,
                     tabIds: [Int],
                     layout: SplitLayout,
                     fractions: [Double],
                     title: String? = nil,
                     icon: String? = nil)
        case visualsChanged(splitId: String,
                            layout: SplitLayout,
                            fractions: [Double],
                            title: String? = nil,
                            icon: String? = nil)
        /// The panes in slot order after a reorder, or after a pane joined or
        /// left a split that stays up.
        case contentsChanged(splitId: String, tabIds: [Int])
        case removed(splitId: String)
        case openLinkAsSplitPartner(partnerTabId: Int, url: String)
    }
}


class EventBus {
    static let shared = EventBus()
    func send<T: AppEvent>(_ event: T) {
             switch event.scope {
             case .window(let windowId):
                 enqueue {
                     self.handleWindowEvent(event, windowId: windowId)
                 }

             case .profile:
                 fatalError("not support")

             case .global: fatalError("not support")
             }
    }
    
    /// Bridge callbacks and mutation completions share one FIFO queue. Never
    /// run inline: a handler may call back into Chromium after its stack unwinds.
    func enqueue(_ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { action() }
        }
    }

    @MainActor
    private func handleWindowEvent<T: AppEvent>(_ event: T, windowId: Int) {
        guard let browserState = BrowserWindowControllersManager.shared
            .getBrowserState(for: windowId) else {
            if BrowserWindowControllersManager.shared.isUnmanagedWindow(windowId) {
                return
            }
            AppLogWarn("Window not found for id: \(windowId)")
            return
        }
        switch event {
        case let tabEvent as TabEvent:
            handleTabEvent(tabEvent, in: browserState)
        case let omniEvent as OmniEvent:
            handleOmniEvent(omniEvent, in: browserState)
        case let extensionEvent as ExtensionEvent:
            handleExtensionEvent(extensionEvent, in: browserState)
        case let tabGroupEvent as TabGroupEvent:
            handleTabGroupEvent(tabGroupEvent, in: browserState)
        case let splitEvent as SplitEvent:
            handleSplitEvent(splitEvent, in: browserState)
        default:  fatalError("not support")
        }
    }
    
    @MainActor
    private func handleTabEvent(_ event: TabEvent, in state: BrowserState) {
        switch event.action {
        case .newTab(let tab):
            state.handleNewTabFromChromium(tab)
        case .newTabWithContext(let tab, let context):
            state.handleNewTabFromChromium(tab, context: context)
        case .closeTab(let tabId):
            state.closeTab(tabId)
        case .tabsRemoved(let tabIds, let indices, let activeTabId, let restoreEntryIds, let movedIds):
            state.applyTabsRemoved(tabIds, indices: indices, activeTabId: activeTabId,
                                   restoreEntryIds: restoreEntryIds, movedIds: movedIds)
        case .tabsInserted(let snapshot):
            state.handleInsertedTabsSnapshot(snapshot)
        case .focusTab(let tab):
            state.focuseTab(tab)
        case .focusTabWithTabId(let tabId):
            state.handleChromiumActiveTabChanged(tabId)
        case .createTab(let url):
            state.createTab(url)
        case .openTab(let url):
            state.openTab(url)
        case .updateTabTitle(let tabId, let newTitle, let sentAt):
            state.updateTabTitle(tabId: tabId, newTitle: newTitle, sentAt: sentAt)
        case .updateTabIndex(let indexesMap):
            state.reorderTabs(indexesMap)
        case .updateTabRelationships(let snapshot):
            state.applyRelationshipSnapshot(snapshot)
        case .move(let tab, let toNewIndex, let selectAfterMove):
            state.move(tab: tab, to: toNewIndex, selectAfterMove: selectAfterMove)
        case .openLinkAsPeek(let sourceTabId, let url):
            state.openLinkAsPeek(urlString: url, sourceTabId: sourceTabId)
        case .tabReadyToDisplay(let tabId):
            state.handleTabReadyToDisplay(tabId: tabId)
        case .tabContentFullscreenChanged(let tabId, let isFullscreen):
            state.handleTabContentFullscreen(tabId: tabId, isFullscreen: isFullscreen)
        case .openReaderView(let tabId):
            state.handleOpenReaderView(tabId: tabId)
        case .collapseAIChat(let chatTabId):
            state.handleCollapseAIChat(chatTabId: chatTabId)
        }
    }

    private func handleOmniEvent(_ event: OmniEvent, in state: BrowserState) {
        switch event.action {
        case .searchSuggestionResultChanged(let suggestions, let input):
            state.searchSuggestionChanged.send((suggestions, input))
        }
    }
    
    @MainActor
    private func handleTabGroupEvent(_ event: TabGroupEvent, in state: BrowserState) {
        switch event.action {
        case let .groupCreated(token, title, color, isCollapsed, initialTabIds):
            state.handleTabGroupCreated(token: token,
                                        title: title,
                                        color: color,
                                        isCollapsed: isCollapsed,
                                        initialTabIds: initialTabIds)
        case let .groupVisualDataChanged(token, title, color, isCollapsed):
            state.handleTabGroupVisualDataChanged(token: token,
                                                  title: title,
                                                  color: color,
                                                  isCollapsed: isCollapsed)
        case .groupClosed(let token):
            state.handleTabGroupClosed(token: token)
        case let .tabJoinedGroup(tabId, token):
            state.handleTabJoinedGroup(tabId: tabId, token: token)
        case let .tabLeftGroup(tabId, token):
            state.handleTabLeftGroup(tabId: tabId, token: token)
        }
    }

    private func handleExtensionEvent(_ event: ExtensionEvent, in state: BrowserState) {
        switch event.action {
        case .extensionChanged(let info):
            if let typedInfo = info as? [[String: Any]] {
                state.extensionManager.extensionChanged(typedInfo)
            }
        case .badgeChanged(let info):
            state.extensionManager.handleBadgeInfo(info)
        case .iconChanged(let info):
            state.extensionManager.handleIconInfo(info)
        }
    }

    @MainActor
    private func handleSplitEvent(_ event: SplitEvent, in state: BrowserState) {
        switch event.action {
        case let .created(splitId, tabIds, layout, fractions, title, icon):
            state.handleSplitCreated(splitId: splitId,
                                     tabIds: tabIds,
                                     layout: layout,
                                     fractions: fractions,
                                     title: title,
                                     icon: icon)
        case let .visualsChanged(splitId, layout, fractions, title, icon):
            state.handleSplitVisualsChanged(splitId: splitId,
                                            layout: layout,
                                            fractions: fractions,
                                            title: title,
                                            icon: icon)
        case let .contentsChanged(splitId, tabIds):
            state.handleSplitContentsChanged(splitId: splitId, tabIds: tabIds)
        case .removed(let splitId):
            state.handleSplitRemoved(splitId: splitId)
        case let .openLinkAsSplitPartner(partnerTabId, url):
            state.handleOpenLinkAsSplitPartner(partnerTabId: partnerTabId, url: url)
        }
    }
}
