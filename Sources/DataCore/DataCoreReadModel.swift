// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// One Space of the strip as the core keeps it, shaped for `Space.Content`:
/// the order is the strip's, and the appearance is the snapshot's own.
struct DataCoreSpaceValue: Equatable, Sendable {
    let id: String
    let profile: String
    let name: String
    let colorHex: String
    let iconName: String
    /// The Space's place in the strip, from 0.
    let sortOrder: Int
    /// False when the owning Profile is not available.
    let profileAvailable: Bool
    /// Absent: the Space has no appearance override.
    let appearance: Phi_Host_V1_SpaceAppearance?
}

/// The visible strip of persistent Spaces in the core's order (without
/// hidden and Incognito Spaces) and the Space that holds the default role.
struct DataCoreSpaceStrip: Equatable, Sendable {
    let revision: Int64
    let spaces: [DataCoreSpaceValue]
    /// It can name a Space that the strip does not hold, as before the
    /// account's first rows.
    let defaultSpace: String
}

struct DataCoreProfileValue: Equatable, Sendable {
    let id: String
    let displayName: String?
    /// False while the Profile is being deleted or is absent natively.
    let available: Bool
    /// The store keeps this Profile on this device only (core ABI 1.63,
    /// `ProfileRow.device_only`), as the app's mark asked.
    var deviceOnly = false
    /// The Profile is mapped to a Profile of the account (core ABI 1.71,
    /// `ProfileRow.in_account`): a conversion to an agent Profile takes it
    /// out of the account, after the user's confirmation.
    var inAccount = false
    /// The Profile left the account and the tombstone of its account Profile
    /// is not settled yet (core ABI 1.71, `ProfileRow.leaving_account`).
    var leavingAccount = false
}

struct DataCoreProfileList: Equatable, Sendable {
    let revision: Int64
    /// In the core's local ID order.
    let profiles: [DataCoreProfileValue]
}

/// Whether a read model ended. It is set from any thread, so that a close
/// never waits for the main actor (the invariant of `DataCoreColdStart`).
final class DataCoreEndFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false

    func end() {
        lock.withLock { ended = true }
    }

    var isEnded: Bool {
        lock.withLock { ended }
    }
}

/// The read model of one mount (docs/phi-data-core.md, "The read model"):
/// the last snapshot of each family, refreshed when a change names it and
/// published on the main actor. A family is either not loaded yet (nil) or
/// loaded, which can be empty: "no rows yet" and "not loaded yet" differ. It
/// is created with the mount and ended with it; after its end it publishes
/// nothing. It holds no AppKit and no Chromium object.
@MainActor
final class DataCoreReadModel {
    typealias Family = Phi_Host_V1_Family

    static let families: [Family] = [.profiles, .spaces, .pins, .bookmarks, .rules, .settings]

    let session: AccountSession
    private let endFlag = DataCoreEndFlag()
    private var ended: Bool { endFlag.isEnded }
    private var loadedRevisions: [Family: Int64] = [:]
    private var inFlight: Set<Family> = []
    private var again: Set<Family> = []

    /// The highest view revision that the model read or was told without a
    /// family: the revision that a command is checked against.
    private(set) var revision: Int64
    /// The highest revision that a change of the session named.
    private(set) var announced: Int64

    private(set) var profiles: DataCoreProfileList?
    private(set) var spaces: DataCoreSpaceStrip?
    /// The other four families as the binding's snapshot types; their app
    /// types come with their call sites.
    private(set) var pins: Phi_Host_V1_PinsSnapshot?
    private(set) var bookmarks: Phi_Host_V1_BookmarksSnapshot?
    private(set) var rules: Phi_Host_V1_RulesSnapshot?
    private(set) var settings: Phi_Host_V1_SettingsSnapshot?

    /// Each family that was published, after its value changed.
    let published = PassthroughSubject<Family, Never>()

    init(session: AccountSession) {
        self.session = session
        revision = session.mounted.revision
        announced = session.mounted.revision
    }

    /// Listens to the session's changes and loads every family once.
    func start() {
        start(first: DataCoreFirstData(session: session, feed: DataCoreChangeFeed(session: session),
                                       snapshots: [:]))
    }

    /// Starts from a mount's first data (`DataCoreColdStart`): the families
    /// that were read before are loaded at once, without a new read; the
    /// changes that the feed kept since its subscription are applied after
    /// them, and every later change as it comes; the other families load.
    /// A kept change reads its families again, so a snapshot older than a
    /// change never stays, and `apply` drops a read older than the one held.
    func start(first: DataCoreFirstData) {
        guard !ended else { return }
        for family in Self.families {
            if let snapshot = first.snapshots[family] { apply(snapshot, family) }
        }
        let kept = first.feed.attach { [weak self] families, revision in
            Task { @MainActor [weak self] in self?.changed(families, revision: revision) }
        }
        for change in kept { changed(change.families, revision: change.revision) }
        for family in Self.families where !isLoaded(family) && !inFlight.contains(family) {
            load(family)
        }
    }

    /// The mount ends: nothing is published any more. It can be called from
    /// any thread.
    nonisolated func end() {
        endFlag.end()
    }

    nonisolated var isEnded: Bool { endFlag.isEnded }

    func isLoaded(_ family: Family) -> Bool {
        loadedRevisions[family] != nil
    }

    /// The view revision of the family's value, nil while it is not loaded.
    /// It can be lower than `revision`, which is the highest of every family.
    func loadedRevision(_ family: Family) -> Int64? {
        loadedRevisions[family]
    }

    /// A change of the session: the families that it names are read again.
    /// A change that names none only moves the revision.
    func changed(_ families: Set<Family>, revision: Int64) {
        guard !ended else { return }
        announced = max(announced, revision)
        if families.isEmpty {
            self.revision = max(self.revision, revision)
            return
        }
        for family in Self.families where families.contains(family) { load(family) }
    }

    /// Reads the family; a change that comes while a read runs reads it
    /// again after it.
    private func load(_ family: Family) {
        guard !ended else { return }
        if inFlight.contains(family) {
            again.insert(family)
            return
        }
        inFlight.insert(family)
        Task { @MainActor in
            let snapshot = try? await session.refresh(family)
            inFlight.remove(family)
            if let snapshot { apply(snapshot, family) }
            if again.remove(family) != nil { load(family) }
        }
    }

    /// Reads every loaded family again and waits for the reads.
    func reloadLoaded() async {
        for family in Self.families where isLoaded(family) && !ended {
            if let snapshot = try? await session.refresh(family) { apply(snapshot, family) }
        }
    }

    private func apply(_ snapshot: Phi_Host_V1_Snapshot, _ family: Family) {
        guard !ended else { return }
        // An older read that finished late changes nothing.
        if let loaded = loadedRevisions[family], snapshot.revision < loaded { return }
        loadedRevisions[family] = snapshot.revision
        revision = max(revision, snapshot.revision)
        switch snapshot.content {
        case .profiles(let list)?:
            let next = DataCoreProfileList(revision: snapshot.revision, profiles: list.profiles.map {
                DataCoreProfileValue(id: $0.id, displayName: $0.hasDisplayName ? $0.displayName : nil,
                                     available: $0.available, deviceOnly: $0.deviceOnly,
                                     inAccount: $0.inAccount, leavingAccount: $0.leavingAccount)
            })
            let changed = profiles == nil || next.profiles != profiles?.profiles
            profiles = next
            guard changed else { return }
        case .spaces(let strip)?:
            let next = DataCoreSpaceStrip(
                revision: snapshot.revision,
                spaces: strip.spaces.enumerated().map { index, row in
                    DataCoreSpaceValue(id: row.id, profile: row.profile, name: row.name,
                                       colorHex: row.colorHex, iconName: row.iconName, sortOrder: index,
                                       profileAvailable: row.profileAvailable,
                                       appearance: row.hasAppearance ? row.appearance : nil)
                },
                defaultSpace: strip.defaultSpace)
            let changed = spaces == nil || next.spaces != spaces?.spaces
                || next.defaultSpace != spaces?.defaultSpace
            spaces = next
            guard changed else { return }
        case .pins(let value)?:
            guard value != pins else { return }
            pins = value
        case .bookmarks(let value)?:
            guard value != bookmarks else { return }
            bookmarks = value
        case .rules(let value)?:
            guard value != rules else { return }
            rules = value
        case .settings(let value)?:
            guard value != settings else { return }
            settings = value
        case nil:
            return
        }
        published.send(family)
    }

    // MARK: - Writes

    /// The writes of the app that have no answer yet, for a caller that closes
    /// the mount and needs them in the store first (`DataCoreWriteQuiet`).
    private(set) var writesUnderWay = 0
    func writeBegins() { writesUnderWay += 1 }
    func writeEnds() { writesUnderWay -= 1 }

    /// How often a command is decided again after `STALE_REVISION`.
    static let writeAttempts = 3

    enum WriteError: Error, Equatable {
        /// The mount ended.
        case ended
    }

    /// Runs one command of the app against the model (docs/phi-data-core.md,
    /// "The write helper"). `decide` builds the command from the model as it
    /// is now, or nil to give up. Each attempt has an operation of its own:
    /// its planned IDs go to `optimistic`, which shows the caller's value
    /// under them, and the command is checked against the model's revision.
    /// A rejection, and a failure to send, withdraw the optimistic value; a
    /// store that could not say whether it committed is asked for the receipt
    /// of the same operation first (`DataCoreUnknownOutcome`).
    /// After `STALE_REVISION` the model reads its loaded families again and
    /// the caller decides again, up to `attempts` times; then the rejection
    /// is the answer. An accepted command keeps the optimistic value until
    /// the next snapshot of its family replaces it. With `checkedAgainst`
    /// the command is checked against that family's revision instead: a
    /// caller that decides from one family alone is then refused as stale
    /// whenever that family's value is older than the store, also when
    /// another family was read later (the bookmark adapter).
    func write(
        attempts: Int = DataCoreReadModel.writeAttempts,
        checkedAgainst family: Family? = nil,
        decide: () -> ((inout Phi_Host_V1_Command) -> Void)?,
        optimistic: (UUID, Phi_Host_V1_PlannedIds) -> Void = { _, _ in },
        withdraw: (UUID) -> Void = { _ in }
    ) async throws -> Phi_Host_V1_Outcome? {
        writeBegins()
        defer { writeEnds() }
        for attempt in 1...max(1, attempts) {
            guard !ended else { throw WriteError.ended }
            guard let fill = decide() else { return nil }
            let operation = UUID()
            let planned = try session.plannedIDs(operation: operation, fill)
            optimistic(operation, planned)
            let outcome: Phi_Host_V1_Outcome
            do {
                let expected = family.flatMap { loadedRevisions[$0] } ?? revision
                outcome = try await session.executeSettled(operation: operation, expectedRevision: expected, fill)
            } catch {
                withdraw(operation)
                throw error
            }
            guard case .rejected(let rejection)? = outcome.kind else { return outcome }
            withdraw(operation)
            guard rejection.code == .staleRevision, attempt < attempts else { return outcome }
            await reloadLoaded()
        }
        return nil
    }
}

/// Waits until the app's writes are in the store. A close refuses what the
/// app's queues still hold, so a caller that deletes the store after it (the
/// guest at a sign-in) waits first.
enum DataCoreWriteQuiet {
    /// Waits as long as writes end, and answers false once none ended for
    /// `stall`. The writes have ended when `pending` is 0 at two looks in a
    /// row: a write that follows another (a theme after its Space) begins
    /// between them.
    @MainActor
    static func wait(stall: Duration, pending: @MainActor () -> Int) async -> Bool {
        var last = Int.max
        var lastEnd = ContinuousClock.now
        var quietLooks = 0
        while true {
            let count = pending()
            if count < last { lastEnd = .now }
            last = count
            quietLooks = count == 0 ? quietLooks + 1 : 0
            if quietLooks == 2 { return true }
            guard ContinuousClock.now < lastEnd + stall else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - An unknown commit outcome

/// The answer of a command whose store could not say whether it committed
/// (docs/phi-data-core.md, "The write helper", rule 7).
enum DataCoreUnknownOutcome {
    /// Whether `error` is the store's `COMMIT_OUTCOME_UNKNOWN`.
    static func isUnknown(_ error: Error) -> Bool {
        if case AccountSessionError.failed(let store) = error { return store.code == .commitOutcomeUnknown }
        return false
    }

    /// Settles `error`, the failure of a command, by the receipt of the same
    /// operation. After `COMMIT_OUTCOME_UNKNOWN` the receipt is asked once,
    /// and its outcome is the command's answer. Without a receipt the command
    /// did not commit and `error` is the answer, as it is when the receipt
    /// cannot be read. No other failure asks: after `interrupted` the runtime
    /// is gone, and the next mount's snapshots show what the store holds.
    /// The command is never sent again, under this operation or another.
    static func settle(_ error: Error,
                       receipt: () async throws -> Phi_Host_V1_Outcome?) async throws -> Phi_Host_V1_Outcome {
        guard isUnknown(error), let outcome = try? await receipt() else { throw error }
        return outcome
    }
}

extension AccountSession {
    /// `execute`, with an unknown commit outcome settled by the receipt of
    /// the same operation (`DataCoreUnknownOutcome.settle`).
    func executeSettled(operation: UUID, expectedRevision: Int64? = nil,
                        _ fill: (inout Phi_Host_V1_Command) -> Void) async throws -> Phi_Host_V1_Outcome {
        do {
            return try await execute(operation: operation, expectedRevision: expectedRevision, fill)
        } catch {
            return try await DataCoreUnknownOutcome.settle(error) { try await self.receipt(operation: operation) }
        }
    }
}


/// The Profile rows of the mount's current read model as they change, for a
/// view that shows a row's flags (the Profiles settings pane reads
/// `inAccount`, which a registration or a conversion changes while the pane
/// is open).
enum DataCoreProfileRows {
    /// The Profile list of the current model when it becomes current and at
    /// each publication of the Profiles family after; nil without a model
    /// and while the family is not loaded. Repeats are dropped. `models`
    /// publishes on the main thread (`AccountDataCore.readModels`).
    static func updates(models: AnyPublisher<DataCoreReadModel?, Never>) -> AnyPublisher<DataCoreProfileList?, Never> {
        models
            .map { model -> AnyPublisher<DataCoreProfileList?, Never> in
                guard let model else { return Just(nil).eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .profiles }
                    .map { _ in () }
                    .prepend(())
                    .map { [weak model] _ -> DataCoreProfileList? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated { model.profiles }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
