// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The journal of a guest import that an earlier version of Phi, whose store
/// was not the core, left unfinished (`guestDataMigration/pending.json`), as
/// far as its end needs it. This version writes none
/// (docs/phi-data-core.md, "An unfinished guest import of an earlier version").
struct DataCoreLegacyGuestJournal: Decodable, Equatable {
    /// In the order in which the earlier version wrote them. It wrote each
    /// after the step that it names, so a step can be done without its phase.
    enum Phase: String, Decodable {
        case prepared, targetImported, sourceDirectoryStaged
    }

    struct Pin: Decodable, Equatable {
        let sourceGUID: String
        let targetGUID: String
        /// False for a Pin that the account held already.
        let shouldInsert: Bool
    }

    struct Rule: Decodable, Equatable {
        let sourceID: String
        let targetID: String
    }

    struct Mappings: Decodable, Equatable {
        let spaceIDs: [String: String]
        let bookmarkGUIDs: [String: String]
        let pinnedTargets: [Pin]
        let urlRuleTargets: [Rule]
        let defaultImportFolderGUID: String?
        let insertedSpaceIDs: [String]
    }

    let operationID: UUID
    let sourceUserID: String
    let targetUserID: String
    let mappings: Mappings
    let phase: Phase

    /// The IDs that the import gave the account's new rows. The default
    /// Space's is left out: every account has that Space.
    var plannedIDs: Set<String> {
        Set(mappings.bookmarkGUIDs.values)
            .union(mappings.pinnedTargets.filter(\.shouldInsert).map(\.targetGUID))
            .union(mappings.urlRuleTargets.map(\.targetID))
            .union(mappings.defaultImportFolderGUID.map { [$0] } ?? [])
            .union(mappings.insertedSpaceIDs)
            .subtracting([LocalStore.defaultSpaceId])
    }

    /// The IDs of the guest's rows that the import read.
    var sourceIDs: Set<String> {
        Set(mappings.bookmarkGUIDs.keys)
            .union(mappings.pinnedTargets.map(\.sourceGUID))
            .union(mappings.urlRuleTargets.map(\.sourceID))
            .union(mappings.spaceIDs.keys)
            .subtracting([LocalStore.defaultSpaceId])
    }
}

/// An import of a backup leaves the journal and the staged directories out by
/// their names (`DataCoreResumableWork`).
struct DataCoreLegacyGuestJournals {
    /// Whether Guest Mode may open the guest's directory while a journal is
    /// pending. Once an import began, the original directory is terminal; a
    /// staged copy proves that a directory at the ordinary place is a later
    /// guest's.
    enum GuestAccess: Equatable {
        case unrestricted
        case deferredCleanup(targetUserID: String)
        case requiresTargetRecovery(targetUserID: String?)
    }

    enum Settlement: Equatable {
        case none
        /// The guest's data is in the account, and the directory that held it
        /// is gone. `guestLeft`: a later guest's directory stays.
        case finished(guestLeft: Bool)
        /// Nothing of the guest reached the account, and that guest is the one
        /// at the ordinary place: it is still to be moved.
        case notMoved
        case later(String)
        /// The guest's data is in the account, and the legacy store in the
        /// guest's directory could not be read to tell whether it is that
        /// guest's. The journal stays, and the next launch looks again.
        case unproven(String)
    }

    /// Why `holdsSource` has no answer.
    private struct Unproven: Error { let reason: String }

    let fileURL: URL

    init(dataDirectory: URL) {
        fileURL = dataDirectory.appendingPathComponent("guestDataMigration", isDirectory: true)
            .appendingPathComponent("pending.json")
    }

    /// Nil without a journal; throws for one that cannot be read, which can
    /// name a directory that is already staged.
    func read() throws -> DataCoreLegacyGuestJournal? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try JSONDecoder().decode(DataCoreLegacyGuestJournal.self, from: Data(contentsOf: fileURL))
    }

    static func stagedDirectory(of guestDirectory: URL, operationID: UUID) -> URL {
        guestDirectory.deletingLastPathComponent().appendingPathComponent(
            ".\(DataCoreMountOwner.guestStorageID).guest-migration-\(operationID.uuidString.lowercased()).pending-delete",
            isDirectory: true)
    }

    func guestAccess(guestDirectory: URL) throws -> GuestAccess {
        guard let journal = try read() else { return .unrestricted }
        let target = journal.targetUserID.isEmpty ? nil : journal.targetUserID
        guard journal.sourceUserID == DataCoreMountOwner.guestStorageID, let target else {
            return .requiresTargetRecovery(targetUserID: target)
        }
        let staged = Self.stagedDirectory(of: guestDirectory, operationID: journal.operationID)
        switch journal.phase {
        case .sourceDirectoryStaged:
            return .deferredCleanup(targetUserID: target)
        case .prepared where FileManager.default.fileExists(atPath: staged.path),
             .targetImported where FileManager.default.fileExists(atPath: staged.path):
            return .deferredCleanup(targetUserID: target)
        case .prepared, .targetImported:
            return .requiresTargetRecovery(targetUserID: target)
        }
    }

    /// Ends the journal in the store of the account that it names. A phase
    /// after `prepared` proves that the import completed, whatever the user
    /// deleted since. The earlier version wrote that phase after the rows, so
    /// `prepared` can follow a complete import too: the account's rows say it
    /// then, and one is enough because the import was one transaction.
    ///
    /// The staged directory is the imported guest's by its name. The one at
    /// the ordinary place is that guest's only when it holds a row that the
    /// import read (`holdsSource`). One that holds none stays as a current
    /// guest's. When its store cannot be read, nobody knows, and nothing
    /// moves or goes. The journal says that the
    /// directory is staged before it is deleted, and goes last, so a quit at
    /// any point leaves the proof that the next step needs.
    func settle(in session: AccountSession, accountID: String, guestDirectory: URL,
                closeGuest: () async throws -> Void, moveFiles: (URL) async throws -> Void,
                note: (String) -> Void) async -> Settlement {
        do {
            guard let journal = try read() else { return .none }
            guard journal.targetUserID == accountID, journal.sourceUserID == DataCoreMountOwner.guestStorageID else {
                // The guest's data can be in the other account already. A
                // staged directory proves that what is at the ordinary place
                // is a later guest's, which this account may take.
                if case .deferredCleanup = try guestAccess(guestDirectory: guestDirectory) { return .none }
                return .later("an unfinished import into another account")
            }
            let files = FileManager.default
            let staged = Self.stagedDirectory(of: guestDirectory, operationID: journal.operationID)
            let isStaged = files.fileExists(atPath: staged.path)
            let guestExists = files.fileExists(atPath: guestDirectory.path)
            let isMoved = if journal.phase == .prepared {
                try await !journal.plannedIDs.isDisjoint(with: Self.rows(in: session))
            } else {
                true
            }
            note("[GuestTransfer] journal of an earlier version: phase \(journal.phase.rawValue), "
                + "in the account: \(isMoved), staged: \(isStaged), a guest: \(guestExists)")

            guard isMoved else {
                if isStaged {
                    // The guest at the ordinary place is another one, which
                    // moves by a sign-in of its own; the staged one follows
                    // when its place is free.
                    guard !guestExists else { return .none }
                    try files.moveItem(at: staged, to: guestDirectory)
                }
                try files.removeItem(at: fileURL)
                return .notMoved
            }
            if journal.phase == .prepared { try write(.targetImported) }
            var guestLeft = guestExists
            if isStaged {
                try await moveFiles(staged)
            } else if guestExists, journal.phase != .sourceDirectoryStaged,
                      try Self.holdsSource(of: journal, guestDirectory) {
                try await moveFiles(guestDirectory)
                try await closeGuest()
                try files.moveItem(at: guestDirectory, to: staged)
                guestLeft = false
            }
            if files.fileExists(atPath: staged.path) {
                try write(.sourceDirectoryStaged)
                try files.removeItem(at: staged)
            }
            try files.removeItem(at: fileURL)
            return .finished(guestLeft: guestLeft)
        } catch let error as Unproven {
            note("[GuestTransfer] the guest's legacy store could not be read, "
                + "the journal of an earlier version stays: \(error.reason)")
            return .unproven(error.reason)
        } catch {
            note("[GuestTransfer] the journal of an earlier version stays: \(error)")
            return .later("\(error)")
        }
    }

    /// Writes the phase and keeps every other field of the journal.
    private func write(_ phase: DataCoreLegacyGuestJournal.Phase) throws {
        guard var journal = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        journal["phase"] = phase.rawValue
        try JSONSerialization.data(withJSONObject: journal).write(to: fileURL, options: .atomic)
    }

    /// Whether the legacy store in `directory` holds a row that the import
    /// read. It is read from a copy, as the legacy import reads it. Only a
    /// store that was read, or a directory that was listed and has none,
    /// answers no; every failure throws `Unproven`.
    private static func holdsSource(of journal: DataCoreLegacyGuestJournal, _ directory: URL) throws -> Bool {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("guest-proof-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        do {
            // A file that cannot be reached would look absent.
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name == "localDB" {
                _ = try FileManager.default.contentsOfDirectory(
                    atPath: directory.appendingPathComponent(name, isDirectory: true).path)
            }
            guard let store = try DataCoreLegacySource.discover(in: directory).seal(into: copy).storeFile else {
                return false
            }
            let ids = try DataCoreLegacyExport.storeRecords(sealedStore: store).records.compactMap {
                record -> String? in
                switch record.body {
                case .macTab(let row)?: return row.guid
                case .macSpace(let row)?: return row.spaceID
                case .macURLRule(let row)?: return row.id
                default: return nil
                }
            }
            return !journal.sourceIDs.isDisjoint(with: ids)
        } catch {
            throw Unproven(reason: "\(error)")
        }
    }

    private static func rows(in session: AccountSession) async throws -> Set<String> {
        var ids = Set(try await session.refresh(.spaces).spaces.spaces.map(\.id))
        ids.formUnion(try await session.refresh(.bookmarks).bookmarks.bookmarks.map(\.id))
        ids.formUnion(try await session.refresh(.pins).pins.pins.map(\.id))
        ids.formUnion(try await session.refresh(.rules).rules.rules.map(\.id))
        return ids
    }
}
