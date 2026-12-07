// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa

/// The menu a right-click on Reload shows while DevTools inspects the page,
/// as in Chrome.
@MainActor
final class ReloadMenuPresenter: NSObject {
    private weak var tab: Tab?

    func show(browserState: BrowserState?) {
        guard let tab = browserState?.focusingTab,
              let wrapper = tab.webContentWrapper,
              wrapper.isDevToolsOpen else {
            return
        }
        self.tab = tab

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(makeItem(
            title: NSLocalizedString("browser.reloadMenu.normalReload", value: "Normal Reload",
                                     comment: "Reload button menu (DevTools open) - Reloads the page"),
            action: #selector(normalReload(_:)),
            command: .IDC_RELOAD))
        menu.addItem(makeItem(
            title: NSLocalizedString("browser.reloadMenu.hardReload", value: "Hard Reload",
                                     comment: "Reload button menu (DevTools open) - Reloads the page bypassing the cache"),
            action: #selector(hardReload(_:)),
            command: .IDC_RELOAD_BYPASSING_CACHE))
        menu.addItem(makeItem(
            title: NSLocalizedString("browser.reloadMenu.emptyCacheAndHardReload", value: "Empty Cache and Hard Reload",
                                     comment: "Reload button menu (DevTools open) - Empties the browser cache, then reloads bypassing it"),
            action: #selector(emptyCacheAndHardReload(_:)),
            command: nil))
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func makeItem(title: String, action: Selector, command: CommandWrapper?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let command, let key = Shortcuts.key(for: command) {
            let menuKey = key.menuKeyEquivalent
            item.keyEquivalent = menuKey.characters
            item.keyEquivalentModifierMask = menuKey.modifiers
        }
        return item
    }

    @objc private func normalReload(_ sender: NSMenuItem) {
        tab?.reload()
    }

    @objc private func hardReload(_ sender: NSMenuItem) {
        tab?.reloadBypassingCache()
    }

    @objc private func emptyCacheAndHardReload(_ sender: NSMenuItem) {
        tab?.webContentWrapper?.reloadClearingCache()
    }
}
