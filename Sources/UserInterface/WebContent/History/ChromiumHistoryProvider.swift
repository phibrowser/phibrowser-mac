// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !HISTORY_MOCK_HARNESS
import AppKit

extension Notification.Name {
    /// userInfo: `profileId` (String) and `deleted` (Bool).
    static let phiNativeHistoryChanged = Notification.Name("PhiNativeHistoryChanged")
}

extension PhiChromiumCoordinator {
    @objc(historyChangedForProfile:change:)
    func historyChanged(profileId: String, change: PhiHistoryChange) {
        guard Thread.isMainThread else { return }
        NotificationCenter.default.post(name: .phiNativeHistoryChanged, object: nil,
                                        userInfo: ["profileId": profileId, "deleted": change == .visitsDeleted])
    }
}

/// Visits of one Chromium Profile. Filtering, counting, grouping and paging run in Chromium.
@MainActor
final class ChromiumHistoryProvider: NativeHistoryProviding {
    private static let pageLimit = 150
    private static let groupPageLimit = 50
    private static let contextLimit = 20

    private struct Range {
        let begin: TimeInterval
        let end: TimeInterval
        let host: String
        let dayStarts: [NSNumber]
    }

    func visits(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryVisit> {
        let range = try range(for: query)
        guard !range.dayStarts.isEmpty else { return HistoryPage(items: [], next: nil) }
        return try await run(query, scope: "visits", operation: "visits", range: range, firstPage: cursor == nil) { bridge, requestID, done in
            bridge.queryHistoryVisits(profileId: query.profileID, requestId: requestID, keyword: query.filter.keyword,
                                      host: range.host, begin: range.begin, end: range.end, cursor: cursor?.token ?? "",
                                      limit: limit) { status, visits, next in
                done(status, visits.map { Self.visit($0, profileID: query.profileID) }, next)
            }
        }
    }

    func groups(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryGroup> {
        let range = try range(for: query)
        guard !range.dayStarts.isEmpty else { return HistoryPage(items: [], next: nil) }
        return try await run(query, scope: "groups", operation: "groups", range: range, firstPage: cursor == nil) { bridge, requestID, done in
            bridge.queryHistoryGroups(profileId: query.profileID, requestId: requestID, keyword: query.filter.keyword,
                                      host: range.host, begin: range.begin, end: range.end, dayStarts: range.dayStarts,
                                      cursor: cursor?.token ?? "", limit: limit) { status, groups, next in
                done(status, groups.map { group in
                    HistoryGroup(id: group.groupId, latest: Self.visit(group.latestVisit, profileID: query.profileID),
                                 day: Date(timeIntervalSince1970: group.dayStart), count: group.visitCount)
                }, next)
            }
        }
    }

    func groupVisits(_ group: HistoryGroup, query: HistoryQuery, cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit> {
        let range = try range(for: query)
        return try await run(query, scope: "group-\(group.id)", operation: "groupVisits", range: range,
                             firstPage: cursor == nil) { bridge, requestID, done in
            bridge.queryHistoryGroupVisits(profileId: query.profileID, requestId: requestID, groupId: group.id,
                                           keyword: query.filter.keyword, host: range.host, begin: range.begin,
                                           end: range.end, dayStarts: range.dayStarts, cursor: cursor?.token ?? "",
                                           limit: Self.groupPageLimit) { status, visits, next in
                done(status, visits.map { Self.visit($0, profileID: query.profileID) }, next)
            }
        }
    }

    func context(_ anchor: HistoryVisit, query: HistoryQuery) async throws -> HistoryContext {
        let older = try await contextPage(anchor, query: query, before: true, cursor: nil)
        let newer = try await contextPage(anchor, query: query, before: false, cursor: nil)
        return HistoryContext(anchor: anchor, before: older, after: newer)
    }

    func contextPage(_ anchor: HistoryVisit, query: HistoryQuery, before: Bool,
                     cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit> {
        try await run(query, scope: before ? "older" : "newer", operation: before ? "contextOlder" : "contextNewer",
                      range: nil, firstPage: cursor == nil) { bridge, requestID, done in
            bridge.queryHistoryContext(profileId: query.profileID, requestId: requestID, anchorVisitId: anchor.id,
                                       end: query.end.timeIntervalSince1970, older: before, cursor: cursor?.token ?? "",
                                       limit: Self.contextLimit) { status, visits, next in
                done(status, visits.map { Self.visit($0, profileID: query.profileID) }, next)
            }
        }
    }

    func delete(_ ids: Set<String>, profileID: String) async throws -> HistoryDeletion {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return HistoryDeletion(unknown: ids) }
        let started = DispatchTime.now()
        return try await withCheckedThrowingContinuation { continuation in
            bridge.deleteHistoryVisits(Array(ids), profileId: profileID) { status, deleted, alreadyGone, failed in
                AppLogDebug("\(Self.logPrefix) delete status=\(status.rawValue) requested=\(ids.count) deleted=\(deleted.count) "
                    + "gone=\(alreadyGone.count) failed=\(failed.count) \(Self.elapsed(since: started))")
                switch status {
                case .OK:
                    continuation.resume(returning: HistoryDeletion(removed: Set(deleted), missing: Set(alreadyGone),
                                                                   failed: Set(failed)))
                case .unavailable, .cancelled:
                    continuation.resume(returning: HistoryDeletion(unknown: ids))
                default:
                    continuation.resume(throwing: Self.failure(status))
                }
            }
        }
    }

    func existing(_ ids: Set<String>, profileID: String) async -> Set<String> {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return ids }
        let started = DispatchTime.now()
        return await withCheckedContinuation { continuation in
            bridge.existingHistoryVisits(Array(ids), profileId: profileID) { status, existing in
                AppLogDebug("\(Self.logPrefix) existing status=\(status.rawValue) requested=\(ids.count) "
                    + "existing=\(existing.count) \(Self.elapsed(since: started))")
                // When the check itself fails, keep treating the IDs as present rather than as deleted.
                continuation.resume(returning: status == .OK ? Set(existing) : ids)
            }
        }
    }

    func clear(_ period: HistoryClearPeriod, includeSiteData: Bool, profileID: String) async throws {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              let timePeriod = PhiClearTimePeriod(rawValue: period.rawValue) else { throw HistoryFailure.unavailable }
        let started = DispatchTime.now()
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<PhiHistoryStatus, Never>) in
            bridge.clearBrowsingData(profileId: profileID, timePeriod: timePeriod,
                                     includeSiteDataAndCache: includeSiteData) { status in
                continuation.resume(returning: status)
            }
        }
        AppLogInfo("\(Self.logPrefix) clear period=\(period.rawValue) siteData=\(includeSiteData) status=\(status.rawValue) "
            + Self.elapsed(since: started))
        guard status == .OK else { throw Self.failure(status) }
    }

    // MARK: Helpers

    private func range(for query: HistoryQuery) throws -> Range {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { throw HistoryFailure.unavailable }
        var host = ""
        if !query.host.isEmpty {
            host = bridge.normalizedHistoryHost(query.host)
            guard !host.isEmpty else { throw HistoryFailure.invalidHost }
        }
        let calendar = query.calendar
        let horizon = calendar.date(byAdding: .day, value: -HistoryRetentionPreference.value.queryHorizonDays, to: calendar.startOfDay(for: query.end))
        guard let begin = query.begin ?? horizon else { throw HistoryFailure.invalidQuery }
        let days = historyDayStarts(from: begin, to: query.end, calendar: calendar)
        return Range(begin: begin.timeIntervalSince1970, end: query.end.timeIntervalSince1970, host: host,
                     dayStarts: days.map { NSNumber(value: $0.timeIntervalSince1970) })
    }

    private typealias Completion<Item> = (PhiHistoryStatus, [Item], String) -> Void
    private static let logPrefix = "[NativeHistory]"

    /// Starts one cancellable Chromium request and turns its page into a `HistoryPage`.
    /// Logs the bridge round trip without URLs, titles or search terms.
    private func run<Item>(_ query: HistoryQuery, scope: String, operation: String, range: Range?, firstPage: Bool,
                           _ start: @escaping (any PhiChromiumBridgeProtocol, String, @escaping Completion<Item>) -> Void)
        async throws -> HistoryPage<Item> {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { throw HistoryFailure.unavailable }
        let requestID = UUID().uuidString
        let profileID = query.profileID
        let filters = "keyword=\(!query.filter.keyword.isEmpty) host=\(!(range?.host.isEmpty ?? true)) "
            + "days=\(range?.dayStarts.count ?? 0)"
        let started = DispatchTime.now()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HistoryPage<Item>, Error>) in
                start(bridge, requestID) { status, items, next in
                    AppLogDebug("\(Self.logPrefix) \(operation) page=\(firstPage ? "first" : "next") status=\(status.rawValue) "
                        + "items=\(items.count) more=\(!next.isEmpty) \(filters) \(Self.elapsed(since: started))")
                    guard status == .OK else { continuation.resume(throwing: Self.failure(status)); return }
                    let cursor = next.isEmpty ? nil
                        : HistoryCursor(queryID: query.id, scope: scope, revision: 0, offset: 0, token: next)
                    continuation.resume(returning: HistoryPage(items: items, next: cursor))
                }
            }
        } onCancel: {
            Task { @MainActor in bridge.cancelHistoryRequest(requestID, profileId: profileID) }
        }
    }

    private static func elapsed(since start: DispatchTime) -> String {
        let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        return String(format: "%.1fms", milliseconds)
    }

    private static func visit(_ visit: any PhiHistoryVisit, profileID: String) -> HistoryVisit {
        HistoryVisit(id: visit.visitId, profileID: profileID, url: visit.url, title: visit.title,
                     date: Date(timeIntervalSince1970: visit.visitTime))
    }

    private static func failure(_ status: PhiHistoryStatus) -> Error {
        switch status {
        case .invalidProfile: return HistoryFailure.missingProfile
        case .invalidQuery: return HistoryFailure.invalidQuery
        case .invalidCursor: return HistoryFailure.staleCursor
        case .missingAnchor: return HistoryFailure.missingAnchor
        case .tooMany: return HistoryFailure.tooMany
        case .disallowed: return HistoryFailure.deletionDisallowed
        case .cancelled: return CancellationError()
        default: return HistoryFailure.unavailable
        }
    }
}

enum HistoryFavicons {
    /// Same Profile-scoped cache and Chromium lookup as sidebar tabs and bookmarks.
    @MainActor
    static func load(profileID: String, pageURL: String, completion: @escaping (NSImage) -> Void) -> (() -> Void)? {
        let request = ProfileScopedFaviconRequest(profileId: profileID, pageURLString: pageURL, snapshotData: nil)
        let handle = ProfileScopedFaviconRepository.shared.loadFavicon(for: request) { result in
            completion(result.image)
        }
        return handle.map { handle in { handle.cancel() } }
    }
}

#endif
