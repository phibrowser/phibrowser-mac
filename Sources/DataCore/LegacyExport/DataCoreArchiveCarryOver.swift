// Copyright 2026 Phinomenon Inc.
import Foundation
import SwiftData

/// The host's carry-over of the tab archives of an imported legacy store
/// (docs/phi-data-core.md, "The tab archives after an import"). The three
/// entities of store format 15 (`DataCoreLegacyExport.outOfScopeEntities`:
/// archived tabs, the per-Profile Auto Archive setting and the tabs' last-use
/// times) are device-local and never synced, and the core has no place for
/// them: their home is the account's legacy-format shell
/// (`DataCoreAdmission.legacyShellDirectory`), which the Mac host owns and
/// which the History page and the idle-archive scheduler already read.
///
/// Order, relative to the core's import:
///
/// 1. The import activates. Its last step (`DataCoreMigrationDriver.finish`)
///    moves the sealed copy of the legacy store, the copy that the export
///    read, to `core/legacy-archive-source/` before it writes the claim.
/// 2. Once the claim names the import, every bind (the attach of the shell
///    and each mount, `AccountDataCore.resumeArchiveCarryOver`) runs `run`
///    off the main thread until the shell holds the completion mark. The
///    mount and the import never wait for it, and a failure is logged
///    without content and tried again at the next bind.
/// 3. `run` reads the rows of the kept copy. When that copy is gone (an
///    import that an earlier build activated), it takes a byte copy of the
///    retained legacy store into the same directory first, as the import's
///    seal does; the legacy store is never opened, moved or migrated in
///    place. A store older than format 15 has none of these entities.
/// 4. One writer transaction of the shell inserts the rows and the
///    completion mark together, so a crash leaves either nothing or
///    everything with the mark. A row that the shell already holds is the
///    user's: an archive with the same ID and a Profile's setting are kept,
///    and a last-use time only moves later. Once the mark is there nothing
///    is carried again, so an archive that the user restored or deleted
///    afterwards never comes back.
/// 5. The copy is removed after the mark; a crash before the removal leaves
///    it for the next bind, which finds the mark and removes it.
enum DataCoreArchiveCarryOver {
    /// The directory under the account's `core/` that holds the copy of the
    /// legacy store that the carry-over reads.
    static let sourceDirectoryName = "legacy-archive-source"
    /// The key of the completion mark: an activity row of the shell that no
    /// tab's key can equal (a tab's key always holds two unit separators,
    /// `TabArchiveActivity.key`), with an empty Profile ID, which no Profile's
    /// deletion matches, and a last-use time in the distant future, which the
    /// pruning of old activity never reaches.
    static let completionMarkKey = "phi.legacy-tab-archive-carry-over.v1"
    /// The first store format whose models hold the tab archives.
    static let firstFormat = 15

    struct Archive: Equatable, Sendable {
        let id: String
        let profileId: String
        let spaceId: String
        let archivedAt: Date
        let reason: String
        let payload: Data
        let isPending: Bool
    }

    struct Preference: Equatable, Sendable {
        let profileId: String
        let idleMinutes: Int
        let enabledAt: Date?
    }

    struct Activity: Equatable, Sendable {
        let key: String
        let profileId: String
        let lastUsedAt: Date
    }

    /// The rows of a legacy store's three entities, as values.
    struct Rows: Equatable, Sendable {
        var archives: [Archive] = []
        var preferences: [Preference] = []
        var activity: [Activity] = []
        static let empty = Rows()
    }

    /// Row counts only, for the log: never content.
    struct Counts: Equatable, Sendable {
        var archives = 0
        var preferences = 0
        var activity = 0
    }

    enum Outcome: Equatable, Sendable {
        /// The account's claim names no import: there is nothing to carry.
        case notImported
        /// The shell already holds the completion mark.
        case alreadyCarried
        /// This run carried the rows (what it inserted or moved later) and
        /// wrote the mark.
        case carried(Counts)
        /// A step failed; nothing was carried, and the next bind tries again.
        case failed(String)
        /// The run was asked to stop at a step (tests).
        case stopped
    }

    /// The steps after which a test can stop a run, as a crash would.
    enum Step: Equatable, Sendable {
        case sourcePrepared
        case rowsRead
        case merged
    }

    /// The shell's side of a run: whether it holds the mark, and the
    /// transaction that merges the rows with the mark.
    struct Writer {
        let isCarried: () async throws -> Bool
        let merge: (Rows) async throws -> Outcome
    }

    static func sourceDirectory(in accountDirectory: URL) -> URL {
        accountDirectory.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(sourceDirectoryName, isDirectory: true)
    }

    private static func partialDirectory(in accountDirectory: URL) -> URL {
        accountDirectory.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(sourceDirectoryName + ".partial", isDirectory: true)
    }

    /// Keeps the import's sealed copy for the carry-over: moves `sealed` to
    /// the source directory unless that exists. Called by the driver before
    /// it writes the claim; a failure leaves the fallback (a copy of the
    /// retained store) to `run`.
    static func keepSealedCopy(_ sealed: URL, accountDirectory: URL, fileManager: FileManager = .default) {
        let target = sourceDirectory(in: accountDirectory)
        guard fileManager.fileExists(atPath: sealed.path), !fileManager.fileExists(atPath: target.path) else { return }
        try? fileManager.moveItem(at: sealed, to: target)
    }

    /// One run for the account in `accountDirectory` (steps 2 to 5 above).
    static func run(accountDirectory: URL, writer: Writer, fileManager: FileManager = .default,
                    note: (String) -> Void = { _ in },
                    stop: (Step) -> Bool = { _ in false }) async -> Outcome {
        let claim = accountDirectory.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            .appendingPathComponent(DataCoreAdmission.claimFileName)
        guard fileManager.fileExists(atPath: claim.path) else { return .notImported }
        do {
            guard try DataCoreAdmission.importedClaim(claim) else { return .notImported }
        } catch {
            return failed("claim: \(type(of: error))", note)
        }
        do {
            if try await writer.isCarried() {
                removeSource(accountDirectory, fileManager)
                return .alreadyCarried
            }
        } catch {
            return failed("shell: \(type(of: error))", note)
        }
        let store: URL?
        do {
            store = try prepareSource(accountDirectory: accountDirectory, fileManager: fileManager)
        } catch {
            try? fileManager.removeItem(at: partialDirectory(in: accountDirectory))
            return failed("copy: \(type(of: error))", note)
        }
        if stop(.sourcePrepared) { return .stopped }
        let rows: Rows
        do {
            rows = try store.map(readRows) ?? .empty
        } catch {
            // A copy that cannot be read is not read again: the next bind
            // copies the retained legacy store afresh.
            removeSource(accountDirectory, fileManager)
            return failed("read: \(type(of: error))", note)
        }
        if stop(.rowsRead) { return .stopped }
        let outcome: Outcome
        do {
            outcome = try await writer.merge(rows)
        } catch {
            return failed("merge: \(type(of: error))", note)
        }
        if stop(.merged) { return .stopped }
        removeSource(accountDirectory, fileManager)
        if case .carried(let counts) = outcome {
            note("[PhiDataCore] tab archives carried from the legacy store: \(counts.archives) archives, "
                 + "\(counts.preferences) Auto Archive settings, \(counts.activity) last-use times")
        }
        return outcome
    }

    private static func failed(_ reason: String, _ note: (String) -> Void) -> Outcome {
        note("[PhiDataCore] carry-over of the legacy tab archives failed (\(reason)); it is tried again at the next bind")
        return .failed(reason)
    }

    private static func removeSource(_ accountDirectory: URL, _ fileManager: FileManager) {
        try? fileManager.removeItem(at: sourceDirectory(in: accountDirectory))
        try? fileManager.removeItem(at: partialDirectory(in: accountDirectory))
    }

    /// The store file to read: the kept sealed copy, or else a byte copy of
    /// the retained legacy store (its file, sidecars and compatibility
    /// record, copied into a partial directory that is renamed when
    /// complete). Nil when the account has no legacy store or the store is
    /// older than format 15.
    static func prepareSource(accountDirectory: URL, fileManager: FileManager = .default) throws -> URL? {
        let directory = sourceDirectory(in: accountDirectory)
        if !fileManager.fileExists(atPath: directory.path) {
            let legacy = try DataCoreLegacySource.discover(in: accountDirectory, fileManager: fileManager)
            guard legacy.storeFile != nil else { return nil }
            if let format = legacy.recordedFormat, format < firstFormat { return nil }
            let storeOnly = DataCoreLegacySource(storeFile: legacy.storeFile, sidecars: legacy.sidecars,
                                                 compatibilityRecord: legacy.compatibilityRecord,
                                                 syncFiles: [], otherSyncEntries: 0)
            let partial = partialDirectory(in: accountDirectory)
            try? fileManager.removeItem(at: partial)
            _ = try storeOnly.seal(into: partial, fileManager: fileManager)
            try fileManager.moveItem(at: partial, to: directory)
        }
        let record = directory.appendingPathComponent(DataCoreLegacySource.compatibilityRecordName)
        let copy = DataCoreLegacySource(storeFile: nil, sidecars: [],
                                        compatibilityRecord: fileManager.fileExists(atPath: record.path) ? record : nil,
                                        syncFiles: [], otherSyncEntries: 0)
        if let format = copy.recordedFormat, format < firstFormat { return nil }
        let store = directory.appendingPathComponent(DataCoreLegacySource.storeFileName)
        return fileManager.fileExists(atPath: store.path) ? store : nil
    }

    /// Reads the three entities of a copy of a legacy store, opened with the
    /// kept models of format 15 and the store's migration plan (on the copy
    /// only).
    static func readRows(store: URL) throws -> Rows {
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: store))
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return Rows(
            archives: try context.fetch(FetchDescriptor<TabArchiveModel>()).map {
                Archive(id: $0.id, profileId: $0.profileId, spaceId: $0.spaceId, archivedAt: $0.archivedAt,
                        reason: $0.reason, payload: $0.payload, isPending: $0.isPending)
            },
            preferences: try context.fetch(FetchDescriptor<TabArchivePreferenceModel>()).map {
                Preference(profileId: $0.profileId, idleMinutes: $0.idleMinutes, enabledAt: $0.enabledAt)
            },
            activity: try context.fetch(FetchDescriptor<TabArchiveActivityModel>())
                .filter { $0.key != completionMarkKey }
                .map { Activity(key: $0.key, profileId: $0.profileId, lastUsedAt: $0.lastUsedAt) })
    }

    /// Whether the shell's context holds the completion mark.
    static func isCarried(in context: ModelContext) throws -> Bool {
        let key = completionMarkKey
        return try context.fetchCount(FetchDescriptor<TabArchiveActivityModel>(predicate: #Predicate { $0.key == key })) > 0
    }

    /// Merges `rows` into the shell's context with the completion mark; the
    /// caller saves (the shell's writer job, one transaction). The shell's
    /// own rows win: an archive ID or a Profile's setting that it holds is
    /// kept, and a last-use time is the later of the two.
    static func merge(_ rows: Rows, into context: ModelContext) throws -> Outcome {
        if try isCarried(in: context) { return .alreadyCarried }
        var counts = Counts()
        let archiveIds = Set(try context.fetch(FetchDescriptor<TabArchiveModel>()).map(\.id))
        for row in rows.archives where !archiveIds.contains(row.id) {
            context.insert(TabArchiveModel(id: row.id, profileId: row.profileId, spaceId: row.spaceId,
                                           archivedAt: row.archivedAt, reason: row.reason, payload: row.payload,
                                           isPending: row.isPending))
            counts.archives += 1
        }
        let preferenceIds = Set(try context.fetch(FetchDescriptor<TabArchivePreferenceModel>()).map(\.profileId))
        for row in rows.preferences where !preferenceIds.contains(row.profileId) {
            let preference = TabArchivePreferenceModel(profileId: row.profileId)
            preference.idleMinutes = row.idleMinutes
            preference.enabledAt = row.enabledAt
            context.insert(preference)
            counts.preferences += 1
        }
        let activity = Dictionary(try context.fetch(FetchDescriptor<TabArchiveActivityModel>()).map { ($0.key, $0) },
                                  uniquingKeysWith: { first, _ in first })
        for row in rows.activity where row.key != completionMarkKey {
            if let existing = activity[row.key] {
                guard row.lastUsedAt > existing.lastUsedAt else { continue }
                existing.lastUsedAt = row.lastUsedAt
            } else {
                context.insert(TabArchiveActivityModel(key: row.key, profileId: row.profileId,
                                                       lastUsedAt: row.lastUsedAt))
            }
            counts.activity += 1
        }
        context.insert(TabArchiveActivityModel(key: completionMarkKey, profileId: "", lastUsedAt: .distantFuture))
        return .carried(counts)
    }
}
