// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Small interface adjustments kept out of Settings and made in the Tinker
/// panel. Each has its own key: a stored value wins over the matching
/// setting, and an adjustment with no stored value follows it.
enum Tinker {
    /// No dots: `@AppStorage` does not observe keys that contain them.
    enum Key: String, CaseIterable {
        case pageMargin = "tinkerPageMargin"
        case fullScreenWithoutMargin = "tinkerFullScreenWithoutMargin"
        case pageCornerRadius = "tinkerPageCornerRadius"
        case sidebarTextSize = "tinkerSidebarTextSize"
        case addressBarTextSize = "tinkerAddressBarTextSize"
        case omniboxTextSize = "tinkerOmniboxTextSize"
        case pinnedTabColumns = "tinkerPinnedTabColumns"
        case compactPinnedTabs = "tinkerCompactPinnedTabs"
        case compactTabStrip = "tinkerCompactTabStrip"
        case balancedBookmarkBar = "tinkerBalancedBookmarkBar"
        case balancedAlwaysShowBookmarkBar = "tinkerBalancedAlwaysShowBookmarkBar"
        case glassWindow = "tinkerGlassWindow"
        case glassWindowStyle = "tinkerGlassWindowStyle"
        case glassWindowThemeOpacity = "tinkerGlassWindowThemeOpacity"
        case glassOmnibox = "tinkerGlassOmnibox"
        case hiddenBalancedHeaderItems = "tinkerHiddenBalancedHeaderItems"
        case balancedHeaderOrder = "tinkerBalancedHeaderOrder"
        case hiddenComfortableHeaderItems = "tinkerHiddenComfortableHeaderItems"
        case comfortableHeaderOrder = "tinkerComfortableHeaderOrder"
        case balancedAddressBarOrder = "tinkerBalancedAddressBarOrder"
        case comfortableAddressBarOrder = "tinkerComfortableAddressBarOrder"
    }

    static let pageMarginRange = 0...16
    static let pageCornerRadiusRange = 0...20
    static let pinnedTabColumnsRange = 3...8
    /// In percent.
    static let glassWindowThemeOpacityRange = 0...100
    private static let textSizeKeys: Set<Key> = [.sidebarTextSize, .addressBarTextSize, .omniboxTextSize]

    /// Stores `value`, or goes back to the default when it is nil.
    static func set(_ value: Any?, for key: Key, in defaults: UserDefaults = .standard) {
        if let value {
            defaults.set(value, forKey: key.rawValue)
        } else {
            defaults.removeObject(forKey: key.rawValue)
            if key == .balancedBookmarkBar {
                defaults.removeObject(forKey: Key.balancedAlwaysShowBookmarkBar.rawValue)
            }
        }
        if textSizeKeys.contains(key) {
            NotificationCenter.default.post(name: InterfaceTextSize.didChangeNotification, object: nil)
        }
    }

    static func resetAll(in defaults: UserDefaults = .standard) {
        let changesTextSize = textSizeKeys.contains { defaults.object(forKey: $0.rawValue) != nil }
        Key.allCases.forEach { defaults.removeObject(forKey: $0.rawValue) }
        for layout in headerLayouts {
            setHeaderArrangement(.standard(in: layout), in: layout, defaults: defaults)
        }
        if changesTextSize {
            NotificationCenter.default.post(name: InterfaceTextSize.didChangeNotification, object: nil)
        }
    }

    static func pageMargin(from defaults: UserDefaults = .standard) -> Int? {
        integer(.pageMargin, in: pageMarginRange, from: defaults)
    }

    static func fullScreenWithoutMargin(from defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Key.fullScreenWithoutMargin.rawValue)
    }

    static func pageCornerRadius(from defaults: UserDefaults = .standard) -> Int? {
        integer(.pageCornerRadius, in: pageCornerRadiusRange, from: defaults)
    }

    static func sidebarTextSize(from defaults: UserDefaults = .standard) -> InterfaceTextSize? {
        integer(.sidebarTextSize, in: InterfaceTextSize.titleSizeRange, from: defaults)
            .map(InterfaceTextSize.init(titleSize:))
    }

    static func addressBarTextSize(from defaults: UserDefaults = .standard) -> InterfaceTextSize? {
        integer(.addressBarTextSize, in: InterfaceTextSize.titleSizeRange, from: defaults)
            .map(InterfaceTextSize.init(titleSize:))
    }

    static func omniboxTextSize(from defaults: UserDefaults = .standard) -> InterfaceTextSize? {
        integer(.omniboxTextSize, in: InterfaceTextSize.titleSizeRange, from: defaults)
            .map(InterfaceTextSize.init(titleSize:))
    }

    static func pinnedTabGridStyle(from defaults: UserDefaults = .standard) -> PinnedTabGridStyle {
        PinnedTabGridStyle(
            columns: integer(.pinnedTabColumns, in: pinnedTabColumnsRange, from: defaults),
            isCompact: defaults.bool(forKey: Key.compactPinnedTabs.rawValue)
        )
    }

    static func compactTabStrip(from defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Key.compactTabStrip.rawValue)
    }

    static func balancedBookmarkBar(from defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Key.balancedBookmarkBar.rawValue)
    }

    enum GlassStyle: String, CaseIterable {
        case clear, regular
    }

    /// Liquid Glass behind the whole browser window, floating sidebar included.
    struct WindowGlass: Equatable {
        var style = GlassStyle.clear
        /// How opaque the theme's color is over the glass, 0...1. Nil keeps
        /// the theme's own opacity.
        var themeOpacity: CGFloat?
    }

    static func windowGlass(from defaults: UserDefaults = .standard) -> WindowGlass? {
        guard defaults.bool(forKey: Key.glassWindow.rawValue) else { return nil }
        return WindowGlass(
            style: defaults.string(forKey: Key.glassWindowStyle.rawValue).flatMap(GlassStyle.init) ?? .clear,
            themeOpacity: integer(.glassWindowThemeOpacity, in: glassWindowThemeOpacityRange, from: defaults)
                .map { CGFloat($0) / 100 }
        )
    }

    static func glassOmnibox(from defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: Key.glassOmnibox.rawValue)
    }

    /// The layouts whose page header Tinker arranges, each on its own.
    static let headerLayouts: [LayoutMode] = [.balanced, .comfortable]

    private static func headerKeys(in layout: LayoutMode) -> (hidden: Key, order: Key, addressBarOrder: Key)? {
        switch layout {
        case .balanced: return (.hiddenBalancedHeaderItems, .balancedHeaderOrder, .balancedAddressBarOrder)
        case .comfortable: return (.hiddenComfortableHeaderItems, .comfortableHeaderOrder, .comfortableAddressBarOrder)
        case .performance: return nil
        }
    }

    static func headerArrangement(in layout: LayoutMode, from defaults: UserDefaults = .standard) -> HeaderArrangement {
        var arrangement = HeaderArrangement.standard(in: layout)
        guard let keys = headerKeys(in: layout) else { return arrangement }
        if let hidden = defaults.object(forKey: keys.hidden.rawValue) as? Int {
            arrangement.hidden = HeaderButtons(rawValue: hidden)
        }
        if layout == .comfortable {
            for (button, setting) in HeaderButtons.comfortableSettings {
                if setting.loadValue(from: defaults) {
                    arrangement.hidden.remove(button)
                } else {
                    arrangement.hidden.insert(button)
                }
            }
        }
        let items = arrangement.order
        arrangement.order = HeaderItem.order(from: defaults.string(forKey: keys.order.rawValue) ?? "")
            .filter(items.contains)
        arrangement.addressBarOrder = AddressBarItem.order(
            from: defaults.string(forKey: keys.addressBarOrder.rawValue) ?? "")
        return arrangement
    }

    static func setHeaderArrangement(
        _ arrangement: HeaderArrangement, in layout: LayoutMode, defaults: UserDefaults = .standard
    ) {
        guard let keys = headerKeys(in: layout) else { return }
        var hidden = arrangement.hidden
        let standard = HeaderArrangement.standard(in: layout)
        var hiddenByDefault = standard.hidden
        if layout == .comfortable {
            for (button, setting) in HeaderButtons.comfortableSettings {
                let isShown = !hidden.contains(button)
                if setting.loadValue(from: defaults) != isShown {
                    defaults.set(isShown, forKey: setting.rawValue)
                }
                hidden.remove(button)
                hiddenByDefault.remove(button)
            }
        }
        set(hidden == hiddenByDefault ? nil : hidden.rawValue, for: keys.hidden, in: defaults)
        set(arrangement.order == standard.order ? nil : HeaderItem.storedValue(of: arrangement.order),
            for: keys.order, in: defaults)
        set(arrangement.addressBarOrder == standard.addressBarOrder
                ? nil : AddressBarItem.storedValue(of: arrangement.addressBarOrder),
            for: keys.addressBarOrder, in: defaults)
    }

    /// The stored adjustments as `name=value` pairs, attached to feedback
    /// reports. Empty when nothing is stored.
    static func summary(from defaults: UserDefaults = .standard) -> String {
        Key.allCases.compactMap { key in
            guard let value = defaults.object(forKey: key.rawValue) else { return nil }
            switch key {
            case .hiddenBalancedHeaderItems, .hiddenComfortableHeaderItems:
                let names = HeaderButtons(rawValue: value as? Int ?? 0).names
                return "\(key)=\(names.isEmpty ? "none" : names.joined(separator: "+"))"
            case .balancedHeaderOrder, .comfortableHeaderOrder, .balancedAddressBarOrder, .comfortableAddressBarOrder:
                return "\(key)=\((value as? String ?? "").replacingOccurrences(of: ",", with: "+"))"
            default:
                return "\(key)=\(value)"
            }
        }
        .joined(separator: ", ")
    }

    private static func integer(_ key: Key, in range: ClosedRange<Int>, from defaults: UserDefaults) -> Int? {
        (defaults.object(forKey: key.rawValue) as? Int).map { min(max($0, range.lowerBound), range.upperBound) }
    }
}

extension LayoutMode {
    /// Whether bookmarks belong to the bookmark bar instead of the sidebar.
    /// An opened bookmark is then an ordinary tab, not a state of its row.
    var showsBookmarksInBar: Bool {
        isTraditional || (self == .balanced && Tinker.balancedBookmarkBar())
    }

    /// The View menu's Always Show Bookmark Bar. Balanced keeps its own, on
    /// at first: sharing Comfortable's could leave bookmarks out of sight as
    /// soon as they leave the sidebar.
    var alwaysShowsBookmarkBar: Bool {
        guard self == .balanced else { return PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.loadValue() }
        return UserDefaults.standard.object(forKey: Tinker.Key.balancedAlwaysShowBookmarkBar.rawValue) as? Bool ?? true
    }

    func setAlwaysShowsBookmarkBar(_ shows: Bool) {
        if self == .balanced {
            Tinker.set(shows ? nil : false, for: .balancedAlwaysShowBookmarkBar)
        } else {
            UserDefaults.standard.set(shows, forKey: PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.rawValue)
        }
    }
}

/// How a layout's page header is set up: what it leaves out and in what order
/// the rest comes.
struct HeaderArrangement: Equatable {
    var hidden: HeaderButtons = []
    var order = HeaderItem.allCases
    var addressBarOrder = AddressBarItem.allCases

    /// `order` with the items it leaves out in their usual places: Balanced
    /// borrows some of the sidebar's buttons while the sidebar is collapsed.
    var completeOrder: [HeaderItem] {
        HeaderItem.order(from: HeaderItem.storedValue(of: order))
    }

    static func standard(in layout: LayoutMode) -> HeaderArrangement {
        switch layout {
        case .balanced:
            // The rest belongs to the sidebar.
            return HeaderArrangement(order: [.back, .forward, .reload, .addressBar, .extensions, .chat])
        case .comfortable:
            let hidden = HeaderButtons.comfortableSettings.filter { !$0.1.defaultValue }.map(\.0)
            return HeaderArrangement(hidden: HeaderButtons(hidden))
        case .performance:
            return HeaderArrangement()
        }
    }
}

/// Buttons of the page header that Tinker can hide.
struct HeaderButtons: OptionSet, Hashable {
    let rawValue: Int

    static let back = HeaderButtons(rawValue: 1 << 0)
    static let forward = HeaderButtons(rawValue: 1 << 1)
    static let reload = HeaderButtons(rawValue: 1 << 2)
    static let reader = HeaderButtons(rawValue: 1 << 3)
    static let siteMemories = HeaderButtons(rawValue: 1 << 4)
    static let copyURL = HeaderButtons(rawValue: 1 << 5)
    static let extensions = HeaderButtons(rawValue: 1 << 6)
    static let memory = HeaderButtons(rawValue: 1 << 7)
    static let downloads = HeaderButtons(rawValue: 1 << 8)
    static let feedback = HeaderButtons(rawValue: 1 << 9)
    static let chat = HeaderButtons(rawValue: 1 << 10)
    static let library = HeaderButtons(rawValue: 1 << 11)
    static let archive = HeaderButtons(rawValue: 1 << 12)
    static let adaptiveTint = HeaderButtons(rawValue: 1 << 13)

    /// Shared with the tab strip's Toolbar Buttons menu, so either place
    /// turns these on and off for both.
    static let comfortableSettings: [(HeaderButtons, PhiPreferences.GeneralSettings)] = [
        (.library, .topBarShowsLibrary), (.archive, .topBarShowsArchive),
        (.downloads, .topBarShowsDownloads), (.memory, .topBarShowsMemory),
        (.feedback, .topBarShowsFeedback), (.chat, .topBarShowsChat),
    ]

    private static let namesByItem: [(HeaderButtons, String)] = [
        (.back, "back"), (.forward, "forward"), (.reload, "reload"), (.reader, "reader"),
        (.siteMemories, "siteMemories"), (.copyURL, "copyURL"), (.extensions, "extensions"),
        (.memory, "memory"), (.downloads, "downloads"), (.feedback, "feedback"), (.chat, "chat"),
        (.library, "library"), (.archive, "archive"), (.adaptiveTint, "adaptiveTint"),
    ]

    var names: [String] {
        Self.namesByItem.filter { contains($0.0) }.map(\.1)
    }
}
