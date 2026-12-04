// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import AppKit

/// The sender of a command Phi hands to Chromium's own
/// `commandDispatchUsingKeyModifiers:`, which turns the current event's
/// modifiers into a window-open disposition (⌘: background tab, ⌘⇧:
/// foreground tab). `CommandDispatcher` leaves such a command to Chromium.
final class ChromiumDispositionCommandSender: NSObject {
    @objc let tag: Int

    init(_ command: CommandWrapper) {
        tag = command.rawValue
    }
}

struct CommandDispatcher {
    // Shortcut -> Chromium command mapping for events handled on the native side.
    private static let shortcutCommandMap: [ShortcutsKey: CommandWrapper] = [
        ShortcutsKey(characters: "t", modifiers: [.command]): .IDC_NEW_TAB,
        ShortcutsKey(characters: "0", modifiers: [.command]): .IDC_SELECT_TAB_0,
        ShortcutsKey(characters: "1", modifiers: [.command]): .IDC_SELECT_TAB_1,
        ShortcutsKey(characters: "2", modifiers: [.command]): .IDC_SELECT_TAB_2,
        ShortcutsKey(characters: "3", modifiers: [.command]): .IDC_SELECT_TAB_3,
        ShortcutsKey(characters: "4", modifiers: [.command]): .IDC_SELECT_TAB_4,
        ShortcutsKey(characters: "5", modifiers: [.command]): .IDC_SELECT_TAB_5,
        ShortcutsKey(characters: "6", modifiers: [.command]): .IDC_SELECT_TAB_6,
        ShortcutsKey(characters: "7", modifiers: [.command]): .IDC_SELECT_TAB_7,
    ]

    /// PHI-only commands intercepted in `handleKeyEquivalent` before Chromium sees them.
    private static let phiInterceptedCommands: [CommandWrapper] = [
        .IDC_SHOW_HISTORY,
        .PHI_TAB_SWITCHER_FORWARD,
        .PHI_TAB_SWITCHER_BACKWARD,
        .PHI_SELECT_NEXT_SPACE,
        .PHI_SELECT_PREVIOUS_SPACE,
        .PHI_FARRINGDON_TOGGLE,
        .PHI_CLEAR_ALL_TABS,
        .PHI_TOGGLE_BALANCED_LAYOUT,
        .PHI_COPY_URL,
        .PHI_TOGGLE_READER,
        .PHI_NEW_KIOSK_WINDOW,
        .PHI_NEW_INCOGNITO_SPACE,
        .PHI_SHARE_PAGE,
        .PHI_CAPTURE_FULL_PAGE,
        .PHI_CAPTURE_AREA,
        .PHI_SAVE_FOR_LATER,
        .PHI_SPLIT_WITH_NEW_TAB,
        .IDC_WINDOW_CLOSE_OTHER_TABS,
        .IDC_WINDOW_CLOSE_TABS_TO_RIGHT,
    ] + CommandWrapper.spaceSelectionCommands

    /// Commands swallowed while the focused tab shows the native NTP — it has no
    /// WebContents to inspect or view source of.
    private static let nativeNtpBlockedCommands: Set<CommandWrapper> = [
        .IDC_DEV_TOOLS,
        .IDC_DEV_TOOLS_INSPECT,
        .IDC_DEV_TOOLS_CONSOLE,
        .IDC_VIEW_SOURCE,
    ]

    /// Commands that stay available while a window is agent-controlled — only
    /// Space navigation, so the user can always leave the agent Space. Every
    /// other browser command (menu or shortcut) is blocked until they take
    /// control. See `isWindowAgentLocked`.
    private static let agentLockAllowedCommands: Set<CommandWrapper> =
        Set(CommandWrapper.spaceSelectionCommands
            + [.PHI_SELECT_NEXT_SPACE, .PHI_SELECT_PREVIOUS_SPACE])

    /// Reverse lookup: user-configured shortcut key → PHI command.
    /// Rebuilt when shortcuts change via `reloadPhiShortcutMap()`.
    private static var phiShortcutMap: [ShortcutsKey: CommandWrapper] = buildPhiShortcutMap()

    static func reloadPhiShortcutMap() {
        phiShortcutMap = buildPhiShortcutMap()
    }

    private static func buildPhiShortcutMap() -> [ShortcutsKey: CommandWrapper] {
        var map: [ShortcutsKey: CommandWrapper] = [:]
        for cmd in phiInterceptedCommands {
            if let key = Shortcuts.key(for: cmd) {
                map[key] = cmd
            }
        }
        return map
    }
    
    private static func isDownloadsURL(_ urlString: String?) -> Bool {
        guard let urlString, let components = URLComponents(string: urlString) else { return false }
        return components.scheme?.lowercased() == "chrome" && components.host?.lowercased() == "downloads"
    }

    @MainActor
    static func dispatchCommand(_ sender: Any, window: NSWindow) -> Bool {
        // Phi sent this command to Chromium on purpose, for the window-open
        // disposition Chromium reads from the event; let Chromium run it.
        if sender is ChromiumDispositionCommandSender { return false }
        guard let command = CommandWrapper(rawValue: (sender as AnyObject).tag) else {
            return false
        }
        return dispatchCommand(command, to: window)
    }
    
    /// True while `window` shows an agent Space the agent currently controls.
    /// Its workspace is off-limits to the user until they take control.
    @MainActor
    static func isWindowAgentLocked(_ window: NSWindow) -> Bool {
        guard let state = SpaceSessionControllersManager.shared
                .findControllerWith(window: window)?.browserState else { return false }
        return AgentSpaceManager.shared.isAgentOwned(state.spaceId)
    }

    @MainActor
    private static func dispatchCommand(_ command: CommandWrapper, to window: NSWindow,
                                        initiatingShortcut: ShortcutsKey? = nil) -> Bool {
        if SpaceSessionControllersManager.shared
            .isGuestTransitionInteractionBlocked {
            return true
        }
        if command == .PHI_NEW_KIOSK_WINDOW {
            guard let appController = AppController.shared else { return false }
            appController.newKioskWindowFromMenu(nil)
            return true
        }
        if command == .PHI_NEW_INCOGNITO_SPACE {
            guard spacesShortcutsEnabled else { return true }
            guard let appController = AppController.shared else { return false }
            appController.newIncognitoSpaceFromMenu(nil)
            return true
        }
        guard let windowController = SpaceSessionControllersManager.shared.findControllerWith(window: window) else {
            return false
        }
        if let kioskWindowController = windowController as? KioskBrowserWindowController {
            switch command {
            case .PHI_COPY_URL, .PHI_SHARE_PAGE, .PHI_TOGGLE_READER, .PHI_SAVE_FOR_LATER,
                 .PHI_CAPTURE_FULL_PAGE, .PHI_CAPTURE_AREA:
                // Kiosk already exposes these native page actions through its
                // menu/toolbar. Run their common handlers below, rather than
                // treating the Kiosk-specific switch's false as action failure.
                break
            default:
                return kioskWindowController.handleCommand(command)
            }
        }
        // Agent lock: while the agent controls this window, block every command
        // except Space navigation. The menu items are greyed and the shortcuts
        // swallowed in `handleKeyEquivalent`; this is the execution backstop for
        // anything that still reaches dispatch. Returning true = swallowed.
        if !agentLockAllowedCommands.contains(command), isWindowAgentLocked(window) {
            return true
        }
        // DevTools can't attach to the native NTP (no WebContents) — swallow the command.
        if nativeNtpBlockedCommands.contains(command),
           let tab = windowController.browserState.focusingTab,
           tab.isShowingNativeNTP {
            AppLogDebug("[DevToolsBlock] swallowed \(command) on native NTP")
            return true
        }

        switch command {
        case .PHI_CLEAR_ALL_TABS:
            windowController.browserState.clearAllTabs()
            return true
        case .PHI_TOGGLE_BALANCED_LAYOUT:
            // Balanced is the target from any other layout; pressing again
            // from Balanced returns to Performance, never to Comfortable.
            let mode = PhiPreferences.GeneralSettings.loadLayoutMode()
            PhiPreferences.GeneralSettings.saveLayoutMode(mode == .balanced ? .performance : .balanced)
            return true
        case .IDC_WINDOW_CLOSE_OTHER_TABS:
            let state = windowController.browserState
            if state.multiSelection.isActive {
                state.closeTabsOutsideMultiSelection()
            } else if let tab = state.focusingTab {
                state.closeTabs(keeping: [tab.guid])
            }
            return true
        case .IDC_WINDOW_CLOSE_TABS_TO_RIGHT:
            let state = windowController.browserState
            if let tab = state.focusingTab {
                state.closeTabs(state.directionalTabCloseCandidates(anchoredAt: [tab.guid], direction: .after))
            }
            return true
        case .IDC_SHOW_HISTORY:
            let state = windowController.browserState
            let historyURL = URLProcessor.processUserInput("phi://history")
            // Incognito cannot show History: Chromium opens it in a regular window.
            if state.isIncognito {
                state.openTab(historyURL)
            } else if let historyTab = state.tabs.first(where: { HistoryRoute.tab(for: $0.url) == .visits }) {
                historyTab.makeSelfActive()
            } else {
                state.createTabAtNewTabPosition(historyURL)
            }
            return true
        case .IDC_SHOW_DOWNLOADS:
            let state = windowController.browserState
            if let downloadsTab = state.tabs.first(where: { isDownloadsURL($0.url) }) {
                downloadsTab.makeSelfActive()
                return true
            }
            // Chromium shows Downloads in place over a new tab or blank page.
            if let tab = state.focusingTab,
               SpaceManager.isStrandedNewTab(tab) || tab.url == "about:blank" {
                return false
            }
            state.createTabAtNewTabPosition(URLProcessor.processUserInput("phi://downloads"))
            return true
        case .IDC_SHOW_BOOKMARK_BAR:
            // Keep the Chromium command identity while Phi owns its presentation.
            if PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
                AppController.shared?.toggleBookmarkBar(nil)
            }
            return true
        case .IDC_HOME:
            guard !AgentAnimationManager.shared.isActive(for: windowController.browserState.focusingTab?.guid ?? 0) else {
                // disable home command when the current tab is excuting agent job
                return true
            }
            return false
        case .IDC_BACK:
            windowController.goBack(nil)
            return true
        case .IDC_FORWARD:
            windowController.goForward(nil)
            return true
        case .IDC_NEW_TAB:
            windowController.newBrowserTab(nil)
            return true
        case .IDC_NEW_TAB_TO_RIGHT:
            // Placeholder mode has no active tab, so "to the right" has no
            // meaning — fall back to a plain new tab. Outside placeholder,
            // let Chromium handle it normally (it operates on active_index()).
            if windowController.browserState.isInPlaceholderMode {
                windowController.newBrowserTab(nil)
                return true
            }
            return false
        case .IDC_CLOSE_TAB:
            if windowController.handleCloseTab() {
                return true
            }
            // Closing the focused pane of a split takes just that pane out,
            // except in a split that a bookmark or a pinned record saves:
            // that one closes whole, and reopens in full from its entry.
            if let focusedTabId = windowController.browserState.focusingTab?.guid,
               windowController.browserState.closeSplitSavedInSidebar(containingTabId: focusedTabId) {
                return true
            }
            // ⌘W closing the last tab in a Space tears the whole window
            // slot down — same as ⇧⌘W / the red ✕ — rather than switching
            // to a sibling Space. It therefore deliberately does NOT tag
            // the slot as a tab-driven close (only the tab-row ✕ button,
            // `Tab.close()`, still does): an untagged close reaches
            // `unregisterWindow` as window-driven and cascades every
            // remaining Space in the slot shut.
            //
            // An INCOGNITO Space is the exception: it is an ephemeral
            // session inside the slot, not a user-perceived window of its
            // own, so ⌘W on its last tab reads as "close this Incognito
            // Space". That teardown is confirmed first ("Do not ask again"
            // suppressible) and then closes the Space's windows in every
            // slot, retreat-first — closing the last incognito window is
            // what makes Chromium destroy the shared OTR profile. Swallow
            // the command either way: on confirm the window close takes the
            // tab with it, on cancel nothing must close.
            let state = windowController.browserState
            if state.isIncognitoSpace, state.tabs.count <= 1 {
                MainActor.assumeIsolated {
                    SpaceManager.shared.requestCloseIncognitoSpace(spaceId: windowController.spaceId)
                }
                return true
            }
            return false
        case .IDC_FOCUS_LOCATION:
            windowController.openLocationBar(nil)
            return true
        case .IDC_TAB_SEARCH:
            windowController.toggleSearchTabs()
            return true
        case .IDC_WINDOW_PIN_TAB:
            return true
        case .IDC_SELECT_PREVIOUS_TAB:
            windowController.browserState.swicthTab(.back)
            return true
        case .IDC_SELECT_NEXT_TAB:
            windowController.browserState.swicthTab(.forward)
            return true
        case .PHI_TAB_SWITCHER_FORWARD:
            windowController.browserState.tabSwitchManager.handleStep(
                .forward, initiatingKey: initiatingShortcut)
            return true
        case .PHI_TAB_SWITCHER_BACKWARD:
            windowController.browserState.tabSwitchManager.handleStep(
                .backward, initiatingKey: initiatingShortcut)
            return true
        case .PHI_SELECT_NEXT_SPACE:
            return activateSpace(by: 1, from: windowController)
        case .PHI_SELECT_PREVIOUS_SPACE:
            return activateSpace(by: -1, from: windowController)
        case .PHI_FARRINGDON_TOGGLE:
            guard FarringdonOrganizer.canOrganizeTabs(in: windowController.browserState) else {
                return false
            }
            FarringdonOrganizer.organizeFocusedWindow()
            return true
        case .PHI_COPY_URL:
            let state = windowController.browserState
            guard let copiedURLs = state.copySelectedTabURLs() else { return false }
            OverlayToastCenter.shared.showURLCopyConfirmation(copiedURLs: copiedURLs, in: state)
            return true
        case .PHI_SHARE_PAGE:
            guard PageSharingPresenter.canShare(tab: windowController.browserState.pageCommandTarget) else {
                return false
            }
            windowController.sharePage(nil)
            return true
        case .PHI_CAPTURE_FULL_PAGE, .PHI_CAPTURE_AREA:
            let state = windowController.browserState
            let area = command == .PHI_CAPTURE_AREA
            guard PageScreenshotService.shared.canCapture(in: state, area: area) else { return false }
            PageScreenshotService.shared.capture(in: state, area: area)
            return true
        case .PHI_TOGGLE_READER:
            let state = windowController.browserState
            guard let tab = state.readerViewTarget(focusingTab: state.focusingTab),
                  !tab.isShowingNativeNTP else {
                return false
            }
            state.toggleReaderView(for: tab, from: .shortcut)
            return true
        case .PHI_SAVE_FOR_LATER:
            let state = windowController.browserState
            guard let tab = state.pageCommandTarget, SaveForLaterService.canSave(tab, in: state) else {
                return false
            }
            SaveForLaterService.save(tab: tab, in: state)
            return true
        case .PHI_SPLIT_WITH_NEW_TAB:
            return windowController.browserState.splitFocusedTabWithNewTab()
        case let c where c.spaceSelectionIndex != nil:
            guard let index = c.spaceSelectionIndex else { return false }
            return activateSpace(at: index, from: windowController)
        case .IDC_SELECT_LAST_TAB:
            windowController.browserState.swicthTab(.last)
            return true
        case .IDC_FOCUS_SEARCH:
            windowController.newBrowserTab(nil)
            return true
        case .IDC_FEEDBACK:
            windowController.showFeedbackWindow()
            return true
        case .IDC_IMPORT_SETTINGS:
            // Migration and browser-data import must not write into the user's
            // data at the same time. The menu item is greyed out while a
            // Migration is in flight, but the command also arrives from
            // Chromium, so the refusal lives at the chokepoint every route
            // passes through. Swallowed rather than explained: the greyed item
            // is where the user is told.
            guard !BrowserDataActivity.migrationBlocksImport else { return true }
            // Import targets the active Space's profile; off-the-record
            // windows (standalone incognito and the Incognito Space) have
            // no importable profile — tell the user instead of opening the
            // import window.
            guard !windowController.browserState.isIncognito else {
                windowController.presentImportUnavailableInIncognitoAlert()
                return true
            }
            windowController.showImportDataWindow()
            return true
        case .IDC_BOOKMARK_THIS_TAB:
            windowController.toggleBookmark(nil)
            return true
        case .IDC_SHOW_BOOKMARK_MANAGER:
            guard !windowController.browserState.isIncognito else { return true }
            windowController.browserState.createTabAtNewTabPosition(
                URLProcessor.processUserInput("phi://bookmarks")
            )
            return true
        case let c where c.rawValue >= CommandWrapper.IDC_SELECT_TAB_0.rawValue && c.rawValue <= CommandWrapper.IDC_SELECT_TAB_7.rawValue:
            SpaceSessionControllersManager.shared.findControllerWith(window: window)?.selectTabWithIndex(c.rawValue - CommandWrapper.IDC_SELECT_TAB_0.rawValue)
            return true
        default: break
        }
        return false
    }

    @MainActor
    private static func activateSpace(by step: Int, from windowController: SpaceSessionController) -> Bool {
        guard spacesShortcutsEnabled else { return false }
        // The slot's own list: agent Spaces hosted by other windows are not
        // cycled through here (`SpaceWindowSlot.presents`).
        guard let slot = windowController.slot else { return true }
        let spaces = slot.presentedSpaces
        guard spaces.count > 1 else { return true }
        guard let currentId = slot.activeSpaceId,
              let currentIdx = spaces.firstIndex(where: { $0.spaceId == currentId }) else {
            slot.activate(spaceId: spaces[0].spaceId, userInitiated: true)
            return true
        }
        let nextIdx = (currentIdx + step + spaces.count) % spaces.count
        slot.activate(spaceId: spaces[nextIdx].spaceId, userInitiated: true)
        return true
    }

    @MainActor
    private static func activateSpace(at index: Int, from windowController: SpaceSessionController) -> Bool {
        guard spacesShortcutsEnabled else { return false }
        guard let slot = windowController.slot else { return false }
        // Indexed into the slot's own list, matching the Spaces menu's
        // ⌃-number rows for this window (`AppController.rebuildSpacesMenu`).
        let spaces = slot.presentedSpaces
        guard spaces.indices.contains(index) else { return false }
        slot.activate(spaceId: spaces[index].spaceId, userInitiated: true)
        return true
    }

    private static var spacesShortcutsEnabled: Bool {
        PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
        && ApplicationState.shared.canUseBrowser
    }
    
    @MainActor
    static func handleKeyEquivalent(_ event: NSEvent, window: NSWindow) -> Bool {
        if SpaceSessionControllersManager.shared
            .isGuestTransitionInteractionBlocked {
            // Keep application lifecycle shortcuts available while every
            // browser command remains frozen behind the migration boundary.
            if ShortcutsKey.eventKeys(for: event)?.canonical
                == ShortcutsKey(characters: "q", modifiers: .command) {
                return false
            }
            return true
        }

        // Kiosk Space actions have independent keys and take precedence over
        // the ordinary window's menu equivalents only inside Kiosk windows.
        if let kiosk = SpaceSessionControllersManager.shared
                .findControllerWith(window: window) as? KioskBrowserWindowController,
           let command = interceptedKioskCommand(for: event) {
            return kiosk.handleCommand(command)
        }

        if let key = ShortcutsKey.eventKeys(for: event)?.canonical {
            for (command, redo) in [(CommandWrapper.IDC_CONTENT_CONTEXT_UNDO, false), (.IDC_CONTENT_CONTEXT_REDO, true)] {
                if key == Shortcuts.key(for: command),
                   let state = AppController.tabCleanupHistoryState(redo: redo),
                   SpaceSessionControllersManager.shared.findControllerWith(window: window)?.browserState === state {
                    if !state.isRestoringClearedTabs {
                        if redo { state.clearTabsUndoManager.redo() }
                        else { state.clearTabsUndoManager.undo() }
                    }
                    return true
                }
            }
        }

        // An applicable binding owns the key even when its action currently
        // has no result (for example, Copy URL without a copyable selection).
        // Returning the action's success here would let a hidden Chromium
        // alias execute a different command for the same press.
        if let phiCommand = interceptedPhiCommand(for: event),
           phiShortcutApplies(phiCommand, to: window) {
            // No Phi command runs from a picture-in-picture window alone on
            // this desktop. The commands that get here from it (a new Kiosk
            // window, a new incognito Space) skip the main menu, which is
            // greyed out then, so they are swallowed here. The global Kiosk
            // shortcut is a system hot key that never gets here, so it still
            // opens a Kiosk window, as it does from any other app.
            if PictureInPictureOnlyDesktop.isActive { return true }
            _ = dispatchCommand(phiCommand, to: window, initiatingShortcut: Shortcuts.key(for: phiCommand))
            return true
        }

        // Agent lock: swallow every other browser shortcut while the agent
        // controls this window, so Chromium never runs it. Space-navigation is
        // handled above and stays live, so the user can still leave the agent
        // Space with the keyboard.
        if isWindowAgentLocked(window) {
            return true
        }

        return false
    }

    /// Window/feature scope is distinct from transient action availability.
    /// Keep non-browser windows, unsupported Kiosk commands and absent indexed
    /// Space targets out of interception, without duplicating action validation.
    @MainActor
    private static func phiShortcutApplies(_ command: CommandWrapper, to window: NSWindow) -> Bool {
        if command == .PHI_NEW_KIOSK_WINDOW { return AppController.shared != nil }
        if command == .PHI_NEW_INCOGNITO_SPACE {
            return spacesShortcutsEnabled && AppController.shared != nil
        }
        guard let controller = SpaceSessionControllersManager.shared.findControllerWith(window: window) else {
            return false
        }
        if controller is KioskBrowserWindowController,
           !command.shortcutScope.contains(.kiosk) { return false }
        if command == .PHI_SELECT_NEXT_SPACE || command == .PHI_SELECT_PREVIOUS_SPACE {
            return spacesShortcutsEnabled
        }
        if let index = command.spaceSelectionIndex {
            return spacesShortcutsEnabled
                && controller.slot?.presentedSpaces.indices.contains(index) == true
        }
        if command == .PHI_SAVE_FOR_LATER {
            return SaveForLaterService.isAvailable(in: controller.browserState)
        }
        return true
    }

    static func interceptedKioskCommand(
        for event: NSEvent,
        inputSourceIdentifier: String? = nil
    ) -> CommandWrapper? {
        Shortcuts.Group.kiosk.commands.first { command in
            guard let key = Shortcuts.key(for: command) else { return false }
            return matchedPhiCommand(
                for: event,
                shortcutMap: [key: command],
                inputSourceIdentifier: inputSourceIdentifier
            ) != nil
        }
    }

    static func interceptedPhiCommand(
        for event: NSEvent,
        inputSourceIdentifier: String? = nil
    ) -> CommandWrapper? {
        matchedPhiCommand(
            for: event,
            shortcutMap: phiShortcutMap,
            inputSourceIdentifier: inputSourceIdentifier
        )
    }

    static func matchedPhiCommand(
        for event: NSEvent,
        shortcutMap: [ShortcutsKey: CommandWrapper],
        inputSourceIdentifier: String? = nil
    ) -> CommandWrapper? {
        let eventKeys: ShortcutsKey.EventKeys?
        if let inputSourceIdentifier {
            eventKeys = ShortcutsKey.eventKeys(
                for: event,
                inputSourceIdentifier: inputSourceIdentifier
            )
        } else {
            eventKeys = ShortcutsKey.eventKeys(for: event)
        }
        guard let eventKeys else { return nil }
        return shortcutMap.compactMap { key, command -> (rank: Int, command: CommandWrapper)? in
            guard let rank = eventKeys.matchingRank(for: key) else { return nil }
            return (rank, command)
        }.min {
            // Old configurations may contain equivalent conflicting bindings.
            // Keep resolution stable instead of depending on Dictionary order.
            $0.rank == $1.rank ? $0.command.rawValue < $1.command.rawValue : $0.rank < $1.rank
        }?.command
    }
    
    @MainActor
    static func dispatchCommand(_ commandId: Int32, window: NSWindow) -> Bool {
        // Chromium asks here before it runs the command a key resolved to in
        // one of its windows, a document picture-in-picture window and its
        // alerts included, and before the page sees the key. Swallow every
        // command while a picture-in-picture window is alone on this
        // desktop, for two reasons: Chromium reads the main menu's enabled
        // states without validating the submenus, so they can predate that
        // state; and its shortcuts outside the main menu are never validated
        // (Control-Command-P would open a tab in a Phi window on another
        // desktop). The page misses those keys then.
        if PictureInPictureOnlyDesktop.isActive { return true }
        guard let command = CommandWrapper(rawValue: Int(commandId)) else {
            return false
        }
        AppLogDebug("will dispatch command: \(command)")
        return dispatchCommand(command, to: window)
    }
}
