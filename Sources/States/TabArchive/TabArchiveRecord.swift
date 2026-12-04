// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

struct TabArchiveRecord: Codable, Equatable, Identifiable, Sendable {
    enum Reason: String, Codable, Sendable {
        case autoArchived
        case manuallyArchived
    }
    struct Member: Codable, Equatable, Sendable {
        let url: String
        let title: String
    }
    let id: String
    let archivedAt: Date
    /// Latest pane activity used for the idle decision. Older records omit this field.
    var lastActiveAt: Date? = nil
    let sourceProfileId: String
    let sourceSpaceId: String
    let sourceSpaceName: String
    let fromKiosk: Bool
    var reason: Reason = .autoArchived
    let members: [Member]
    let splitLayout: String?
    let splitRatio: Double?

    // Pairs use splitRatio so existing archives keep their original wire format.
    var splitFractions: [Double]? = nil

    // The archive table stores reason separately so it can be queried directly.
    private enum CodingKeys: String, CodingKey {
        case id, archivedAt, lastActiveAt, sourceProfileId, sourceSpaceId, sourceSpaceName
        case fromKiosk, members, splitLayout, splitRatio, splitFractions
    }

    var paneFractions: [Double] {
        if let splitFractions { return splitFractions }
        let ratio = splitRatio ?? 0.5
        return [ratio, 1 - ratio]
    }

    var isValid: Bool {
        !sourceProfileId.isEmpty && !sourceSpaceId.isEmpty &&
        (1...SplitGroup.maxPaneCount).contains(members.count) &&
        members.allSatisfy { Self.isArchivableURL($0.url) } &&
        (members.count == 1 || ["vertical", "horizontal"].contains(splitLayout ?? "")) &&
        (members.count <= 2 || splitFractions?.count == members.count) &&
        (splitFractions.map { shares in
            shares.count == members.count && shares.allSatisfy { $0.isFinite && (0...1).contains($0) } &&
                shares.reduce(0, +) > 0
        } ?? true) &&
        (splitRatio.map { $0.isFinite && (0.0...1.0).contains($0) } ?? true)
    }

    static func isArchivableURL(_ value: String) -> Bool {
        guard !closesWithoutArchive(value), let url = URL(string: value),
              let scheme = url.scheme?.lowercased() else { return false }
        return !["http", "https"].contains(scheme) || url.host?.isEmpty == false
    }

    /// Idle tabs on these URLs close without an entry: they hold nothing to
    /// restore, or reopening them has side effects.
    static func closesWithoutArchive(_ value: String) -> Bool {
        guard let colon = value.firstIndex(of: ":") else { return false }
        let scheme = value[..<colon].lowercased()
        if ["about", "blob", "data", "javascript"].contains(scheme) { return true }
        guard ["chrome", "phi"].contains(scheme), let url = URL(string: value),
              let host = url.host?.lowercased() else { return false }
        if discardedInternalHosts.contains(host) { return true }
        guard host == "settings", let page = url.path.split(separator: "/").first else { return false }
        return discardedSettingsPages.contains(page.lowercased())
    }

    // Chromium's debug URLs (kChromeDebugURLs), quit/restart, and pages with nothing to restore.
    private static let discardedInternalHosts: Set<String> = [
        "newtab", "conversation", "quit", "restart",
        "badcastcrash", "blink-oom", "checkcrash", "crash", "crashdump", "delayeduithreadhang",
        "gpuclean", "gpucrash", "gpuhang", "hang", "inducebrowsercrashforrealz",
        "inducebrowserdcheckforrealz", "kill", "memory-exhaust", "memory-pressure-critical",
        "memory-pressure-moderate", "shorthang", "uithreadhang", "v8-oom", "webuijserror",
    ]

    // Settings subpages that open a destructive dialog on load.
    private static let discardedSettingsPages: Set<String> = [
        "clearbrowserdata", "resetprofilesettings", "triggeredresetprofilesettings",
    ]
}

struct TabArchivePreference: Equatable, Sendable {
    enum Interval: Int, CaseIterable, Sendable {
        // Existing positive values are persisted in minutes. A negative value
        // encodes seconds so older builds safely ignore sub-minute settings.
        case off = 0
        #if DEBUG || NIGHTLY_BUILD
        case fifteenSeconds = -15
        case oneMinute = 1
        #endif
        case twelveHours = 720
        case oneDay = 1440
        case threeDays = 4320
        case oneWeek = 10080
        case thirtyDays = 43200

        var seconds: TimeInterval {
            rawValue < 0 ? TimeInterval(-rawValue) : TimeInterval(rawValue) * 60
        }

        var checkInterval: TimeInterval {
            self == .off ? TabArchivePreference.checkInterval : min(seconds, TabArchivePreference.checkInterval)
        }
    }

    var interval: Interval = .off
    var enabledAt: Date?

    static var checkInterval: TimeInterval {
        #if DEBUG || NIGHTLY_BUILD
        return 60
        #else
        return 300
        #endif
    }
    /// Activity older than the longest threshold no longer decides anything:
    /// a live tab that idle is archived, and enabling later restarts from `enabledAt`.
    static var activityRetention: TimeInterval {
        Interval.thirtyDays.seconds + 24 * 3600
    }

    func isDue(lastUsedAt: Date, now: Date) -> Bool {
        guard interval != .off, let enabledAt else { return false }
        return now.timeIntervalSince(max(lastUsedAt, enabledAt)) >= interval.seconds
    }
}

/// App-wide, like the other Kiosk settings: a Kiosk window can switch Profile.
struct KioskArchivePreference: Equatable, Sendable {
    enum Interval: Int, CaseIterable, Sendable {
        // Positive values are minutes; a negative value encodes seconds.
        case off = 0
        #if DEBUG || NIGHTLY_BUILD
        case fifteenSeconds = -15
        case oneMinute = 1
        #endif
        case oneHour = 60
        case sixHours = 360
        case twelveHours = 720

        var seconds: TimeInterval {
            rawValue < 0 ? TimeInterval(-rawValue) : TimeInterval(rawValue) * 60
        }

        var checkInterval: TimeInterval {
            self == .off ? TabArchivePreference.checkInterval : min(seconds, TabArchivePreference.checkInterval)
        }
    }

    static let didChange = Notification.Name("KioskArchivePreferenceDidChange")

    var interval: Interval = .off
    var enabledAt: Date?

    func isDue(lastUsedAt: Date, now: Date) -> Bool {
        guard interval != .off, let enabledAt else { return false }
        return now.timeIntervalSince(max(lastUsedAt, enabledAt)) >= interval.seconds
    }
}

/// A URL bucket intentionally errs toward keeping duplicate open tabs. Running
/// tab IDs do not survive session restore, and customGuid belongs to saved-tab
/// bindings. Sharing the latest timestamp never makes a duplicate expire early.
enum TabArchiveActivity {
    static func key(profileId: String, spaceId: String, url: String) -> String {
        // Unit separator: never present in ids or in a parsed URL string.
        [profileId, spaceId, url].joined(separator: "\u{1F}")
    }
}
