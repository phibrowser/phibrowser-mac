// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

// The move of a guest's data into the account at a sign-in from Guest Mode
// (docs/phi-data-core.md, "The guest's data at a sign-in"). The core moves
// the rows (`TransferGuest`, ABI 1.73); this file holds what the app adds: its
// record of the sign-in, the order of the works, what each answer means, and
// the removal of the guest's directory. It imports nothing of the app, so the
// hostless tests run it against the real core.

/// The app's one durable fact about a sign-in from Guest Mode: which account
/// it was for, and the ID of the transfer.
struct DataCoreGuestTransferRecord: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// The core was not asked yet: nothing of the guest is in the account.
        case owed
        /// The core was, or is about to be, asked: only the account's store
        /// says whether the data moved.
        case sent
        /// Guest Mode opened the guest's store again before a `sent` transfer
        /// could be settled. The guest's data is the guest's own from then
        /// on: nothing moves, ends or is deleted on the strength of this
        /// record. Only a new sign-in from Guest Mode asks again.
        case reopened
    }

    var format = 1
    var transfer: UUID
    var accountID: String
    var phase: Phase
}

/// The file of the record, `<data directory>/guestTransfer/pending.json`:
/// outside the guest's directory, which the transfer deletes, and outside the
/// account's, because Guest Mode reads it too.
struct DataCoreGuestTransferRecords: Sendable {
    let fileURL: URL

    init(dataDirectory: URL) {
        fileURL = dataDirectory.appendingPathComponent("guestTransfer", isDirectory: true)
            .appendingPathComponent("pending.json")
    }

    /// Nil without a record, and for one that cannot be read: nothing is owed
    /// then. The core still knows a guest that it moved, so the next sign-in
    /// moves nothing twice.
    func read() -> DataCoreGuestTransferRecord? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(DataCoreGuestTransferRecord.self, from: data)
    }

    /// Whether a transfer has to be settled before Guest Mode opens the
    /// guest's store. Changes nothing.
    var holdsGuest: Bool { read()?.phase == .sent }

    func write(_ record: DataCoreGuestTransferRecord) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: fileURL, options: .atomic)
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    /// The sign-in from Guest Mode to `accountID` begins. A transfer to the
    /// same account that was begun before goes on under its ID, unless the
    /// guest opened again since; one that was owed to another account ends
    /// here, because the guest signs in to this account now.
    func remember(accountID: String) throws {
        if let record = read(), record.accountID == accountID, record.phase != .reopened { return }
        try write(DataCoreGuestTransferRecord(transfer: UUID(), accountID: accountID, phase: .owed))
    }

    /// Guest Mode begins again: a transfer that the core was never asked for
    /// is given up, since the guest goes on using its data and its next
    /// sign-in decides anew. So is a record that is no record, which would
    /// keep the user from a backup for good (`DataCoreResumableWork`). Returns
    /// the record that has to be settled with the account's store first.
    func guestReturns() -> DataCoreGuestTransferRecord? {
        guard let record = read() else {
            if (try? Data(contentsOf: fileURL)) != nil { try? remove() }
            return nil
        }
        switch record.phase {
        case .sent: return record
        case .reopened: return nil
        case .owed:
            try? remove()
            return nil
        }
    }
}

extension Error {
    /// The error for the log. A generated message prints as its type name
    /// alone in a release build, so the core's code is named here.
    var guestTransferReason: String {
        if case .failed(let failure)? = self as? AccountSessionError {
            return "the core failed: \(failure.code)"
        }
        return "\(self)"
    }
}

/// Where the guest's rows are in the account, for the app's own references.
struct DataCoreGuestMappings: Equatable, Sendable {
    /// A Pin of the account that a guest's Pin became, one for each owner.
    struct Pin: Equatable, Sendable {
        let id: String
        let owner: PinOwner
        /// The members of the account's split in pane order; empty for a Pin
        /// alone.
        let panes: [String]

        /// The other pane of a split of two, as `PinRecord.splitPartnerId`.
        var splitPartnerId: String? { panes.count == 2 ? panes.first { $0 != id } : nil }
        /// Every pane of a wider split, as `PinRecord.splitPaneIds`.
        var splitPaneIds: [String] { panes.count > 2 ? panes : [] }
    }

    var profileIDs: [String: String] = [:]
    var spaceIDs: [String: String] = [:]
    /// Bookmarks, folders and the roots of Spaces.
    var bookmarkIDs: [String: String] = [:]
    var pins: [String: [Pin]] = [:]

    /// Nothing moved: every reference stays as it is.
    static let empty = DataCoreGuestMappings()
}

extension DataCoreGuestMappings {
    init(_ mappings: [Phi_Host_V1_GuestTransferMapping], owners: DataCorePinOwners) {
        for mapping in mappings {
            switch mapping.kind {
            case .profile(let ids)?: profileIDs[ids.from] = ids.to
            case .space(let ids)?: spaceIDs[ids.from] = ids.to
            case .bookmark(let ids)?: bookmarkIDs[ids.from] = ids.to
            case .pin(let pin)?:
                pins[pin.from, default: []].append(
                    Pin(id: pin.to, owner: owners.owner(pin.owner), panes: pin.panes))
            case nil: break
            }
        }
    }

    /// Whether the account has the guest's Pin or bookmark `id`.
    func has(_ id: String) -> Bool { pins[id]?.isEmpty == false || bookmarkIDs[id] != nil }

    /// Whether the account has the guest's row `id` under another ID.
    func moves(_ id: String) -> Bool {
        if let targets = pins[id] { return targets.contains { $0.id != id } }
        return bookmarkIDs[id].map { $0 != id } ?? false
    }

    enum Target: Equatable {
        case bookmark(String)
        case pin(Pin)
        /// The Pin has several owners and none of them shows at the place.
        case ambiguous
        case none
    }

    /// What the guest's row `id` is for a tab at `place` (in the account's
    /// IDs). All owners of a mapping are of the account's one Pin scope, so at
    /// most one of the place's three possible owners is among them.
    func target(of id: String, at place: PinPlace) -> Target {
        guard let targets = pins[id], !targets.isEmpty else {
            return bookmarkIDs[id].map(Target.bookmark) ?? .none
        }
        let owners = [PinnedTabScope.space, .profile, .app].map { PinOwner.of(place, scope: $0) }
        if let pin = targets.first(where: { owners.contains($0.owner) }) ?? (targets.count == 1 ? targets[0] : nil) {
            return .pin(pin)
        }
        return .ambiguous
    }
}

/// Why a guest's data was not moved and will not be by another attempt: it
/// stays in the guest's store.
enum DataCoreGuestKept: Equatable, Sendable {
    case unreadable
    /// A newer build wrote the guest's store.
    case newer
    case tooLarge
    /// The guest was used after its data moved; what is new stays with it.
    case changedAfterTransfer
    /// The account's store refused a part of it.
    case rejected
    /// The guest's legacy data cannot be imported.
    case importRefused
    /// The app asked wrongly.
    case defect(String)
}

/// What an answer of `transferGuest` means for the app.
enum DataCoreGuestAnswer: Equatable {
    /// The data is in the account, or there was none: go on with this report.
    case goOn(Phi_Host_V1_GuestTransferReport)
    /// Nothing was written, and a later attempt can succeed.
    case later(String)
    /// The guest was finished before: delete its directory.
    case retired
    /// There is no store, or it was not closed properly: opening the guest
    /// once cures both.
    case openGuestOnce
    case keep(DataCoreGuestKept)

    static func of(_ answer: Phi_Host_V1_GuestTransferred) -> DataCoreGuestAnswer {
        switch answer.outcome {
        case .committed, .alreadyTransferred, .nothingToTransfer: return .goOn(answer.report)
        case .refused: return of(answer.refusal)
        case .unspecified, .UNRECOGNIZED: return .keep(.defect("outcome \(answer.outcome)"))
        }
    }

    static func of(_ refusal: Phi_Host_V1_GuestTransferRefusal) -> DataCoreGuestAnswer {
        switch refusal {
        case .guestBusy, .targetNotReady, .targetScopeChangePending: return .later("\(refusal)")
        case .guestRetired: return .retired
        case .guestUnreadable: return .openGuestOnce
        case .guestNewer: return .keep(.newer)
        case .tooLarge: return .keep(.tooLarge)
        case .sourceChangedAfterTransfer: return .keep(.changedAfterTransfer)
        case .targetIsGuest, .guestIsTarget, .migrationSession, .unspecified, .UNRECOGNIZED:
            return .keep(.defect("\(refusal)"))
        }
    }

    /// A work that gave no answer. Only a refusal by the account's own rules
    /// repeats itself; everything else (a store that was disturbed, a mount
    /// that ended, a commit whose outcome is unknown) is asked again, under
    /// the same ID.
    static func of(_ error: Error) -> DataCoreGuestAnswer {
        if case .failed(let failure)? = error as? AccountSessionError, failure.code == .guestTransferRejected {
            return .keep(.rejected)
        }
        return .later(error.guestTransferReason)
    }
}

/// The guest's directory, which goes as a whole once its data moved.
enum DataCoreGuestDirectory {
    /// Where a directory whose data moved waits for its deletion.
    static func tombstone(of directory: URL, transfer: UUID) -> URL {
        directory.deletingLastPathComponent().appendingPathComponent(
            tombstonePrefix + transfer.uuidString.lowercased() + ".pending-delete", isDirectory: true)
    }

    private static let tombstonePrefix = ".\(DataCoreMountOwner.guestStorageID).guest-transfer-"

    /// Deletes what an interrupted deletion left.
    static func sweep(beside directory: URL) {
        let users = directory.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? []
        where name.hasPrefix(tombstonePrefix) {
            try? FileManager.default.removeItem(at: users.appendingPathComponent(name, isDirectory: true))
        }
    }
}

/// The move of the guest's data into one account's mounted store.
struct DataCoreGuestTransfer {
    enum Step: Equatable {
        /// This account is owed nothing.
        case nothingOwed
        /// The data is in the account; `finish` ends the transfer.
        case moved(DataCoreGuestMappings)
        case later(String)
        case kept(DataCoreGuestKept)
    }

    enum End: Equatable {
        /// The guest's directory is gone.
        case retired
        /// Nothing to finish: nothing of the guest is known to be in the
        /// account.
        case nothingMoved
        case later(String)
        case kept(DataCoreGuestKept)
    }

    let accountID: String
    let guestDirectory: URL
    let records: DataCoreGuestTransferRecords
    let journals: DataCoreLegacyGuestJournals
    let owners: DataCorePinOwners
    /// Closes what the app itself holds open in the guest's directory.
    var closeGuest: () async throws -> Void = {}
    /// Moves the app's own files of the guest, from the given directory.
    var moveFiles: (URL) async throws -> Void = { _ in }
    var onImportReport: (DataCoreImportReport) -> Void = { _ in }
    var note: (String) -> Void = { _ in }

    /// Moves the guest's rows, or finds that they moved before. The guest's
    /// mount is closed; `session` is the account's, with its first rows.
    func move(into session: AccountSession, folderTitle: String) async -> Step {
        switch await journals.settle(in: session, accountID: accountID, guestDirectory: guestDirectory,
                                     closeGuest: closeGuest, moveFiles: moveFiles, note: note) {
        case .none: break
        case .later(let reason): return .later(reason)
        case .unproven(let reason):
            // The guest can be the one that the earlier version moved, so
            // this sign-in owes nothing. The journal asks again.
            if records.read()?.phase == .owed { try? records.remove() }
            return .later(reason)
        case .finished(let guestLeft):
            // The earlier version moved this guest. A directory beside the
            // one that it staged is a newer guest's.
            if !guestLeft { try? records.remove() }
        case .notMoved:
            // The earlier version recorded this account as the target of the
            // guest at the ordinary place.
            do { try records.remember(accountID: accountID) } catch { return .later(error.guestTransferReason) }
        }
        guard var record = records.read(), record.accountID == accountID else { return .nothingOwed }
        do {
            if record.phase == .reopened {
                let report = try? await session.guestTransferStatus(transfer: record.transfer)
                note("[GuestTransfer] the guest opened again; in the account: \(report.map(Self.summary) ?? "nothing")")
                try records.remove()
                return .nothingOwed
            }
            if record.phase == .sent {
                if try removalWasInterrupted(record) { return .nothingOwed }
                if let report = try await session.guestTransferStatus(transfer: record.transfer) {
                    return .moved(try await mappings(of: report, in: session))
                }
            }
            if let reason = try await profilesAreMissing(in: session) { return .later(reason) }
            if let refused = importLegacyData() { return refused }
            var openedOnce = false
            while true {
                let request = try DataCoreAdmission.request(owner: .guest, accountDirectory: guestDirectory)
                // Before the request leaves: from here on only the account's
                // store says whether the data moved.
                record.phase = .sent
                try records.write(record)
                let answer: DataCoreGuestAnswer
                var isRefused = false
                do {
                    let transferred = try await session.transferGuest(
                        transfer: record.transfer, from: AccountSession.guestStore(request), folderTitle: folderTitle)
                    isRefused = transferred.outcome == .refused
                    answer = .of(transferred)
                } catch {
                    answer = .of(error)
                }
                if case .later = answer, isRefused {
                    // Nothing of the guest moved.
                    record.phase = .owed
                    try records.write(record)
                }
                switch answer {
                case .goOn(let report):
                    note("[GuestTransfer] the core answered: \(Self.summary(report))")
                    if let recorded = UUID(report.transfer), recorded != record.transfer {
                        record.transfer = recorded
                        try records.write(record)
                    }
                    return .moved(try await mappings(of: report, in: session))
                case .later(let reason):
                    return .later(reason)
                case .retired:
                    try await moveFiles(guestDirectory)
                    try await removeGuest(record)
                    return .nothingOwed
                case .openGuestOnce where !openedOnce:
                    openedOnce = true
                    guard await openGuestOnce(request) else { return keep(.unreadable) }
                case .openGuestOnce:
                    return keep(.unreadable)
                case .keep(let reason):
                    return keep(reason)
                }
            }
        } catch {
            return .later(error.guestTransferReason)
        }
    }

    /// Why the account's store does not follow the device's Profiles yet, or
    /// nil when it does. The core leaves out the guest's rows of a Profile
    /// that the store holds as gone, and the end then deletes them with the
    /// guest, so nothing moves on an old list.
    private func profilesAreMissing(in session: AccountSession) async throws -> String? {
        for _ in 0..<Self.profileAttempts {
            let followed = try await session.followNativeProfiles()
            switch followed.outcome {
            case .changed, .unchanged:
                return nil
            case .held where followed.hold == .sync:
                // A round is under way. It ends soon.
                try await Task.sleep(for: .milliseconds(500))
            default:
                return "the device's Profiles: \(followed.outcome), \(followed.hold)"
            }
        }
        return "the device's Profiles: a round of sync is under way"
    }

    private static let profileAttempts = 10

    /// Ends a transfer whose rows are in the account, once the app rebound
    /// its own references: the core's finish, then the app's files, then the
    /// guest's directory. Safe to repeat from any point. The finish discards
    /// the mappings for good, so a caller that has windows of the guest calls
    /// it only after `move` answered `moved` and they follow its mappings.
    func finish(in session: AccountSession) async -> End {
        guard var record = records.read(), record.accountID == accountID, record.phase == .sent else {
            return .nothingMoved
        }
        do {
            let finished = try await session.finishGuestTransfer(transfer: record.transfer)
            switch finished.outcome {
            case .retired:
                try await moveFiles(guestDirectory)
                try await removeGuest(record)
                return .retired
            case .sourceChanged:
                let report = try await session.guestTransferStatus(transfer: record.transfer)
                if report?.moved == false {
                    // Nothing had moved, so what the guest holds now moves
                    // under a new ID.
                    record.transfer = UUID()
                    record.phase = .owed
                    try records.write(record)
                    return .later("the guest was used after an empty transfer")
                }
                return kept(.changedAfterTransfer)
            case .unknown:
                record.phase = .owed
                try records.write(record)
                return .later("the account has no record of the transfer")
            case .refused, .unspecified, .UNRECOGNIZED:
                return .later("finish: \(finished.refusal)")
            }
        } catch {
            return .later(error.guestTransferReason)
        }
    }

    /// Settles a transfer that the core was asked for before Guest Mode opens
    /// the guest's store again: data that is in the account does not show in
    /// Guest Mode a second time. `account` is the account's store, or nil when
    /// it cannot be opened. A transfer that cannot be settled now is given up
    /// durably (`reopened`), because the guest's data is the guest's own from
    /// here on. Answers whether Guest Mode may open.
    func settleBeforeGuest(account session: AccountSession?) async -> Bool {
        guard let record = records.guestReturns() else { return true }
        do {
            if try removalWasInterrupted(record) { return true }
            if let session {
                if try await session.guestTransferStatus(transfer: record.transfer) == nil {
                    try records.remove()
                    return true
                }
                let end = await finish(in: session)
                note("[GuestTransfer] settled before Guest Mode: \(end)")
                guard case .later = end else { return true }
            }
        } catch {
            note("[GuestTransfer] not settled: \(error.guestTransferReason)")
        }
        if await guestIsRetired() {
            // Its store never opens again, so its directory is due whatever
            // the account's store would say.
            do {
                try await moveFiles(guestDirectory)
                try await removeGuest(record)
                return true
            } catch {
                note("[GuestTransfer] the retired guest's directory stays: \(error.guestTransferReason)")
                return false
            }
        }
        do {
            try records.write(DataCoreGuestTransferRecord(transfer: record.transfer, accountID: record.accountID,
                                                          phase: .reopened))
            return true
        } catch {
            note("[GuestTransfer] the record could not be written: \(error.guestTransferReason)")
            return (try? records.remove()) != nil
        }
    }

    /// Whether the end of `record`'s transfer was interrupted after the
    /// guest's directory went aside, which is completed then: what is at the
    /// directory's place now is a newer guest's.
    private func removalWasInterrupted(_ record: DataCoreGuestTransferRecord) throws -> Bool {
        let aside = DataCoreGuestDirectory.tombstone(of: guestDirectory, transfer: record.transfer)
        guard FileManager.default.fileExists(atPath: aside.path) else { return false }
        try records.remove()
        DataCoreGuestDirectory.sweep(beside: guestDirectory)
        return true
    }

    private func mappings(of report: Phi_Host_V1_GuestTransferReport,
                          in session: AccountSession) async throws -> DataCoreGuestMappings {
        guard !report.finished else { return .empty }
        guard let rows = try await session.allGuestTransferMappings(transfer: report.transfer) else {
            throw MappingsUnread()
        }
        return DataCoreGuestMappings(rows, owners: owners)
    }

    /// The core names no mappings of a transfer that it calls unfinished. An
    /// empty list instead would let the finish discard them.
    private struct MappingsUnread: Error {}

    /// Imports the guest's legacy data as its core store, as Guest Mode does
    /// at its start; nil when the store is there to move.
    private func importLegacyData() -> Step? {
        do {
            _ = try DataCoreAdmission.request(owner: .guest, accountDirectory: guestDirectory)
            return nil
        } catch DataCoreAdmission.Refusal.legacyData {
            let outcome = DataCoreMigrationDriver(
                accountDirectory: guestDirectory, backend: DataCoreMountOwner.guest.backend,
                storageID: DataCoreMountOwner.guest.storageID, appBuild: DataCoreMigrationDriver.buildIdentity,
                note: note, onReport: onImportReport).run()
            if outcome == .activated { return nil }
            return outcome.isHopeless ? keep(.importRefused) : .later("import: \(outcome.tag)")
        } catch {
            return .later(error.guestTransferReason)
        }
    }

    private func openGuestOnce(_ request: Phi_Host_V1_OpenRequest) async -> Bool {
        guard let guest = try? await AccountSession.open(request) else { return false }
        return (try? await guest.close()) != nil
    }

    private func guestIsRetired() async -> Bool {
        guard let request = try? DataCoreAdmission.request(owner: .guest, accountDirectory: guestDirectory) else {
            return false
        }
        do {
            _ = try await AccountSession.open(request).close()
            return false
        } catch AccountSessionError.unavailable(let unavailable) {
            return unavailable.store.code == .guestRetired
        } catch {
            return false
        }
    }

    /// The directory goes aside in one step before the record goes, so that a
    /// newer guest's directory at its place is never taken for it.
    private func removeGuest(_ record: DataCoreGuestTransferRecord) async throws {
        try await closeGuest()
        if FileManager.default.fileExists(atPath: guestDirectory.path) {
            try FileManager.default.moveItem(
                at: guestDirectory, to: DataCoreGuestDirectory.tombstone(of: guestDirectory, transfer: record.transfer))
        }
        try records.remove()
        DataCoreGuestDirectory.sweep(beside: guestDirectory)
    }

    private func keep(_ reason: DataCoreGuestKept) -> Step {
        try? records.remove()
        return .kept(reason)
    }

    private func kept(_ reason: DataCoreGuestKept) -> End {
        try? records.remove()
        return .kept(reason)
    }

    /// Counts only.
    static func summary(_ report: Phi_Host_V1_GuestTransferReport) -> String {
        "moved \(report.moved), finished \(report.finished), "
            + report.counts.map { "\($0.kind)/\($0.fate) \($0.rows)" }.joined(separator: ", ")
    }
}

private extension UUID {
    init?(_ bytes: Data) {
        guard bytes.count == 16 else { return nil }
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
