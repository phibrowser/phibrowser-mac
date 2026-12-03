// Copyright 2026 Phinomenon Inc.
#if DEBUG || HISTORY_MOCK_HARNESS
import Foundation

/// Archive fixtures have their own identity and lifetime, independent of visits.
actor MockArchiveProvider: NativeArchiveProviding {
    private var records: [ArchivedHistoryTab]
    private var revision = 0
    private let scenario: HistoryFixtureScenario
    private var restoredMembers: [String: (count: Int, space: String)] = [:]
    private let delay: Duration

    init(now: Date = Date(), scenario: HistoryFixtureScenario = .normal, delay: Duration = .milliseconds(120)) {
        self.scenario = scenario
        self.delay = delay
        records = scenario == .empty ? [] : Self.fixtures(now: now)
    }

    private func prepare(cursor: HistoryCursor? = nil) async throws {
        try await Task.sleep(for: scenario == .slow ? .seconds(2) : delay)
        try Task.checkCancellation()
        if scenario == .error || (scenario == .nextPageError && cursor != nil) { throw HistoryFailure.unavailable }
    }

    func archives(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<ArchivedHistoryTab> {
        try await prepare(cursor: cursor)
        let items = records.filter { item in
            item.profileID == query.profileID &&
            query.filter.source.matches(spaceID: item.spaceID, fromKiosk: item.fromKiosk) &&
            item.members.contains { query.matches(title: $0.title, url: $0.url, date: item.date) }
        }.sorted { $0.date == $1.date ? $0.id > $1.id : $0.date > $1.date }
        return try historyPage(items, query: query, scope: "archives", revision: revision, cursor: cursor, limit: limit)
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
        records.removeAll { $0.profileID == profileID && result.removed.contains($0.id) }
        if !result.removed.isEmpty { revision += 1 }
        if scenario == .unknownDelete { result.unknown = result.removed; result.removed = [] }
        return result
    }
    func existing(_ ids: Set<String>, profileID: String) -> Set<String> {
        Set(records.filter { $0.profileID == profileID }.map(\.id)).intersection(ids)
    }

    func restore(_ items: [ArchivedHistoryTab], targetSpace: String) async throws -> ArchiveRestoreResult {
        try await prepare()
        var restored = Set<String>()
        var messages: [String] = []
        for item in items {
            do {
                let result = try restore(item, targetSpace: targetSpace)
                if result.complete { restored.insert(item.id) }
                messages.append(result.message)
            } catch {
                messages.append("Failed: \(error.localizedDescription)")
            }
        }
        return ArchiveRestoreResult(restored: restored, messages: messages)
    }

    private func restore(_ item: ArchivedHistoryTab, targetSpace: String) throws -> (complete: Bool, message: String) {
        guard item.sourceAvailable else { throw HistoryFailure.missingProfile }
        guard !targetSpace.isEmpty else { throw HistoryFailure.unavailable }
        guard records.contains(where: { $0.id == item.id && $0.profileID == item.profileID }) else { throw HistoryFailure.missingAnchor }
        guard item.members.allSatisfy({ historyURLIsSafe($0.url) }) else { throw HistoryFailure.unsafeURL }
        if let pending = restoredMembers[item.id], pending.space != targetSpace {
            throw HistoryFailure.restoreDestinationChanged
        }
        if scenario == .partialRestore && item.isSplit && restoredMembers[item.id] == nil {
            restoredMembers[item.id] = (1, targetSpace)
            return (false, "Partial demo restore: one pane created. Retry to create only the missing pane. Archive kept.")
        }
        let remaining = item.members.count - (restoredMembers[item.id]?.count ?? 0)
        restoredMembers.removeValue(forKey: item.id)
        records.removeAll { $0.id == item.id }
        revision += 1
        return (true, "Simulated \(remaining) page(s) in \(targetSpace) · \(item.layout ?? "single tab"). Archive removed. No browser tabs were opened.")
    }

    func sourceSpaces(profileID: String) -> [ArchiveSpace] {
        var seen = Set<String>()
        return records.filter { $0.profileID == profileID && seen.insert($0.spaceID).inserted }
            .map { ArchiveSpace(id: $0.spaceID, name: $0.spaceName) }
    }

    func restoreSpaces(profileID: String) -> [ArchiveSpace] {
        [ArchiveSpace(id: "research", name: "Research"), ArchiveSpace(id: "reading", name: "Reading")]
    }

    static func fixtures(now: Date) -> [ArchivedHistoryTab] {
        var result: [ArchivedHistoryTab] = []
        for profile in ["demo-work", "demo-personal"] {
            for index in 0..<185 {
                let split = index.isMultiple(of: 2)
                let missingSpace = index.isMultiple(of: 7)
                var members = [ArchivedHistoryTab.Member(title: "Cache design · \(index)", url: "https://example.com/cache")]
                if split {
                    members.append(.init(title: "Implementation discussion", url: "https://docs.example.com/discussion/\(index)"))
                } else {
                    members = [.init(title: "Reading notes \(index)", url: "https://swift.org/notes/\(index)")]
                }
                result.append(ArchivedHistoryTab(id: "\(profile)-archive-\(index)", profileID: profile,
                    spaceID: missingSpace ? "deleted" : "research", spaceName: missingSpace ? "Old project (deleted)" : "Research",
                    spaceAvailable: !missingSpace, sourceAvailable: index != 3, date: now.addingTimeInterval(-Double(index * 3600 + 120)),
                    members: members,
                    layout: split ? "Side by side · 50/50" : nil, fromKiosk: !split && index.isMultiple(of: 5)))
            }
        }
        return result
    }
}
#endif
