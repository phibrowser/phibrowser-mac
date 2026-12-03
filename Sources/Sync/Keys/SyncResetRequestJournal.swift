// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// Durable record of a reset request this Mac made while it is not set up for sync (docs/sync.md,
/// "Starting over from a Mac that is not set up for sync"). Written before the request is sent,
/// so a lost response or a restart still finds the operation; while it exists the setup window
/// lands on the waiting page and Settings → Sync shows **Start over pending**.
///
/// `executeAfter` and `joinRequestId` are nil until the server has answered the request: the
/// waiting page and the Settings row show the date from here without a network call, and an
/// approval opens the join request named here.
struct SyncResetRequestJournal: Codable, Equatable {
    static let currentVersion = 1

    let v: Int
    let operationId: UUID
    /// The device key the request was made under. Cancel and execute send it; the server
    /// refuses them from any other key.
    let deviceKeyID: String
    let createdAtMs: Int64
    var executeAfterMs: Int64?
    var joinRequestId: String?

    init(operationId: UUID, deviceKeyID: String, createdAt: Date,
         executeAfter: Date? = nil, joinRequestId: String? = nil) {
        self.v = Self.currentVersion
        self.operationId = operationId
        self.deviceKeyID = deviceKeyID
        self.createdAtMs = Self.milliseconds(createdAt)
        self.executeAfterMs = executeAfter.map(Self.milliseconds)
        self.joinRequestId = joinRequestId
    }

    var createdAt: Date { Date(timeIntervalSince1970: TimeInterval(createdAtMs) / 1000) }
    var executeAfter: Date? { executeAfterMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }

    /// The same request with the server's answer recorded.
    func confirmed(executeAfter: Date, joinRequestId: String) -> SyncResetRequestJournal {
        var copy = self
        copy.executeAfterMs = Self.milliseconds(executeAfter)
        copy.joinRequestId = joinRequestId
        return copy
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

enum SyncResetRequestJournalError: Error { case writeFailed }

/// Reads, writes and clears the journal through two closures over the account defaults key
/// `sync.resetRequest`, the shape `SyncPairingLocalResetMarkerStore` uses, so the store stays
/// testable without an account. It lives in the same account defaults as `sync.pairingEnrollment`.
///
/// Cleared when the server answers a terminal status (approved, denied, blocked, expired,
/// cancelled, executed, gone) or refuses an operation that was never sent before, and only
/// while it still holds the operation the answer is about (`clear(operation:)`). Kept on
/// transport errors and on sign-out: the request lives on the server regardless. An account
/// switch needs no clearing: another account never reads this account's defaults.
///
/// Every exchange with the server that reads or changes the journal takes a turn at
/// `exchanges` first, so the setup windows and Settings → Sync handle the answers in the order
/// the questions were asked.
struct SyncResetRequestJournalStore {
    static let defaultsKey = "sync.resetRequest"

    private let readData: () -> Data?
    private let writeData: (Data?) -> Bool
    /// One per store, shared by its copies: the account's turn-taking for reset request exchanges.
    let exchanges = SyncResetRequestExchangeGate()

    /// `writeData(nil)` removes the key. Both closures report persistence the way
    /// `AccountUserDefaults.set(_:forKey:)` does.
    init(readData: @escaping () -> Data?, writeData: @escaping (Data?) -> Bool) {
        self.readData = readData
        self.writeData = writeData
    }

    /// The journal, or nil when there is none, it cannot be decoded or it has an unknown version.
    func load() -> SyncResetRequestJournal? {
        guard let data = readData(),
              let journal = try? JSONDecoder().decode(SyncResetRequestJournal.self, from: data),
              journal.v == SyncResetRequestJournal.currentVersion else { return nil }
        return journal
    }

    func save(_ journal: SyncResetRequestJournal) throws {
        guard writeData(try JSONEncoder().encode(journal)) else {
            throw SyncResetRequestJournalError.writeFailed
        }
    }

    /// Writes `journal` unless the store holds another operation. For a `PUT` answered `pending`
    /// after its window closed: the request is on the server and needs its journal to be seen
    /// and cancelled, even if the journal was dropped meanwhile (through another store for the
    /// same account, after a sign-out and sign-in). Returns false when another operation is
    /// journaled or the write failed.
    @discardableResult
    func restore(_ journal: SyncResetRequestJournal) -> Bool {
        if let current = load(), current.operationId != journal.operationId { return false }
        return (try? save(journal)) != nil
    }

    /// Removes the journal only while it still holds `operation`: an answer about one request
    /// never clears another. Returns false when the removal could not be persisted.
    @discardableResult
    func clear(operation: UUID) -> Bool {
        guard let journal = load(), journal.operationId == operation else { return true }
        return writeData(nil)
    }

    /// Removes the journal whatever it holds. Idempotent. Returns false when the removal could not
    /// be persisted.
    @discardableResult
    func clear() -> Bool {
        guard readData() != nil else { return true }
        return writeData(nil)
    }
}

/// Turn-taking for the exchanges about one account's reset request: the status read, the
/// request, the cancel and the execute, each with the journal change its answer causes. A setup
/// window's exchange keeps running after the window closes; without turns the next window (or
/// Settings → Sync) would read the journal and ask the server while that answer is still on its
/// way, and the two answers could be handled in either order. With turns the next exchange starts
/// only after the earlier one has changed the journal, so it sees what that one left.
///
/// A turn is held for one exchange (bounded by the request timeout), never across the fresh
/// sign-in or any other wait for the user.
@MainActor
final class SyncResetRequestExchangeGate {
    /// One exchange's turn. `end()` passes the turn on; calling it again does nothing.
    @MainActor
    final class Turn {
        private var gate: SyncResetRequestExchangeGate?
        fileprivate init(gate: SyncResetRequestExchangeGate) { self.gate = gate }
        func end() {
            gate?.pass()
            gate = nil
        }
    }

    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    nonisolated init() {}

    /// Waits for the exchanges that asked earlier, in order, then returns this one's turn.
    func begin() async -> Turn {
        if taken {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            taken = true
        }
        return Turn(gate: self)
    }

    private func pass() {
        if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() }
    }
}
