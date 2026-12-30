// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Phi commands offered in the V2 omnibox. Chromium ranks them by title,
/// keywords and use, and forwards the chosen raw value back for execution.
/// Command mode lists equally good, equally used matches in declaration order.
enum OmniboxCommand: String, CaseIterable {
    case copyURL
    case sharePage
    case captureFullPage
    case captureArea
    case saveToFolio
    case toggleReaderView
    case duplicateTab
    case muteSite
    case reloadPage
    case forceReloadPage
    case nextTab
    case previousTab
    case closeTab
    case reopenClosedTab
    case nextSpace
    case previousSpace
    case closeWindow
    case newIncognitoWindow
    case newIncognitoSpace
    case newKioskWindow
    case organizeTabs
    case clearAllTabs
    case expandAllFolders
    case collapseAllFolders
    case toggleChat
    case newConversation
    case openLibrary
    case openHistory
    case openDownloads
    case openBookmarkManager
    case openSettings
    case clearBrowsingData
    case manageExtensions
    case newSplitView
    case addVerticalSplitView
    case addLeftSplit
    case addTopSplit
    case removeSplitView
    case closeSplitPane
    case switchToLightMode
    case switchToDarkMode
    case switchToBalancedMode
    case switchToPerformanceMode
    case switchToComfortableMode

    var title: String {
        switch self {
        case .copyURL:
            return NSLocalizedString("omnibox.command.copyURL", value: "Copy URL",
                comment: "Omnibox commands - Copies the current page's URL")
        case .sharePage:
            return NSLocalizedString("omnibox.command.sharePage", value: "Share page",
                comment: "Omnibox commands - Opens the system share menu for the current page")
        case .captureFullPage:
            return NSLocalizedString("omnibox.command.captureFullPage", value: "Capture full page",
                comment: "Omnibox commands - Takes a screenshot of the entire current page")
        case .captureArea:
            return NSLocalizedString("omnibox.command.captureArea", value: "Capture area",
                comment: "Omnibox commands - Selects an area of the current page for a screenshot")
        case .saveToFolio:
            return NSLocalizedString("omnibox.command.saveToFolio", value: "Save to Folio",
                comment: "Omnibox commands - Saves the current page to Folio")
        case .toggleReaderView:
            return NSLocalizedString("omnibox.command.toggleReaderView", value: "Toggle reader view",
                comment: "Omnibox commands - Opens or closes Reader for the current page")
        case .duplicateTab:
            return NSLocalizedString("omnibox.command.duplicateTab", value: "Duplicate tab",
                comment: "Omnibox commands - Opens a copy of the current tab")
        case .muteSite:
            return NSLocalizedString("omnibox.command.muteSite", value: "Mute site",
                comment: "Omnibox commands - Mutes or unmutes the current site")
        case .reloadPage:
            return NSLocalizedString("omnibox.command.reloadPage", value: "Reload page",
                comment: "Omnibox commands - Reloads the current page")
        case .forceReloadPage:
            return NSLocalizedString("omnibox.command.forceReloadPage", value: "Force reload page",
                comment: "Omnibox commands - Reloads the current page without using the cache")
        case .nextTab:
            return NSLocalizedString("omnibox.command.nextTab", value: "Next tab",
                comment: "Omnibox commands - Switches to the next tab")
        case .previousTab:
            return NSLocalizedString("omnibox.command.previousTab", value: "Previous tab",
                comment: "Omnibox commands - Switches to the previous tab")
        case .closeTab:
            return NSLocalizedString("omnibox.command.closeTab", value: "Close tab",
                comment: "Omnibox commands - Closes the current tab")
        case .reopenClosedTab:
            return NSLocalizedString("omnibox.command.reopenClosedTab", value: "Reopen closed tab",
                comment: "Omnibox commands - Reopens the most recently closed tab")
        case .nextSpace:
            return NSLocalizedString("omnibox.command.nextSpace", value: "Next Space",
                comment: "Omnibox commands - Switches to the next Space")
        case .previousSpace:
            return NSLocalizedString("omnibox.command.previousSpace", value: "Previous Space",
                comment: "Omnibox commands - Switches to the previous Space")
        case .closeWindow:
            return NSLocalizedString("omnibox.command.closeWindow", value: "Close window",
                comment: "Omnibox commands - Closes the current window")
        case .newIncognitoWindow:
            return NSLocalizedString("omnibox.command.newIncognitoWindow", value: "New Incognito window",
                comment: "Omnibox commands - Opens a new Incognito window")
        case .newIncognitoSpace:
            return NSLocalizedString("omnibox.command.newIncognitoSpace", value: "New Incognito Space",
                comment: "Omnibox commands - Creates a new Incognito Space")
        case .newKioskWindow:
            return NSLocalizedString("omnibox.command.newKioskWindow", value: "New Kiosk window",
                comment: "Omnibox commands - Asks for a page and opens it in a new Kiosk window")
        case .organizeTabs:
            return NSLocalizedString("omnibox.command.organizeTabs", value: "Organize tabs with AI",
                comment: "Omnibox commands - Groups the open tabs with AI")
        case .clearAllTabs:
            return NSLocalizedString("omnibox.command.clearAllTabs", value: "Clear all tabs",
                comment: "Omnibox commands - Closes ordinary tabs that are not currently displayed")
        case .expandAllFolders:
            return NSLocalizedString("omnibox.command.expandAllFolders", value: "Expand all folders",
                comment: "Omnibox commands - Expands every bookmark folder in the sidebar")
        case .collapseAllFolders:
            return NSLocalizedString("omnibox.command.collapseAllFolders", value: "Collapse all folders",
                comment: "Omnibox commands - Collapses every bookmark folder in the sidebar")
        case .toggleChat:
            return NSLocalizedString("omnibox.command.toggleChat", value: "Toggle chat",
                comment: "Omnibox commands - Shows or hides the chat panel")
        case .newConversation:
            return NSLocalizedString("omnibox.command.newConversation", value: "New conversation",
                comment: "Omnibox commands - Starts a new conversation in the chat panel")
        case .openLibrary:
            return NSLocalizedString("omnibox.command.openLibrary", value: "Open Library",
                comment: "Omnibox commands - Shows Library")
        case .openHistory:
            return NSLocalizedString("omnibox.command.openHistory", value: "Open History",
                comment: "Omnibox commands - Opens the browsing history page")
        case .openDownloads:
            return NSLocalizedString("omnibox.command.openDownloads", value: "Open Downloads",
                comment: "Omnibox commands - Opens the downloads page")
        case .openBookmarkManager:
            return NSLocalizedString("omnibox.command.openBookmarkManager", value: "Open Bookmark manager",
                comment: "Omnibox commands - Opens the bookmark manager page")
        case .openSettings:
            return NSLocalizedString("omnibox.command.openSettings", value: "Open Settings",
                comment: "Omnibox commands - Opens the Settings window")
        case .clearBrowsingData:
            return NSLocalizedString("omnibox.command.clearBrowsingData", value: "Clear browsing data",
                comment: "Omnibox commands - Opens the page for choosing which browsing data to clear")
        case .switchToBalancedMode:
            return NSLocalizedString("omnibox.command.switchToBalancedMode", value: "Switch to balanced mode",
                comment: "Omnibox commands - Sets the browser layout preference to balanced mode")
        case .switchToPerformanceMode:
            return NSLocalizedString("omnibox.command.switchToPerformanceMode", value: "Switch to performance mode",
                comment: "Omnibox commands - Sets the browser layout preference to performance mode")
        case .switchToComfortableMode:
            return NSLocalizedString("omnibox.command.switchToComfortableMode", value: "Switch to comfortable mode",
                comment: "Omnibox commands - Sets the browser layout preference to comfortable mode")
        case .switchToLightMode:
            return NSLocalizedString("omnibox.command.switchToLightMode", value: "Switch to light mode",
                comment: "Omnibox commands - Sets the browser appearance preference to light mode")
        case .switchToDarkMode:
            return NSLocalizedString("omnibox.command.switchToDarkMode", value: "Switch to dark mode",
                comment: "Omnibox commands - Sets the browser appearance preference to dark mode")
        case .removeSplitView:
            return NSLocalizedString("omnibox.command.removeSplitView", value: "Remove split view",
                comment: "Omnibox commands - Separates the current split into two tabs without closing either page")
        case .closeSplitPane:
            return NSLocalizedString("omnibox.command.closeSplitPane", value: "Close split pane",
                comment: "Omnibox commands - Closes the focused pane of the current split and its page")
        case .manageExtensions:
            return NSLocalizedString("omnibox.command.manageExtensions", value: "Manage extensions",
                comment: "Omnibox commands - Command that opens the extensions management page")
        case .newSplitView:
            return NSLocalizedString("omnibox.command.addRightSplit", value: "Add right split",
                comment: "Omnibox commands - Adds a new pane to the right of the current tab")
        case .addVerticalSplitView:
            return NSLocalizedString("omnibox.command.addBottomSplit", value: "Add bottom split",
                comment: "Omnibox commands - Adds a new pane below the current tab")
        case .addLeftSplit:
            return NSLocalizedString("omnibox.command.addLeftSplit", value: "Add left split",
                comment: "Omnibox commands - Adds a new pane to the left of the current tab")
        case .addTopSplit:
            return NSLocalizedString("omnibox.command.addTopSplit", value: "Add top split",
                comment: "Omnibox commands - Adds a new pane above the current tab")
        }
    }

    /// English, so they also match when the title is localized.
    var keywords: [String] {
        switch self {
        case .copyURL: return ["link", "clipboard"]
        case .sharePage: return ["send", "airdrop", "link"]
        case .captureFullPage: return ["screenshot", "image"]
        case .captureArea: return ["screenshot", "image", "region"]
        case .saveToFolio: return ["read", "later", "markdown"]
        case .toggleReaderView: return ["reading", "article"]
        case .duplicateTab: return ["copy", "clone"]
        case .muteSite: return ["unmute", "sound", "audio"]
        case .reloadPage: return ["refresh", "current"]
        case .forceReloadPage: return ["refresh", "hard", "cache", "current"]
        case .nextTab: return ["switch", "select"]
        case .previousTab: return ["switch", "select"]
        case .closeTab: return ["page", "current"]
        case .reopenClosedTab: return ["restore", "undo"]
        case .nextSpace: return ["switch", "select"]
        case .previousSpace: return ["switch", "select"]
        case .closeWindow: return ["current"]
        case .newIncognitoWindow: return ["private"]
        case .newIncognitoSpace: return ["private"]
        case .newKioskWindow: return ["popup"]
        case .organizeTabs: return ["group", "tidy", "clean"]
        case .clearAllTabs: return ["close", "clean"]
        case .expandAllFolders: return ["unfold", "bookmarks", "sidebar"]
        case .collapseAllFolders: return ["fold", "bookmarks", "sidebar"]
        case .toggleChat: return ["ai", "assistant", "sidebar"]
        case .newConversation: return ["ai", "chat", "assistant"]
        case .openLibrary: return ["media", "archive"]
        case .openHistory: return ["visited", "recent"]
        case .openDownloads: return ["files"]
        case .openBookmarkManager: return ["bookmarks", "favorites"]
        case .openSettings: return ["preferences", "options"]
        case .clearBrowsingData: return ["cookies", "cache", "history", "privacy", "delete"]
        case .switchToBalancedMode: return ["switch", "balanced", "mode", "layout"]
        case .switchToPerformanceMode: return ["switch", "performance", "mode", "layout"]
        case .switchToComfortableMode: return ["switch", "comfortable", "mode", "layout"]
        case .switchToLightMode: return ["switch", "light", "mode", "appearance", "theme"]
        case .switchToDarkMode: return ["switch", "dark", "mode", "appearance", "theme"]
        case .removeSplitView: return ["remove", "split", "view", "unsplit", "separate"]
        case .closeSplitPane: return ["current", "view", "tab"]
        case .manageExtensions: return ["manage", "extensions", "add-ons", "plugins"]
        case .newSplitView: return ["add", "new", "right", "split", "view", "pane", "side by side"]
        case .addVerticalSplitView: return ["add", "vertical", "split", "view", "bottom", "stacked"]
        case .addLeftSplit: return ["add", "left", "split", "horizontal", "pane"]
        case .addTopSplit: return ["add", "top", "split", "vertical", "pane"]
        }
    }

    var symbolName: String {
        switch self {
        case .copyURL: return "link"
        case .sharePage: return "square.and.arrow.up"
        case .captureFullPage: return "camera.viewfinder"
        case .captureArea: return "rectangle.dashed"
        case .saveToFolio: return "tray.and.arrow.down"
        case .toggleReaderView: return "doc.plaintext"
        case .duplicateTab: return "plus.square.on.square"
        case .muteSite: return "speaker.slash"
        case .reloadPage: return "arrow.clockwise"
        case .forceReloadPage: return "arrow.triangle.2.circlepath"
        case .nextTab: return "chevron.right"
        case .previousTab: return "chevron.left"
        case .closeTab: return "xmark"
        case .reopenClosedTab: return "arrow.uturn.backward"
        case .nextSpace: return "chevron.right.2"
        case .previousSpace: return "chevron.left.2"
        case .closeWindow: return "xmark.rectangle"
        case .newIncognitoWindow: return "eyeglasses"
        case .newIncognitoSpace: return "eyeglasses"
        case .newKioskWindow: return "macwindow"
        case .organizeTabs: return "wand.and.stars"
        case .clearAllTabs: return "xmark.square"
        case .expandAllFolders: return "rectangle.expand.vertical"
        case .collapseAllFolders: return "rectangle.compress.vertical"
        case .toggleChat: return "bubble.left.and.bubble.right"
        case .newConversation: return "square.and.pencil"
        case .openLibrary: return "books.vertical"
        case .openHistory: return "clock"
        case .openDownloads: return "arrow.down.circle"
        case .openBookmarkManager: return "bookmark"
        case .openSettings: return "gearshape"
        case .clearBrowsingData: return "trash"
        case .switchToBalancedMode, .switchToPerformanceMode, .switchToComfortableMode:
            return "rectangle.3.group"
        case .switchToLightMode: return "sun.max"
        case .switchToDarkMode: return "moon"
        case .removeSplitView: return "rectangle"
        case .closeSplitPane: return "xmark.rectangle.portrait"
        case .manageExtensions: return "puzzlepiece.extension"
        case .newSplitView, .addLeftSplit: return "rectangle.split.2x1"
        case .addVerticalSplitView, .addTopSplit: return "rectangle.split.1x2"
        }
    }

    /// The action in Settings > Shortcuts this command runs, if it is one.
    var shortcut: CommandWrapper? {
        switch self {
        case .copyURL: return .PHI_COPY_URL
        case .sharePage: return .PHI_SHARE_PAGE
        case .captureFullPage: return .PHI_CAPTURE_FULL_PAGE
        case .captureArea: return .PHI_CAPTURE_AREA
        case .saveToFolio: return .PHI_SAVE_FOR_LATER
        case .toggleReaderView: return .PHI_TOGGLE_READER
        case .duplicateTab: return .IDC_DUPLICATE_TAB
        case .muteSite: return .IDC_WINDOW_MUTE_SITE
        case .reloadPage: return .IDC_RELOAD
        case .forceReloadPage: return .IDC_RELOAD_BYPASSING_CACHE
        case .nextTab: return .IDC_SELECT_NEXT_TAB
        case .previousTab: return .IDC_SELECT_PREVIOUS_TAB
        case .closeTab: return .IDC_CLOSE_TAB
        case .reopenClosedTab: return .IDC_RESTORE_TAB
        case .nextSpace: return .PHI_SELECT_NEXT_SPACE
        case .previousSpace: return .PHI_SELECT_PREVIOUS_SPACE
        case .closeWindow: return .IDC_CLOSE_WINDOW
        case .newIncognitoWindow: return .IDC_NEW_INCOGNITO_WINDOW
        case .newIncognitoSpace: return .PHI_NEW_INCOGNITO_SPACE
        case .newKioskWindow: return .PHI_NEW_KIOSK_WINDOW
        case .organizeTabs: return .PHI_FARRINGDON_TOGGLE
        case .clearAllTabs: return .PHI_CLEAR_ALL_TABS
        case .toggleChat: return .PHI_TOGGLE_CHATBAR
        case .newConversation: return .PHI_NEW_CONVERSATION
        case .openLibrary: return .PHI_TOGGLE_LIBRARY
        case .openHistory: return .IDC_SHOW_HISTORY
        case .openDownloads: return .IDC_SHOW_DOWNLOADS
        case .openBookmarkManager: return .IDC_SHOW_BOOKMARK_MANAGER
        case .openSettings: return .IDC_OPTIONS
        case .clearBrowsingData: return .IDC_CLEAR_BROWSING_DATA
        case .manageExtensions: return .IDC_MANAGE_EXTENSIONS
        case .newSplitView: return .PHI_SPLIT_WITH_NEW_TAB
        default: return nil
        }
    }

    /// Whether Enter may run the command as the first search result. Commands
    /// that change or close many tabs at once must be picked.
    var canBeOmniboxDefault: Bool {
        switch self {
        case .organizeTabs, .clearAllTabs, .closeWindow: return false
        default: return true
        }
    }

    /// Prefix of the key the new tab page sends to `sidecar.getCustomIcon`
    /// for a command's icon, followed by the command's ID.
    static let sidecarIconPrefix = "command:"

    /// A command's symbol as a template PNG at twice the new tab page's row
    /// size. The page tints it.
    @MainActor
    fileprivate static func symbolPNGDataURL(_ symbolName: String) -> String? {
        let side: CGFloat = 32
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .medium)),
              symbol.size.width > 0, symbol.size.height > 0 else { return nil }
        let scale = min(side / symbol.size.width, side / symbol.size.height, 1)
        let drawn = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
        let canvas = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            symbol.draw(in: NSRect(x: bounds.midX - drawn.width / 2, y: bounds.midY - drawn.height / 2,
                                   width: drawn.width, height: drawn.height))
            return true
        }
        guard let data = canvas.pngData() else { return nil }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}

/// A command as the omnibox lists it: an `OmniboxCommand`, or switching to one
/// of the window's Spaces.
struct OmniboxCommandItem: Equatable {
    /// `OmniboxCommand.rawValue`, or `spaceIDPrefix` and the Space's ID.
    /// Chromium accepts up to 64 letters, digits, dots, dashes and underscores.
    let id: String
    let title: String
    let keywords: [String]
    /// An SF Symbol or an `IconPickerSelection` storage value.
    let iconName: String
    let canBeDefault: Bool

    private static let spaceIDPrefix = "space."
    private static let fallbackSpaceIconName = "rectangle.stack"

    init(_ command: OmniboxCommand) {
        id = command.rawValue
        title = command.title
        keywords = command.keywords
        iconName = command.symbolName
        canBeDefault = command.canBeOmniboxDefault
    }

    /// Never the default of a search: a Space's name can be any word the user
    /// also searches for.
    init(switchingTo space: Space) {
        id = Self.spaceIDPrefix + space.spaceId
        title = String(format: NSLocalizedString("omnibox.command.switchToSpace", value: "Switch to Space %@",
            comment: "Omnibox commands - Switches to the Space with the given name"), space.name)
        keywords = ["switch", "space"]
        iconName = Self.iconName(of: space)
        canBeDefault = false
    }

    static func spaceID(ofCommand id: String) -> String? {
        id.hasPrefix(spaceIDPrefix) ? String(id.dropFirst(spaceIDPrefix.count)) : nil
    }

    static func iconName(ofCommand id: String) -> String? {
        guard let spaceID = spaceID(ofCommand: id) else { return OmniboxCommand(rawValue: id)?.symbolName }
        return SpaceManager.shared.spaces.first { $0.spaceId == spaceID }.map(iconName(of:))
    }

    private static func iconName(of space: Space) -> String {
        if IconPickerSelection.fromStorageValue(space.iconName) != nil
            || NSImage(systemSymbolName: space.iconName, accessibilityDescription: nil) != nil {
            return space.iconName
        }
        return fallbackSpaceIconName
    }

    /// The reply to the new tab page's request for a command's icon. Icons are
    /// templates unless marked otherwise.
    @MainActor
    static func sidecarIconReply(iconName: String) -> String? {
        let selection = IconPickerSelection.fromStorageValue(iconName)
        guard let url = selection.map({ $0.pngDataURL() }) ?? OmniboxCommand.symbolPNGDataURL(iconName) else {
            return nil
        }
        return selection?.isEmoji == true
            ? #"{"dataUrl":"\#(url)","template":false}"#
            : #"{"dataUrl":"\#(url)"}"#
    }

    fileprivate var titleWords: [String] {
        var words: [String] = []
        title.enumerateSubstrings(in: title.startIndex..., options: .byWords) { word, _, _, _ in
            if let word { words.append(word) }
        }
        return words
    }
}

extension BrowserState {
    /// Chromium drops the whole catalog past these limits.
    private static let omniboxCatalogLimit = (commands: 256, titleBytes: 256)

    @MainActor
    func omniboxCommandCatalog() -> OmniboxNativeCommandSnapshot {
        let limit = Self.omniboxCatalogLimit
        let commands = availableOmniboxCommands.filter { $0.title.utf8.count <= limit.titleBytes }.prefix(limit.commands)
        return .init(status: .complete, entities: commands.map {
            .init(commandID: $0.id, title: $0.title, keywords: $0.keywords,
                  useCount: omniboxCommandUseCount($0.id), canBeDefault: $0.canBeDefault)
        })
    }

    @MainActor
    private var availableOmniboxCommands: [OmniboxCommandItem] {
        OmniboxCommand.allCases.filter { canPerformOmniboxCommand($0) }.map(OmniboxCommandItem.init)
            + omniboxSwitchableSpaces.map(OmniboxCommandItem.init(switchingTo:))
    }

    /// The other Spaces this window shows, in strip order.
    @MainActor
    private var omniboxSwitchableSpaces: [Space] {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue() else { return [] }
        return (windowController?.slot?.presentedSpaces ?? []).filter { $0.spaceId != spaceId }
    }

    /// The keys that run the command from the open Omnibox, if any. Close Tab's
    /// only close the Omnibox there.
    @MainActor
    func omniboxShortcut(ofCommand id: String) -> String? {
        guard id != OmniboxCommand.closeTab.rawValue, let command = shortcutCommand(ofOmniboxCommand: id),
              let key = Shortcuts.effectiveKey(for: command),
              !OmniBoxContainerViewController.reserves(key) else { return nil }
        return Shortcuts.displayString(for: command)
    }

    /// A Space's shortcut goes by its position in the strip.
    @MainActor
    private func shortcutCommand(ofOmniboxCommand id: String) -> CommandWrapper? {
        guard let spaceID = OmniboxCommandItem.spaceID(ofCommand: id) else {
            return OmniboxCommand(rawValue: id)?.shortcut
        }
        return windowController?.slot?.presentedSpaces.firstIndex { $0.spaceId == spaceID }
            .flatMap(CommandWrapper.spaceSelectionCommand(at:))
    }

    /// What the open Omnibox runs for `event` once it has closed: the available
    /// command with that shortcut, or an action that shows its UI over the page.
    @MainActor
    func omniboxShortcutAction(for event: NSEvent) -> (@MainActor () -> Void)? {
        guard let keys = ShortcutsKey.eventKeys(for: event),
              keys.canonical.isStandardFunctionKey
                || !event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return nil }
        func matches(_ command: CommandWrapper) -> Bool { keys.matches(Shortcuts.effectiveKey(for: command)) }

        if let id = omniboxCommandID(where: matches) {
            return { [weak self] in self?.runOmniboxCommand(id: id) }
        }
        let pageActions: [CommandWrapper] = isIncognito ? [.IDC_FIND] : [.IDC_FIND, .IDC_BOOKMARK_THIS_TAB]
        guard omniboxCommandPage != nil, let action = pageActions.first(where: matches) else { return nil }
        return { [weak self] in self?.performShortcutCommand(action) }
    }

    @MainActor
    private func omniboxCommandID(where matches: (CommandWrapper) -> Bool) -> String? {
        if let command = OmniboxCommand.allCases.first(where: {
            $0.shortcut.map(matches) == true && canPerformOmniboxCommand($0)
        }) { return command.rawValue }
        let spaces = windowController?.slot?.presentedSpaces ?? []
        guard let index = spaces.indices.first(where: {
            CommandWrapper.spaceSelectionCommand(at: $0).map(matches) == true
        }) else { return nil }
        let id = OmniboxCommandItem(switchingTo: spaces[index]).id
        return canPerformOmniboxCommand(id: id) ? id : nil
    }

    /// Available commands matching `query`, best kind of match first: every
    /// term starts a title word; the query starts the title's initials (`os`
    /// for "Open Settings"); every term starts a title word or keyword; a
    /// query of three or more characters appears anywhere in the title.
    /// The most used come first within a kind. An empty query returns them all.
    @MainActor
    func omniboxCommands(matching query: String) -> [OmniboxCommandItem] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        func matches(_ words: [String]) -> Bool {
            terms.allSatisfy { term in
                words.contains { $0.range(of: term, options: folding.union(.anchored)) != nil }
            }
        }
        let phrase = terms.joined(separator: " ")
        let isInitials = terms.count == 1 && phrase.count >= 2 && phrase.allSatisfy(\.isLetter)
        func matchKind(_ command: OmniboxCommandItem) -> Int? {
            let words = command.titleWords
            if matches(words) { return 0 }
            if isInitials, words.count >= 2,
               String(words.compactMap(\.first)).range(of: phrase, options: folding.union(.anchored)) != nil {
                return 1
            }
            if matches(words + command.keywords) { return 2 }
            if phrase.count >= 3, command.title.range(of: phrase, options: folding) != nil { return 3 }
            return nil
        }
        let matched = availableOmniboxCommands.compactMap { command in
            matchKind(command).map { (command: command, kind: $0, useCount: omniboxCommandUseCount(command.id)) }
        }
        return matched.sorted { ($0.kind, $1.useCount) < ($1.kind, $0.useCount) }.map(\.command)
    }

    @MainActor
    private func canPerformOmniboxCommand(id: String) -> Bool {
        if let spaceID = OmniboxCommandItem.spaceID(ofCommand: id) {
            return omniboxSwitchableSpaces.contains { $0.spaceId == spaceID }
        }
        return OmniboxCommand(rawValue: id).map(canPerformOmniboxCommand) ?? false
    }

    @MainActor
    func canPerformOmniboxCommand(_ command: OmniboxCommand) -> Bool {
        if isKioskWindow, command.shortcut?.isUnavailableInKiosk == true { return false }
        switch command {
        case .copyURL:
            return omniboxCommandPage != nil && hasCopyableSelectedTabURLs
        case .sharePage:
            return PageSharingPresenter.canShare(tab: omniboxCommandPage)
        case .captureFullPage, .captureArea:
            return omniboxCommandPage != nil
                && PageScreenshotService.shared.canCapture(in: self, area: command == .captureArea)
        case .saveToFolio:
            return SaveForLaterService.canSave(omniboxCommandPage, in: self)
        case .toggleReaderView, .reloadPage, .forceReloadPage:
            return omniboxCommandPage != nil
        case .duplicateTab, .muteSite:
            return omniboxCommandPage != nil && isChromiumCommandEnabled(command.shortcut)
        case .reopenClosedTab, .newIncognitoWindow, .clearBrowsingData:
            return isChromiumCommandEnabled(command.shortcut)
        case .nextTab, .previousTab:
            return focusingTab != nil && pinnedTabs.count + visibleBookmarkTabs.count + normalTabs.count > 1
        case .closeTab:
            return focusingTab != nil && !isInPlaceholderMode && groupOverviewState == nil
        case .nextSpace, .previousSpace:
            return PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
                && (windowController?.slot?.presentedSpaces.count ?? 0) > 1
        case .newIncognitoSpace:
            return PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue()
        case .newKioskWindow:
            return ApplicationState.shared.canOpenExternalLinksInKiosk
        case .organizeTabs:
            return FarringdonOrganizer.canOrganizeTabs(in: self)
        case .clearAllTabs:
            return canClearAllTabs
        case .expandAllFolders, .collapseAllFolders:
            return !layoutMode.isTraditional && !isIncognito && !isKioskWindow
                && bookmarkManager.getAllBookmarks().contains(where: \.isFolder)
        case .toggleChat, .newConversation:
            return PhiPreferences.AISettings.phiAIEnabled.loadValue() && !isIncognito
                && !isInPlaceholderMode && groupOverviewState == nil
                && focusingTab?.aiChatEnabled == true
        case .openBookmarkManager:
            return !isIncognito && !isKioskWindow
        case .openLibrary, .openHistory, .openDownloads, .openSettings, .closeWindow:
            return true
        case .removeSplitView:
            guard !isKioskWindow, !isInPlaceholderMode, groupOverviewState == nil,
                  pendingSplitPreview == nil, let tab = focusingTab,
                  let split = splitGroup(forTabId: tab.guid) else { return false }
            return !split.isPinned
        case .closeSplitPane:
            // A split saved as a pin or bookmark only closes whole, as Close tab does.
            guard !isInPlaceholderMode, groupOverviewState == nil, let tab = focusingTab,
                  let split = splitGroup(forTabId: tab.guid) else { return false }
            return splitAllowsPaneRearrangement(split)
        case .manageExtensions, .switchToLightMode, .switchToDarkMode,
             .switchToBalancedMode, .switchToPerformanceMode, .switchToComfortableMode:
            return true
        case .newSplitView, .addLeftSplit:
            return canAddOmniboxSplitPane(layout: .vertical)
        case .addVerticalSplitView, .addTopSplit:
            return canAddOmniboxSplitPane(layout: .horizontal)
        }
    }

    /// The page a page command acts on; nil on a new tab page.
    @MainActor
    private var omniboxCommandPage: Tab? {
        guard !isInPlaceholderMode, groupOverviewState == nil, let tab = pageCommandTarget,
              !tab.isNTP, !tab.isShowingNativeNTP else { return nil }
        return tab
    }

    @MainActor
    private func isChromiumCommandEnabled(_ command: CommandWrapper?) -> Bool {
        guard let command, let bridge = ChromiumLauncher.sharedInstance().bridge else { return false }
        return bridge.isCommandEnabled(Int32(command.rawValue), windowId: Int64(windowId))
    }

    /// Runs `command` as its menu item does: Phi's handler first, then Chromium's.
    @MainActor
    private func performShortcutCommand(_ command: CommandWrapper) {
        guard let window = windowController?.window,
              !CommandDispatcher.dispatchCommand(Int32(command.rawValue), window: window) else { return }
        ChromiumLauncher.sharedInstance().bridge?.executeCommand(Int32(command.rawValue), windowId: Int64(windowId))
    }

    /// A pane joining the focused tab's split takes that split's layout, so
    /// only commands for the same layout apply.
    @MainActor
    private func canAddOmniboxSplitPane(layout: SplitLayout) -> Bool {
        guard canSplitFocusedTabWithNewTab else { return false }
        guard let tab = focusingTab, let group = splitGroup(forTabId: tab.guid) else { return true }
        return group.layout == layout
    }

    /// Validates now and performs on a later main-actor turn, once the
    /// Chromium selection that forwarded the command has unwound.
    /// `learningText` is the search input the command was chosen for, if any.
    @MainActor
    func scheduleOmniboxCommand(_ commandID: String, learningText: String? = nil) -> Bool {
        guard canPerformOmniboxCommand(id: commandID) else { return false }
        recordOmniboxCommand(commandID, learningText: learningText)
        Task { @MainActor [weak self] in
            self?.performOmniboxCommand(id: commandID)
        }
        return true
    }

    /// The choosing omnibox closes first: hiding it would otherwise end a
    /// surface the command presents, such as the split pane picker.
    @MainActor
    private func performOmniboxCommand(id: String) {
        guard canPerformOmniboxCommand(id: id) else { return }
        if let omnibox = windowController?.omniBoxContainerViewController, omnibox.hasShown {
            omnibox.hideOmniBox()
        }
        // A Peek or Reader beneath takes the keyboard back on the turn after the
        // hide. Run after that, so it cannot take it from what the command opens.
        DispatchQueue.main.async { [weak self] in
            self?.runOmniboxCommand(id: id)
        }
    }

    @MainActor
    private func runOmniboxCommand(id: String) {
        guard canPerformOmniboxCommand(id: id) else { return }
        AppLogInfo("[OmniboxNative] perform command=\(id)")
        if let spaceID = OmniboxCommandItem.spaceID(ofCommand: id) {
            windowController?.slot?.activate(spaceId: spaceID, userInitiated: true)
        } else if let command = OmniboxCommand(rawValue: id) {
            performOmniboxCommand(command)
        }
    }

    @MainActor
    private func performOmniboxCommand(_ command: OmniboxCommand) {
        switch command {
        case .openSettings:
            AppController.shared?.showPreferences(nil)
        case .toggleChat:
            toggleAIChat(trigger: .shortcut)
        case .newConversation:
            // A panel opened for the first time already starts a new conversation.
            if focusingTab?.aiChatCollapsed == true { toggleAIChat(false, trigger: .shortcut) }
            AppController.shared?.newConversation(nil)
        case .copyURL, .sharePage, .captureFullPage, .captureArea, .saveToFolio, .toggleReaderView,
             .duplicateTab, .muteSite, .reloadPage, .forceReloadPage, .nextTab, .previousTab,
             .reopenClosedTab, .nextSpace, .previousSpace, .closeWindow, .newIncognitoWindow, .newIncognitoSpace,
             .newKioskWindow, .organizeTabs, .clearAllTabs, .openLibrary, .openHistory, .openDownloads,
             .openBookmarkManager, .clearBrowsingData:
            if let shortcut = command.shortcut { performShortcutCommand(shortcut) }
        case .closeTab:
            // Like Cmd+W there, a Reader or Peek in front closes instead of the tab beneath it.
            if let page = pageCommandTarget, readerOverlayState.reader(forOrigin: page.guid) != nil {
                closeReaderOverlay(forOrigin: page.guid)
            } else if let peek = visiblePeek(focusingTab: focusingTab) {
                closePeek(forOpener: peek.openerTabId)
            } else {
                performShortcutCommand(.IDC_CLOSE_TAB)
            }
        case .expandAllFolders:
            setAllBookmarkFoldersExpanded(true)
        case .collapseAllFolders:
            setAllBookmarkFoldersExpanded(false)
        case .switchToBalancedMode:
            PhiPreferences.GeneralSettings.saveLayoutMode(.balanced)
        case .switchToPerformanceMode:
            PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        case .switchToComfortableMode:
            PhiPreferences.GeneralSettings.saveLayoutMode(.comfortable)
        case .switchToLightMode:
            ThemeManager.shared.setUserAppearanceChoice(.light)
        case .switchToDarkMode:
            ThemeManager.shared.setUserAppearanceChoice(.dark)
        case .removeSplitView:
            if let tab = focusingTab, let split = splitGroup(forTabId: tab.guid) {
                removeSplit(split.id)
            }
        case .closeSplitPane:
            focusingTab?.close()
        case .manageExtensions:
            createTab(URLProcessor.processUserInput("phi://extensions"))
        case .newSplitView:
            splitFocusedTabWithNewTab()
        case .addVerticalSplitView:
            splitFocusedTabWithNewTab(layout: .horizontal)
        case .addLeftSplit:
            splitFocusedTabWithNewTab(newTabSlot: .left)
        case .addTopSplit:
            splitFocusedTabWithNewTab(newTabSlot: .left, layout: .horizontal)
        }
    }
}
