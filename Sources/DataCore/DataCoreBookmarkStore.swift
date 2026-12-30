// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The bookmark facade over the data core (docs/phi-data-core.md, "The core's
/// bookmark adapter"). Since step B2 `LocalStore.bookmarkStore` answers the
/// account's one instance (`AccountDataCore.bookmarkStore`); the open-source
/// build keeps the legacy implementation.
///
/// Reads come from the mount's read model, as trees whose images are read
/// before they are delivered. Writes run one at a time in the order of their
/// submission: each after the answer of the one before, and a write decided
/// from the tree after the model shows that answer. A creation is planned at
/// submission under one operation without an expected revision (decision C),
/// so its ticket names the IDs at once; every other command goes through the
/// read model's write path, checked against the Bookmarks family's revision.
/// A structural write that is not taken delivers the core's trees again, so
/// a surface that showed its change before the answer goes back to them.
final class DataCoreBookmarkStore: BookmarkStore, @unchecked Sendable {
    struct Configuration: Sendable {
        var owners: DataCoreBookmarkOwners
        var importedFolders: DataCoreImportedFolders
        /// The app's canonical form of a page URL (`canonicalFaviconURLString`),
        /// which the image guard compares as the legacy store did.
        var canonicalURL: @Sendable (String) -> String?
        /// Where the adapter reports what it dropped (B2: `AppLogWarn`).
        var note: @Sendable (String) -> Void = { _ in }
        /// Attempts after `STALE_REVISION`; nil: the read model's own.
        var writeAttempts: Int? = nil
        /// How long a write that is decided from the tree waits for the model
        /// to show the answer of the write before it.
        var catchUp: Duration = .seconds(2)
    }

    private struct Mount {
        let model: DataCoreReadModel
        let session: AccountSession
        let store: Data
    }

    /// A creation, planned at its submission.
    private struct Creation {
        let operation: UUID
        let fill: DataCoreSpaceCommands.Fill
        let store: Data
    }

    private struct Queued {
        let write: BookmarkWrite
        let ticket: BookmarkWriteTicket
        let creation: Creation?
    }

    private struct Answer {
        var outcome: BookmarkWriteAnswer.Outcome
        var skipped: [Int] = []
        /// The view revision of a change that the write made.
        var revision: Int64?
    }

    let configuration: Configuration
    private let mirror: DataCoreBookmarkMirror
    /// The forest as the mirror delivers it (nil while not loaded), for the
    /// readers outside the main actor (`trees`).
    private let delivered: CurrentValueSubject<DataCoreBookmarkForest?, Never>
    private var following: AnyCancellable?

    private let lock = NSLock()
    private var mount: Mount?
    private var queue: [Queued] = []
    private var draining = false
    /// Counts the read models that `models` delivered, so that a delivery
    /// that reaches the main actor late never replaces a newer one.
    private var deliveries = 0
    private var attached = 0

    /// Follows the mount's current read model (`AccountDataCore.readModels`).
    /// A model comes on the main thread; a close sends nil from any thread,
    /// which stops the writes at once and reaches the reads on the main actor.
    /// It can be made on any thread.
    init(models: AnyPublisher<DataCoreReadModel?, Never>, configuration: Configuration) {
        self.configuration = configuration
        let delivered = CurrentValueSubject<DataCoreBookmarkForest?, Never>(nil)
        self.delivered = delivered
        mirror = DataCoreBookmarkMirror(owners: configuration.owners, delivered: delivered)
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
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.attach(model, sequence: sequence) }
                }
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

    /// Every tree of the mounted store after each delivery, nil while not
    /// loaded; sent on the main thread. The omnibox's bookmark source follows
    /// it (`OmniboxBookmarkSource`).
    var trees: AnyPublisher<[BookmarkOwner: BookmarkTree]?, Never> {
        delivered.map { $0?.trees }.eraseToAnyPublisher()
    }

    /// Whether the Bookmarks family and its images were delivered once.
    @MainActor var isLoaded: Bool { mirror.forest.value != nil }

    /// Rows whose images were read so far (a witness of the cache).
    @MainActor var imageRowsRead: Int { mirror.imageRowsRead }

    // MARK: Reads

    @MainActor
    func tree(of owner: BookmarkOwner) -> BookmarkTree {
        mirror.forest.value?.tree(of: owner) ?? .empty(owner)
    }

    /// Nothing until the family is loaded with its images, then the owner's
    /// tree on subscription and after each change of it.
    /// A structural write that was not taken delivers the tree again
    /// (`DataCoreBookmarkMirror.republish`), equal or not.
    @MainActor
    func treeUpdates(of owner: BookmarkOwner) -> AnyPublisher<BookmarkTreeDelivery, Never> {
        mirror.forest
            .compactMap { $0?.tree(of: owner) }
            .removeDuplicates()
            .merge(with: mirror.republished.map { $0.tree(of: owner) })
            .map { BookmarkTreeDelivery.tree($0) }
            .eraseToAnyPublisher()
    }

    @MainActor
    func record(id: String) -> BookmarkRecord? {
        mirror.forest.value?.records[id]
    }

    func images(of ids: [String]) async -> [String: Data] {
        guard let session = lock.withLock({ self.mount?.session }) else { return [:] }
        let bookmarks = await MainActor.run { [mirror] in
            ids.filter { mirror.forest.value?.records[$0]?.isFolder == false }
        }
        var images: [String: Data] = [:]
        var start = 0
        while start < bookmarks.count {
            let batch = Array(bookmarks[start..<min(start + DataCoreBookmarkImages.readLimit, bookmarks.count)])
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
    func submit(_ write: BookmarkWrite) -> BookmarkWriteTicket {
        if case .copy(let rows, _, _, _) = write {
            guard !rows.isEmpty else { return .settled(.refused(.notFound)) }
            // Decision D: a copy of more than 1,000 rows is refused.
            guard rows.count <= BookmarkTree.cloneLimit else {
                return .settled(.refused(.tooManyRows(limit: BookmarkTree.cloneLimit)))
            }
        }
        var dropped = false
        let creation = creationFill(write, dropped: &dropped)
        if dropped {
            configuration.note("[DataCoreBookmarkStore] panes after the fourth were not written: a bookmark has at most four")
        }
        var planned: Creation?
        let ticket: BookmarkWriteTicket
        if let creation {
            guard let mount = lock.withLock({ self.mount }) else { return .settled(.refused(.storeUnavailable)) }
            let operation = UUID()
            guard let plan = try? mount.session.plannedIDs(operation: operation, creation),
                  case .created(let ids)? = plan.kind else {
                return .settled(.refused(.failed("the core planned no IDs")))
            }
            ticket = BookmarkWriteTicket(ids: ids.ids)
            planned = Creation(operation: operation, fill: creation, store: mount.store)
        } else {
            ticket = BookmarkWriteTicket()
        }
        lock.withLock { queue.append(Queued(write: write, ticket: ticket, creation: planned)) }
        Task { @MainActor [weak self] in await self?.drain() }
        return ticket
    }

    /// The command of a creation, which is planned at submission.
    private func creationFill(_ write: BookmarkWrite, dropped: inout Bool) -> DataCoreSpaceCommands.Fill? {
        let owners = configuration.owners
        switch write {
        case .createFolder(let title, let destination, let index):
            return DataCoreBookmarkCommands.createFolder(
                title: title, at: owners.destination(destination.owner, destination.parent), index: index)
        case .createBookmark(let content, let destination, let index):
            return DataCoreBookmarkCommands.createBookmark(
                content, at: owners.destination(destination.owner, destination.parent), index: index,
                dropped: &dropped)
        case .createFolderWithBookmarks(let title, let destination, let index, let bookmarks):
            return DataCoreBookmarkCommands.createFolderWithBookmarks(
                title: title, at: owners.destination(destination.owner, destination.parent), index: index,
                bookmarks: bookmarks, dropped: &dropped)
        case .importBookmarks(let chunk, let destination):
            return DataCoreBookmarkCommands.importChunk(
                chunk, at: owners.destination(destination.owner, destination.parent))
        case .copy(let rows, let source, let destination, let index):
            return DataCoreBookmarkCommands.clone(
                rows, source: owners.spaceOwner(source),
                destination: owners.destination(destination.owner, destination.parent), index: index)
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
        guard let revision = lock.withLock({ mount })?.model.loadedRevision(.bookmarks) else { return }
        await mirror.delivered(atLeast: revision, within: configuration.catchUp)
    }

    /// Runs the queued writes one at a time, in their order. One drain runs
    /// at a time; a write queued while it runs is taken by it.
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
            if case .refused = answer.outcome, Self.restoresTreeWhenRefused(next.write) { mirror.republish() }
            guard let revision = answer.revision else {
                next.ticket.settle(answer.outcome, skipped: answer.skipped)
                continue
            }
            mirror.written = max(mirror.written, revision)
            // A write that changed the store is answered once the trees show
            // it (at most `catchUp`), so a caller that reads the tree after the
            // answer sees its write, as it did with the legacy store; the
            // next write does not wait for that.
            let ticket = next.ticket
            let mirror = self.mirror
            let limit = configuration.catchUp
            Task { @MainActor in
                await mirror.delivered(atLeast: revision, within: limit)
                ticket.settle(answer.outcome, skipped: answer.skipped)
            }
        }
    }

    /// The writes whose refusal puts the core's trees back on the surfaces
    /// ("Refused writes" in docs/phi-data-core.md): every write that a
    /// surface may show before its answer. A mark of the last seen and an
    /// image are device-local caches that no surface shows ahead of the
    /// store, and an image that the row holds already is answered as not
    /// written, so they deliver nothing again.
    static func restoresTreeWhenRefused(_ write: BookmarkWrite) -> Bool {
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
            // Planned against another store: never sent to this one.
            guard creation.store == mount.store else { return Answer(outcome: .refused(.storeUnavailable)) }
            let icons = Self.icons(of: queued.write, ids: queued.ticket.ids)
            guard !icons.isEmpty else { return await create(queued.write, creation, session: mount.session) }
            return await holding(mount.model) {
                var answer = await create(queued.write, creation, session: mount.session)
                guard answer.outcome == .taken else { return answer }
                for (id, icons) in icons {
                    let set = await setIcons(id, .bookmark(panes: icons.panes, split: icons.split), session: mount.session)
                    answer.revision = set.revision ?? answer.revision
                }
                return answer
            }
        }
        await catchUp(mount.model)
        let owners = configuration.owners
        switch queued.write {
        case .edit(let id, let owner, let edit):
            var icons: Phi_Host_V1_SetRowIcons.OneOf_Icons?
            func send() async -> Answer {
                await checked(mount.model) { forest in
                    guard let row = forest.records[id], row.owner == owner else { return .refuse(.notFound) }
                    var dropped = false
                    let fill = DataCoreBookmarkCommands.edit(edit, of: row, owner: owners.spaceOwner(owner),
                                                             dropped: &dropped)
                    if dropped { self.configuration.note("[DataCoreBookmarkStore] panes after the fourth of an edit were dropped") }
                    icons = DataCoreBookmarkCommands.icons(edit, of: row)
                    return fill.map { .send($0) } ?? .nothing
                }
            }
            guard edit.icons != nil || edit.folderColor != nil else { return await send() }
            return await holding(mount.model) {
                let answer = await send()
                guard answer.outcome == .taken, let icons else { return answer }
                var set = await setIcons(id, icons, session: mount.session)
                set.revision = set.revision ?? answer.revision
                return set
            }

        case .move(let id, let owner, let parent, let index):
            return await checked(mount.model) { forest in
                guard let row = forest.records[id], row.owner == owner else { return .refuse(.notFound) }
                guard !row.isRoot else { return .refuse(.root) }
                let tree = forest.tree(of: owner)
                let folder: String?
                switch DataCoreBookmarkForest.resolve(parent, in: tree) {
                case .missing: return .refuse(.notFound)
                case .root: folder = nil
                case .folder(let id): folder = id
                }
                // The app counts the siblings after the row left them, the
                // core before (`BookmarkMoveIndex.beforeRemoval`).
                let current = row.parentId == folder ? tree.siblingIndex(of: id) : nil
                let coreIndex = BookmarkMoveIndex.beforeRemoval(afterRemoval: index, currentIndex: current)
                return .send(DataCoreBookmarkCommands.move(
                    ids: [id], source: owners.spaceOwner(owner),
                    destination: owners.destination(owner, folder.map { .folder($0) } ?? .root), index: coreIndex))
            }

        case .moveSelection(let ids, let owner, let parent, let index):
            return await checked(mount.model) { forest in
                guard !ids.isEmpty else { return .refuse(.notFound) }
                let tree = forest.tree(of: owner)
                guard let destination = Self.destination(parent, in: tree, owners: owners) else {
                    return .refuse(.notFound)
                }
                return .send(DataCoreBookmarkCommands.moveSelection(
                    .selection, ids: ids, sourceProfile: owner.profileId,
                    sourceSpace: owners.spaceRef(owner.spaceId), destination: destination, index: index))
            }

        case .moveToSpace(let ids, let source, let target, let index):
            return await checked(mount.model) { forest in
                guard !ids.isEmpty else { return .refuse(.notFound) }
                guard let destination = Self.destination(target.parent, in: forest.tree(of: target.owner),
                                                         owners: owners) else {
                    return .refuse(.notFound)
                }
                return .send(DataCoreBookmarkCommands.moveSelection(
                    .spaceBatch, ids: ids, sourceProfile: source.profileId,
                    sourceSpace: owners.spaceRef(source.spaceId), destination: destination, index: index))
            }

        case .delete(let ids, let owner):
            return await checked(mount.model) { forest in
                // A row that is gone already, of another owner, or a root is
                // left out, as the legacy store left it; the core refuses the
                // whole list for any of them.
                var seen = Set<String>()
                let kept = ids.filter { id in
                    guard let row = forest.records[id], row.owner == owner, !row.isRoot else { return false }
                    return seen.insert(id).inserted
                }
                guard !kept.isEmpty else { return .refuse(.notFound) }
                return .send(DataCoreBookmarkCommands.delete(ids: kept, owner: owners.spaceOwner(owner)))
            }

        case .clone(let ids, let source, let target):
            return await checked(mount.model) { forest in
                let rows = forest.tree(of: source).cloneRows(for: ids)
                guard !rows.isEmpty else { return .refuse(.notFound) }
                // Decision D: a copy of more than 1,000 rows is refused.
                guard rows.count <= BookmarkTree.cloneLimit else {
                    return .refuse(.tooManyRows(limit: BookmarkTree.cloneLimit))
                }
                guard forest.tree(of: target).rootId != nil else { return .refuse(.notFound) }
                return .send(DataCoreBookmarkCommands.clone(rows, source: owners.spaceOwner(source),
                                                            destination: owners.destination(target, .root)))
            }

        case .reorderImportedFolders(let owner):
            return await checked(mount.model) { forest in
                let tree = forest.tree(of: owner)
                guard let order = self.configuration.importedFolders.order(
                    rootChildren: tree.children(of: nil), sources: forest.sources) else { return .nothing }
                return .send(DataCoreBookmarkCommands.move(
                    ids: order, source: owners.spaceOwner(owner),
                    destination: owners.destination(owner, .root), index: 0))
            }

        case .markSeen(let id, let date):
            guard isBookmark(id, in: mount.model) else { return Answer(outcome: .refused(.notFound)) }
            do {
                let seen = try await mount.session.markRowSeen(row: id, seenAt: date)
                switch seen.outcome {
                case .marked: return Answer(outcome: .taken, revision: seen.revision)
                case .unchanged: return Answer(outcome: .taken)
                default: return Answer(outcome: .refused(DataCoreBookmarkAnswers.refusal(seen.rejection.code)))
                }
            } catch {
                return Answer(outcome: .refused(.failed(String(describing: error))))
            }

        case .setImage(let id, let image, let expectedURL, let onlyIfMissing):
            guard let row = bookmark(id, in: mount.model) else { return Answer(outcome: .refused(.notFound)) }
            // The legacy guard compares the canonical page URLs in the app;
            // the core then writes only while the row's URL is still exactly
            // the one read here.
            if let expectedURL {
                guard let expected = configuration.canonicalURL(expectedURL),
                      configuration.canonicalURL(row.url) == expected else {
                    return Answer(outcome: .refused(.notFound))
                }
            }
            let write = AccountSession.rowImageWrite(row: id, encoded: image, onlyIfMissing: onlyIfMissing,
                                                     expectedURL: expectedURL == nil ? nil : row.url)
            do {
                let written = try await mount.session.setRowImages([write])
                guard let result = written.results.first else { return Answer(outcome: .refused(.notFound)) }
                switch result.outcome {
                case .changed: return Answer(outcome: .taken, revision: written.revision)
                // The legacy writer answered an image it held already, a row
                // with an image under `onlyIfMissing` and another page as
                // not written.
                case .unchanged, .urlMismatch: return Answer(outcome: .refused(.notFound))
                default: return Answer(outcome: .refused(DataCoreBookmarkAnswers.refusal(result.rejection.code)))
                }
            } catch {
                return Answer(outcome: .refused(.failed(String(describing: error))))
            }

        case .createFolder, .createBookmark, .createFolderWithBookmarks, .importBookmarks, .copy:
            // Planned at submission; a plan that failed was answered there.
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

    /// The icons that a creation states, by the new bookmark's ID.
    private static func icons(of write: BookmarkWrite, ids: [String]) -> [(id: String, icons: BookmarkIcons)] {
        let created: [(String, BookmarkContent)]
        switch write {
        case .createBookmark(let content, _, _): created = Array(zip(ids, [content]))
        case .createFolderWithBookmarks(_, _, _, let bookmarks): created = Array(zip(ids.dropFirst(), bookmarks))
        default: return []
        }
        return created.compactMap { $1.icons.isEmpty ? nil : ($0, $1.icons) }
    }

    @MainActor
    private func setIcons(_ id: String, _ icons: Phi_Host_V1_SetRowIcons.OneOf_Icons,
                          session: AccountSession) async -> Answer {
        do {
            let set = try await session.setRowIcons(row: id, icons)
            switch set.outcome {
            case .set: return Answer(outcome: .taken, revision: set.revision)
            case .unchanged: return Answer(outcome: .taken)
            default: return Answer(outcome: .refused(DataCoreBookmarkAnswers.refusal(set.rejection.code)))
            }
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    /// Sends a creation under its one operation, without an expected
    /// revision: what it creates does not depend on what the model holds,
    /// and another operation would name other IDs than its ticket holds.
    @MainActor
    private func create(_ write: BookmarkWrite, _ creation: Creation, session: AccountSession) async -> Answer {
        do {
            if case .importBookmarks(let chunk, _) = write {
                let imported = try await session.importBookmarks(operation: creation.operation, creation.fill)
                var answer = Answer(outcome: DataCoreBookmarkAnswers.outcome(imported.outcome),
                                    revision: DataCoreBookmarkAnswers.changedRevision(imported.outcome))
                guard answer.outcome == .taken else { return answer }
                // The rows carry their source (ABI 1.35); the adapter keeps none.
                for (place, row) in imported.rows.enumerated() where place < chunk.rows.count && row.skipped {
                    answer.skipped.append(place)
                }
                return answer
            }
            let outcome = try await session.executeSettled(operation: creation.operation, creation.fill)
            return Answer(outcome: DataCoreBookmarkAnswers.outcome(outcome),
                          revision: DataCoreBookmarkAnswers.changedRevision(outcome))
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    private enum Decision {
        case send(DataCoreSpaceCommands.Fill)
        case refuse(BookmarkWriteRefusal)
        /// Nothing to send: the store holds the write already.
        case nothing
    }

    /// One command decided from the model's tree, through the read model's
    /// write path: checked against the Bookmarks family's revision, decided
    /// again after `STALE_REVISION` up to `writeAttempts` times.
    @MainActor
    private func checked(_ model: DataCoreReadModel,
                         _ decide: @escaping (DataCoreBookmarkForest) -> Decision) async -> Answer {
        var decision: Decision?
        do {
            let outcome = try await model.write(attempts: configuration.writeAttempts ?? DataCoreReadModel.writeAttempts,
                                                checkedAgainst: .bookmarks,
                                                decide: {
                guard let snapshot = model.bookmarks else {
                    decision = .refuse(.storeUnavailable)
                    return nil
                }
                let next = decide(DataCoreBookmarkForest.build(snapshot, owners: configuration.owners))
                decision = next
                if case .send(let fill) = next { return fill }
                return nil
            })
            if let outcome {
                return Answer(outcome: DataCoreBookmarkAnswers.outcome(outcome),
                              revision: DataCoreBookmarkAnswers.changedRevision(outcome))
            }
            if case .refuse(let refusal)? = decision { return Answer(outcome: .refused(refusal)) }
            return Answer(outcome: .taken)
        } catch DataCoreReadModel.WriteError.ended {
            return Answer(outcome: .refused(.storeUnavailable))
        } catch {
            return Answer(outcome: .refused(.failed(String(describing: error))))
        }
    }

    /// The destination of a selection move inside `tree`, nil for a missing
    /// folder.
    private static func destination(_ parent: BookmarkParent, in tree: BookmarkTree,
                                     owners: DataCoreBookmarkOwners) -> Phi_Host_V1_BookmarkDestination? {
        switch DataCoreBookmarkForest.resolve(parent, in: tree) {
        case .missing: return nil
        case .root: return owners.destination(tree.owner, .root)
        case .folder(let id): return owners.destination(tree.owner, .folder(id))
        }
    }

    /// Waits until the model's Bookmarks family shows the last change that a
    /// write of this adapter made, at most `catchUp`, so that a write decided
    /// from the tree sees its predecessors. Later than that, the write is
    /// decided anyway and the core refuses it as stale if the family is old.
    @MainActor
    private func catchUp(_ model: DataCoreReadModel) async {
        let written = mirror.written
        guard written > 0 else { return }
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: configuration.catchUp)
        while (model.loadedRevision(.bookmarks) ?? -1) < written, !model.isEnded, clock.now < end {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @MainActor
    private func bookmark(_ id: String, in model: DataCoreReadModel) -> BookmarkRecord? {
        guard let row = model.bookmarks?.bookmarks.first(where: { $0.id == id }), !row.folder else { return nil }
        return DataCoreBookmarkForest.record(row, owner: configuration.owners.owner(row.owner), favicon: nil)
    }

    @MainActor
    private func isBookmark(_ id: String, in model: DataCoreReadModel) -> Bool {
        bookmark(id, in: model) != nil
    }
}

/// The adapter's read side on the main actor: the forest of the current
/// model with its images, and the image cache.
@MainActor
final class DataCoreBookmarkMirror {
    let owners: DataCoreBookmarkOwners
    /// Nil while not loaded: no model, or before the family and its images
    /// were read.
    let forest: CurrentValueSubject<DataCoreBookmarkForest?, Never>
    /// The loaded forest again after a structural write that was not taken.
    let republished = PassthroughSubject<DataCoreBookmarkForest, Never>()
    /// The highest revision that a write of the adapter answered.
    var written: Int64 = 0
    /// The Bookmarks family's revision of the last forest built, delivered or
    /// equal to the one before.
    private(set) var deliveredRevision: Int64 = 0
    private(set) var imageRowsRead = 0

    private var model: DataCoreReadModel?
    private var subscription: AnyCancellable?
    private var generation = 0
    private var reading = false
    private var again = false
    private var holds = 0
    /// The primary image of each bookmark under the row's revision, its
    /// image tag: an edit of the row moves it, and the row is read again.
    private var cache: [String: (revision: Int64, image: Data?)] = [:]

    nonisolated init(owners: DataCoreBookmarkOwners, delivered: CurrentValueSubject<DataCoreBookmarkForest?, Never>) {
        self.owners = owners
        forest = delivered
    }

    /// Delivers the loaded forest again; nothing while not loaded.
    func republish() {
        if let current = forest.value { republished.send(current) }
    }

    /// Delivers nothing until `release`.
    func hold() {
        holds += 1
    }

    func release() {
        holds -= 1
        refresh()
    }

    /// Waits until a forest of at least `revision` was built, at most
    /// `limit`, or until the mount changes.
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
        forest.send(nil)
        guard let model else { return }
        subscription = model.published
            .filter { $0 == .bookmarks }
            .map { _ in () }
            .prepend(())
            .sink { [weak self] in self?.refresh() }
    }

    /// Reads the images of the rows whose revision is not cached, then
    /// delivers the forest; a snapshot that comes meanwhile is taken after.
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
                if self.holds == 0, let snapshot = model.bookmarks {
                    let revision = model.loadedRevision(.bookmarks) ?? 0
                    await self.readImages(snapshot, session: model.session, generation: generation)
                    guard generation == self.generation else { return }
                    let next = DataCoreBookmarkForest.build(snapshot, owners: self.owners,
                                                            favicon: { self.cache[$0.id]?.image })
                    if next != self.forest.value { self.forest.send(next) }
                    self.deliveredRevision = max(self.deliveredRevision, revision)
                }
                if !self.again {
                    self.reading = false
                    return
                }
            }
        }
    }

    private func readImages(_ snapshot: Phi_Host_V1_BookmarksSnapshot, session: AccountSession,
                            generation: Int) async {
        var wanted: [String] = []
        var live = Set<String>()
        for row in snapshot.bookmarks where !row.folder {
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
            // A failed read keeps the rows' older images, if any, and reads
            // them again with the next snapshot.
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
