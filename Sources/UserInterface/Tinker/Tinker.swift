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
        case hiddenBalancedHeaderItems = "tinkerHiddenBalancedHeaderItems"
        case balancedHeaderOrder = "tinkerBalancedHeaderOrder"
    }

    static let pageMarginRange = 0...16
    static let pageCornerRadiusRange = 0...20
    static let pinnedTabColumnsRange = 3...8
    private static let textSizeKeys: Set<Key> = [.sidebarTextSize, .addressBarTextSize, .omniboxTextSize]

    /// Stores `value`, or goes back to the default when it is nil.
    static func set(_ value: Any?, for key: Key, in defaults: UserDefaults = .standard) {
        if let value {
            defaults.set(value, forKey: key.rawValue)
        } else {
            defaults.removeObject(forKey: key.rawValue)
        }
        if textSizeKeys.contains(key) {
            NotificationCenter.default.post(name: InterfaceTextSize.didChangeNotification, object: nil)
        }
    }

    static func resetAll(in defaults: UserDefaults = .standard) {
        let changesTextSize = textSizeKeys.contains { defaults.object(forKey: $0.rawValue) != nil }
        Key.allCases.forEach { defaults.removeObject(forKey: $0.rawValue) }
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

    static func hiddenBalancedHeaderItems(from defaults: UserDefaults = .standard) -> BalancedHeaderItems {
        (defaults.object(forKey: Key.hiddenBalancedHeaderItems.rawValue) as? Int)
            .map(BalancedHeaderItems.init(rawValue:)) ?? .hiddenByDefault
    }

    static func balancedHeaderOrder(from defaults: UserDefaults = .standard) -> [HeaderItem] {
        HeaderItem.order(from: defaults.string(forKey: Key.balancedHeaderOrder.rawValue) ?? "")
    }

    /// The stored adjustments as `name=value` pairs, attached to feedback
    /// reports. Empty when nothing is stored.
    static func summary(from defaults: UserDefaults = .standard) -> String {
        Key.allCases.compactMap { key in
            guard let value = defaults.object(forKey: key.rawValue) else { return nil }
            switch key {
            case .hiddenBalancedHeaderItems:
                let names = hiddenBalancedHeaderItems(from: defaults).names
                return "\(key)=\(names.isEmpty ? "none" : names.joined(separator: "+"))"
            case .balancedHeaderOrder:
                return "\(key)=\(balancedHeaderOrder(from: defaults).map(\.rawValue).joined(separator: "+"))"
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

/// Buttons of the Balanced page header that Tinker can hide.
struct BalancedHeaderItems: OptionSet, Hashable {
    let rawValue: Int

    static let back = BalancedHeaderItems(rawValue: 1 << 0)
    static let forward = BalancedHeaderItems(rawValue: 1 << 1)
    static let reload = BalancedHeaderItems(rawValue: 1 << 2)
    static let reader = BalancedHeaderItems(rawValue: 1 << 3)
    static let siteMemories = BalancedHeaderItems(rawValue: 1 << 4)
    static let copyURL = BalancedHeaderItems(rawValue: 1 << 5)
    static let extensions = BalancedHeaderItems(rawValue: 1 << 6)
    static let memory = BalancedHeaderItems(rawValue: 1 << 7)
    static let downloads = BalancedHeaderItems(rawValue: 1 << 8)
    static let feedback = BalancedHeaderItems(rawValue: 1 << 9)
    static let chat = BalancedHeaderItems(rawValue: 1 << 10)
    static let library = BalancedHeaderItems(rawValue: 1 << 11)
    static let archive = BalancedHeaderItems(rawValue: 1 << 12)

    /// Balanced has these two in the sidebar; the header gets them on request.
    static let hiddenByDefault: BalancedHeaderItems = [.library, .archive]

    private static let namesByItem: [(BalancedHeaderItems, String)] = [
        (.back, "back"), (.forward, "forward"), (.reload, "reload"), (.reader, "reader"),
        (.siteMemories, "siteMemories"), (.copyURL, "copyURL"), (.extensions, "extensions"),
        (.memory, "memory"), (.downloads, "downloads"), (.feedback, "feedback"), (.chat, "chat"),
        (.library, "library"), (.archive, "archive"),
    ]

    var names: [String] {
        Self.namesByItem.filter { contains($0.0) }.map(\.1)
    }
}
