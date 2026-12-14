// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// The Back or Forward list a right-click on those buttons shows, as in
/// Chrome. ⌘ opens the chosen page in a new background tab, ⌘⇧ in a new
/// foreground tab.
@MainActor
final class NavigationHistoryMenuPresenter: NSObject {
    private static let maxTitleLength = 70
    private static let iconSize = NSSize(width: 16, height: 16)

    /// How long the menu waits for its icons; entries still loading then
    /// show the placeholder.
    private static let iconWaitTimeout: TimeInterval = 0.25

    private weak var tab: Tab?
    private weak var window: NSWindow?
    private var pending: PendingMenu?

    private final class PendingMenu {
        let entries: [PhiNavigationHistoryEntry]
        var icons: [NSImage?]
        var answered: Set<Int> = []
        var handles: [ProfileScopedFaviconLoadHandle] = []

        init(entries: [PhiNavigationHistoryEntry]) {
            self.entries = entries
            icons = Array(repeating: nil, count: entries.count)
        }
    }

    /// Loads the entries' icons through the shared favicon repository first
    /// and pops the menu up once they are in, so it never changes while open.
    func show(forward: Bool, browserState: BrowserState?, in view: NSView) {
        guard let browserState else { return }
        if browserState.closePeekForBackForwardNavigation() { return }
        if browserState.closeReaderOverlayForBackForwardNavigation() { return }
        guard let tab = browserState.focusingTab,
              let entries = tab.webContentWrapper?.navigationHistoryEntries(forward: forward),
              !entries.isEmpty else {
            return
        }
        cancelPending()
        self.tab = tab
        window = view.window

        let pending = PendingMenu(entries: entries)
        self.pending = pending
        for (index, entry) in entries.enumerated() {
            let request = ProfileScopedFaviconRequest(
                profileId: browserState.profileId, pageURLString: entry.url, snapshotData: nil)
            let handle = ProfileScopedFaviconRepository.shared.loadFavicon(for: request) { [weak self, weak pending] result in
                guard let self, let pending, self.pending === pending else { return }
                pending.icons[index] = result.image
                pending.answered.insert(index)
                if pending.answered.count == pending.entries.count {
                    // Answers can arrive synchronously; never pop up inside one.
                    DispatchQueue.main.async { self.popUp(pending) }
                }
            }
            if let handle {
                pending.handles.append(handle)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.iconWaitTimeout) { [weak self, weak pending] in
            guard let self, let pending else { return }
            self.popUp(pending)
        }
    }

    private func popUp(_ menuToShow: PendingMenu) {
        guard pending === menuToShow else { return }
        cancelPending()

        let menu = NSMenu()
        menu.autoenablesItems = false
        for (entry, icon) in zip(menuToShow.entries, menuToShow.icons) {
            menu.addItem(makeItem(for: entry, icon: icon))
        }
        menu.addItem(.separator())
        let historyItem = NSMenuItem(
            title: NSLocalizedString(
                "browser.navigationHistoryMenu.showFullHistory",
                value: "Show Full History",
                comment: "Back/Forward history menu - Item that opens the History page"),
            action: #selector(showFullHistory(_:)),
            keyEquivalent: "")
        historyItem.tag = CommandWrapper.IDC_SHOW_HISTORY.rawValue
        historyItem.target = self
        setMenuIcon(NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil),
                    on: historyItem)
        menu.addItem(historyItem)

        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func cancelPending() {
        pending?.handles.forEach { $0.cancel() }
        pending = nil
    }

    private func makeItem(for entry: PhiNavigationHistoryEntry, icon: NSImage?) -> NSMenuItem {
        let title = entry.title.count > Self.maxTitleLength
            ? String(entry.title.prefix(Self.maxTitleLength)) + "…"
            : entry.title
        let item = NSMenuItem(title: title, action: #selector(goToEntry(_:)), keyEquivalent: "")
        item.target = self
        item.tag = entry.uniqueId
        item.toolTip = entry.url
        setMenuIcon(icon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil), on: item)
        return item
    }

    private func setMenuIcon(_ image: NSImage?, on item: NSMenuItem) {
        let icon = image?.copy() as? NSImage
        icon?.size = Self.iconSize
        item.image = icon
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            // macOS 27 hides menu item images unless asked to show them.
            item.preferredImageVisibility = .visible
        }
        #endif
    }

    @objc private func goToEntry(_ sender: NSMenuItem) {
        guard let wrapper = tab?.webContentWrapper else { return }
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            wrapper.goToNavigationHistoryEntryInNewTab(uniqueId: sender.tag,
                                                       foreground: flags.contains(.shift))
        } else {
            wrapper.goToNavigationHistoryEntry(uniqueId: sender.tag)
        }
    }

    @objc private func showFullHistory(_ sender: NSMenuItem) {
        guard let window else { return }
        _ = CommandDispatcher.dispatchCommand(sender, window: window)
    }
}
