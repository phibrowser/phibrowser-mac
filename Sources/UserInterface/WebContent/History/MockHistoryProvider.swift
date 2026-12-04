// Copyright 2026 Phinomenon Inc.
#if DEBUG || HISTORY_MOCK_HARNESS
import Foundation

/// In-memory fixtures only. Never reads Chromium or persists browsing data.
actor MockHistoryProvider: NativeHistoryProviding {
    private var records: [HistoryVisit]
    private var revision = 0
    private let now: Date
    private let scenario: HistoryFixtureScenario
    private let delay: Duration

    init(now: Date = Date(), scenario: HistoryFixtureScenario = .normal, records: [HistoryVisit]? = nil,
         delay: Duration = .milliseconds(120)) {
        self.now = now
        self.scenario = scenario
        self.delay = delay
        self.records = scenario == .empty ? [] : records ?? Self.fixtures(now: now)
    }

    private func prepare(cursor: HistoryCursor? = nil) async throws {
        try await Task.sleep(for: scenario == .slow ? .seconds(2) : delay)
        try Task.checkCancellation()
        if scenario == .error || (scenario == .nextPageError && cursor != nil) { throw HistoryFailure.unavailable }
    }

    private func matching(_ query: HistoryQuery) -> [HistoryVisit] {
        records.filter { $0.profileID == query.profileID && query.matches(title: $0.title, url: $0.url, date: $0.date) }
            .sorted { $0.date == $1.date ? $0.id > $1.id : $0.date > $1.date }
    }

    func visits(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryVisit> {
        try await prepare(cursor: cursor)
        return try historyPage(matching(query), query: query, scope: "visits", revision: revision, cursor: cursor, limit: limit)
    }

    func groups(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<HistoryGroup> {
        try await prepare(cursor: cursor)
        let grouped = Dictionary(grouping: matching(query)) { visit in
            Self.groupKey(visit, query: query)
        }
        let items = grouped.compactMap { key, visits -> HistoryGroup? in
            guard let latest = visits.first else { return nil }
            return HistoryGroup(id: key, latest: latest, day: query.calendar.startOfDay(for: latest.date), count: visits.count)
        }.sorted { $0.latest.date == $1.latest.date ? $0.id > $1.id : $0.latest.date > $1.latest.date }
        return try historyPage(items, query: query, scope: "groups", revision: revision, cursor: cursor, limit: limit)
    }

    static func groupKey(_ visit: HistoryVisit, query: HistoryQuery) -> String {
        "\(visit.profileID)|\(query.calendar.startOfDay(for: visit.date).timeIntervalSince1970)|\(visit.url)"
    }

    func groupVisits(_ group: HistoryGroup, query: HistoryQuery, cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit> {
        try await prepare(cursor: cursor)
        let items = matching(query).filter { Self.groupKey($0, query: query) == group.id }
        return try historyPage(items, query: query, scope: group.id, revision: revision, cursor: cursor, limit: 50)
    }

    func context(_ anchor: HistoryVisit, query: HistoryQuery) async throws -> HistoryContext {
        let before = try await contextPage(anchor, query: query, before: true, cursor: nil)
        let after = try await contextPage(anchor, query: query, before: false, cursor: nil)
        return HistoryContext(anchor: anchor, before: before, after: after)
    }

    func contextPage(_ anchor: HistoryVisit, query: HistoryQuery, before: Bool, cursor: HistoryCursor?) async throws -> HistoryPage<HistoryVisit> {
        try await prepare(cursor: cursor)
        let all = records.filter { $0.profileID == query.profileID && $0.date < query.end }
            .sorted { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
        guard let index = all.firstIndex(where: { $0.id == anchor.id }), anchor.profileID == query.profileID else {
            throw HistoryFailure.missingAnchor
        }
        let items = before ? Array(all[..<index].reversed()) : Array(all.dropFirst(index + 1))
        return try historyPage(items, query: query, scope: "context-\(anchor.id)-\(before)", revision: revision, cursor: cursor, limit: 20)
    }

    func delete(_ ids: Set<String>, profileID: String) async throws -> HistoryDeletion {
        guard ids.count <= 500 else { throw HistoryFailure.tooMany }
        try await prepare()
        let present = Set(records.filter { $0.profileID == profileID }.map(\.id)).intersection(ids)
        var result = HistoryDeletion(missing: ids.subtracting(present))
        for (index, id) in present.sorted().enumerated() {
            if scenario == .partialDelete && index.isMultiple(of: 2) { result.failed.insert(id) }
            else { result.removed.insert(id) }
        }
        records.removeAll { result.removed.contains($0.id) && $0.profileID == profileID }
        if !result.removed.isEmpty { revision += 1 }
        if scenario == .unknownDelete { result.unknown = result.removed; result.removed = [] }
        return result
    }

    func existing(_ ids: Set<String>, profileID: String) -> Set<String> {
        Set(records.filter { $0.profileID == profileID }.map(\.id)).intersection(ids)
    }

    func clear(_ period: HistoryClearPeriod, includeSiteData: Bool, profileID: String) async throws {
        try await prepare()
        let hours: Double? = switch period {
        case .lastHour: 1
        case .lastDay: 24
        case .lastWeek: 7 * 24
        case .fourWeeks: 28 * 24
        case .allTime: nil
        }
        let begin = hours.map { now.addingTimeInterval(-$0 * 3600) } ?? .distantPast
        records.removeAll { $0.profileID == profileID && $0.date >= begin }
        revision += 1
    }

    func addDemoVisit(profileID: String, now: Date) {
        records.append(HistoryVisit(id: UUID().uuidString, profileID: profileID,
                                   url: "https://example.com/new-fixture", title: "New demo visit", date: now))
    }

    static func fixtures(now: Date) -> [HistoryVisit] {
        var result: [HistoryVisit] = []
        for profile in ["demo-work", "demo-personal"] {
            for index in 0..<780 {
                let host = ["example.com", "docs.example.com", "www.example.com", "swift.org"][index % 4]
                let url = "https://\(host)/\(index < 70 ? "cache" : "article/\(index)")"
                result.append(HistoryVisit(id: "\(profile)-\(index)", profileID: profile, url: url,
                    title: index % 23 == 0 ? "" : (index < 70 ? "Cache design notes · 缓存" : "Reading notes \(index)"),
                    date: now.addingTimeInterval(-Double(index < 70 ? index * 30 + 60 : index * 1700))))
            }
        }
        result.append(HistoryVisit(id: "unsafe", profileID: "demo-work", url: "javascript:alert(1)", title: "Invalid URL fixture", date: now.addingTimeInterval(-90)))
        return result
    }
}
#endif
