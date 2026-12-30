// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !HISTORY_MOCK_HARNESS
import Foundation

/// Archived Tabs backed by the account's LocalStore. Restoring goes through
/// `TabArchiveCoordinator`, which removes the entry once the tabs exist.
@MainActor
final class LocalArchiveProvider: NativeArchiveProviding {
    private let store: LocalStore
    /// Filtered results per query, so later pages come from the same snapshot.
    private var snapshots: [(queryID: UUID, items: [ArchivedHistoryTab])] = []

    init(store: LocalStore) {
        self.store = store
    }

    private var isCurrentStore: Bool {
        AccountController.shared.localDataAccount?.localStorage === store
    }

    func archives(_ query: HistoryQuery, cursor: HistoryCursor?, limit: Int) async throws -> HistoryPage<ArchivedHistoryTab> {
        let items: [ArchivedHistoryTab]
        if let cursor {
            guard let snapshot = snapshots.first(where: { $0.queryID == cursor.queryID }) else { throw HistoryFailure.staleCursor }
            items = snapshot.items
        } else {
            items = try await load(query)
            snapshots = Array((snapshots.filter { $0.queryID != query.id } + [(query.id, items)]).suffix(3))
        }
        return try historyPage(items, query: query, scope: "archives", revision: 0, cursor: cursor, limit: limit)
    }

    func delete(_ ids: Set<String>, profileID: String) async throws -> HistoryDeletion {
        guard ids.count <= 500 else { throw HistoryFailure.tooMany }
        guard isCurrentStore else { throw HistoryFailure.unavailable }
        let removed = try await store.removeTabArchives(ids: ids, profileId: profileID)
        return HistoryDeletion(removed: removed, missing: ids.subtracting(removed))
    }

    func existing(_ ids: Set<String>, profileID: String) async -> Set<String> {
        (try? await store.existingTabArchiveIds(ids, profileId: profileID)) ?? ids
    }

    func restore(_ items: [ArchivedHistoryTab], targetSpace: String) async throws -> ArchiveRestoreResult {
        guard items.allSatisfy({ $0.members.allSatisfy { historyURLIsSafe($0.url) } }) else { throw HistoryFailure.unsafeURL }
        guard let profileID = items.first?.profileID, items.allSatisfy({ $0.profileID == profileID }),
              ProfileManager.shared.profile(for: profileID) != nil else { throw HistoryFailure.missingProfile }
        guard isCurrentStore, let coordinator = AppController.shared?.tabArchiveCoordinator else { throw HistoryFailure.unavailable }
        let restored: Set<String>
        do {
            restored = try await coordinator.restore(archiveIds: items.map(\.id), store: store, targetSpaceId: targetSpace)
        } catch TabArchiveCoordinator.ArchiveError.destinationMissing {
            throw HistoryFailure.archiveSpaceMissing
        } catch {
            throw HistoryFailure.unavailable
        }
        let pages = items.filter { restored.contains($0.id) }.reduce(0) { $0 + $1.members.count }
        return ArchiveRestoreResult(restored: restored, messages: ["Restored \(pages) page(s)"])
    }

    func sourceSpaces(profileID: String) async -> [ArchiveSpace] {
        guard isCurrentStore, let rows = try? await store.tabArchives(profileId: profileID, includePending: true) else { return [] }
        let spaces = liveSpaces(profileID: profileID)
        var seen = Set<String>()
        return rows.map(\.record).filter { seen.insert($0.sourceSpaceId).inserted }
            .map { ArchiveSpace(id: $0.sourceSpaceId, name: Self.spaceName($0, live: spaces[$0.sourceSpaceId])) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func restoreSpaces(profileID: String) async -> [ArchiveSpace] {
        guard isCurrentStore else { return [] }
        return liveSpaces(profileID: profileID).values
            .filter { !AgentSpaceManager.shared.isAgentSpace($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func load(_ query: HistoryQuery) async throws -> [ArchivedHistoryTab] {
        guard isCurrentStore else { throw HistoryFailure.unavailable }
        let rows = try await store.tabArchives(profileId: query.profileID, includePending: true)
        guard isCurrentStore else { throw HistoryFailure.unavailable }
        let closing = AppController.shared?.tabArchiveCoordinator.closingArchiveIds ?? []
        let spaces = liveSpaces(profileID: query.profileID)
        let profileAvailable = ProfileManager.shared.profile(for: query.profileID) != nil
        return rows.map(\.record).compactMap { record in
            guard !closing.contains(record.id),
                  query.filter.source.matches(spaceID: record.sourceSpaceId, fromKiosk: record.fromKiosk),
                  record.members.contains(where: { query.matches(title: $0.title, url: $0.url, date: record.archivedAt) }) else { return nil }
            let live = spaces[record.sourceSpaceId]
            return ArchivedHistoryTab(
                id: record.id, profileID: record.sourceProfileId, spaceID: record.sourceSpaceId,
                spaceName: Self.spaceName(record, live: live), spaceAvailable: live != nil,
                sourceAvailable: profileAvailable, date: record.archivedAt, lastActiveAt: record.lastActiveAt,
                members: record.members.map { .init(title: $0.title, url: $0.url) },
                layout: record.splitLayout, fromKiosk: record.fromKiosk)
        }
    }

    private func liveSpaces(profileID: String) -> [String: ArchiveSpace] {
        var result: [String: ArchiveSpace] = [:]
        // The account's Spaces as the core's read model holds them.
        for space in SpaceManager.shared.storeSpaces(of: store.account) where space.profileId == profileID {
            result[space.spaceId] = ArchiveSpace(id: space.spaceId, name: space.name)
        }
        return result
    }

    private static func spaceName(_ record: TabArchiveRecord, live: ArchiveSpace?) -> String {
        if let live { return live.name }
        return String.localizedStringWithFormat(NSLocalizedString("history.archive.deletedSpaceName", value: "%@ (Deleted)",
                      comment: "History - Source Space of an archived tab that no longer exists; the argument is its name when archived"), record.sourceSpaceName)
    }
}
#endif
