// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit

/// Adaptive Dark Mode: while Phi's appearance is dark, Chromium darkens web
/// pages that have no dark appearance of their own.
///
/// A site is a page's host. The app-level switch covers sites without a
/// choice of their own. Chromium holds both in local state, shared by every
/// profile; there is no Mac-side copy. Reads fall back to off while the bridge
/// is not yet wired.
enum AdaptiveDarkModePreference {
    /// Posted after any setting here changes.
    static let didChange = Notification.Name("AdaptiveDarkModePreferenceDidChange")

    /// Mirrored for the launch `user_defaults_snapshot`, which runs before Chromium is up.
    static let enabledMirrorKey = "metrics.adaptiveTint.enabled"

    private static var bridge: (any PhiChromiumBridgeProtocol)? {
        ChromiumLauncher.sharedInstance().bridge
    }

    static var isEnabled: Bool {
        get { bridge?.isAdaptiveDarkModeEnabled() ?? false }
        set {
            bridge?.setAdaptiveDarkModeEnabled(newValue)
            updateEnabledMirror()
            NotificationCenter.default.post(name: didChange, object: nil)
        }
    }

    static func updateEnabledMirror() {
        guard let bridge else { return }
        UserDefaults.standard.set(bridge.isAdaptiveDarkModeEnabled(), forKey: enabledMirrorKey)
    }

    /// The site of `url`, or nil for a page that is not http(s).
    static func site(forURL url: String) -> String? {
        guard let site = bridge?.adaptiveDarkModeSite(forURL: url), !site.isEmpty else { return nil }
        return site
    }

    /// Sites with a choice of their own, mapped to it.
    static var siteChoices: [String: Bool] {
        (bridge?.adaptiveDarkModeSiteChoices() ?? [:]).mapValues(\.boolValue)
    }

    static func isEnabled(forSite site: String) -> Bool {
        bridge?.isAdaptiveDarkModeEnabled(forSite: site) ?? false
    }

    /// Whether the page at `url` is set to be darkened. Only meaningful while
    /// Phi is dark.
    static func isEnabled(forURL url: String?) -> Bool {
        guard let url, let site = site(forURL: url) else { return false }
        return isEnabled(forSite: site)
    }

    static func setEnabled(_ enabled: Bool, forSite site: String) {
        bridge?.setAdaptiveDarkModeEnabled(enabled, forSite: site)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func removeChoice(forSite site: String) {
        bridge?.removeAdaptiveDarkModeSiteChoice(site)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

/// What Adaptive Dark Mode does to a tab's page, for the address bar button.
enum AdaptiveDarkModePageState: Equatable {
    /// The page is not darkened: the feature is off for it, it has a dark
    /// appearance of its own, or Phi is light.
    case inactive
    case darkened(site: String)
    /// The tab's page was darkened until its site was turned off. Kept while
    /// the tab stays on the site so the button can turn it back on.
    case turnedOff(site: String)

    var site: String? {
        switch self {
        case .inactive: nil
        case .darkened(let site), .turnedOff(let site): site
        }
    }

    var isDarkened: Bool {
        if case .darkened = self { true } else { false }
    }

    var icon: NSImage? { Self.icon(isDark: isDarkened) }

    /// Shown in place of the URL while a tab announces its darkened page.
    static var announcementText: String {
        NSLocalizedString("browser.addressBar.adaptiveDarkMode.announcement", value: "Adapting Tint", comment: "Address bar - Text shown in place of the URL for a few seconds after Phi first darkens a tab's page with Adaptive Tint")
    }

    /// The theme editor's moon, or sun when `isDark` is false, with its 22pt
    /// canvas trimmed to the 16pt of other menu and toolbar icons.
    static func icon(isDark: Bool) -> NSImage? {
        guard let asset = NSImage(named: isDark ? "theme-editor-moon" : "theme-editor-sun") else { return nil }
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            asset.draw(in: rect.insetBy(dx: -3, dy: -3))
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Tooltip and accessibility label of the address bar button.
    var buttonTitle: String {
        isDarkened
            ? NSLocalizedString("browser.addressBar.adaptiveDarkMode.turnOff", value: "Turn Off Adaptive Tint for This Website", comment: "Address bar - Tooltip of the button shown while Phi darkens the current page; clicking it stops darkening this website")
            : NSLocalizedString("browser.addressBar.adaptiveDarkMode.turnOn", value: "Turn On Adaptive Tint for This Website", comment: "Address bar - Tooltip of the same button after dark mode was turned off for this website; clicking it darkens the website again")
    }
}
