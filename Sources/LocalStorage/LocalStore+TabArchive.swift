// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation
import SwiftData

extension LocalStore {
    static let tabArchiveChanged = Notification.Name("LocalStore.tabArchiveChanged")
    static let tabArchivePreferenceChanged = Notification.Name("LocalStore.tabArchivePreferenceChanged")

    /// Value snapshots only: callers may outlive this store's ModelContext.
    func tabArchives(profileId: String? = nil, includePending: Bool = false) async throws -> [(record: TabArchiveRecord, pending: Bool)] {
        try await performBackgroundWriteAndWaitThrowing { context in
            var descriptor = FetchDescriptor<TabArchiveModel>(sortBy: [SortDescriptor(\.archivedAt, order: .reverse)])
            if let profileId { descriptor.predicate = #Predicate { $0.profileId == profileId } }
            return try context.fetch(descriptor)
                .filter { includePending || !$0.isPending }
                .compactMap { row in
                    row.archiveRecord.map { ($0, row.isPending) }
                }
        }
    }

    func tabArchive(id: String) async throws -> TabArchiveRecord? {
        try await performBackgroundWriteAndWaitThrowing { context in
            try context.fetch(FetchDescriptor<TabArchiveModel>(predicate: #Predicate { $0.id == id })).first?.archiveRecord
        }
    }

    func existingTabArchiveIds(_ ids: Set<String>, profileId: String) async throws -> Set<String> {
        let candidates = Array(ids)
        return try await performBackgroundWriteAndWaitThrowing { context in
            Set(try context.fetch(FetchDescriptor<TabArchiveModel>(
                predicate: #Predicate { $0.profileId == profileId && candidates.contains($0.id) })).map(\.id))
        }
    }

    func saveTabArchive(_ record: TabArchiveRecord, pending: Bool) async throws {
        guard record.isValid else { throw CocoaError(.fileWriteInvalidFileName) }
        let payload = try JSONEncoder().encode(record)
        try await performBackgroundWriteAndWaitThrowing { context in
            let id = record.id
            if let row = try context.fetch(FetchDescriptor<TabArchiveModel>(predicate: #Predicate { $0.id == id })).first {
                row.reason = record.reason.rawValue
                row.payload = payload
                row.isPending = pending
            } else {
                context.insert(TabArchiveModel(id: id, profileId: record.sourceProfileId,
                    spaceId: record.sourceSpaceId, archivedAt: record.archivedAt, reason: record.reason.rawValue,
                    payload: payload, isPending: pending))
            }
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.tabArchiveChanged, object: self) }
    }

    /// Returns the ids actually removed; with `profileId`, other Profiles' entries are left alone.
    @discardableResult
    func removeTabArchives(ids: Set<String>, profileId: String? = nil) async throws -> Set<String> {
        let candidates = Array(ids)
        let removed = try await performBackgroundWriteAndWaitThrowing { context in
            var removed = Set<String>()
            for row in try context.fetch(FetchDescriptor<TabArchiveModel>(predicate: #Predicate { candidates.contains($0.id) }))
            where profileId == nil || row.profileId == profileId {
                removed.insert(row.id)
                context.delete(row)
            }
            return removed
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.tabArchiveChanged, object: self) }
        return removed
    }

    func tabArchivePreferences() async throws -> [String: TabArchivePreference] {
        try await performBackgroundWriteAndWaitThrowing { context in
            Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<TabArchivePreferenceModel>()).map {
                ($0.profileId, TabArchivePreference(interval: .init(rawValue: $0.idleMinutes) ?? .off, enabledAt: $0.enabledAt))
            })
        }
    }

    func setTabArchivePreference(profileId: String, interval: TabArchivePreference.Interval, now: Date = Date()) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            let existing = try context.fetch(FetchDescriptor<TabArchivePreferenceModel>(predicate: #Predicate { $0.profileId == profileId })).first
            let row = existing ?? TabArchivePreferenceModel(profileId: profileId)
            if existing == nil { context.insert(row) }
            let previous = TabArchivePreference.Interval(rawValue: row.idleMinutes) ?? .off
            if interval != .off && previous == .off { row.enabledAt = now }
            if interval == .off { row.enabledAt = nil }
            row.idleMinutes = interval.rawValue
        }
        await MainActor.run { NotificationCenter.default.post(name: Self.tabArchivePreferenceChanged, object: self, userInfo: ["interval": interval]) }
    }

    func tabArchiveActivity(keys: Set<String>) async throws -> [String: Date] {
        guard !keys.isEmpty else { return [:] }
        let candidates = Array(keys)
        return try await performBackgroundWriteAndWaitThrowing { context in
            Dictionary(try context.fetch(FetchDescriptor<TabArchiveActivityModel>(predicate: #Predicate { candidates.contains($0.key) }))
                .map { ($0.key, $0.lastUsedAt) }, uniquingKeysWith: max)
        }
    }

    func saveTabArchiveActivity(_ values: [String: (profileId: String, date: Date)]) async throws {
        guard !values.isEmpty else { return }
        let keys = Array(values.keys)
        try await performBackgroundWriteAndWaitThrowing { context in
            let existing = Dictionary(try context.fetch(FetchDescriptor<TabArchiveActivityModel>(predicate: #Predicate { keys.contains($0.key) }))
                .map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            for (key, value) in values {
                if let row = existing[key] { row.lastUsedAt = max(row.lastUsedAt, value.date) }
                else { context.insert(TabArchiveActivityModel(key: key, profileId: value.profileId, lastUsedAt: value.date)) }
            }
        }
    }

    func pruneTabArchiveActivity(before cutoff: Date) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            for row in try context.fetch(FetchDescriptor<TabArchiveActivityModel>(predicate: #Predicate { $0.lastUsedAt < cutoff })) {
                context.delete(row)
            }
        }
    }

    /// Removes a deleted Profile's archives, preferences and activity, in
    /// one writer job. The tab archive is device-local data of this store,
    /// which keeps these rows writable once the core has claimed the account
    /// (`DataCoreDataGuards.shellKeepsWrites`).
    func deleteTabArchiveData(profileId: String) async throws {
        try await performBackgroundWriteAndWaitThrowing { context in
            try Self.deleteTabArchiveData(profileId: profileId, in: context)
        }
    }

    static func deleteTabArchiveData(profileId: String, in context: ModelContext) throws {
        for row in try context.fetch(FetchDescriptor<TabArchiveModel>(predicate: #Predicate { $0.profileId == profileId })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<TabArchivePreferenceModel>(predicate: #Predicate { $0.profileId == profileId })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<TabArchiveActivityModel>(predicate: #Predicate { $0.profileId == profileId })) { context.delete(row) }
    }
}

extension LocalStore {
    /// The account's side of the carry-over of an imported legacy store's
    /// tab archives (`DataCoreArchiveCarryOver`): each step is one job of
    /// this store's writer, and the merge with its completion mark is one
    /// transaction. After a merge that carried rows, the History page and the
    /// idle-archive scheduler are told, as after any archive write.
    var legacyArchiveCarryOverWriter: DataCoreArchiveCarryOver.Writer {
        DataCoreArchiveCarryOver.Writer(
            isCarried: { [weak self] in
                guard let self else { throw LocalStoreWriteError.storeUnavailable }
                return try await self.performBackgroundWriteAndWaitThrowing { try DataCoreArchiveCarryOver.isCarried(in: $0) }
            },
            merge: { [weak self] rows in
                guard let self else { throw LocalStoreWriteError.storeUnavailable }
                let outcome = try await self.performBackgroundWriteAndWaitThrowing {
                    try DataCoreArchiveCarryOver.merge(rows, into: $0)
                }
                if case .carried = outcome {
                    await MainActor.run {
                        NotificationCenter.default.post(name: Self.tabArchiveChanged, object: self)
                        NotificationCenter.default.post(name: Self.tabArchivePreferenceChanged, object: self)
                    }
                }
                return outcome
            })
    }
}

private extension TabArchiveModel {
    var archiveRecord: TabArchiveRecord? {
        guard let storedReason = TabArchiveRecord.Reason(rawValue: reason),
              var record = try? JSONDecoder().decode(TabArchiveRecord.self, from: payload),
              record.isValid else { return nil }
        record.reason = storedReason
        return record
    }
}
