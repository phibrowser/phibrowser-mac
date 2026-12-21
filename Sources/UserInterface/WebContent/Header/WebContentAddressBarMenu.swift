// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import AppKit
import Security
import SecurityInterface

final class WebContentAddressBarMenuPresenter {
    private final class MenuActionTarget: NSObject {
        let action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func performAction(_ sender: NSMenuItem) {
            action()
        }
    }

    static func present(
        browserState: BrowserState?,
        currentTab: Tab?,
        anchorView: NSView?,
        onPresentationChanged: (Bool) -> Void
    ) {
        guard let anchorView = anchorView ?? browserState?.windowController?.window?.contentView else {
            return
        }

        let resolvedTab = currentTab ?? browserState?.focusingTab
        let extensionManager = browserState?.extensionManager
        extensionManager?.refreshExtensions()
        let rawURLString = resolvedTab?.url ?? ""
        let brandedURLString = URLProcessor.phiBrandEnsuredUrlString(rawURLString)

        var actionTargets: [MenuActionTarget] = []
        let menu = NSMenu()
        menu.autoenablesItems = false

        func addMenuItem(
            title: String,
            keyEquivalent: String = "",
            state: NSControl.StateValue = .off,
            isEnabled: Bool = true,
            image: NSImage? = nil,
            action: (() -> Void)? = nil
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: keyEquivalent)
            item.state = state
            item.isEnabled = isEnabled
            item.image = image
            if let action {
                let target = MenuActionTarget(action: action)
                actionTargets.append(target)
                item.target = target
                item.action = #selector(MenuActionTarget.performAction(_:))
            }
            menu.addItem(item)
            return item
        }

        @MainActor
        func buildExtensionsSubmenu() -> NSMenu {
            let submenu = NSMenu(title: NSLocalizedString("browser.addressBarMenu.extensionsSubmenu.title", value: "Extensions", comment: "Address bar menu - Extensions submenu title"))
            let extensions = extensionManager?.extensions ?? []

            if extensions.isEmpty {
                let emptyItem = NSMenuItem(
                    title: NSLocalizedString("browser.addressBarMenu.extensionsSubmenu.emptyPlaceholder", value: "No extensions found", comment: "Address bar menu - Empty extension submenu item"),
                    action: nil,
                    keyEquivalent: ""
                )
                emptyItem.isEnabled = false
                submenu.addItem(emptyItem)
            } else {
                for ext in extensions {
                    let item = NSMenuItem(title: ext.name, action: nil, keyEquivalent: "")
                    item.image = normalizedExtensionMenuIcon(from: ext.icon)
                    let target = MenuActionTarget {
                        let windowId = browserState?.windowId.int64Value ?? 0
                        ChromiumLauncher.sharedInstance().bridge?.triggerExtension(
                            withId: ext.id,
                            anchorRect: ExtensionPopupAnchor.rectOfView(anchorView),
                            windowId: windowId
                        )
                    }
                    actionTargets.append(target)
                    item.target = target
                    item.action = #selector(MenuActionTarget.performAction(_:))
                    submenu.addItem(item)
                }
            }

            submenu.addItem(.separator())
            let manageItem = NSMenuItem(
                title: NSLocalizedString("browser.addressBarMenu.manageExtensionsAction", value: "Manage Extensions", comment: "Address bar menu - Extensions submenu item to open extension management"),
                action: nil,
                keyEquivalent: ""
            )
            let manageTarget = MenuActionTarget {
                let url = URLProcessor.processUserInput("phi://extensions")
                browserState?.createTab(url)
            }
            actionTargets.append(manageTarget)
            manageItem.target = manageTarget
            manageItem.action = #selector(MenuActionTarget.performAction(_:))
            submenu.addItem(manageItem)

            return submenu
        }

        func buildSettingsSubmenu(_ url: String?) -> NSMenu {
            let submenu = NSMenu(title: NSLocalizedString("browser.addressBarMenu.siteSettingsSubmenu.title", value: "Site Settings", comment: "Address bar menu - Settings submenu title"))

            let windowId = browserState?.windowId ?? 0
            let clearCacheItem = NSMenuItem(
                title: NSLocalizedString("browser.addressBarMenu.clearCacheAction", value: "Clear Cache", comment: "Address bar menu - Settings submenu item to clear cache"),
                action: nil,
                keyEquivalent: ""
            )
            let clearCacheTarget = MenuActionTarget {
                ChromiumLauncher.sharedInstance()
                    .bridge?
                    .clearWebsiteCache(url ?? "", windowId: windowId.int64Value)
                
            }
            actionTargets.append(clearCacheTarget)
            clearCacheItem.target = clearCacheTarget
            clearCacheItem.action = #selector(MenuActionTarget.performAction(_:))
            submenu.addItem(clearCacheItem)

            let clearCookieItem = NSMenuItem(
                title: NSLocalizedString("browser.addressBarMenu.clearCookiesAction", value: "Clear Cookie", comment: "Address bar menu - Settings submenu item to clear cookie"),
                action: nil,
                keyEquivalent: ""
            )
            
            let clearCookieTarget = MenuActionTarget {
                ChromiumLauncher.sharedInstance()
                    .bridge?
                    .clearWebsiteCookies(url ?? "", windowId: windowId.int64Value)
            }
            actionTargets.append(clearCookieTarget)
            clearCookieItem.target = clearCookieTarget
            clearCookieItem.action = #selector(MenuActionTarget.performAction(_:))
            submenu.addItem(clearCookieItem)
            
            submenu.addItem(.separator())
            
            let moreSettingsItem = NSMenuItem(
                title: NSLocalizedString("browser.addressBarMenu.openBrowserSettingsAction", value: "More Settings", comment: "Address bar menu - Settings submenu item to open settings page"),
                action: nil,
                keyEquivalent: ""
            )
            let moreSettingsTarget = MenuActionTarget {
                let url = URLProcessor.siteSettingsURL(for: rawURLString)
                browserState?.createTab(url)
            }
            actionTargets.append(moreSettingsTarget)
            moreSettingsItem.target = moreSettingsTarget
            moreSettingsItem.action = #selector(MenuActionTarget.performAction(_:))
            submenu.addItem(moreSettingsItem)

            return submenu
        }

        // Share lives in this menu rather than as a standalone address bar
        // action; the File menu item and shortcut offer the same services.
        let shareItem = addMenuItem(
            title: NSLocalizedString("browser.addressBarMenu.shareSubmenu.title", value: "Share", comment: "Address bar menu - Share submenu title"),
            image: menuSymbol(named: "square.and.arrow.up")
        )
        MainActor.assumeIsolated {
            #if compiler(>=6.4)
            if #available(macOS 27.0, *) {
                shareItem.preferredImageVisibility = .visible
            }
            #endif
            shareItem.submenu = PageSharingPresenter.shareSubmenu(for: resolvedTab)
        }

        menu.addItem(.separator())

        let settingsItem = addMenuItem(
            title: NSLocalizedString("browser.addressBarMenu.siteSettingsAction", value: "Site Settings", comment: "Address bar menu - Settings menu item"),
            image: menuSymbol(named: "gearshape")
        )
        settingsItem.submenu = buildSettingsSubmenu(rawURLString)

        // The page picks up the new rule set on its next load.
        if let contentBlocking = MainActor.assumeIsolated({
            SiteContentBlockingToggle.current(browserState: browserState, urlString: rawURLString)
        }) {
            let item = MainActor.assumeIsolated {
                contentBlocking.makeMenuItem { resolvedTab?.reload() }
            }
            item.image = menuSymbol(named: "shield.lefthalf.filled")
            menu.addItem(item)
        }

        MainActor.assumeIsolated {
            guard let site = adaptiveDarkModeSite(browserState: browserState, urlString: rawURLString) else { return }
            let item = addMenuItem(
                title: adaptiveDarkModeTitle,
                image: AdaptiveDarkModePageState.icon(isDark: AdaptiveDarkModePreference.isEnabled(forSite: site))
            )
            if #available(macOS 14.4, *) {
                item.subtitle = adaptiveDarkModeState(site: site)
            }
            item.submenu = makeAdaptiveDarkModeMenu(site: site)
        }

        menu.addItem(.separator())

        let alwaysShowURLPath = PhiPreferences.GeneralSettings.alwaysShowURLPath.loadValue()
        addMenuItem(
            title: NSLocalizedString("browser.addressBarMenu.showFullURLToggle", value: "Always Show URL Path", comment: "Address bar menu - Toggle URL path visibility"),
            state: alwaysShowURLPath ? .on : .off
        ) {
            UserDefaults.standard.set(
                !alwaysShowURLPath,
                forKey: PhiPreferences.GeneralSettings.alwaysShowURLPath.rawValue
            )
        }

        if shouldShowSecuritySection(for: rawURLString) {
            menu.addItem(.separator())

            let securityInfo = resolvedTab?.securityInfo
            let isConnectionUnsafe = !(securityInfo?.isSecure ?? false)
            let isCertValid = certificateIsValid(from: securityInfo)
            let hasCertificates = !(securityInfo?.certificates.isEmpty ?? true)
            let securityItem = addMenuItem(
                title: securityStatusText(from: securityInfo),
                isEnabled: true,
                image: statusSymbol(
                    named: (securityInfo?.isSecure ?? false) ? "lock.fill" : "xmark.circle.fill",
                    isCritical: isConnectionUnsafe
                ),
                action:  hasCertificates ? {
                    showCertificatePanel(certificates: securityInfo?.certificates ?? [])
                } : nil
            )
            securityItem.indentationLevel = 0
            applyStatusColor(to: securityItem, isCritical: isConnectionUnsafe)

        }

        onPresentationChanged(true)
        anchorView.effectiveAppearance.performAsCurrentDrawingAppearance {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -6), in: anchorView)
        }
        onPresentationChanged(false)

        _ = actionTargets
    }

    @MainActor
    static func presentMemoryMenu(
        browserState: BrowserState?,
        currentTab: Tab?,
        anchorView: NSView?,
        onPresentationChanged: (Bool) -> Void
    ) {
        guard let anchorView = anchorView ?? browserState?.windowController?.window?.contentView,
              let actions = SiteMemoryMenuActions.current(
                browserState: browserState,
                urlString: (currentTab ?? browserState?.focusingTab)?.url ?? ""
              ) else { return }

        let menu = makeMemoryMenu(actions: actions, window: anchorView.window)
        onPresentationChanged(true)
        defer { onPresentationChanged(false) }
        anchorView.effectiveAppearance.performAsCurrentDrawingAppearance {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -6), in: anchorView)
        }
    }

    @MainActor
    static func makeMemoryMenu(actions: SiteMemoryMenuActions, window: NSWindow?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        func addItem(title: String, state: NSControl.StateValue = .off,
                     isEnabled: Bool, image: NSImage? = nil, action: SiteMemoryMenuActions.Action) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.state = state
            item.isEnabled = isEnabled
            item.image = image
            let target = MenuActionTarget { actions.perform(action, window: window) }
            item.representedObject = target
            item.target = target
            item.action = #selector(MenuActionTarget.performAction(_:))
            menu.addItem(item)
        }

        addItem(title: SiteMemoryMenuActions.collectionTitle, state: actions.collectionState,
                isEnabled: actions.canToggleCollection, action: .toggleCollection)
        addItem(title: SiteMemoryMenuActions.removalTitle, isEnabled: actions.canRemoveMemories,
                action: .removeMemories)
        menu.addItem(.separator())
        addItem(title: SiteMemoryMenuActions.profileCollectionTitle,
                state: actions.profileCollectionDisabledState,
                isEnabled: actions.profileCollectionEnabled != nil, action: .toggleProfileCollection)
        return menu
    }

    static var adaptiveDarkModeTitle: String {
        NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.title", value: "Adaptive Tint", comment: "Address bar menu - Item whose submenu sets Adaptive Tint, the feature that darkens websites without a dark appearance while Phi is dark")
    }

    /// The site the Adaptive Tint item covers, or nil where it has no
    /// item: pages are only darkened while Phi is dark, and a choice made in a
    /// private window would persist beyond it.
    @MainActor
    static func adaptiveDarkModeSite(browserState: BrowserState?, urlString: String) -> String? {
        guard let browserState, !browserState.isIncognito,
              NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua else {
            return nil
        }
        return AdaptiveDarkModePreference.site(forURL: urlString)
    }

    private static var adaptiveDarkModeOnTitle: String {
        NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.on", value: "On", comment: "Address bar menu - Adaptive Tint submenu item that turns the feature on for every website, also shown as the state below the item's title")
    }

    private static var adaptiveDarkModeOffTitle: String {
        NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.off", value: "Off", comment: "Address bar menu - Adaptive Tint submenu item that turns the feature off for every website, also shown as the state below the item's title")
    }

    /// The Adaptive Tint state of `site`, shown below the item's title.
    @MainActor
    static func adaptiveDarkModeState(site: String) -> String {
        let isEnabled = AdaptiveDarkModePreference.isEnabled
        return switch (isEnabled, AdaptiveDarkModePreference.siteChoices[site] ?? isEnabled) {
        case (true, true): adaptiveDarkModeOnTitle
        case (false, false): adaptiveDarkModeOffTitle
        case (true, false): NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.offForSite", value: "Off for This Website", comment: "Address bar menu - State below the Adaptive Tint item when the feature is on but turned off for the current website")
        case (false, true): NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.onForSite", value: "On for This Website", comment: "Address bar menu - State below the Adaptive Tint item when the feature is off but turned on for the current website")
        }
    }

    /// The Adaptive Tint submenu for `site`. `onAction` runs after
    /// any choice.
    @MainActor
    static func makeAdaptiveDarkModeMenu(site: String, onAction: (() -> Void)? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let isEnabled = AdaptiveDarkModePreference.isEnabled

        func addItem(_ title: String, state: NSControl.StateValue, action: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(MenuActionTarget.performAction(_:)), keyEquivalent: "")
            item.state = state
            let target = MenuActionTarget {
                action()
                MainActor.assumeIsolated { AdaptiveDarkModePrompt.markHandled() }
                onAction?()
            }
            item.representedObject = target
            item.target = target
            menu.addItem(item)
        }

        addItem(adaptiveDarkModeOnTitle, state: isEnabled ? .on : .off) {
            AdaptiveDarkModePreference.isEnabled = true
        }
        addItem(adaptiveDarkModeOffTitle, state: isEnabled ? .off : .on) {
            AdaptiveDarkModePreference.isEnabled = false
        }

        // On/Off is the setting for websites without their own; with it on,
        // the site can be left out. Unchecking drops the site's own choice.
        guard isEnabled else { return menu }
        menu.addItem(.separator())
        let isTurnedOff = AdaptiveDarkModePreference.siteChoices[site] == false
        addItem(
            NSLocalizedString("browser.addressBarMenu.adaptiveDarkMode.turnOffForSite", value: "Turn Off for This Website", comment: "Address bar menu - Adaptive Tint submenu checkmark item that keeps the current website out of dark mode while the feature is on"),
            state: isTurnedOff ? .on : .off
        ) {
            if isTurnedOff {
                AdaptiveDarkModePreference.removeChoice(forSite: site)
            } else {
                AdaptiveDarkModePreference.setEnabled(false, forSite: site)
            }
        }
        return menu
    }

    private static func securityStatusText(from info: TabSecurityInfo?) -> String {
        guard let info else {
            return NSLocalizedString("browser.addressBarMenu.security.unknownStatus", value: "Unknown", comment: "Address bar menu - Website security unknown")
        }
        guard let isSecure = info.isSecure else {
            return NSLocalizedString("browser.addressBarMenu.security.partiallySecureStatus", value: "Connection is not fully secure", comment: "Address bar menu - Website security not fully secure")
        }
        return isSecure
            ? NSLocalizedString("browser.addressBarMenu.security.secureStatus", value: "Connection is secure", comment: "Address bar menu - Website security secure")
            : NSLocalizedString("browser.addressBarMenu.security.notSecureStatus", value: "Connection is not secure", comment: "Address bar menu - Website security not secure")
    }

    private static func certificateStatusText(from info: TabSecurityInfo?) -> String {
        return certificateIsValid(from: info)
            ? NSLocalizedString("browser.addressBarMenu.security.validCertificateStatus", value: "Certificate is valid", comment: "Address bar menu - Certificate validity status")
            : NSLocalizedString("browser.addressBarMenu.security.invalidCertificateStatus", value: "Certificate is invalid", comment: "Address bar menu - Certificate validity status")
    }

    private static func certificateIsValid(from info: TabSecurityInfo?) -> Bool {
        guard let info else {
            return false
        }

        let certStatus: UInt64 = {
            if let value = info.raw["certStatus"] as? UInt64 {
                return value
            }
            if let value = info.raw["certStatus"] as? Int {
                return UInt64(max(0, value))
            }
            if let value = info.raw["certStatus"] as? NSNumber {
                return value.uint64Value
            }
            return 1
        }()

        return certStatus == 0 && !info.certificates.isEmpty
    }

    private static func showCertificatePanel(certificates: [SecCertificate]) {
        guard !certificates.isEmpty else {
            return
        }
        guard let docWindow =
                BrowserWindowControllersManager.shared.activeWindowController?.window
                ?? NSApp.keyWindow else {
            return
        }

        let panel = SFCertificatePanel()
        panel.beginSheet(
            for: docWindow,
            modalDelegate: CertificatePanelSheetDelegate.shared,
            didEnd: #selector(CertificatePanelSheetDelegate.certificateSheetDidEnd(_:returnCode:contextInfo:)),
            contextInfo: nil,
            certificates: certificates,
            showGroup: certificates.count > 1
        )
    }

    private static func normalizedExtensionMenuIcon(from image: NSImage?) -> NSImage? {
        let targetSize = NSSize(width: 16, height: 16)
        guard let source = image else {
            return NSImage(
                systemSymbolName: "puzzlepiece.extension",
                accessibilityDescription: nil
            )
        }

        let normalized = NSImage(size: targetSize)
        normalized.lockFocus()

        let sourceSize = source.size
        let safeWidth = max(sourceSize.width, 1)
        let safeHeight = max(sourceSize.height, 1)
        let scale = min(targetSize.width / safeWidth, targetSize.height / safeHeight)
        let drawSize = NSSize(width: safeWidth * scale, height: safeHeight * scale)
        let drawOrigin = NSPoint(
            x: (targetSize.width - drawSize.width) * 0.5,
            y: (targetSize.height - drawSize.height) * 0.5
        )

        source.draw(
            in: NSRect(origin: drawOrigin, size: drawSize),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        normalized.unlockFocus()
        normalized.size = targetSize
        return normalized
    }

    private static func applyStatusColor(to item: NSMenuItem, isCritical: Bool) {
        guard isCritical else { return }
        item.attributedTitle = NSAttributedString(
            string: item.title,
            attributes: [.foregroundColor: NSColor.systemRed]
        )
    }

    private static func statusSymbol(named systemName: String, isCritical: Bool) -> NSImage? {
        guard let base = NSImage(systemSymbolName: systemName, accessibilityDescription: nil) else {
            return nil
        }
        guard isCritical else {
            return base
        }
        if #available(macOS 11.0, *) {
            return base.withSymbolConfiguration(.init(hierarchicalColor: .systemRed)) ?? base
        }
        return base
    }

    private static func menuSymbol(named systemName: String) -> NSImage? {
        NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
    }

    private static func shouldShowSecuritySection(for rawURLString: String) -> Bool {
        let lowercased = rawURLString.lowercased()
        return !lowercased.hasPrefix("chrome://") && !lowercased.hasPrefix("phi://")
    }
}
