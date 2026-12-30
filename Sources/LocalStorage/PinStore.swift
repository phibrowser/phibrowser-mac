// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation

// The Pin facade (docs/phi-data-core.md, "The Pin facade"). Every Pin row the
// app reads or writes goes through `PinStore`. Its one implementation is the
// data core's adapter (`DataCorePinStore`, since step P2), in every build; the
// legacy implementation was removed when the open-source build moved to the
// core. Nothing here names SwiftData or the core, so the hostless adapter
// package and the harnesses compile it as it is.

enum PinnedTabScope: String, CaseIterable, Identifiable {
    case space
    case profile
    case app

    var id: String { rawValue }

    var hierarchyLevel: Int {
        switch self {
        case .space: 0
        case .profile: 1
        case .app: 2
        }
    }
}

/// Where a window stands: the Profile and Space that the app knows for it.
/// The scope decides which owner's list the place shows.
struct PinPlace: Hashable, Sendable {
    let profileId: String
    let spaceId: String
}

/// The owner of one Pin list (the core's `PinOwner`).
enum PinOwner: Hashable, Sendable {
    case app
    case profile(String)
    case space(profileId: String, spaceId: String)

    /// The owner whose list a place shows at a scope.
    static func of(_ place: PinPlace, scope: PinnedTabScope) -> PinOwner {
        switch scope {
        case .space: return .space(profileId: place.profileId, spaceId: place.spaceId)
        case .profile: return .profile(place.profileId)
        case .app: return .app
        }
    }

    /// The legacy store's owner columns: a Profile ID, a Space ID, both nil
    /// for the app. Nil for owner columns that name no owner.
    static func legacy(profileId: String?, spaceId: String?) -> PinOwner? {
        switch (profileId, spaceId) {
        case (nil, nil): return .app
        case (let profileId?, nil): return .profile(profileId)
        case (let profileId?, let spaceId?): return .space(profileId: profileId, spaceId: spaceId)
        case (nil, _?): return nil
        }
    }

    var profileId: String? {
        switch self {
        case .app: return nil
        case .profile(let profileId), .space(let profileId, _): return profileId
        }
    }
}

/// A Pin as the store delivers it.
struct PinRecord: Equatable, Sendable {
    let id: String
    let owner: PinOwner
    let url: String
    let title: String
    /// The row's place in its owner's list.
    let index: Int
    /// The other pane of a split of two.
    let splitPartnerId: String?
    /// Every pane of a split of three or four, this one included; empty
    /// otherwise. The core's rows carry it once its wider splits land
    /// (decision A).
    let splitPaneIds: [String]
    let layout: String?
    let lastSeen: Date?
    /// The icon the user picked for this Pin on this device (a picker value,
    /// for example `"emoji:1F680"`); nil shows the page's favicon. Not synced:
    /// the core keeps it as device-local data of the Pin row (ABI 1.37).
    let icon: String?
    /// The row's image. The core keeps images apart from the rows
    /// (`ReadRowImages`); its adapter resolves them, cached by the row's
    /// revision, before it delivers a list.
    let favicon: Data?
    /// The legacy lineage. Internal to the core, which delivers nil.
    let lineageId: String?
    /// The creation date (the HTML export; the core's Pin rows carry it
    /// since ABI 1.35).
    let createdDate: Date?
    /// The title that the omnibox searches and shows in place of `title`,
    /// which the Pin grid shows. Only a Pin of an imported legacy store has
    /// one (ABI 1.70).
    var overrideTitle: String?
    /// The icon the user picked for the Pin's whole split on this device; nil
    /// shows the panes. Not synced (ABI 1.74).
    var splitIcon: String?

    var searchTitle: String {
        overrideTitle.flatMap { $0.isEmpty ? nil : $0 } ?? title
    }

    var isSplitMember: Bool {
        splitPartnerId?.isEmpty == false || !splitPaneIds.isEmpty
    }
}

/// The Pins one place shows, in their order.
struct PinList: Equatable, Sendable {
    let place: PinPlace
    let scope: PinnedTabScope
    let rows: [PinRecord]

    static func empty(_ place: PinPlace, scope: PinnedTabScope = .profile) -> PinList {
        PinList(place: place, scope: scope, rows: [])
    }

    var owner: PinOwner { PinOwner.of(place, scope: scope) }

    func record(_ id: String) -> PinRecord? {
        rows.first { $0.id == id }
    }

    func contains(_ id: String) -> Bool {
        rows.contains { $0.id == id }
    }

    /// The units in list order, as the Library shows them: a solo Pin is one
    /// row; a split is the row and then its other panes in list order. A
    /// wider split is named by any member's pane list, a pair by either
    /// side's partner link; a pane that names a row the list does not hold
    /// stands alone.
    func units() -> [[PinRecord]] {
        Self.units(of: rows)
    }

    static func units(of rows: [PinRecord]) -> [[PinRecord]] {
        let sorted = rows.sorted { ($0.index, $0.id) < ($1.index, $1.id) }
        let byId = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var consumed = Set<String>()
        return sorted.compactMap { row in
            guard consumed.insert(row.id).inserted else { return nil }
            let listedIds = row.splitPaneIds.isEmpty
                ? sorted.first(where: { $0.splitPaneIds.contains(row.id) })?.splitPaneIds ?? []
                : row.splitPaneIds
            let listed = sorted.filter { listedIds.contains($0.id) && $0.id != row.id && !consumed.contains($0.id) }
            if !listed.isEmpty {
                listed.forEach { consumed.insert($0.id) }
                return [row] + listed
            }
            let linked = row.splitPartnerId.flatMap { byId[$0] }
                ?? sorted.first { $0.splitPartnerId == row.id }
            guard let partner = linked, !consumed.contains(partner.id) else { return [row] }
            consumed.insert(partner.id)
            return [row, partner]
        }
    }

    /// The core's index for a creation or a move at `position`: the place in
    /// the list without the rows that move. Nil appends. An anchor that the
    /// list does not hold is nil as well (the legacy store refuses it).
    func index(for position: PinPosition, moving ids: [String] = []) -> Int?? {
        let moving = Set(ids)
        let remaining = rows.filter { !moving.contains($0.id) }
        switch position {
        case .after(nil):
            return .some(0)
        case .after(let anchor?):
            guard let place = remaining.firstIndex(where: { $0.id == anchor }) else { return nil }
            return .some(place + 1)
        case .index(nil):
            return .some(nil)
        case .index(let index?):
            return .some(min(max(index, 0), remaining.count))
        }
    }
}

/// Old Pin IDs and the IDs that replace them, by the owner of the new rows.
/// A scope application that narrows the scope copies one row to several
/// owners, so an old ID can have one new ID in each owner.
struct PinIdRemap: Equatable, Sendable {
    var byOwner: [PinOwner: [String: String]] = [:]

    var isEmpty: Bool { byOwner.values.allSatisfy(\.isEmpty) }

    /// The replacements that a place sees: those in its owner.
    func ids(for owner: PinOwner) -> [String: String] {
        byOwner[owner] ?? [:]
    }

    /// Every replacement of a write that has one target owner.
    var single: [String: String] {
        byOwner.values.reduce(into: [:]) { result, map in
            result.merge(map) { first, _ in first }
        }
    }
}

/// What a list subscription delivers: the list, and the IDs that a scope
/// application replaced in this place's owner since the last delivery
/// (decision B). A delivery's remap names old IDs that the list no longer
/// holds and new IDs that it holds.
struct PinDelivery: Equatable, Sendable {
    let list: PinList
    var remap: [String: String] = [:]
}

/// Where a creation or a move lands. `after(nil)` is the first place, as the
/// app's sidebar anchors put it; `index(nil)` appends. The legacy store
/// resolves an anchor when the write runs, after the writes before it; the
/// core's adapter translates it with `PinList.index(for:moving:)`.
enum PinPosition: Hashable, Sendable {
    case after(String?)
    case index(Int?)
}

/// One pane of a new Pin. `url` is what a tab shows or a user typed; the
/// store parses it. `icon` is the pane's custom icon.
struct PinContent: Equatable, Sendable {
    var url: String
    var title: String
    var icon: String?
}

/// A new unit: one pane, or a split of two to four panes with its layout
/// (decision A: the core takes splits of two to four panes) and its icon.
struct PinUnitContent: Equatable, Sendable {
    var panes: [PinContent]
    var layout: String?
    var splitIcon: String?

    init(_ panes: [PinContent], layout: String? = nil, splitIcon: String? = nil) {
        self.panes = panes
        self.layout = layout
        self.splitIcon = splitIcon
    }

    var hasIcons: Bool { splitIcon != nil || panes.contains { $0.icon != nil } }

    static let maximumPanes = 4
}

/// An edit of one row. A nil member keeps its value.
struct PinEdit: Equatable, Sendable {
    var url: String?
    var title: String?
}

/// One entry of a browser migration's Pins (the core's `ImportPins` entry).
/// The lineage keys are the planner's; the legacy store writes them as the
/// rows' lineage so that every owner's copy of an entry shares one, and the
/// core mints its own.
struct PinImportEntry: Equatable, Sendable {
    var primary: PinContent
    var secondary: PinContent?
    var layout: String?
    var lineageKey: String
    var secondaryLineageKey: String?
}

/// The scope that the Pins have, and a choice of another one that is not
/// applied yet (the core's `pending`).
struct PinScopeState: Equatable, Sendable {
    let scope: PinnedTabScope
    let pending: PinnedTabScope?
}

/// A write, one for each core command that it becomes in step P2. Writes are
/// submitted in order and run in that order.
enum PinWrite: Equatable, Sendable {
    /// `CreatePins`: one unit of one to four panes, then the icons it states.
    /// Answers one ID for each pane, in order, at submission.
    case create(PinUnitContent, at: PinPlace, position: PinPosition)
    /// `EditPin`. A nil place names the row exactly in the active scope (the
    /// agent API); a place resolves a row that a scope application replaced
    /// in that place's owner (the legacy store's lineage; the core answers
    /// `STALE_SCOPE` or not found).
    case edit(id: String, at: PinPlace?, PinEdit)
    /// `DeletePin` of each named row's whole unit, in one transaction. Rows
    /// that are gone already are left out. Answers the removed IDs.
    case delete(ids: [String], at: PinPlace)
    /// `DeletePin` naming the pane: the named rows go, the rest of their unit
    /// stays split when two or more panes remain. A nil place names the row
    /// exactly in the active scope (the agent API).
    case deletePanes(ids: [String], at: PinPlace?)
    /// `TransferPin` inside one owner: the rows (one unit, in their order)
    /// move together to `position`.
    case move(ids: [String], at: PinPlace, position: PinPosition)
    /// `TransferPin` between places. Between two owners the rows get new IDs,
    /// known only from the answer (`remap`); inside one owner it reorders.
    /// `members` names the unit when the app knows it better than the store;
    /// `indexIncludesSource` says that `index` counts the moving rows.
    /// Answers the moved unit's old IDs (`affected`).
    case transfer(id: String, from: PinPlace, to: PinPlace, index: Int, members: [String]?,
                  indexIncludesSource: Bool)
    /// `SetPinSplit`: the rows form one split in this order with the layout,
    /// shown with `icon` (nil shows the panes).
    case setSplit(ids: [String], layout: String, icon: String? = nil)
    /// `SetPinSplit(unsplit)`.
    case clearSplit(ids: [String])
    /// `SetPinSplit` with the members as they are and a new layout.
    case setSplitLayout(ids: [String], layout: String)
    /// The work `MarkRowSeen`.
    case markSeen(id: String, at: Date)
    /// The icon the user picked for a Pin on this device, or `"default"` for
    /// the page's favicon; not published. A place resolves a row that a scope
    /// application replaced in that place's owner, as `edit` does. No core
    /// member yet: in P2 a device-local write of the Pin row, shaped like
    /// `MarkRowSeen` (open point 52 of the core's M5 plan).
    case setIcon(id: String, at: PinPlace, icon: String)
    /// The icon the user picked on this device for the whole split that a Pin
    /// is in; nil shows the panes. The work `SetRowIcons`.
    case setSplitIcon(id: String, at: PinPlace, icon: String?)
    /// The work `SetRowImages`. `expectedURL` limits the write to a row whose
    /// URL is still that page; `onlyIfMissing` to a row without an image.
    case setImage(id: String, image: Data, expectedURL: String?, onlyIfMissing: Bool)
    /// `ChangePinScope`: the user's choice of a scope, applied later.
    case changeScope(to: PinnedTabScope)
    /// `CancelPinScope`: takes back the last choice that is not applied.
    case cancelScope
    /// `ApplyPinScope`: applies the choice. Answers the replaced IDs by owner
    /// (decision B), which every subscribed place also gets with its next
    /// delivery. Refused `scopeApplicationBlocked` while a browser migration
    /// runs.
    case applyScope(to: PinnedTabScope, preferredProfileId: String?, preferredSpaceId: String?)
    /// `ImportPins`: every owner gets a copy of every entry. Answers, for
    /// each owner in order, one ID for each entry's first page and then one
    /// for its second, at submission; a page whose URL cannot be read has an
    /// empty ID, and `skipped` names the entries whose first page is left
    /// out. The legacy store still writes such an entry's second page alone,
    /// as the runner's row-by-row writes did; the core skips the entry.
    case importPins([PinImportEntry], owners: [PinPlace])
    /// `ConvertBookmarksToPins` of one bookmark from the sidebar, which carries
    /// the bookmark's icons. Answers the Pins' IDs at submission. Until P2 (decision F): the core's bookmark
    /// deletion, then the unit at `position`, the deletion undone when the unit
    /// is not written.
    case pinBookmark(id: String, owner: BookmarkOwner, PinUnitContent, at: PinPlace, position: PinPosition)
    /// `ConvertBookmarksToPins` from the Library: the bookmarks become Pins at
    /// `index` of the place. Until P2 (decision F): the core's deletion of the
    /// bookmarks, then the Pins in one transaction, the deletion undone when
    /// the Pins are not written.
    case convertBookmarksToPins(ids: [String], from: BookmarkOwner, to: PinPlace, index: Int)
    /// `ConvertPinToBookmark` from the sidebar: the bookmark is created with
    /// the app's content (the live favicon) and the Pins' icons, then the named
    /// Pins go (a solo Pin, or every pane of a split). Answers the bookmark's ID at
    /// submission. Until P2 (decision F): the core's creation first, deleted
    /// again when the Pins' removal is not taken.
    case saveAsBookmark(pinIds: [String], at: PinPlace, BookmarkContent, to: BookmarkDestination, index: Int?)
    /// `ConvertPinToBookmark` from the Library: the Pin's unit becomes one
    /// bookmark. Answers the bookmark's ID at submission and the removed Pins'
    /// IDs (`affected`). Until P2 (decision F): the core's creation first,
    /// deleted again when the unit's removal is not taken.
    case convertPinToBookmark(id: String, from: PinPlace, to: BookmarkDestination, index: Int)
    /// The Pin rows of a Space that the core deleted (its bookmark tree went
    /// with the core's `DeleteSpace` since step B2). None in P2: the core's
    /// `DeleteSpace` deletes them.
    case spaceDeleted(spaceId: String)
    /// The Pin rows (Space scope) of a Space that the core bound to another
    /// Profile (its bookmark tree moved with the core's `RebindSpace` since step
    /// B2). None in P2: the core's `RebindSpace` moves them.
    case spaceRebound(spaceId: String, profileId: String)
    /// The rows that a deleted native Profile leaves. No command in P2 while
    /// Profiles stay legacy (open point 43 of the core).
    case profileDeleted(profileId: String, hiddenSpaceIds: [String])
    /// The rows of a Profile that the pairing reset deleted. The core's
    /// `replaceLocalData` in P2.
    case profileRemovedForPairingReset(profileId: String)
}

/// Why a write was not taken.
enum PinWriteRefusal: Error, Equatable, Sendable {
    case invalidURL
    case notFound
    /// The row is not in the active scope (a backup of an earlier scope).
    case notInActiveScope
    /// A choice of scope is pending, or the write was prepared under an
    /// older scope generation (the core's `STALE_SCOPE`). The legacy store
    /// never answers it.
    case staleScope
    /// A browser migration runs (the core's `SCOPE_APPLICATION_BLOCKED`).
    case scopeApplicationBlocked
    case storeUnavailable
    case failed(String)
}

/// The answer to one write.
struct PinWriteAnswer: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case taken
        case refused(PinWriteRefusal)
    }

    let outcome: Outcome
    /// The IDs of what the write creates, in the order the write names them.
    let ids: [String]
    /// The IDs that the write replaced (a transfer between owners, a scope
    /// application).
    var remap = PinIdRemap()
    /// The IDs that the write took away or moved: a deletion's removed rows,
    /// a transfer's source unit, a conversion's removed Pins.
    var affected: [String] = []
    /// For an import: the entries that were not written.
    var skipped: [Int] = []

    var isTaken: Bool { outcome == .taken }
}

/// A submitted write. A creation's IDs are known at once, before the write is
/// durable: the legacy store mints them here, the core plans them (open point
/// 19, decision C: one fixed operation without an expected revision, so a
/// planned ID never changes). A caller binds these IDs and no others; IDs
/// that a write replaces are bound from the answer.
final class PinWriteTicket: @unchecked Sendable {
    let ids: [String]
    private let lock = NSLock()
    private var answer: PinWriteAnswer?
    private var waiters: [CheckedContinuation<PinWriteAnswer, Never>] = []

    init(ids: [String] = []) {
        self.ids = ids
    }

    /// A ticket whose answer is already known.
    static func settled(ids: [String] = [], _ outcome: PinWriteAnswer.Outcome) -> PinWriteTicket {
        let ticket = PinWriteTicket(ids: ids)
        ticket.settle(outcome)
        return ticket
    }

    /// Records the answer; only the first one counts.
    func settle(_ outcome: PinWriteAnswer.Outcome, remap: PinIdRemap = PinIdRemap(),
                affected: [String] = [], skipped: [Int] = []) {
        lock.lock()
        guard answer == nil else {
            lock.unlock()
            return
        }
        let settled = PinWriteAnswer(outcome: outcome, ids: ids, remap: remap, affected: affected, skipped: skipped)
        answer = settled
        let resumed = waiters
        waiters = []
        lock.unlock()
        resumed.forEach { $0.resume(returning: settled) }
    }

    /// The answer, once the write ran.
    var settledAnswer: PinWriteAnswer? {
        lock.lock()
        defer { lock.unlock() }
        return answer
    }

    func answer() async -> PinWriteAnswer {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let answer {
                lock.unlock()
                continuation.resume(returning: answer)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}

/// The Pin facade. Reads happen on the main actor; writes are submitted on
/// the main thread, and their answers come from any thread.
protocol PinStore: AnyObject {
    /// The scope and a pending choice; nil while the store cannot be read.
    @MainActor func scopeState() -> PinScopeState?
    /// The Pins that a place shows now.
    @MainActor func pins(at place: PinPlace) -> PinList
    /// The Pins that a place shows now and after every change, delivered on
    /// the main queue; the first delivery comes on subscription.
    @MainActor func pinUpdates(at place: PinPlace) -> AnyPublisher<PinDelivery, Never>
    /// One row of the active scope, of any owner.
    @MainActor func record(id: String) -> PinRecord?
    /// Submits a write. Writes run in the order of submission.
    @discardableResult
    func submit(_ write: PinWrite) -> PinWriteTicket
    /// The work `ReadRowImages`.
    func images(of ids: [String]) async -> [String: Data]
}

extension PinStore {
    func perform(_ write: PinWrite) async -> PinWriteAnswer {
        await submit(write).answer()
    }

    /// The scope, `.profile` while the store cannot be read, as the legacy
    /// reader showed it.
    @MainActor var displayedScope: PinnedTabScope {
        scopeState()?.scope ?? .profile
    }

    /// The owner of a place at the current scope; nil while the store cannot
    /// be read.
    @MainActor func owner(of place: PinPlace) -> PinOwner? {
        scopeState().map { PinOwner.of(place, scope: $0.scope) }
    }

    /// `perform` for a throwing flow: a refusal is thrown.
    @discardableResult
    func performThrowing(_ write: PinWrite) async throws -> PinWriteAnswer {
        let answer = await perform(write)
        if case .refused(let refusal) = answer.outcome { throw refusal }
        return answer
    }
}
