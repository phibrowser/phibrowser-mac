// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Combine
import Foundation
import PhiDataCore

/// One delivery of the Spaces family to the app: the strip as the app's
/// Spaces and the Space that holds the default role.
struct DataCoreSpaceUpdate {
    let spaces: [Space]
    let defaultSpace: String
    /// Each Space's theme (`DataCoreSpaceTheme`).
    var themes: [String: DataCoreSpaceTheme] = [:]
    /// The Spaces whose Profile is unavailable, which the app hides
    /// (`DataCoreAvailability.unavailableSpaces`). `spaces` holds them.
    var unavailable: Set<String> = []
}

/// The app's Space values from the read model (docs/phi-data-core.md, "The
/// Spaces family"). `SpaceManager` reads its Spaces only through it.
enum DataCoreSpaceRows {
    /// The core keeps no dates of a Space for the app. The app's dates only
    /// break ties between equal sort orders, and the core's order has none:
    /// each Space's sort order is its place in the strip.
    static let undated = Date(timeIntervalSince1970: 0)

    /// The strip as the app's Spaces, in the core's order, or nil while the
    /// family is not loaded (before the first snapshot). `store` is the
    /// identity of the mount (`Space.storeIdentifier`).
    static func spaces(_ strip: DataCoreSpaceStrip?, store: UUID) -> [Space]? {
        strip.map { strip in
            strip.spaces.map { row in
                Space(spaceId: row.id, profileId: row.profile, name: row.name,
                      colorHex: row.colorHex, iconName: row.iconName, sortOrder: row.sortOrder,
                      createdDate: undated, updatedDate: undated, storeIdentifier: store)
            }
        }
    }

    /// The Space that holds the default role, or nil while the family is not
    /// loaded. It can name a Space that the strip does not hold yet, as
    /// before the account's first rows.
    static func defaultSpace(_ strip: DataCoreSpaceStrip?) -> String? {
        strip?.defaultSpace
    }

    /// The strip as the interim lookup's facts (`LegacySpaceFacts`), nil while
    /// it is not loaded.
    static func facts(_ strip: DataCoreSpaceStrip?) -> [LegacySpaceFact]? {
        strip?.spaces.map { LegacySpaceFact(spaceId: $0.id, profileId: $0.profile) }
    }

    /// The model's strip as one delivery, or nil while it is not loaded.
    @MainActor
    static func update(of model: DataCoreReadModel, store: UUID) -> DataCoreSpaceUpdate? {
        guard let strip = model.spaces, let spaces = spaces(strip, store: store) else { return nil }
        return DataCoreSpaceUpdate(spaces: spaces, defaultSpace: strip.defaultSpace,
                                   themes: themes(strip) ?? [:],
                                   unavailable: DataCoreAvailability.unavailableSpaces(strip))
    }

    /// Every loaded strip of the mount's current read model: the strip that
    /// it holds when it becomes current, and each strip that it publishes
    /// after. A model that is not loaded yet delivers nothing until its first
    /// snapshot; no model (before the mount, after its close) delivers
    /// nothing. `models` publishes on the main thread whenever it publishes a
    /// model (`AccountDataCore.readModels`).
    static func updates(models: AnyPublisher<DataCoreReadModel?, Never>,
                        store: UUID) -> AnyPublisher<DataCoreSpaceUpdate, Never> {
        models
            .map { model -> AnyPublisher<DataCoreSpaceUpdate, Never> in
                guard let model else { return Empty().eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .spaces }
                    .map { _ in () }
                    .prepend(())
                    .compactMap { [weak model] _ -> DataCoreSpaceUpdate? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated { update(of: model, store: store) }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .eraseToAnyPublisher()
    }

    /// The complete strip in the order that the user asked for: the
    /// requested Spaces that the strip holds, in their order and once each,
    /// then every other Space of the strip in its current order. The core's
    /// reorder names the whole strip; the app's request can lack a Space that
    /// arrived meanwhile or name one that left.
    static func completeOrder(_ requested: [String], strip: [String]) -> [String] {
        let held = Set(strip)
        var seen = Set<String>()
        var order: [String] = []
        for id in requested where held.contains(id) && seen.insert(id).inserted {
            order.append(id)
        }
        return order + strip.filter { !seen.contains($0) }
    }
}

extension LegacySpaceFactsSnapshot {
    /// INTERIM (open point 49): follows the mount's read model. Every loaded
    /// strip replaces the facts on the main thread; no model, and a model
    /// before its first snapshot, make them nil (not loaded).
    func follow(_ models: AnyPublisher<DataCoreReadModel?, Never>) -> AnyCancellable {
        models
            .map { model -> AnyPublisher<[LegacySpaceFact]?, Never> in
                guard let model else { return Just(nil).eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .spaces }
                    .map { _ in () }
                    .prepend(())
                    .map { [weak model] _ -> [LegacySpaceFact]? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated { DataCoreSpaceRows.facts(model.spaces) }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .sink { [weak self] facts in self?.replace(facts) }
    }
}

/// An operation reserved for a Space creation whose content is not known
/// yet, with the Space's ID planned under it (ABI 1.33: the ID of a creation
/// depends on the store and the operation only). The agent-Space prewarm keys
/// its prepared content by `spaceId` and creates the Space under `operation`
/// later. Planning writes nothing: an operation that is never sent leaves
/// nothing in the core.
struct DataCoreSpaceReservation: Equatable, Sendable {
    let operation: UUID
    let spaceId: String
}

/// The operations of the app's Space deletions that the core left open
/// (`unknown`): an open deletion fences writes to its Space until the same
/// operation is sent again, so the next deletion of the Space reuses it.
/// Every other answer ends the operation. One per mount.
final class DataCoreSpaceDeletions: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [String: UUID] = [:]

    func operation(for space: String) -> UUID {
        lock.withLock { open[space] ?? UUID() }
    }

    func finish(_ space: String, operation: UUID, result: DataCoreSpaceDeletionResult) {
        lock.withLock { open[space] = result == .unresolved ? operation : nil }
    }

    var openSpaces: Set<String> { lock.withLock { Set(open.keys) } }
}

/// How the app's deletion of a Space ended (`AccountSession.deleteSpace`).
enum DataCoreSpaceDeletionResult: Equatable {
    /// The Space and what it owned in the core are gone; the core handed the
    /// default role on when the Space held it.
    case deleted
    /// Nothing was deleted: the windows did not leave, an import runs, or it
    /// is the last Space of a user (the core's state).
    case kept(Phi_Host_V1_SpaceDeletionState)
    /// Still open after the operation was sent again: the core fences writes
    /// to the Space until the same operation resolves it.
    case unresolved
    /// Not sent, or the session failed it.
    case failed
}

/// The core's Space commands, as the app sends them.
enum DataCoreSpaceCommands {
    typealias Fill = (inout Phi_Host_V1_Command) -> Void

    /// A new Space with its bookmark root, placed after `after` when that Space
    /// can take part in the placement, and appended otherwise.
    static func create(profile: String, name: String, colorHex: String, iconName: String,
                       rootTitle: String, after: String?) -> Fill {
        { command in
            command.createSpace.profile = profile
            command.createSpace.name = name
            command.createSpace.colorHex = colorHex
            command.createSpace.iconName = iconName
            command.createSpace.rootTitle = rootTitle
            if let after { command.createSpace.after = after }
        }
    }

    /// The name, the colour and the icon; an absent member keeps its value.
    static func edit(space: String, name: String? = nil, colorHex: String? = nil,
                     iconName: String? = nil) -> Fill {
        { command in
            command.editSpace.space = space
            if let name { command.editSpace.name = name }
            if let colorHex { command.editSpace.colorHex = colorHex }
            if let iconName { command.editSpace.iconName = iconName }
        }
    }

    /// The complete visible strip in its new order.
    static func reorder(_ spaces: [String]) -> Fill {
        { command in command.reorderSpaces.spaces = spaces }
    }

    static func rebind(space: String, profile: String) -> Fill {
        { command in
            command.rebindSpace.space = space
            command.rebindSpace.profile = profile
        }
    }

    static func setDefault(space: String) -> Fill {
        { command in command.setDefaultSpace.space = space }
    }
}

/// Sends the app's Space writes. A creation names its Space at once; every
/// other write goes through the read model's write path.
@MainActor
struct DataCoreSpaceWriter {
    let model: DataCoreReadModel
    let session: AccountSession

    /// How a creation ended.
    enum Created: Equatable {
        case created(String)
        /// Rejected, or not sent; the planned ID was withdrawn.
        case withdrawn(String)
    }

    /// Whether the linked core promises the planned ID of a creation from the
    /// operation alone (ABI 1.33).
    nonisolated static let plansSpacesBeforeContent: Bool = {
        guard let info = try? CoreClient.info() else { return false }
        return info.abiMajor == 1 && info.abiMinor >= 33
    }()

    /// Reserves an operation and plans the Space that a creation under it
    /// will make, before its content is known. Nil when the linked core does
    /// not promise it or cannot plan.
    nonisolated static func reserveCreation(session: AccountSession) -> DataCoreSpaceReservation? {
        guard plansSpacesBeforeContent else { return nil }
        let operation = UUID()
        let placeholder = DataCoreSpaceCommands.create(profile: "reserved", name: "", colorHex: "",
                                                       iconName: "", rootTitle: "", after: nil)
        guard let planned = try? session.plannedIDs(operation: operation, placeholder),
              case .spaceCreated(let space)? = planned.kind, !space.id.isEmpty else { return nil }
        return DataCoreSpaceReservation(operation: operation, spaceId: space.id)
    }

    /// Creates a Space and returns its ID before the command is sent:
    /// `optimistic` shows the caller's value under it at once, and
    /// `finished` reports the answer. One operation, without an expected
    /// revision: what a creation does does not depend on what the model
    /// holds (an anchor that cannot take part appends), and a retry under a
    /// new operation would name another Space than the one the caller holds.
    /// Nil when the core cannot plan it; nothing is sent then.
    /// With `reservation`, the creation goes under its operation and must
    /// plan its Space; otherwise nothing is sent.
    func create(profile: String, name: String, colorHex: String, iconName: String,
                rootTitle: String, after: String?,
                reservation: DataCoreSpaceReservation? = nil,
                creations: DataCoreSpaceCreations? = nil,
                optimistic: (String) -> Void,
                finished: @escaping @MainActor (Created) -> Void = { _ in }) -> String? {
        guard !model.isEnded else { return nil }
        let fill = DataCoreSpaceCommands.create(profile: profile, name: name, colorHex: colorHex,
                                                iconName: iconName, rootTitle: rootTitle, after: after)
        let operation = reservation?.operation ?? UUID()
        guard let planned = try? session.plannedIDs(operation: operation, fill),
              case .spaceCreated(let space)? = planned.kind, !space.id.isEmpty,
              reservation == nil || reservation?.spaceId == space.id else { return nil }
        optimistic(space.id)
        let session = session
        let creation = Task { @MainActor in
            let outcome = try? await session.execute(operation: operation, fill)
            if case .spaceCreated(let created)? = outcome?.kind, created.id == space.id {
                finished(.created(space.id))
            } else {
                finished(.withdrawn(space.id))
            }
        }
        // A write that names the new Space (its theme) goes after it.
        if let creations {
            creations.started(space.id, creation)
            Task { @MainActor in
                await creation.value
                creations.finished(space.id)
            }
        }
        return space.id
    }

    /// Edits the name, the colour or the icon of a Space that the model holds.
    func edit(space: String, name: String? = nil, colorHex: String? = nil,
              iconName: String? = nil) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard model.spaces?.spaces.contains(where: { $0.id == space }) == true else { return nil }
            return DataCoreSpaceCommands.edit(space: space, name: name, colorHex: colorHex, iconName: iconName)
        })
    }

    /// Reorders the strip. `order` names the complete strip; a strip that no
    /// longer holds exactly these Spaces (after `STALE_REVISION` too) sends
    /// nothing and answers nil.
    func reorder(_ order: [String]) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard let held = model.spaces?.spaces.map(\.id),
                  held.count == order.count, Set(held) == Set(order) else { return nil }
            return held == order ? nil : DataCoreSpaceCommands.reorder(order)
        })
    }

    /// Reorders the strip as the user asked: the requested order completed
    /// with the Spaces of the strip that it lacks (`completeOrder`), decided
    /// again from the model after `STALE_REVISION`. An order that changes
    /// nothing is not sent.
    func reorder(requesting order: [String]) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard let held = model.spaces?.spaces.map(\.id) else { return nil }
            let complete = DataCoreSpaceRows.completeOrder(order, strip: held)
            return complete == held ? nil : DataCoreSpaceCommands.reorder(complete)
        })
    }

    /// Binds a Space of the model to another Profile.
    func rebind(space: String, profile: String) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard let row = model.spaces?.spaces.first(where: { $0.id == space }),
                  row.profile != profile else { return nil }
            return DataCoreSpaceCommands.rebind(space: space, profile: profile)
        })
    }

    /// Deletes a Space through the core, which asks the app to observe it and
    /// to take its windows off (the Space effects) before the rows go. When
    /// the answer is `unknown` the same operation is sent once more, as the
    /// core asks; a deletion that stays open keeps its operation in
    /// `deletions`, and the next deletion of that Space sends it again.
    func delete(space: String, deletions: DataCoreSpaceDeletions) async -> DataCoreSpaceDeletionResult {
        guard !model.isEnded else { return .failed }
        let operation = deletions.operation(for: space)
        let result = await delete(space: space, operation: operation)
        deletions.finish(space, operation: operation, result: result)
        return result
    }

    private func delete(space: String, operation: UUID) async -> DataCoreSpaceDeletionResult {
        for attempt in 0..<2 {
            guard let answer = try? await session.deleteSpace(operation: operation, space: space) else {
                return .failed
            }
            switch answer.state {
            case .deleted:
                return .deleted
            case .unknown:
                if attempt == 0 { continue }
                return .unresolved
            default:
                return .kept(answer.state)
            }
        }
        return .unresolved
    }

    /// Gives the default role to a Space of the model.
    func setDefault(space: String) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard let strip = model.spaces, strip.defaultSpace != space,
                  strip.spaces.contains(where: { $0.id == space }) else { return nil }
            return DataCoreSpaceCommands.setDefault(space: space)
        })
    }
}
#endif
