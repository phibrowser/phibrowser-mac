// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The Pin facade over the data core (docs/phi-data-core.md, "The core's Pin
/// adapter (step P1, not wired)"). Step P1: built and tested on real sessions,
/// not wired; `LocalStore.pinStore` still answers the legacy implementation,
/// and step P2 points it here.
///
/// It is the bookmark adapter's shape for Pins. Reads come from the mount's
/// read model as lists whose images are read before they are delivered.
/// Writes run one at a time in the order of their submission, each after the
/// answer of the one before; a write that changed the store is answered once
/// the lists show it. A creation (a unit, an import, a conversion) is planned
/// at submission under one operation (decision C), so its ticket names the IDs
/// at once; every other command goes through the read model's write path,
/// checked against the Pins family's revision. While a scope choice is pending
/// the core refuses every Pin write (`STALE_SCOPE`): the adapter waits for the
/// choice to settle, at most `scopeWait`, and sends the write once more
/// (the coordinator's decision). A scope conversion's new IDs come with the
/// first lists of the new scope (`PinDelivery.remap`): from the answer of the
/// adapter's own `ApplyPinScope` or from the core's `PinScopeApplied` event,
/// and when neither came in time, by the URL rule of the ABI 1.35 host note
/// (`DataCorePinRebind`).
final class DataCorePinStore: PinStore, @unchecked Sendable {
    struct Configuration: Sendable {
        var owners: DataCorePinOwners
        var bookmarkOwners: DataCoreBookmarkOwners
        /// The app's canonical form of a page URL (`canonicalFaviconURLString`).
        var canonicalURL: @Sendable (String) -> String?
        var note: @Sendable (String) -> Void = { _ in }
        var writeAttempts: Int? = nil
        /// How long a write waits for the lists to show the write before it,
        /// and an answer for the lists to show its write.
        var catchUp: Duration = .seconds(2)
        /// How long a write waits for a pending scope choice to settle.
        var scopeWait: Duration = .seconds(2)
        /// How long the first lists of a new scope wait for its new IDs.
        var remapWait: Duration = .seconds(2)
    }

    private struct Mount {
        let model: DataCoreReadModel
        let session: AccountSession
        let store: Data
    }

    /// A creation, planned at its submission. `refill` builds the command
    /// again from the model when it is sent; it is sent when it plans the
    /// same IDs, else the command of the submission is.
    private struct Creation {
        let operation: UUID
        let fill: DataCoreSpaceCommands.Fill
        let refill: @MainActor (DataCorePinForest, Phi_Host_V1_BookmarksSnapshot?) -> DataCoreSpaceCommands.Fill?
        let store: Data
    }

    private struct Queued {
        let write: PinWrite
        let ticket: PinWriteTicket
        let creation: Creation?
        /// For a conversion to a bookmark: the unit's IDs read at submission.
        let affected: [String]
    }

    private struct Answer {
        var outcome: PinWriteAnswer.Outcome
        var revision: Int64?
        var remap = PinIdRemap()
        var affected: [String] = []
        var skipped: [Int] = []
    }

    let configuration: Configuration
    private let mirror: DataCorePinMirror
    private var following: AnyCancellable?
    private let lock = NSLock()
    private var mount: Mount?
    private var queue: [Queued] = []
    private var draining = false
    private var deliveries = 0
    private var attached = 0

    /// Follows the mount's read model as the bookmark adapter does: a model
    /// comes on the main thread, a close from any thread stops the writes at
    /// once, and a late delivery never replaces a newer one.
    init(models: AnyPublisher<DataCoreReadModel?, Never>, configuration: Configuration) {
        self.configuration = configuration
        mirror = DataCorePinMirror(owners: configuration.owners, remapWait: configuration.remapWait)
        following = models.sink { [weak self] model in
            guard let self else { return }
            let sequence = self.lock.withLock { () -> Int in
                self.deliveries += 1
                if model == nil { self.mount = nil }
                return self.deliveries
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.attach(model, sequence: sequence) }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self.attach(model, sequence: sequence) } }
            }
        }
    }

    @MainActor
    private func attach(_ model: DataCoreReadModel?, sequence: Int) {
        let current = lock.withLock { () -> Bool in
            guard sequence > attached else { return false }
            attached = sequence
            mount = model.map { Mount(model: $0, session: $0.session, store: $0.session.mounted.store) }
            return true
        }
        guard current else { return }
        mirror.attach(model)
    }

    /// Whether the Pins family and its images were delivered once.
    @MainActor var isLoaded: Bool { mirror.delivery.value != nil }
    @MainActor var imageRowsRead: Int { mirror.imageRowsRead }
    /// Every delivered forest (nil while not loaded), for the omnibox's
    /// source (`DataCorePinSearchSource`, wired in P2).
    var forests: AnyPublisher<DataCorePinForest?, Never> {
        mirror.delivery.map { $0?.forest }.eraseToAnyPublisher()
    }

    // MARK: Reads

    /// The delivered forest; before the first delivery of a mount, the
    /// model's family as it stands (the bounded cold-start wait read it), so
    /// a window made at bind shows its Pins at once; its images follow.
    @MainActor
    private var currentForest: DataCorePinForest? {
        mirror.delivery.value?.forest ?? mirror.modelForest()
    }

    @MainActor
    func scopeState() -> PinScopeState? {
        currentForest?.state
    }

    @MainActor
    func pins(at place: PinPlace) -> PinList {
        currentForest?.list(at: place) ?? .empty(place)
    }

    /// Nothing until the family and its images are loaded, then the place's
    /// list on subscription and after each change of it. The first list of a
    /// new scope carries the place's owner's new IDs.
    @MainActor
    func pinUpdates(at place: PinPlace) -> AnyPublisher<PinDelivery, Never> {
        var last: (list: PinList, generation: Int64)?
        return mirror.delivery
            .compactMap { $0 }
            .merge(with: mirror.republished)
            .compactMap { delivery -> PinDelivery? in
                let list = delivery.forest.list(at: place)
                var value = PinDelivery(list: list)
                if last == nil {
                    value.remap = delivery.startRemap.ids(for: list.owner).filter { !list.contains($0.key) }
                } else if let previous = last, previous.generation != delivery.forest.generation {
                    value.remap = delivery.remapGeneration == delivery.forest.generation
                        ? delivery.remap.ids(for: list.owner)
                        : DataCorePinRebind.byURL(previous: previous.list.rows, current: list.rows)
                }
                let republished = delivery.republished
                defer { last = (list, delivery.forest.generation) }
                guard republished || value.list != last?.list || !value.remap.isEmpty else { return nil }
                return value
            }
            .eraseToAnyPublisher()
    }

    @MainActor
    func record(id: String) -> PinRecord? {
        currentForest?.records[id]
    }

    func images(of ids: [String]) async -> [String: Data] {
        guard let session = lock.withLock({ self.mount?.session }) else { return [:] }
        var images: [String: Data] = [:]
        var start = 0
        while start < ids.count {
            let batch = Array(ids[start..<min(start + DataCoreBookmarkImages.readLimit, ids.count)])
            guard let answer = try? await session.readRowImages(batch), !answer.rows.isEmpty else { break }
            for (offset, row) in answer.rows.enumerated() {
                if let image = DataCoreBookmarkImages.primary(row) { images[batch[offset]] = image }
            }
            start += answer.rows.count
        }
        return images
    }

    // MARK: Writes

    @discardableResult
    func submit(_ write: PinWrite) -> PinWriteTicket {
        var creation: Creation?
        var affected: [String] = []
        var ticketIds: [String] = []
        if Self.isCreation(write) {
            guard let mount = lock.withLock({ self.mount }) else { return .settled(.refused(.storeUnavailable)) }
            // Planned from the model, which lives on the main actor; the app
            // submits there, a caller elsewhere waits for one main-queue turn.
            var notLoaded = false
            let plan = { () -> (Creation, [String], [String])? in MainActor.assumeIsolated { () -> (Creation, [String], [String])? in
                guard let forest = self.mirror.delivery.value?.forest ?? self.mirror.modelForest() else {
                    notLoaded = true
                    return nil
                }
                guard let refill = self.creationFill(write) else { return nil }
                guard let fill = refill(forest, mount.model.bookmarks) else { return nil }
                let operation = UUID()
                guard let plan = try? mount.session.plannedIDs(operation: operation, fill),
                      case .created(let ids)? = plan.kind else { return nil }
                var ticketIds = ids.ids
                if case .importPins(let entries, let owners) = write {
                    guard let reordered = DataCorePinCommands.importIDs(planned: ids.ids, entries: entries,
                                                                        owners: owners.count) else { return nil }
                    ticketIds = reordered
                }
                var unit: [String] = []
                if case .convertPinToBookmark(let id, _, _, _) = write { unit = forest.unit(of: id).map(\.id) }
                if case .saveAsBookmark(let pinIds, _, _, _, _) = write { unit = pinIds }
                return (Creation(operation: operation, fill: fill, refill: refill, store: mount.store), ticketIds, unit)
            } }
            let planned = Thread.isMainThread ? plan() : DispatchQueue.main.sync(execute: plan)
            guard let planned else { return .settled(.refused(notLoaded ? .storeUnavailable : .notFound)) }
            (creation, ticketIds, affected) = planned
        }
        let ticket = PinWriteTicket(ids: ticketIds)
        lock.withLock { queue.append(Queued(write: write, ticket: ticket, creation: creation, affected: affected)) }
        Task { @MainActor [weak self] in await self?.drain() }
        return ticket
    }

    private static func isCreation(_ write: PinWrite) -> Bool {
        switch write {
        case .create, .importPins, .pinBookmark, .convertBookmarksToPins, .saveAsBookmark, .convertPinToBookmark:
            return true
        default:
            return false
        }
    }

    /// The command of a creation from the forest (and, for a conversion of
    /// bookmarks, the Bookmarks family), or nil when it cannot be built.
    @MainActor
    private func creationFill(_ write: PinWrite)
        -> (@MainActor (DataCorePinForest, Phi_Host_V1_BookmarksSnapshot?) -> DataCoreSpaceCommands.Fill?)? {
        let owners = configuration.owners
        let bookmarkOwners = configuration.bookmarkOwners
        func statements(_ ids: [String], _ bookmarks: Phi_Host_V1_BookmarksSnapshot?)
            -> [(id: String, split: Bool, extraPanes: UInt32)]? {
            guard let bookmarks else { return nil }
            var result: [(id: String, split: Bool, extraPanes: UInt32)] = []
            for id in ids {
                guard let row = bookmarks.bookmarks.first(where: { $0.id == id }), !row.folder else { return nil }
                result.append(row.conversionStatement)
            }
            return result
        }
        switch write {
        case .create(let unit, let place, let position):
            guard (1...PinUnitContent.maximumPanes).contains(unit.panes.count) else { return nil }
            return { forest, _ in
                let list = forest.list(at: place)
                guard let index = list.index(for: position) else { return nil }
                return DataCorePinCommands.create(unit, owner: owners.pinOwner(list.owner),
                                                  generation: forest.generation, index: index)
            }
        case .importPins(let entries, let places):
            guard !entries.isEmpty, !places.isEmpty else { return nil }
            return { forest, _ in
                DataCorePinCommands.importPins(entries, owners: places.map {
                    (owners.pinOwner(PinOwner.of($0, scope: forest.scope)), forest.generation)
                })
            }
        case .pinBookmark(let id, let source, _, let place, let position):
            return { forest, bookmarks in
                let list = forest.list(at: place)
                guard let index = list.index(for: position), let stated = statements([id], bookmarks) else { return nil }
                return AccountSession.bookmarksToPins(stated, source: bookmarkOwners.spaceOwner(source),
                                                      target: owners.pinOwner(list.owner),
                                                      scopeGeneration: forest.generation,
                                                      index: index.map(Int64.init))
            }
        case .convertBookmarksToPins(let ids, let source, let place, let index):
            return { forest, bookmarks in
                guard let stated = statements(ids, bookmarks),
                      DataCorePinCommands.pinCount(stated) <= DataCorePinCommands.conversionLimit else { return nil }
                let list = forest.list(at: place)
                return AccountSession.bookmarksToPins(stated, source: bookmarkOwners.spaceOwner(source),
                                                      target: owners.pinOwner(list.owner),
                                                      scopeGeneration: forest.generation,
                                                      index: Int64(min(max(index, 0), list.rows.count)))
            }
        case .saveAsBookmark(let pinIds, let place, _, let destination, let index):
            return { forest, _ in
                guard let first = pinIds.first, let owner = forest.records[first]?.owner else { return nil }
                _ = place
                return AccountSession.pinToBookmark(first, owner: owners.pinOwner(owner),
                                                    scopeGeneration: forest.generation,
                                                    destination: bookmarkOwners.destination(destination.owner,
                                                                                            destination.parent),
                                                    index: index.map(Int64.init))
            }
        case .convertPinToBookmark(let id, _, let destination, let index):
            return { forest, _ in
                guard let owner = forest.records[id]?.owner else { return nil }
                return AccountSession.pinToBookmark(id, owner: owners.pinOwner(owner),
                                                    scopeGeneration: forest.generation,
                                                    destination: bookmarkOwners.destination(destination.owner,
                                                                                            destination.parent),
                                                    index: Int64(max(index, 0)))
            }
        default:
            return nil
        }
    }

    /// How many submitted writes have not ended.
    var pendingWrites: Int { lock.withLock { queue.count + (draining ? 1 : 0) } }

    /// Waits until the lists show what the read model has loaded, at most
    /// `catchUp`.
    @MainActor
    func caughtUp() async {
        guard let revision = lock.withLock({ mount })?.model.loadedRevision(.pins) else { return }
        await mirror.delivered(atLeast: revision, within: configuration.catchUp)
    }

    @MainActor
    private func drain() async {
        let starts = lock.withLock { () -> Bool in
            guard !draining else { return false }
            draining = true
            return true
        }
        guard starts else { return }
        while let next = lock.withLock({ () -> Queued? in
            guard !queue.isEmpty else {
                draining = false
                return nil
            }
            return queue.removeFirst()
        }) {
            let answer = await perform(next)
            if case .refused = answer.outcome, Self.restoresListsWhenRefused(next.write) { mirror.republish() }
            guard let revision = answer.revision else {
                next.ticket.settle(answer.outcome, remap: answer.remap, affected: answer.affected,
                                   skipped: answer.skipped)
                continue
            }
            mirror.written = max(mirror.written, revision)
            // Answered once the lists show the write, as the bookmark adapter.
            let ticket = next.ticket
            let mirror = self.mirror
            let limit = configuration.catchUp
            Task { @MainActor in
                await mirror.delivered(atLeast: revision, within: limit)
                ticket.settle(answer.outcome, remap: answer.remap, affected: answer.affected, skipped: answer.skipped)
            }
        }
    }

    /// A refused write that a surface may have shown before its answer
    /// delivers the lists again; a mark of the last seen and an image do not.
    static func restoresListsWhenRefused(_ write: PinWrite) -> Bool {
        switch write {
        case .markSeen, .setImage: return false
        default: return true
        }
    }

    @MainActor
    private func perform(_ queued: Queued) async -> Answer {
        guard let mount = lock.withLock({ self.mount }), !mount.model.isEnded else {
            return Answer(outcome: .refused(.storeUnavailable))
        }
        if let creation = queued.creation {
            guard creation.store == mount.store else { return Answer(outcome: .refused(.storeUnavailable)) }
            guard case .create(let unit, _, _) = queued.write, unit.hasIcons else {
                return await create(queued, creation, mount: mount)
            }
            return await holding(mount.model) {
                var answer = await create(queued, creation, mount: mount)
                guard answer.outcome == .taken else { return answer }
                for (id, pane) in zip(queued.ticket.ids, unit.panes) {
                    guard let icon = pane.icon else { continue }
                    answer.revision = await setIcon(id, icon, session: mount.session).revision ?? answer.revision
                }
                if let icon = unit.splitIcon, let first = queued.ticket.ids.first {
                    answer.revision = await setSplitIcon(first, icon, session: mount.session).revision ?? answer.revision
                }
                return answer
            }
        }
        await catchUp(mount.model)
        let owners = configuration.owners
        switch queued.write {
        case .edit(let id, let place, let edit):
            return await scoped(mount.model) { forest in
                guard let row = forest.records[id] else { return .refuse(.notFound) }
                let owner = place.map { PinOwner.of($0, scope: forest.scope) } ?? row.owner
                guard row.owner == owner else { return .refuse(.notFound) }
                return .send(DataCorePinCommands.edit(id: id, owner: owners.pinOwner(owner),
                                                      generation: forest.generation, edit))
            }.plain

        case .delete(let ids, let place):
            return await sequence(mount.model, ids: ids) { forest, id, done in
                guard let row = forest.records[id], row.owner == PinOwner.of(place, scope: forest.scope),
                      !done.contains(id) else { return nil }
                return (DataCorePinCommands.delete(id: id, owner: owners.pinOwner(row.owner),
                                                   generation: forest.generation, onlyThisPane: false),
                        forest.unit(of: id).map(\.id))
            }

        case .deletePanes(let ids, let place):
            return await sequence(mount.model, ids: ids) { forest, id, done in
                guard let row = forest.records[id], !done.contains(id) else { return nil }
                if let place, row.owner != PinOwner.of(place, scope: forest.scope) { return nil }
                return (DataCorePinCommands.delete(id: id, owner: owners.pinOwner(row.owner),
                                                   generation: forest.generation, onlyThisPane: true), [id])
            }

        case .move(let ids, let place, let position):
            return await scoped(mount.model) { forest in
                let list = forest.list(at: place)
                guard let id = ids.first, list.contains(id) else { return .refuse(.notFound) }
                guard let index = list.index(for: position, moving: ids) else { return .refuse(.notFound) }
                let owner = owners.pinOwner(list.owner)
                let remaining = list.rows.filter { !ids.contains($0.id) }.count
                return .send(DataCorePinCommands.transfer(id: id, source: owner, target: owner,
                                                          index: index ?? remaining, partnerHint: nil,
                                                          indexIncludesSource: false, generation: forest.generation))
            }.plain

        case .transfer(let id, let source, let target, let index, let members, let indexIncludesSource):
            var unit: [String] = []
            var targetOwner: PinOwner?
            var answer = await scoped(mount.model) { forest in
                guard let row = forest.records[id], row.owner == PinOwner.of(source, scope: forest.scope) else {
                    return .refuse(.notFound)
                }
                unit = forest.unit(of: id).map(\.id)
                let to = PinOwner.of(target, scope: forest.scope)
                targetOwner = to
                let hint = members.flatMap { $0.count == 2 ? $0.first { $0 != id } : nil }
                return .send(DataCorePinCommands.transfer(id: id, source: owners.pinOwner(row.owner),
                                                          target: owners.pinOwner(to), index: index,
                                                          partnerHint: unit.count == 2 ? hint : nil,
                                                          indexIncludesSource: indexIncludesSource,
                                                          generation: forest.generation))
            }
            if answer.outcome == .taken {
                answer.affected = unit.sorted()
                if let created = answer.created, let targetOwner {
                    answer.remap = DataCorePinAnswers.transferRemap(unit: unit, created: created, target: targetOwner)
                }
            }
            return answer.plain

        case .setSplit(let ids, let layout, let icon):
            guard ids.count >= 2 else { return Answer(outcome: .refused(.failed("a split needs two panes"))) }
            return await holding(mount.model) {
                var answer = await split(mount.model, ids: ids, layout: layout)
                guard answer.outcome == .taken else { return answer }
                answer.revision = await setSplitIcon(ids[0], icon, session: mount.session).revision ?? answer.revision
                return answer
            }

        case .setSplitLayout(let ids, let layout):
            return await scoped(mount.model) { forest in
                guard let first = ids.first, let row = forest.records[first] else { return .refuse(.notFound) }
                // The unit as it stands, with the new layout.
                let current = row.splitPaneIds.count >= 3 ? row.splitPaneIds
                    : [first] + (row.splitPartnerId.map { [$0] } ?? [])
                guard current.count >= 2, let fill = DataCorePinCommands.split(
                    ids: current, owner: owners.pinOwner(row.owner), generation: forest.generation,
                    layout: layout) else { return .refuse(.notFound) }
                return .send(fill)
            }.plain

        case .clearSplit(let ids):
            return await sequence(mount.model, ids: ids) { forest, id, done in
                guard let row = forest.records[id], row.isSplitMember, !done.contains(id) else { return nil }
                return (DataCorePinCommands.split(ids: [id], owner: owners.pinOwner(row.owner),
                                                  generation: forest.generation, layout: nil),
                        forest.unit(of: id).map(\.id))
            }

        case .markSeen(let id, let date):
            guard mount.model.pins?.pins.contains(where: { $0.id == id }) == true else {
                return Answer(outcome: .refused(.notFound))
            }
            do {
                let seen = try await mount.session.markRowSeen(row: id, seenAt: date)
                switch seen.outcome {
                case .marked: return Answer(outcome: .taken, revision: seen.revision)
                case .unchanged: return Answer(outcome: .taken)
                default: return Answer(outcome: .refused(DataCorePinAnswers.refusal(seen.rejection.code)))
                }
            } catch {
                return Answer(outcome: .refused(.failed(String(describing: error))))
            }

        case .setImage(let id, let image, let expectedURL, let onlyIfMissing):
            guard let row = mount.model.pins?.pins.first(where: { $0.id == id }) else {
                return Answer(outcome: .refused(.notFound))
            }
            if let expectedURL {
                guard let expected = configuration.canonicalURL(expectedURL),
                      configuration.canonicalURL(row.url) == expected else { return Answer(outcome: .refused(.notFound)) }
            }
            let write = AccountSession.rowImageWrite(row: id, encoded: image, onlyIfMissing: onlyIfMissing,
                                                     expectedURL: expectedURL == nil ? nil : row.url)
            do {
                let written = try await mount.session.setRowImages([write])
                guard let result = written.results.first else { return Answer(outcome: .refused(.notFound)) }
                switch result.outcome {
                case .changed: return Answer(outcome: .taken, revision: written.revision)
                case .unchanged, .urlMismatch: return Answer(outcome: .refused(.notFound))
                default: return Answer(outcome: .refused(DataCorePinAnswers.refusal(result.rejection.code)))
                }
            } catch {
                return Answer(outcome: .refused(.failed(String(describing: error))))
            }

        case .setIcon(let id, let place, let icon):
            // The row that the place shows; the core refuses a Pin that is not
            // shown and resolves no stale ID (the window rebinds its records
            // with every remap before it writes).
            guard let snapshot = mount.model.pins else { return Answer(outcome: .refused(.storeUnavailable)) }
            let forest = DataCorePinForest.build(snapshot, owners: configuration.owners)
            guard forest.list(at: place).contains(id) else { return Answer(outcome: .refused(.notFound)) }
            return await setIcon(id, icon, session: mount.session)

        case .setSplitIcon(let id, let place, let icon):
            guard let snapshot = mount.model.pins else { return Answer(outcome: .refused(.storeUnavailable)) }
            let forest = DataCorePinForest.build(snapshot, owners: configuration.owners)
            guard forest.list(at: place).contains(id) else { return Answer(outcome: .refused(.notFound)) }
            return await setSplitIcon(id, icon, session: mount.session)

        case .changeScope(let scope):
            return await scoped(mount.model, waitsForScope: false) { forest in
                guard forest.scope != scope || forest.pending != nil else { return .nothing }
                return .send(DataCorePinCommands.changeScope(from: forest.scope, to: scope,
                                                             generation: forest.generation))
            }.plain

        case .cancelScope:
            return await scoped(mount.model, waitsForScope: false) { forest in
                guard let pending = forest.pending else { return .refuse(.notFound) }
                return .send(DataCorePinCommands.cancelScope(pending))
            }.plain

        case .applyScope(let scope, let preferredProfile, let preferredSpace):
            return await apply(mount, scope: scope, preferredProfile: preferredProfile, preferredSpace: preferredSpace)

        case .spaceDeleted, .spaceRebound, .profileDeleted, .profileRemovedForPairingReset:
            // The core's own: `DeleteSpace` deletes a Space's Pins, `RebindSpace`
            // moves its Space-scope Pins, an absent Profile's Pins stay with it
            // (unavailable) and the pairing reset is `ReplaceLocalData`.
            return Answer(outcome: .taken)

        case .create, .importPins, .pinBookmark, .convertBookmarksToPins, .saveAsBookmark, .convertPinToBookmark:
            return Answer(outcome: .refused(.storeUnavailable))
        }
    }

    /// Runs a write and the icons it states, which the core takes as a second
    /// write, and delivers both at once: a row never shows without its icons.
    @MainActor
    private func holding(_ model: DataCoreReadModel, _ writes: () async -> Answer) async -> Answer {
        mirror.hold()
        defer { mirror.release() }
        let answer = await writes()
        if let revision = answer.revision {
            mirror.written = max(mirror.written, revision)
            await catchUp(model)
        }
        return answer
    }

    @MainActor
    private func setIcon(_ id: String, _ icon: String, session: AccountSession) async -> Answer {
        do {
            let set = try await session.setPinIcon(pin: id, icon: DataCorePinIcons.stored(icon))
            switch set.outcome {
            case .set: return Answer(outcome: .taken, revision: set.revision)
            case .unchanged: return Answer(outcome: .taken)
            default: return Answer(outcome: .refused(DataCorePinAnswers.refusal(set.rejection.code)))
            }
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    /// `id` is any member of the split.
    @MainActor
    private func setSplitIcon(_ id: String, _ icon: String?, session: AccountSession) async -> Answer {
        do {
            let set = try await session.setRowIcons(row: id, .pinSplit(icon: icon))
            switch set.outcome {
            case .set: return Answer(outcome: .taken, revision: set.revision)
            case .unchanged: return Answer(outcome: .taken)
            default: return Answer(outcome: .refused(DataCorePinAnswers.refusal(set.rejection.code)))
            }
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    /// Sends a creation under its one operation, without an expected
    /// revision, after a pending scope choice settled; the command is built
    /// again from the model when it plans the same IDs.
    @MainActor
    private func create(_ queued: Queued, _ creation: Creation, mount: Mount) async -> Answer {
        await waitForScope(mount.model)
        var fill = creation.fill
        if let snapshot = mount.model.pins,
           let refill = creation.refill(DataCorePinForest.build(snapshot, owners: configuration.owners),
                                        mount.model.bookmarks),
           let replanned = try? mount.session.plannedIDs(operation: creation.operation, refill),
           let original = try? mount.session.plannedIDs(operation: creation.operation, creation.fill),
           replanned == original {
            fill = refill
        }
        do {
            if case .importPins = queued.write {
                let imported = try await mount.session.importPins(operation: creation.operation, fill)
                var answer = Answer(outcome: DataCorePinAnswers.outcome(imported.outcome),
                                    revision: DataCorePinAnswers.changedRevision(imported.outcome))
                answer.skipped = imported.entries.indices.filter { imported.entries[$0].skipped }
                return answer
            }
            let outcome = try await mount.session.executeSettled(operation: creation.operation, fill)
            var answer = Answer(outcome: DataCorePinAnswers.outcome(outcome),
                                revision: DataCorePinAnswers.changedRevision(outcome))
            if answer.outcome == .taken { answer.affected = queued.affected.sorted() }
            if case .saveAsBookmark(_, _, let content, _, _) = queued.write, answer.outcome == .taken,
               let favicon = content.favicon, case .created(let ids)? = outcome.kind, let id = ids.ids.first {
                // The sidebar's live image goes to the new bookmark, as the
                // legacy two writes made it.
                _ = try? await mount.session.setRowImages([AccountSession.rowImageWrite(row: id, encoded: favicon)])
            }
            return answer
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    private enum Decision {
        case send(DataCoreSpaceCommands.Fill)
        case refuse(PinWriteRefusal)
        case nothing
    }

    /// An answer with what a transfer needs: the created IDs.
    private struct Checked {
        var outcome: PinWriteAnswer.Outcome
        var revision: Int64?
        var created: [String]?
        var remap = PinIdRemap()
        var affected: [String] = []
        var operation: UUID?

        var plain: Answer {
            Answer(outcome: outcome, revision: revision, remap: remap, affected: affected)
        }
    }

    /// One command decided from the forest through the read model's write
    /// path, checked against the Pins family's revision. Refused as
    /// `STALE_SCOPE` (a scope choice is pending), it waits for the choice to
    /// settle and is decided and sent once more.
    @MainActor
    private func scoped(_ model: DataCoreReadModel, waitsForScope: Bool = true,
                        _ decide: @escaping (DataCorePinForest) -> Decision) async -> Checked {
        /// One sending, and whether the core refused it as stale for a
        /// pending scope choice.
        func send() async -> (checked: Checked, stale: Bool) {
            var decision: Decision?
            var operation: UUID?
            let outcome: Phi_Host_V1_Outcome?
            do {
                outcome = try await model.write(attempts: configuration.writeAttempts ?? DataCoreReadModel.writeAttempts,
                                                checkedAgainst: .pins,
                                                decide: {
                    guard let snapshot = model.pins else {
                        decision = .refuse(.storeUnavailable)
                        return nil
                    }
                    let next = decide(DataCorePinForest.build(snapshot, owners: configuration.owners))
                    decision = next
                    if case .send(let fill) = next { return fill }
                    return nil
                }, optimistic: { op, _ in operation = op })
            } catch DataCoreReadModel.WriteError.ended {
                return (Checked(outcome: .refused(.storeUnavailable)), false)
            } catch {
                return (Checked(outcome: .refused(.failed(String(describing: error)))), false)
            }
            guard let outcome else {
                if case .refuse(let refusal)? = decision { return (Checked(outcome: .refused(refusal)), false) }
                return (Checked(outcome: .taken), false)
            }
            var created: [String]?
            if case .created(let ids)? = outcome.kind { created = ids.ids }
            return (Checked(outcome: DataCorePinAnswers.outcome(outcome),
                            revision: DataCorePinAnswers.changedRevision(outcome), created: created,
                            operation: operation),
                    DataCorePinAnswers.isStaleScope(outcome))
        }
        return await Self.sentOnceMoreAfterAScopeChoice(waits: waitsForScope, isStale: { $0.stale },
                                                        wait: { await self.waitForScope(model) },
                                                        send: send).checked
    }

    /// The rule of a write during a pending scope choice (the coordinator's
    /// decision): a sending that the core refuses as stale waits until no
    /// choice is pending (`wait`, at most `scopeWait`) and is sent once more;
    /// the second answer stands, a second refusal included. Without `waits`
    /// the first answer stands.
    static func sentOnceMoreAfterAScopeChoice<Result>(waits: Bool, isStale: (Result) -> Bool,
                                                      wait: () async -> Void,
                                                      send: () async -> Result) async -> Result {
        let first = await send()
        guard waits, isStale(first) else { return first }
        await wait()
        return await send()
    }

    /// Several commands, one for each named row that still needs one, in
    /// order: `command` answers nil for a row that a command before took
    /// with it (its unit is in `done`). Taken when one was taken.
    @MainActor
    private func sequence(_ model: DataCoreReadModel, ids: [String],
                          _ command: @escaping (DataCorePinForest, String, Set<String>)
                            -> (DataCoreSpaceCommands.Fill?, [String])?) async -> Answer {
        var done = Set<String>()
        var affected: [String] = []
        var last: Checked?
        for id in ids {
            await catchUp(model)
            var took: [String] = []
            let checked = await scoped(model) { forest in
                guard let result = command(forest, id, done) else { return .nothing }
                took = result.1
                return result.0.map { .send($0) } ?? .refuse(.notFound)
            }
            if checked.revision != nil {
                done.formUnion(took)
                affected += took
                mirror.written = max(mirror.written, checked.revision ?? 0)
                last = checked
            } else if case .refused = checked.outcome {
                return checked.plain
            }
        }
        guard let last else { return Answer(outcome: .refused(.notFound)) }
        return Answer(outcome: last.outcome, revision: last.revision, affected: affected)
    }

    @MainActor
    private func split(_ model: DataCoreReadModel, ids: [String], layout: String) async -> Answer {
        let owners = configuration.owners
        return await scoped(model) { forest in
            guard let first = ids.first, let row = forest.records[first],
                  ids.allSatisfy({ forest.records[$0]?.owner == row.owner }) else { return .refuse(.notFound) }
            guard let fill = DataCorePinCommands.split(ids: ids, owner: owners.pinOwner(row.owner),
                                                       generation: forest.generation, layout: layout) else {
                return .refuse(.failed("a split has two to four panes"))
            }
            return .send(fill)
        }.plain
    }

    /// `ApplyPinScope` of the pending choice of `scope` (made first with
    /// `ChangePinScope` when none is pending), then its new IDs by owner.
    @MainActor
    private func apply(_ mount: Mount, scope: PinnedTabScope, preferredProfile: String?,
                       preferredSpace: String?) async -> Answer {
        guard let snapshot = mount.model.pins else { return Answer(outcome: .refused(.storeUnavailable)) }
        let forest = DataCorePinForest.build(snapshot, owners: configuration.owners)
        var transition: Data
        var desired: Int64
        if let pending = forest.pending, DataCorePinOwners.scope(pending.target) == scope {
            transition = pending.transition
            desired = pending.desiredRevision
        } else if forest.pending == nil, forest.scope == scope {
            return Answer(outcome: .taken)
        } else {
            let operation = UUID()
            let fill = DataCorePinCommands.changeScope(from: forest.scope, to: scope, generation: forest.generation,
                                                       preferredProfile: preferredProfile,
                                                       preferredSpace: preferredSpace)
            guard let outcome = try? await mount.session.executeSettled(operation: operation, fill) else {
                return Answer(outcome: .refused(.failed("change of scope not sent")))
            }
            guard case .pinScopeRequested? = outcome.kind else {
                return Answer(outcome: DataCorePinAnswers.outcome(outcome) == .taken
                              ? .refused(.failed("no scope requested")) : DataCorePinAnswers.outcome(outcome))
            }
            transition = withUnsafeBytes(of: operation.uuid) { Data($0) }
            desired = outcome.revision
        }
        let operation = UUID()
        do {
            let outcome = try await mount.session.execute(
                operation: operation, DataCorePinCommands.applyScope(transition: transition, desiredRevision: desired))
            var answer = Answer(outcome: DataCorePinAnswers.outcome(outcome),
                                revision: DataCorePinAnswers.changedRevision(outcome))
            if DataCorePinAnswers.isStaleScope(outcome) {
                // The core's follower applied the choice first: the scope is
                // the target once the family shows it, and the follower's
                // event brings the new IDs with the lists.
                let applied = await waitUntil(mount.model) {
                    $0.map { DataCorePinOwners.scope($0.scope) == scope && !$0.hasPending } ?? false
                }
                return Answer(outcome: applied ? .taken : .refused(.staleScope))
            }
            guard answer.outcome == .taken else { return answer }
            let changes = try await mount.session.pinIDChanges(operation: operation)
            if changes.converted {
                answer.remap = DataCorePinAnswers.remap(changes, owners: configuration.owners)
                mirror.recordRemap(answer.remap, revision: outcome.revision)
            }
            // Not converted: the core's follower applied the choice first, and
            // its `PinScopeApplied` event brings the new IDs.
            return answer
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    /// Waits until no scope choice is pending, at most `scopeWait`.
    @MainActor
    private func waitForScope(_ model: DataCoreReadModel) async {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: configuration.scopeWait)
        while model.pins?.hasPending == true, !model.isEnded, clock.now < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits until the model's Pins family satisfies `condition`, at most
    /// `scopeWait`; whether it did.
    @MainActor
    private func waitUntil(_ model: DataCoreReadModel,
                           _ condition: (Phi_Host_V1_PinsSnapshot?) -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: configuration.scopeWait)
        while !condition(model.pins), !model.isEnded, clock.now < end {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition(model.pins)
    }

    @MainActor
    private func catchUp(_ model: DataCoreReadModel) async {
        let written = mirror.written
        guard written > 0 else { return }
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: configuration.catchUp)
        while (model.loadedRevision(.pins) ?? -1) < written, !model.isEnded, clock.now < end {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// What the Pin mirror delivers: the forest, and the new IDs of the scope
/// conversion that made its generation, when the adapter learned them.
struct DataCorePinDelivery {
    let forest: DataCorePinForest
    let remap: PinIdRemap
    /// The generation that `remap` belongs to.
    let remapGeneration: Int64?
    /// The new IDs of the store's last conversion before this mount, for a
    /// subscriber's first list (its old IDs that the list does not hold).
    var startRemap = PinIdRemap()
    var republished = false
}

/// The Pin adapter's read side on the main actor: the forest with its
/// images, the image cache by row and revision, and the new IDs of scope
/// conversions.
@MainActor
final class DataCorePinMirror {
    let owners: DataCorePinOwners
    let remapWait: Duration
    let delivery = CurrentValueSubject<DataCorePinDelivery?, Never>(nil)
    let republished = PassthroughSubject<DataCorePinDelivery, Never>()
    var written: Int64 = 0
    private(set) var deliveredRevision: Int64 = 0
    private(set) var imageRowsRead = 0

    private var model: DataCoreReadModel?
    private var subscription: AnyCancellable?
    private var generation = 0
    private var reading = false
    private var again = false
    private var holds = 0
    private var cache: [String: (revision: Int64, image: Data?)] = [:]
    /// The new IDs of conversions by their revision, until a delivery of a
    /// new scope takes them.
    private var remaps: [(revision: Int64, remap: PinIdRemap)] = []
    private var startRemap = PinIdRemap()

    nonisolated init(owners: DataCorePinOwners, remapWait: Duration) {
        self.owners = owners
        self.remapWait = remapWait
    }

    /// The model's Pins family without images, nil while not loaded.
    func modelForest() -> DataCorePinForest? {
        model?.pins.map { DataCorePinForest.build($0, owners: owners) }
    }

    func republish() {
        if var current = delivery.value {
            current.republished = true
            republished.send(current)
        }
    }

    func recordRemap(_ remap: PinIdRemap, revision: Int64) {
        remaps.append((revision, remap))
    }

    /// Delivers nothing until `release`.
    func hold() {
        holds += 1
    }

    func release() {
        holds -= 1
        refresh()
    }

    func delivered(atLeast revision: Int64, within limit: Duration) async {
        let generation = self.generation
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: limit)
        while deliveredRevision < revision, generation == self.generation, model?.isEnded == false, clock.now < end {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func attach(_ model: DataCoreReadModel?) {
        guard model !== self.model else { return }
        generation += 1
        self.model = model
        subscription = nil
        cache = [:]
        reading = false
        again = false
        written = 0
        deliveredRevision = 0
        remaps = []
        startRemap = PinIdRemap()
        delivery.send(nil)
        guard let model else { return }
        let session = model.session
        let owners = self.owners
        let generation = self.generation
        // The core's own application of a scope choice: its new IDs.
        session.onPinScopeApplied { [weak self] applied in
            Task {
                guard let changes = try? await session.pinIDChanges(operation: applied.operation) else { return }
                await MainActor.run {
                    guard let self, generation == self.generation else { return }
                    self.recordRemap(DataCorePinAnswers.remap(changes, owners: owners), revision: applied.revision)
                }
            }
        }
        subscription = model.published
            .filter { $0 == .pins }
            .map { _ in () }
            .prepend(())
            .sink { [weak self] in self?.refresh() }
    }

    private func refresh() {
        guard let model, holds == 0 else { return }
        if reading {
            again = true
            return
        }
        reading = true
        let generation = self.generation
        Task { @MainActor [weak self] in
            while let self, generation == self.generation {
                self.again = false
                if self.holds == 0, let snapshot = model.pins {
                    let revision = model.loadedRevision(.pins) ?? 0
                    if self.delivery.value == nil {
                        // The first list of a mount goes out before its images
                        // (decision G: the restored windows match their Pins at
                        // bind); the images follow with the next delivery.
                        let first = DataCorePinForest.build(snapshot, owners: self.owners,
                                                            favicon: { self.cache[$0.id]?.image })
                        await self.deliver(first, revision: revision, generation: generation)
                        guard generation == self.generation else { return }
                    }
                    await self.readImages(snapshot, session: model.session, generation: generation)
                    guard generation == self.generation else { return }
                    let forest = DataCorePinForest.build(snapshot, owners: self.owners,
                                                         favicon: { self.cache[$0.id]?.image })
                    await self.deliver(forest, revision: revision, generation: generation)
                    guard generation == self.generation else { return }
                }
                if !self.again {
                    self.reading = false
                    return
                }
            }
        }
    }

    /// The first lists of a new scope wait, at most `remapWait`, for the
    /// conversion's new IDs (the adapter's `ApplyPinScope` or the core's
    /// event) and come with them; without them a subscriber rebinds by URL.
    private func deliver(_ forest: DataCorePinForest, revision: Int64, generation: Int) async {
        let previous = delivery.value
        var remap = previous?.remap ?? PinIdRemap()
        var remapGeneration = previous?.remapGeneration
        if let previous, previous.forest.generation != forest.generation {
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: remapWait)
            while !remaps.contains(where: { $0.revision <= revision }), generation == self.generation,
                  clock.now < end {
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard generation == self.generation else { return }
            let taken = remaps.filter { $0.revision <= revision }
            remaps.removeAll { $0.revision <= revision }
            if !taken.isEmpty {
                remap = PinIdRemap()
                for entry in taken {
                    for (owner, map) in entry.remap.byOwner { remap.byOwner[owner, default: [:]].merge(map) { $1 } }
                }
                remapGeneration = forest.generation
            }
        } else if previous == nil {
            // ABI 1.36: the store's last completed conversion, read at a
            // mount's first lists, gives the IDs of an application that an
            // earlier mount announced (a host that missed its event). Its old
            // IDs that the lists no longer hold are rebound with the first
            // list; an ID that is still there is not touched.
            remaps.removeAll()
            startRemap = await lastConversion(generation: generation)
            guard generation == self.generation else { return }
        }
        if previous?.forest != forest || previous == nil {
            delivery.send(DataCorePinDelivery(forest: forest, remap: remap, remapGeneration: remapGeneration,
                                              startRemap: startRemap))
        }
        deliveredRevision = max(deliveredRevision, revision)
    }

    /// The new IDs of the store's last completed scope conversion, empty
    /// when none completed or the read failed.
    private func lastConversion(generation: Int) async -> PinIdRemap {
        guard let session = model?.session,
              let last = try? await session.lastPinScopeConversion(), last.converted,
              let changes = try? await session.pinIDChanges(operation: last.operation) else { return PinIdRemap() }
        return DataCorePinAnswers.remap(changes, owners: owners)
    }

    private func readImages(_ snapshot: Phi_Host_V1_PinsSnapshot, session: AccountSession, generation: Int) async {
        var wanted: [String] = []
        var live = Set<String>()
        for row in snapshot.pins {
            live.insert(row.id)
            if !row.imagePrimary {
                cache[row.id] = (row.revision, nil)
            } else if cache[row.id]?.revision != row.revision {
                wanted.append(row.id)
            }
        }
        cache = cache.filter { live.contains($0.key) }
        var start = 0
        while start < wanted.count {
            let batch = Array(wanted[start..<min(start + DataCoreBookmarkImages.readLimit, wanted.count)])
            guard let answer = try? await session.readRowImages(batch), generation == self.generation,
                  !answer.rows.isEmpty else { return }
            for (offset, row) in answer.rows.enumerated() {
                cache[batch[offset]] = (row.revision, DataCoreBookmarkImages.primary(row))
            }
            imageRowsRead += answer.rows.count
            start += answer.rows.count
        }
    }
}
