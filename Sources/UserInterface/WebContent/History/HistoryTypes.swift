// Copyright 2026 Phinomenon Inc.
import AppKit

enum NativeHistoryDemo {
    static var isEnabled: Bool {
        #if DEBUG || HISTORY_MOCK_HARNESS
        ProcessInfo.processInfo.arguments.contains("--native-history-mock")
        #else
        false
        #endif
    }
}

/// Loads a page's favicon in a Profile and returns a cancel action; the completion may run more than once.
typealias HistoryFaviconLoader = @MainActor (_ profileID: String, _ pageURL: String,
                                             _ completion: @escaping (NSImage) -> Void) -> (() -> Void)?

struct HistoryVisit: Identifiable, Hashable, Sendable {
    let id: String
    let profileID: String
    let url: String
    let title: String
    let date: Date
    var displayTitle: String { title.isEmpty ? url : title }
    var host: String { historyURLHost(url) ?? "" }
}

struct HistoryGroup: Identifiable, Equatable, Sendable {
    let id: String
    let latest: HistoryVisit
    let day: Date
    let count: Int
}

struct ArchivedHistoryTab: Identifiable, Hashable, Sendable {
    struct Member: Hashable, Sendable { let title: String; let url: String }
    let id: String
    let profileID: String
    let spaceID: String
    let spaceName: String
    /// The source Space still exists in the source Profile.
    let spaceAvailable: Bool
    /// The source Profile is loaded.
    let sourceAvailable: Bool
    let date: Date
    var lastActiveAt: Date? = nil
    let members: [Member]
    let layout: String?
    var fromKiosk = false
    var isSplit: Bool { members.count > 1 }
}

struct ArchiveSpace: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
}

enum HistoryDateRange: String, CaseIterable, Sendable {
    case all = "All dates", today = "Today", yesterday = "Yesterday", week = "Last 7 days", custom = "Custom"
}
/// Archived Tabs' Sources filter. A Space also matches Kiosk entries listed under it.
enum ArchiveSource: Hashable, Sendable {
    case all
    case space(String)
    case kiosk

    func matches(spaceID: String, fromKiosk: Bool) -> Bool {
        switch self {
        case .all: true
        case .space(let id): spaceID == id
        case .kiosk: fromKiosk
        }
    }
}

struct HistoryFilter: Equatable, Sendable {
    var keyword = ""
    var host = ""
    var range: HistoryDateRange = .all
    var start = Date()
    var end = Date()
    var source: ArchiveSource = .all
}

struct HistoryQuery: Equatable, Sendable {
    let id: UUID
    let profileID: String
    let filter: HistoryFilter
    let host: String
    let begin: Date?
    let end: Date
    let calendar: Calendar

    init(profileID: String, filter: HistoryFilter, now: Date = Date(), calendar: Calendar = .current) throws {
        self.id = UUID()
        self.profileID = profileID
        self.filter = filter
        self.calendar = calendar
        host = try Self.normalizedHost(filter.host)
        let today = calendar.startOfDay(for: now)
        var begin: Date?
        var end = now
        switch filter.range {
        case .all: break
        case .today: begin = today
        case .yesterday:
            begin = calendar.date(byAdding: .day, value: -1, to: today)
            end = today
        case .week: begin = calendar.date(byAdding: .day, value: -6, to: today)
        case .custom:
            begin = calendar.startOfDay(for: filter.start)
            guard let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: filter.end)),
                  let begin, begin < next else { throw HistoryFailure.invalidDates }
            end = min(now, next)
        }
        self.begin = begin
        self.end = end
    }

    static func normalizedHost(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        guard !value.contains(where: \.isWhitespace), !value.contains("*"),
              let url = URL(string: value.contains("://") ? value : "https://" + value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, var host = url.host?.lowercased(), !host.isEmpty else {
            throw HistoryFailure.invalidHost
        }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { throw HistoryFailure.invalidHost }
        return host
    }

    /// The website a search text names, when the whole text is one URL or host such as `github.com`.
    static func suggestedHost(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains("://") || value.contains("."),
              let host = try? normalizedHost(value) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isIPv4 = labels.count == 4 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        let hasTopLevelDomain = labels.count >= 2 && labels.allSatisfy { !$0.isEmpty }
            && (labels.last?.count ?? 0) >= 2 && labels.last?.allSatisfy(\.isLetter) == true
        return isIPv4 || hasTopLevelDomain || host == "localhost" ? host : nil
    }

    func matches(title: String, url: String, date: Date) -> Bool {
        guard date < end, begin.map({ date >= $0 }) ?? true else { return false }
        guard host.isEmpty || (try? Self.normalizedHost(url)) == host else { return false }
        let haystack = title + " " + url
        return filter.keyword.split(whereSeparator: \.isWhitespace).allSatisfy {
            haystack.localizedStandardContains(String($0))
        }
    }
}

struct HistoryCursor: Equatable, Sendable {
    let queryID: UUID
    let scope: String
    let revision: Int
    let offset: Int
    /// Chromium's opaque cursor; empty for in-memory providers.
    var token = ""
}
struct HistoryPage<Item: Sendable>: Sendable { let items: [Item]; let next: HistoryCursor? }
struct HistoryContext: Sendable {
    let anchor: HistoryVisit
    let before: HistoryPage<HistoryVisit>
    let after: HistoryPage<HistoryVisit>
}
struct HistoryDeletion: Sendable {
    var removed: Set<String> = []
    var missing: Set<String> = []
    var failed: Set<String> = []
    var unknown: Set<String> = []
}

enum HistoryFailure: Error, LocalizedError, Equatable {
    case invalidHost, invalidDates, invalidQuery, staleCursor, unavailable, missingAnchor, tooMany, unsafeURL, missingProfile
    case restoreDestinationChanged, archiveSpaceMissing, deletionDisallowed
    var errorDescription: String? {
        switch self {
        case .invalidHost:
            return NSLocalizedString("history.error.invalidHost", value: "Enter an exact website hostname or an HTTP(S) URL. Wildcards are not supported.",
                          comment: "History - Website filter is not a usable host")
        case .invalidDates:
            return NSLocalizedString("history.error.invalidDates", value: "The end date must be on or after the start date.", comment: "History - Invalid custom date range")
        case .invalidQuery:
            return NSLocalizedString("history.error.invalidQuery", value: "This search couldn't be run. Change the filters and try again.",
                          comment: "History - Chromium rejected the query")
        case .staleCursor:
            return NSLocalizedString("history.error.staleCursor", value: "These results changed. Refresh to continue; your filters will be kept.",
                          comment: "History - Paging failed because history changed")
        case .unavailable:
            return NSLocalizedString("history.error.unavailable", value: "History is temporarily unavailable. Try again.", comment: "History - History service unavailable")
        case .missingAnchor:
            return NSLocalizedString("history.error.missingAnchor", value: "This visit no longer exists.", comment: "History - Visit used for nearby visits was deleted")
        case .tooMany:
            return NSLocalizedString("history.error.tooMany", value: "Select no more than 500 records, and open no more than 50 pages at once.",
                          comment: "History - Selection or open limit reached")
        case .unsafeURL:
            return NSLocalizedString("history.error.unsafeURL", value: "This address cannot be opened. Only HTTP, HTTPS and file URLs are supported.",
                          comment: "History - Address with an unsupported scheme")
        case .restoreDestinationChanged:
            return NSLocalizedString("history.error.restoreDestinationChanged", value: "A partial restore must finish in its original destination Space.",
                          comment: "History - Retrying an archived split restore")
        case .missingProfile:
            return NSLocalizedString("history.error.missingProfile", value: "This Profile is unavailable. No other Profile was used.",
                          comment: "History - Profile of the page is not loaded")
        case .archiveSpaceMissing:
            return NSLocalizedString("history.error.archiveSpaceMissing", value: "The original Space no longer exists. Choose another Space in the same Profile.",
                          comment: "History - Restoring an archived tab whose source Space was deleted")
        case .deletionDisallowed:
            return NSLocalizedString("history.error.deletionDisallowed", value: "Your organization doesn't allow deleting history.",
                          comment: "History - Policy forbids deleting history")
        }
    }
}

enum HistoryRetention {
    /// Chromium's default history expiry (`kExpireDaysThreshold`); "All dates" covers this many days.
    static let days = 90
}

/// Starts of the local days from the day containing `begin` through the day containing `end`.
func historyDayStarts(from begin: Date, to end: Date, calendar: Calendar) -> [Date] {
    var days: [Date] = []
    var day = calendar.startOfDay(for: begin)
    while day < end {
        days.append(day)
        guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
        day = next
    }
    return days
}

enum HistoryFixtureScenario: String, CaseIterable, Sendable {
    case normal = "Normal", empty = "Empty", slow = "Slow loading", error = "Read error"
    case nextPageError = "Next page error", partialDelete = "Partial delete", unknownDelete = "Unknown delete result"
    case partialRestore = "Partial split restore"
}

/// Raw values match PhiClearTimePeriod.
enum HistoryClearPeriod: Int, CaseIterable, Sendable {
    case lastHour = 0, lastDay, lastWeek, fourWeeks, allTime

    var title: String {
        switch self {
        case .lastHour: NSLocalizedString("history.clear.lastHour", value: "Last hour", comment: "History - Clear History time range")
        case .lastDay: NSLocalizedString("history.clear.lastDay", value: "Last 24 hours", comment: "History - Clear History time range")
        case .lastWeek: NSLocalizedString("history.clear.lastWeek", value: "Last 7 days", comment: "History - Clear History time range")
        case .fourWeeks: NSLocalizedString("history.clear.fourWeeks", value: "Last 4 weeks", comment: "History - Clear History time range")
        case .allTime: NSLocalizedString("history.clear.allTime", value: "All time", comment: "History - Clear History time range")
        }
    }
}

protocol NativeHistoryProviding: Sendable {
    func visits(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryVisit>
    func groups(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryGroup>
    func groupVisits(_ group: HistoryGroup, query: HistoryQuery, cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit>
    func context(_ anchor: HistoryVisit, query: HistoryQuery) async throws -> HistoryContext
    func contextPage(_ anchor: HistoryVisit, query: HistoryQuery, before: Bool, cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit>
    func delete(_ ids: Set<String>, profileID: String) async throws -> HistoryDeletion
    func existing(_ ids: Set<String>, profileID: String) async -> Set<String>
    func clear(_ period: HistoryClearPeriod, includeSiteData: Bool, profileID: String) async throws
}
struct ArchiveRestoreResult: Sendable { let restored: Set<String>; let messages: [String] }

protocol NativeArchiveProviding: Sendable {
    func archives(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<ArchivedHistoryTab>
    func delete(_ ids: Set<String>, profileID: String) async throws -> HistoryDeletion
    func existing(_ ids: Set<String>, profileID: String) async -> Set<String>
    /// Restores the archives together; `targetSpace` is a Space ID in their source Profile.
    /// Archives missing from `restored` were kept and can be retried.
    func restore(_ items: [ArchivedHistoryTab], targetSpace: String) async throws -> ArchiveRestoreResult
    /// Source Spaces of the Profile's archives, for filtering.
    func sourceSpaces(profileID: String) async -> [ArchiveSpace]
    /// Spaces an archive whose source Space is gone can be restored into.
    func restoreSpaces(profileID: String) async -> [ArchiveSpace]
}

func historyPage<T: Sendable>(_ items: [T], query: HistoryQuery, scope: String,
                              revision: Int, cursor: HistoryCursor?, limit: Int) throws -> HistoryPage<T> {
    if let cursor {
        guard cursor.queryID == query.id, cursor.scope == scope, cursor.revision == revision,
              cursor.offset >= 0, cursor.offset <= items.count else { throw HistoryFailure.staleCursor }
    }
    let start = cursor?.offset ?? 0
    let end = min(items.count, start + max(1, min(limit, 150)))
    return HistoryPage(items: Array(items[start..<end]), next: end < items.count
        ? HistoryCursor(queryID: query.id, scope: scope, revision: revision, offset: end) : nil)
}

func historyURLHost(_ value: String) -> String? {
    guard let host = URL(string: value)?.host, !host.isEmpty else { return nil }
    return host.lowercased()
}

func historyURLIsSafe(_ value: String) -> Bool {
    guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return false }
    return scheme == "file" || (["http", "https"].contains(scheme) && url.host?.isEmpty == false)
}
