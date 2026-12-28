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
        let targetGUID: String
        /// False for a Pin that the account held already.
        let shouldInsert: Bool
    }

    struct Rule: Decodable, Equatable {
        let targetID: String
    }

    struct Mappings: Decodable, Equatable {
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
}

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
        /// Nothing of the guest reached the account: what is at the ordinary
        /// place is still to be moved.
        case notMoved
        case later(String)
    }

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
        case .targetImported where FileManager.default.fileExists(atPath: staged.path):
            return .deferredCleanup(targetUserID: target)
        case .prepared, .targetImported:
            return .requiresTargetRecovery(targetUserID: target)
        }
    }

    /// Ends the journal in the store of the account that it names. Whether
    /// the guest's rows are in the account is read from the account, because
    /// the earlier version wrote the phase after the rows: a journal that says
    /// `prepared` can follow a complete import. The import was one
    /// transaction, so one of its rows proves all of them.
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
            let planned = journal.plannedIDs
            let isMoved = planned.isEmpty
                ? journal.phase != .prepared
                : try await !planned.isDisjoint(with: Self.rows(in: session))
            note("[GuestTransfer] journal of an earlier version: phase \(journal.phase.rawValue), "
                + "\(planned.count) planned rows, in the account: \(isMoved), staged: \(isStaged)")

            guard isMoved else {
                if isStaged {
                    // Both: the guest at the ordinary place moves first, and
                    // the staged one after its directory is free.
                    guard !guestExists else { return .notMoved }
                    try files.moveItem(at: staged, to: guestDirectory)
                }
                try files.removeItem(at: fileURL)
                return .notMoved
            }
            // The directory is the imported one unless that one was staged.
            let isLaterGuest = guestExists && (isStaged || journal.phase == .sourceDirectoryStaged)
            if guestExists, !isLaterGuest {
                try await moveFiles(guestDirectory)
                try await closeGuest()
                try files.moveItem(at: guestDirectory, to: staged)
            } else if isStaged {
                try await moveFiles(staged)
            }
            if files.fileExists(atPath: staged.path) { try files.removeItem(at: staged) }
            try files.removeItem(at: fileURL)
            return .finished(guestLeft: isLaterGuest)
        } catch {
            note("[GuestTransfer] the journal of an earlier version stays: \(error)")
            return .later("\(error)")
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
