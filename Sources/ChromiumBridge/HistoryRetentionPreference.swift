// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// How long Phi keeps browsing history before deleting it.
enum HistoryRetention: Int, CaseIterable, Identifiable {
    /// Raw values are the days stored in Chromium local state; 0 means forever.
    case days30 = 30
    case days90 = 90
    case days360 = 360
    case forever = 0

    static let defaultValue: HistoryRetention = .days90

    var id: Int { rawValue }

    /// How many days the History page's "All dates" range covers: the
    /// retention itself, or for Forever ten years, which stays within the
    /// 4000 local days a Chromium history groups query accepts.
    var queryHorizonDays: Int {
        self == .forever ? 3650 : rawValue
    }

    var displayName: String {
        switch self {
        case .days30:
            NSLocalizedString("settings.advanced.historyRetention.option.30Days", value: "30 days", comment: "Advanced settings - Keep browsing history option: history older than 30 days is deleted")
        case .days90:
            NSLocalizedString("settings.advanced.historyRetention.option.90Days", value: "90 days", comment: "Advanced settings - Keep browsing history option: history older than 90 days is deleted")
        case .days360:
            NSLocalizedString("settings.advanced.historyRetention.option.360Days", value: "360 days", comment: "Advanced settings - Keep browsing history option: history older than 360 days is deleted")
        case .forever:
            NSLocalizedString("settings.advanced.historyRetention.option.forever", value: "Forever", comment: "Advanced settings - Keep browsing history option: history is never deleted automatically")
        }
    }
}

/// The single accessor for the app-level history retention setting.
///
/// The value lives in Chromium local state, where each profile's history
/// service reads it when it starts; writing it through the bridge also applies
/// it to every open profile at once. There is no Mac-side copy. Reads fall
/// back to the default, and writes are dropped, while the bridge is not wired
/// or the Chromium framework predates the setting.
enum HistoryRetentionPreference {
    static var value: HistoryRetention {
        get {
            guard let bridge = supportingBridge else { return .defaultValue }
            return HistoryRetention(rawValue: bridge.historyRetentionDays()) ?? .defaultValue
        }
        set {
            supportingBridge?.setHistoryRetentionDays(newValue.rawValue)
        }
    }

    private static var supportingBridge: (any PhiChromiumBridgeProtocol)? {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              (bridge as AnyObject).responds(to: #selector(PhiChromiumBridgeProtocol.historyRetentionDays)) else {
            return nil
        }
        return bridge
    }
}
