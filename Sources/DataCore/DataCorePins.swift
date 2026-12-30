// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

// The pure half of the core's Pin adapter (docs/phi-data-core.md, "The core's
// Pin adapter (step P1, not wired)"): owners and scopes in both terms, the
// rows of the Pins family as the facade's lists, the commands of the facade's
// writes, the answers, the remap of a scope application, the seam of the Pin
// icon, and the omnibox's Pin candidates. Step P1: nothing in the app uses it.

/// Owners and scopes in the facade's and in the core's terms.
struct DataCorePinOwners: Sendable {
    /// `LocalStore.defaultSpaceId`: the facade's name of `SpaceRef.default_space`.
    let defaultSpace: String

    func owner(_ owner: Phi_Host_V1_PinOwner) -> PinOwner {
        switch owner.kind {
        case .profile(let profile)?: return .profile(profile)
        case .space(let space)?:
            switch space.space.kind {
            case .space(let id)?: return .space(profileId: space.profile, spaceId: id)
            case .defaultSpace?, nil: return .space(profileId: space.profile, spaceId: defaultSpace)
            }
        case .app?, nil: return .app
        }
    }

    func pinOwner(_ owner: PinOwner) -> Phi_Host_V1_PinOwner {
        var value = Phi_Host_V1_PinOwner()
        switch owner {
        case .app: value.app = Phi_Host_V1_Empty()
        case .profile(let profile): value.profile = profile
        case .space(let profile, let spaceId):
            value.space.profile = profile
            if spaceId == defaultSpace {
                value.space.space.defaultSpace = Phi_Host_V1_Empty()
            } else {
                value.space.space.space = spaceId
            }
        }
        return value
    }

    static func scope(_ scope: Phi_Host_V1_PinScope) -> PinnedTabScope {
        switch scope {
        case .app: return .app
        case .space: return .space
        default: return .profile
        }
    }

    static func scope(_ scope: PinnedTabScope) -> Phi_Host_V1_PinScope {
        switch scope {
        case .app: return .app
        case .profile: return .profile
        case .space: return .space
        }
    }
}

/// The Pin icon that the user picked on this device (`PinRecord.icon`,
/// `PinWrite.setIcon`): since ABI 1.37 the Pin row's `custom_icon` (none for
/// the page's image) and the device-local work `setPinIcon`, which publishes
/// and stamps nothing. The facade's `"default"` is the core's none.
enum DataCorePinIcons {
    /// The facade's value of the page's image.
    static let pageImage = "default"

    static func icon(of row: Phi_Host_V1_PinRow) -> String? { row.customIcon }

    /// The value `setPinIcon` takes: nil resets to the page's image.
    static func stored(_ icon: String) -> String? { icon == pageImage || icon.isEmpty ? nil : icon }
}

/// The facade's values of the Pins family.
struct DataCorePinForest: Equatable {
    let scope: PinnedTabScope
    let generation: Int64
    /// The requested scope that is neither applied nor cancelled.
    let pending: Phi_Host_V1_PendingPinScope?
    /// Each owner's Pins in their order (index, then ID).
    let lists: [PinOwner: [PinRecord]]
    let records: [String: PinRecord]

    var state: PinScopeState {
        PinScopeState(scope: scope, pending: pending.map { DataCorePinOwners.scope($0.target) })
    }

    /// The Pins that a place shows at the current scope.
    func list(at place: PinPlace) -> PinList {
        PinList(place: place, scope: scope, rows: lists[PinOwner.of(place, scope: scope)] ?? [])
    }

    /// The unit of a Pin in grid order (the order of its owner's list): the
    /// Pin alone, the pair, or every member of a split of three or four.
    func unit(of id: String) -> [PinRecord] {
        guard let row = records[id] else { return [] }
        let rows = lists[row.owner] ?? []
        return PinList.units(of: rows).first { $0.contains { $0.id == id } } ?? [row]
    }

    static func build(_ snapshot: Phi_Host_V1_PinsSnapshot, owners: DataCorePinOwners,
                      favicon: (Phi_Host_V1_PinRow) -> Data? = { _ in nil }) -> DataCorePinForest {
        var lists: [PinOwner: [PinRecord]] = [:]
        var records: [String: PinRecord] = [:]
        for row in snapshot.pins {
            let owner = owners.owner(row.owner)
            let index = lists[owner, default: []].count
            let record = Self.record(row, owner: owner, index: index, favicon: favicon(row))
            lists[owner, default: []].append(record)
            records[record.id] = record
        }
        return DataCorePinForest(scope: DataCorePinOwners.scope(snapshot.scope), generation: snapshot.scopeGeneration,
                                 pending: snapshot.hasPending ? snapshot.pending : nil, lists: lists,
                                 records: records)
    }

    /// One row as the facade's value: its place among its owner's rows is its
    /// index; the lineage is the core's own and none is delivered.
    static func record(_ row: Phi_Host_V1_PinRow, owner: PinOwner, index: Int, favicon: Data?) -> PinRecord {
        PinRecord(id: row.id, owner: owner, url: row.url, title: row.title, index: index,
                  splitPartnerId: row.hasPartner && !row.partner.isEmpty ? row.partner : nil,
                  splitPaneIds: row.panes, layout: row.hasLayout && !row.layout.isEmpty ? row.layout : nil,
                  lastSeen: row.hasLastSeenMs ? Date(timeIntervalSince1970: Double(row.lastSeenMs) / 1000) : nil,
                  icon: DataCorePinIcons.icon(of: row), favicon: favicon, lineageId: nil,
                  createdDate: row.created, overrideTitle: row.hasOverrideTitle ? row.overrideTitle : nil,
                  splitIcon: row.customSplitIcon)
    }
}

/// The commands of the facade's writes.
enum DataCorePinCommands {
    typealias Fill = DataCoreSpaceCommands.Fill

    static func url(_ text: String) -> Phi_Host_V1_UrlInput {
        DataCoreBookmarkCommands.userText(text)
    }

    /// The entries of one unit: a Pin alone, a pair that names each other as
    /// partners with the layout, or a split of three or four with its panes.
    static func entries(_ unit: PinUnitContent) -> [Phi_Host_V1_NewPin] {
        switch unit.panes.count {
        case 0: return []
        case 1:
            var pin = Phi_Host_V1_NewPin()
            pin.title = unit.panes[0].title
            pin.url = url(unit.panes[0].url)
            return [pin]
        case 2:
            return unit.panes.enumerated().map { offset, pane in
                var pin = Phi_Host_V1_NewPin()
                pin.title = pane.title
                pin.url = url(pane.url)
                pin.partner = UInt32(1 - offset)
                if let layout = unit.layout { pin.layout = layout }
                return pin
            }
        default:
            return AccountSession.splitPins(unit.panes.map { (title: $0.title, url: url($0.url)) },
                                            layout: unit.layout, first: 0)
        }
    }

    static func create(_ unit: PinUnitContent, owner: Phi_Host_V1_PinOwner, generation: Int64, index: Int?) -> Fill {
        let entries = entries(unit)
        return { command in
            command.createPins.owner = owner
            command.createPins.scopeGeneration = generation
            command.createPins.entries = entries
            if let index { command.createPins.index = Int64(index) }
        }
    }

    static func edit(id: String, owner: Phi_Host_V1_PinOwner, generation: Int64, _ edit: PinEdit) -> Fill {
        { command in
            command.editPin.id = id
            command.editPin.owner = owner
            command.editPin.scopeGeneration = generation
            if let title = edit.title { command.editPin.title = title }
            if let text = edit.url { command.editPin.url = url(text) }
        }
    }

    static func delete(id: String, owner: Phi_Host_V1_PinOwner, generation: Int64, onlyThisPane: Bool) -> Fill {
        AccountSession.deletePin(id, owner: owner, scopeGeneration: generation, onlyThisPane: onlyThisPane)
    }

    static func transfer(id: String, source: Phi_Host_V1_PinOwner, target: Phi_Host_V1_PinOwner, index: Int,
                         partnerHint: String?, indexIncludesSource: Bool, generation: Int64) -> Fill {
        { command in
            command.transferPin.id = id
            command.transferPin.source = source
            command.transferPin.target = target
            if let partnerHint { command.transferPin.partnerHint = partnerHint }
            command.transferPin.index = Int64(max(index, 0))
            command.transferPin.indexIncludesSource = indexIncludesSource
            command.transferPin.scopeGeneration = generation
        }
    }

    /// The split of `ids` in pane order: unsplit for none, the partner form
    /// for a pair, the panes for three or four; the layout set, or kept.
    static func split(ids: [String], owner: Phi_Host_V1_PinOwner, generation: Int64, layout: String?) -> Fill? {
        guard let id = ids.first, ids.count <= PinUnitContent.maximumPanes else { return nil }
        var patch: Phi_Host_V1_TextPatch?
        if let layout {
            var value = Phi_Host_V1_TextPatch()
            value.set = layout
            patch = value
        }
        if ids.count >= 3 {
            return AccountSession.setPinPanes(id, panes: ids, owner: owner, scopeGeneration: generation, layout: patch)
        }
        return { command in
            command.setPinSplit.id = id
            command.setPinSplit.owner = owner
            command.setPinSplit.scopeGeneration = generation
            if ids.count == 2 {
                command.setPinSplit.partner = ids[1]
            } else {
                command.setPinSplit.unsplit = Phi_Host_V1_Empty()
            }
            if let patch { command.setPinSplit.layout = patch }
        }
    }

    static func changeScope(from source: PinnedTabScope, to target: PinnedTabScope, generation: Int64,
                            preferredProfile: String? = nil, preferredSpace: String? = nil) -> Fill {
        { command in
            command.changePinScope.source = DataCorePinOwners.scope(source)
            command.changePinScope.target = DataCorePinOwners.scope(target)
            command.changePinScope.generation = generation
            if let preferredProfile { command.changePinScope.preferredProfile = preferredProfile }
            if let preferredSpace { command.changePinScope.preferredSpace = preferredSpace }
        }
    }

    static func cancelScope(_ pending: Phi_Host_V1_PendingPinScope) -> Fill {
        { command in
            command.cancelPinScope.transition = pending.transition
            command.cancelPinScope.desiredRevision = pending.desiredRevision
        }
    }

    static func applyScope(transition: Data, desiredRevision: Int64) -> Fill {
        { command in
            command.applyPinScope.transition = transition
            command.applyPinScope.desiredRevision = desiredRevision
        }
    }

    /// `ImportPins` of every entry for every owner in one command, so the
    /// copies of an entry share a lineage. The facade's lineage keys are the
    /// legacy store's; the core mints its own.
    static func importPins(_ entries: [PinImportEntry],
                           owners: [(owner: Phi_Host_V1_PinOwner, generation: Int64)]) -> Fill {
        let imported = entries.map { entry -> Phi_Host_V1_ImportedPin in
            var pin = Phi_Host_V1_ImportedPin()
            pin.title = entry.primary.title
            pin.url = url(entry.primary.url)
            if let second = entry.secondary {
                pin.second.title = second.title
                pin.second.url = url(second.url)
                if let layout = entry.layout { pin.layout = layout }
            }
            return pin
        }
        let copies = owners.map { owner -> Phi_Host_V1_CopyOwner in
            var copy = Phi_Host_V1_CopyOwner()
            copy.owner = owner.owner
            copy.scopeGeneration = owner.generation
            return copy
        }
        return AccountSession.importPins(imported, owners: copies)
    }

    /// The facade's IDs of an import, for each owner in order one ID for each
    /// entry's first page and then one for its second, from the core's
    /// planned IDs, which name for each entry and each owner the first page
    /// and then the second.
    static func importIDs(planned: [String], entries: [PinImportEntry], owners: Int) -> [String]? {
        var cursor = 0
        var byOwner = [[String]](repeating: [], count: owners)
        for entry in entries {
            for owner in 0..<owners {
                let width = entry.secondary == nil ? 1 : 2
                guard cursor + width <= planned.count else { return nil }
                byOwner[owner] += planned[cursor..<cursor + width]
                cursor += width
            }
        }
        return cursor == planned.count ? byOwner.flatMap { $0 } : nil
    }

    /// Bookmarks to Pins: each bookmark as its row states it.
    static let conversionLimit = 2_000

    static func pinCount(_ statements: [(id: String, split: Bool, extraPanes: UInt32)]) -> Int {
        statements.reduce(0) { $0 + 1 + ($1.split ? 1 : 0) + Int($1.extraPanes) }
    }
}

/// The core's answers as the Pin facade's.
enum DataCorePinAnswers {
    static func refusal(_ code: Phi_Host_V1_RejectionCode) -> PinWriteRefusal {
        switch code {
        case .notFound, .wrongOwner, .invalidParent, .protectedRoot: return .notFound
        case .invalidURL: return .invalidURL
        case .staleScope: return .staleScope
        case .scopeApplicationBlocked: return .scopeApplicationBlocked
        default: return .failed("\(code)")
        }
    }

    static func outcome(_ outcome: Phi_Host_V1_Outcome) -> PinWriteAnswer.Outcome {
        switch outcome.kind {
        case .rejected(let rejection)?: return .refused(refusal(rejection.code))
        case .changed?, .created?, .unchanged?, .pinScopeRequested?: return .taken
        default: return .refused(.failed("unexpected outcome"))
        }
    }

    static func changedRevision(_ outcome: Phi_Host_V1_Outcome) -> Int64? {
        switch outcome.kind {
        case .changed?, .created?, .pinScopeRequested?: return outcome.revision
        default: return nil
        }
    }

    static func isStaleScope(_ outcome: Phi_Host_V1_Outcome?) -> Bool {
        if case .rejected(let rejection)? = outcome?.kind { return rejection.code == .staleScope }
        return false
    }

    /// The facade's remap of one scope conversion, by owner.
    static func remap(_ changes: Phi_Host_V1_PinIdChanges, owners: DataCorePinOwners) -> PinIdRemap {
        var remap = PinIdRemap()
        guard changes.converted else { return remap }
        for owner in changes.owners {
            var map: [String: String] = [:]
            for change in owner.changes where change.oldID != change.newID { map[change.oldID] = change.newID }
            if !map.isEmpty { remap.byOwner[owners.owner(owner.owner), default: [:]].merge(map) { first, _ in first } }
        }
        return remap
    }

    /// The remap of a transfer to another owner: the n-th member of the source
    /// unit in grid order became the n-th created ID.
    static func transferRemap(unit: [String], created: [String], target: PinOwner) -> PinIdRemap {
        var remap = PinIdRemap()
        let pairs = zip(unit, created).filter { $0 != $1 }
        if !pairs.isEmpty { remap.byOwner[target] = Dictionary(pairs, uniquingKeysWith: { first, _ in first }) }
        return remap
    }
}

/// A scope conversion whose IDs the adapter did not learn (an application
/// announced in an earlier mount, or an event that did not come in time): the
/// ABI 1.35 host note's rule. A Pin ID of the place's earlier list that the
/// new list does not hold is rebound to a Pin of the new list with the same
/// URL that no other ID took, in list order, and dropped otherwise.
enum DataCorePinRebind {
    static func byURL(previous: [PinRecord], current: [PinRecord]) -> [String: String] {
        let currentIds = Set(current.map(\.id))
        var taken = Set(previous.map(\.id)).intersection(currentIds)
        var remap: [String: String] = [:]
        for old in previous where !currentIds.contains(old.id) {
            guard let match = current.first(where: { $0.url == old.url && !taken.contains($0.id) }) else { continue }
            taken.insert(match.id)
            remap[old.id] = match.id
        }
        return remap
    }
}

/// The omnibox's Pin candidates over the core's Pins (step P1, wired in P2):
/// a thread-safe copy of every owner's Pins with the scope, replaced on the
/// main thread at each delivery, with an epoch that advances at each
/// replacement, as `OmniboxBookmarkSource` is for the bookmarks. The omnibox
/// offers a split once, by its first member in sidebar order, with its panes
/// in that order, as the legacy reader did; nil while not loaded.
final class DataCorePinSearchSource: @unchecked Sendable {
    struct Candidate: Equatable, Sendable {
        let id: String
        let title: String
        let url: String
        /// Two to four panes for a split, in sidebar order; empty otherwise.
        let panes: [(title: String, url: String)]
        let lastSeen: Date?
        /// The solo Pin's device-local icon (`PinRecord.icon`), or the split's
        /// (`PinRecord.splitIcon`).
        var icon: String? = nil

        static func == (lhs: Candidate, rhs: Candidate) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.url == rhs.url && lhs.lastSeen == rhs.lastSeen
                && lhs.icon == rhs.icon
                && lhs.panes.map(\.title) == rhs.panes.map(\.title) && lhs.panes.map(\.url) == rhs.panes.map(\.url)
        }
    }

    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var forest: (scope: PinnedTabScope, lists: [PinOwner: [PinRecord]])?

    func replace(_ forest: DataCorePinForest?) {
        let next = forest.map { (scope: $0.scope, lists: $0.lists) }
        lock.withLock {
            epoch &+= 1
            self.forest = next
        }
    }

    /// The epoch, the scope and the candidates that a place shows; nil
    /// candidates while not loaded.
    func read(_ place: PinPlace) -> (epoch: UInt64, scope: PinnedTabScope?, candidates: [Candidate]?) {
        lock.withLock {
            guard let forest else { return (epoch, nil, nil) }
            let rows = forest.lists[PinOwner.of(place, scope: forest.scope)] ?? []
            return (epoch, forest.scope, Self.candidates(rows))
        }
    }

    static func candidates(_ rows: [PinRecord]) -> [Candidate] {
        PinList.units(of: rows).compactMap { unit in
            guard let first = unit.first else { return nil }
            guard unit.count >= 2 else {
                return Candidate(id: first.id, title: first.searchTitle, url: first.url, panes: [], lastSeen: first.lastSeen,
                                 icon: first.icon)
            }
            let panes = unit.map { (title: $0.searchTitle, url: $0.url) }
            return Candidate(id: first.id, title: panes.map(\.title).joined(separator: " | "), url: first.url,
                             panes: panes, lastSeen: unit.compactMap(\.lastSeen).max(),
                             icon: unit.lazy.compactMap(\.splitIcon).first)
        }
    }
}
