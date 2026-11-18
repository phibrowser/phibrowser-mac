// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import PhiDataCore

/// The app's Space values from the read model (docs/phi-data-core.md, "The
/// Spaces family"). Nothing in the app uses it yet: the switch of the Space
/// readers and writers is the next part of the slice.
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

    /// Creates a Space and returns its ID before the command is sent:
    /// `optimistic` shows the caller's value under it at once, and
    /// `finished` reports the answer. One operation, without an expected
    /// revision: what a creation does does not depend on what the model
    /// holds (an anchor that cannot take part appends), and a retry under a
    /// new operation would name another Space than the one the caller holds.
    /// Nil when the core cannot plan it; nothing is sent then.
    func create(profile: String, name: String, colorHex: String, iconName: String,
                rootTitle: String, after: String?,
                optimistic: (String) -> Void,
                finished: @escaping @MainActor (Created) -> Void = { _ in }) -> String? {
        guard !model.isEnded else { return nil }
        let fill = DataCoreSpaceCommands.create(profile: profile, name: name, colorHex: colorHex,
                                                iconName: iconName, rootTitle: rootTitle, after: after)
        let operation = UUID()
        guard let planned = try? session.plannedIDs(operation: operation, fill),
              case .spaceCreated(let space)? = planned.kind, !space.id.isEmpty else { return nil }
        optimistic(space.id)
        let session = session
        Task { @MainActor in
            let outcome = try? await session.execute(operation: operation, fill)
            if case .spaceCreated(let created)? = outcome?.kind, created.id == space.id {
                finished(.created(space.id))
            } else {
                finished(.withdrawn(space.id))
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

    /// Binds a Space of the model to another Profile.
    func rebind(space: String, profile: String) async throws -> Phi_Host_V1_Outcome? {
        try await model.write(decide: {
            guard let row = model.spaces?.spaces.first(where: { $0.id == space }),
                  row.profile != profile else { return nil }
            return DataCoreSpaceCommands.rebind(space: space, profile: profile)
        })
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
