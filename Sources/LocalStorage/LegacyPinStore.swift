// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import SwiftData

extension LocalStore {
    /// The Pin facade of this store's account. On the data core's integration
    /// branch (step P2) it is the core's adapter of the account
    /// (`AccountDataCore.pinStore`), the guest's as an account's, and nothing
    /// reachable reads or writes a legacy Pin row; the open-source build keeps
    /// the legacy store until its guards go.
    var pinStore: PinStore {
        #if PHI_OSS_BUILD
        LegacyPinStore(store: self)
        #else
        account.dataCore.pinStore
        #endif
    }
}

/// What the Pin facade keeps per store: the scope application in flight, the
/// IDs that the last one replaced, and the choice that `cancelScope` takes
/// back. Any thread.
final class LegacyPinStoreState: @unchecked Sendable {
    private let lock = NSLock()
    private var applications = 0
    private var remapSequence = 0
    private var lastRemap = PinIdRemap()
    private var choice: (previous: String?, target: String)?
    /// Sent on the main queue after a scope application settled; every list
    /// subscription reads its list again.
    let settled = PassthroughSubject<Void, Never>()

    var isApplyingScope: Bool {
        lock.lock()
        defer { lock.unlock() }
        return applications > 0
    }

    /// The last remap and its sequence number.
    var remap: (sequence: Int, remap: PinIdRemap) {
        lock.lock()
        defer { lock.unlock() }
        return (remapSequence, lastRemap)
    }

    func beginScopeApplication() {
        lock.lock()
        applications += 1
        lock.unlock()
    }

    /// Ends one application; a taken one records its IDs for the next
    /// deliveries. The subscriptions read their lists again on the main queue.
    func endScopeApplication(_ remap: PinIdRemap?) {
        lock.lock()
        applications -= 1
        if let remap, !remap.isEmpty {
            remapSequence += 1
            lastRemap = remap
        }
        lock.unlock()
        DispatchQueue.main.async { self.settled.send(()) }
    }

    func recordChoice(previous: String?, target: String) {
        lock.lock()
        choice = (previous, target)
        lock.unlock()
    }

    func takeChoice() -> (previous: String?, target: String)? {
        lock.lock()
        defer { lock.unlock() }
        let taken = choice
        choice = nil
        return taken
    }
}

/// The Pin facade over the legacy store (step F2). Each write runs the legacy
/// body that the old fire-and-forget or awaited entry ran, on the same FIFO
/// writer, in one transaction that a throw rolls back. Creations mint their
/// IDs here, before the write is queued, as the core plans them.
final class LegacyPinStore: PinStore {
    private weak var store: LocalStore?

    init(store: LocalStore) {
        self.store = store
    }

    // MARK: Reads

    @MainActor
    func scopeState() -> PinScopeState? {
        guard let scope = store?.pinnedTabScopeIfReadable() else { return nil }
        // The desired scope is the device's synced setting until the core
        // holds the choice (`PinnedTabScopeMirror`).
        let desired = UserDefaults.standard.string(forKey: PinnedTabScopeMirror.key)
            .flatMap(PinnedTabScope.init(rawValue:))
        return PinScopeState(scope: scope, pending: desired == scope ? nil : desired)
    }

    @MainActor
    func pins(at place: PinPlace) -> PinList {
        guard let store, let context = store.mainContext else { return .empty(place) }
        do {
            let scope = try store.pinnedTabScope(in: context)
            let models = try store.pinnedTabs(profileId: place.profileId, spaceId: place.spaceId,
                                              scope: scope, in: context)
            return PinList(place: place, scope: scope, rows: models.map(Self.record))
        } catch {
            AppLogError("Failed to fetch pinned tabs for profile \(place.profileId), Space \(place.spaceId): \(error)")
            return .empty(place)
        }
    }

    @MainActor
    func pinUpdates(at place: PinPlace) -> AnyPublisher<PinDelivery, Never> {
        guard let store else { return Just(PinDelivery(list: .empty(place))).eraseToAnyPublisher() }
        let state = store.legacyPinState
        var deliveredSequence = state.remap.sequence
        var lastList: PinList?
        // A delivery while a scope application runs waits for its end, so the
        // list with the new rows comes together with the IDs they replace.
        let changes = store.pinnedTabsPublisher(for: place.profileId, spaceId: place.spaceId)
            .map { _ in () }
            .merge(with: state.settled)
        // The facade value is made for each use; the subscription keeps it
        // (it holds the store weakly).
        let reader = self
        return changes
            .compactMap { _ -> PinDelivery? in
                guard !state.isApplyingScope else { return nil }
                let list = MainActor.assumeIsolated { reader.pins(at: place) }
                let (sequence, remap) = state.remap
                var delivery = PinDelivery(list: list)
                if sequence != deliveredSequence {
                    deliveredSequence = sequence
                    delivery.remap = remap.ids(for: list.owner)
                }
                guard delivery.list != lastList || !delivery.remap.isEmpty else { return nil }
                lastList = delivery.list
                return delivery
            }
            .eraseToAnyPublisher()
    }

    @MainActor
    func record(id: String) -> PinRecord? {
        guard let store, let model = store.getTab(by: id), model.dataType == .pinnedTab,
              store.isPinnedTabInActiveScope(model) else { return nil }
        return Self.record(model)
    }

    func images(of ids: [String]) async -> [String: Data] {
        let store = self.store
        return await MainActor.run {
            var images: [String: Data] = [:]
            for id in ids {
                guard let model = store?.getTab(by: id), model.dataType == .pinnedTab,
                      let favicon = model.favicon else { continue }
                images[id] = favicon
            }
            return images
        }
    }

    static func record(_ model: TabDataModel) -> PinRecord {
        let owner = PinOwner.legacy(profileId: model.profileId ?? model.profile?.profileId,
                                    spaceId: model.spaceId) ?? .app
        return PinRecord(id: model.guid, owner: owner, url: model.url.absoluteString, title: model.title,
                         index: model.index, splitPartnerId: model.splitPartnerGuid,
                         splitPaneIds: model.decodedSplitPaneGuids, layout: model.layout,
                         lastSeen: model.lastSeen, icon: model.icon == "default" ? nil : model.icon,
                         favicon: model.favicon,
                         lineageId: model.pinLineageId ?? model.guid, createdDate: model.createdDate)
    }

    // MARK: Writes

    @discardableResult
    func submit(_ write: PinWrite) -> PinWriteTicket {
        guard let store else { return .settled(.refused(.storeUnavailable)) }
        switch write {
        case .create(let unit, let place, let position):
            let ids = unit.panes.map { _ in UUID().uuidString }
            guard let urls = Self.parsedURLs(unit.panes) else {
                return .settled(ids: ids, .refused(.invalidURL))
            }
            return run(store, ids: ids) { store, context in
                try Self.createUnitBody(store, ids: ids, unit: unit, urls: urls, place: place,
                                        position: position, in: context)
                return .taken
            }

        case .edit(let id, let place, let edit):
            var url: URL?
            if let raw = edit.url {
                guard let parsed = URL(string: raw) else { return .settled(.refused(.invalidURL)) }
                url = parsed
            }
            guard url != nil || edit.title != nil else { return .settled(.refused(.failed("empty edit"))) }
            return run(store) { store, context in
                guard let place else {
                    try store.updateActivePinnedTabBody(guid: id, url: url, title: edit.title, in: context)
                    return .taken
                }
                // As `updatePinnedTab(resolving:)`: the row of the place's owner,
                // also one that a scope application replaced.
                guard let row = try store.activePinnedTab(resolving: id, profileId: place.profileId,
                                                          spaceId: place.spaceId, in: context) else {
                    AppLogWarn("[LocalStore] Active pinned tab not found for update: \(id)")
                    return .notTaken
                }
                if let url {
                    row.url = url
                    row.needUpdateMetaData = true
                }
                if let title = edit.title {
                    row.title = title
                }
                row.updatedDate = Date()
                return .taken
            }

        case .delete(let ids, let place):
            return run(store) { store, context in
                let scope = try store.pinnedTabScope(in: context)
                let rows = try store.pinnedTabs(profileId: place.profileId, spaceId: place.spaceId,
                                                scope: scope, in: context)
                var removed: [TabDataModel] = []
                for id in ids {
                    guard let row = try store.activePinnedTab(resolving: id, profileId: place.profileId,
                                                              spaceId: place.spaceId, in: context) else { continue }
                    // A missing partner must not make an orphaned pin impossible to delete.
                    let unit = (try? LocalStore.pinnedTransferUnit(containing: row, memberGuidsHint: nil,
                                                                   in: rows)) ?? [row]
                    for member in unit where !removed.contains(where: { $0 === member }) {
                        removed.append(member)
                    }
                }
                guard !removed.isEmpty else { return .notTaken }
                let removedIds = removed.map(\.guid)
                removed.forEach { context.delete($0) }
                return PinBodyResult(taken: true, affected: removedIds)
            }

        case .deletePanes(let ids, let place):
            return run(store) { store, context in
                try Self.deletePanesBody(store, ids: ids, place: place, in: context)
            }

        case .move(let ids, let place, let position):
            return run(store) { store, context in
                var anchor: String?
                switch position {
                case .after(let after):
                    anchor = after
                case .index(let index):
                    let scope = try store.pinnedTabScope(in: context)
                    let rest = try store.pinnedTabs(profileId: place.profileId, spaceId: place.spaceId,
                                                    scope: scope, in: context).filter { !ids.contains($0.guid) }
                    let target = min(max(index ?? rest.count, 0), rest.count)
                    anchor = target > 0 ? rest[target - 1].guid : nil
                }
                for id in ids {
                    // A lineage makes the body refuse a row that is gone instead of
                    // creating one.
                    try store.moveOrCreatePinnedTabBody(guid: id, lineageId: id, title: "", url: nil,
                                                        after: anchor, profileId: place.profileId,
                                                        spaceId: place.spaceId, newGuid: nil, in: context)
                    anchor = id
                }
                return .taken
            }

        case .transfer(let id, let source, let target, let index, let members, let indexIncludesSource):
            return run(store) { store, context in
                let result = try store.transferPinnedTabBody(
                    guid: id, sourceProfileId: source.profileId, sourceSpaceId: source.spaceId,
                    targetProfileId: target.profileId, targetSpaceId: target.spaceId, memberGuidsHint: members,
                    destinationIndex: index, destinationIndexIncludesSourceUnit: indexIncludesSource, in: context)
                let scope = try store.pinnedTabScope(in: context)
                let changed = result.guidMapping.filter { $0.key != $0.value }
                var remap = PinIdRemap()
                if !changed.isEmpty {
                    remap.byOwner[PinOwner.of(target, scope: scope)] = changed
                }
                return PinBodyResult(taken: true, remap: remap, affected: Array(result.guidMapping.keys).sorted())
            }

        case .setSplit(let ids, let layout):
            guard ids.count >= 2 else { return .settled(.refused(.failed("a split needs two panes"))) }
            return run(store) { store, context in
                try store.updatePinnedSplitBody(guids: ids, layout: layout, in: context) ? .taken : .notTaken
            }

        case .clearSplit(let ids):
            return run(store) { store, context in
                try store.clearPinnedSplitBody(guids: ids, in: context)
                return .taken
            }

        case .setSplitLayout(let ids, let layout):
            return run(store) { store, context in
                try store.updatePinnedSplitLayoutBody(guids: ids, layout: layout, in: context) ? .taken : .notTaken
            }

        case .markSeen(let id, let date):
            return run(store) { _, context in
                guard let row = try Self.pinRow(id, in: context) else { return .notTaken }
                row.lastSeen = date
                row.updatedDate = date
                return .taken
            }

        case .setIcon(let id, let place, let icon):
            // As `updatePinnedTabIcon(resolving:)`: the row of the place's
            // owner, also one that a scope application replaced.
            return run(store) { store, context in
                guard let row = try store.activePinnedTab(resolving: id, profileId: place.profileId,
                                                          spaceId: place.spaceId, in: context) else {
                    return .notTaken
                }
                guard row.icon != icon else { return .taken }
                row.icon = icon
                row.updatedDate = Date()
                return .taken
            }

        case .setImage(let id, let image, let expectedURL, let onlyIfMissing):
            return run(store) { _, context in
                guard let row = try Self.pinRow(id, in: context) else { return .notTaken }
                if let expectedURL {
                    guard let stored = canonicalFaviconURLString(row.url.absoluteString),
                          canonicalFaviconURLString(expectedURL) == stored else { return .notTaken }
                }
                if onlyIfMissing, row.favicon != nil { return .notTaken }
                guard row.favicon != image else { return .notTaken }
                row.favicon = image
                row.updatedDate = Date()
                return .taken
            }

        case .changeScope(let scope):
            // The choice is the device's synced setting until the core holds it
            // (`PinnedTabScopeMirror`); the follower applies it.
            let previous = UserDefaults.standard.string(forKey: PinnedTabScopeMirror.key)
            store.legacyPinState.recordChoice(previous: previous, target: scope.rawValue)
            UserDefaults.standard.set(scope.rawValue, forKey: PinnedTabScopeMirror.key)
            return .settled(.taken)

        case .cancelScope:
            // Takes the choice back unless the setting has moved on since.
            guard let choice = store.legacyPinState.takeChoice(),
                  UserDefaults.standard.string(forKey: PinnedTabScopeMirror.key) == choice.target else {
                return .settled(.refused(.notFound))
            }
            UserDefaults.standard.set(choice.previous, forKey: PinnedTabScopeMirror.key)
            return .settled(.taken)

        case .applyScope(let scope, let preferredProfileId, let preferredSpaceId):
            // The legacy migration checks for a browser migration on the main
            // actor before it queues, so it is queued after one main-actor hop.
            let ticket = PinWriteTicket()
            let state = store.legacyPinState
            state.beginScopeApplication()
            Task {
                do {
                    let remap = try await store.changePinnedTabScope(to: scope, preferredProfileId: preferredProfileId,
                                                                     preferredSpaceId: preferredSpaceId)
                    state.endScopeApplication(remap)
                    ticket.settle(.taken, remap: remap)
                } catch {
                    AppLogError("[PinStore] scope application failed: \(error)")
                    state.endScopeApplication(nil)
                    ticket.settle(.refused(Self.refusal(error)))
                }
            }
            return ticket

        case .importPins(let entries, let owners):
            // As the migration runner wrote them row by row: a page whose URL
            // cannot be read is left out (an entry whose first page is left out
            // is reported as skipped; its second page still lands alone), and
            // a pair is linked when both pages landed.
            let urls = entries.map { entry in
                (primary: Self.parsedURL(entry.primary.url), secondary: entry.secondary.flatMap { Self.parsedURL($0.url) })
            }
            let skipped = entries.indices.filter { urls[$0].primary == nil }
            for offset in skipped {
                AppLogWarn("[LocalStore] createPinnedTab: invalid URL \(entries[offset].primary.url)")
            }
            var ids: [String] = []
            var rows: [(place: PinPlace, entry: PinImportEntry, primary: (String, URL)?, secondary: (String, URL)?)] = []
            for owner in owners {
                for (offset, entry) in entries.enumerated() {
                    let primary = urls[offset].primary.map { (UUID().uuidString, $0) }
                    ids.append(primary?.0 ?? "")
                    var secondary: (String, URL)?
                    if entry.secondary != nil {
                        secondary = urls[offset].secondary.map { (UUID().uuidString, $0) }
                        ids.append(secondary?.0 ?? "")
                    }
                    rows.append((owner, entry, primary, secondary))
                }
            }
            return run(store, ids: ids, skipped: skipped) { store, context in
                for row in rows {
                    if let primary = row.primary {
                        try store.createPinnedTabBody(guid: primary.0, url: primary.1, title: row.entry.primary.title,
                                                      profileId: row.place.profileId, spaceId: row.place.spaceId,
                                                      index: nil, lineageId: row.entry.lineageKey, createdDate: nil,
                                                      source: 0, in: context)
                    }
                    if let secondary = row.secondary, let content = row.entry.secondary {
                        try store.createPinnedTabBody(guid: secondary.0, url: secondary.1, title: content.title,
                                                      profileId: row.place.profileId, spaceId: row.place.spaceId,
                                                      index: nil, lineageId: row.entry.secondaryLineageKey,
                                                      createdDate: nil, source: 0, in: context)
                    }
                    guard let primary = row.primary, let secondary = row.secondary else { continue }
                    _ = try store.updatePinnedSplitBody(guids: [primary.0, secondary.0],
                                                        layout: row.entry.layout ?? SplitLayout.vertical.rawValue,
                                                        in: context)
                }
                return .taken
            }

        case .pinBookmark(let bookmarkId, let owner, let unit, let place, let position):
            // Two writes, as the sidebar wrote them: the Pins, then the bookmark's
            // removal, queued one behind the other.
            let pins = submit(.create(unit, at: place, position: position))
            let bookmark = store.bookmarkStore.submit(.delete(ids: [bookmarkId], owner: owner))
            let ticket = PinWriteTicket(ids: pins.ids)
            Task {
                let created = await pins.answer()
                let removed = await bookmark.answer()
                if !removed.isTaken { AppLogWarn("[PinStore] bookmark \(bookmarkId) not removed after pinning") }
                ticket.settle(created.outcome)
            }
            return ticket

        case .convertBookmarksToPins(let ids, let source, let target, let index):
            return run(store) { store, context in
                try store.convertBookmarksToPinnedTabsBody(ids, sourceProfileId: source.profileId,
                                                           sourceSpaceId: source.spaceId,
                                                           targetProfileId: target.profileId,
                                                           targetSpaceId: target.spaceId, destinationIndex: index,
                                                           in: context)
                return .taken
            }

        case .saveAsBookmark(let pinIds, let place, let content, let destination, let index):
            // Two writes, as the sidebar wrote them: the bookmark, then the Pins'
            // removal.
            let bookmark = store.bookmarkStore.submit(.createBookmark(content, at: destination, index: index))
            // Exactly the named rows, as the sidebar removed them one by one.
            let pins = submit(.deletePanes(ids: pinIds, at: place))
            let ticket = PinWriteTicket(ids: bookmark.ids)
            Task {
                let created = await bookmark.answer()
                let removed = await pins.answer()
                ticket.settle(created.isTaken ? .taken : .refused(.failed("bookmark not created")),
                              affected: removed.affected)
            }
            return ticket

        case .convertPinToBookmark(let id, let source, let destination, let index):
            let bookmarkId = UUID().uuidString
            return run(store, ids: [bookmarkId]) { store, context in
                let removed = try store.convertPinnedTabToBookmarkBody(
                    id, sourceProfileId: source.profileId, sourceSpaceId: source.spaceId,
                    targetProfileId: destination.owner.profileId, targetSpaceId: destination.owner.spaceId,
                    parentGuid: destination.parent.folderId, destinationIndex: index, bookmarkGuid: bookmarkId,
                    in: context)
                return PinBodyResult(taken: true, affected: removed.sorted())
            }

        // Only the data core's integration branch sends these two, after the
        // core deleted or bound the Space. The core's `DeleteSpace` removes the
        // Space's bookmark tree with it and `RebindSpace` moves the tree to the
        // new Profile, so since step B2 only the legacy Pin rows are touched
        // here (the URL rules are the core's as well).
        case .spaceDeleted(let spaceId):
            return run(store) { _, context in
                try Self.deleteSpacePinsBody(spaceId: spaceId, in: context)
                return .taken
            }

        case .spaceRebound(let spaceId, let profileId):
            return run(store) { store, context in
                guard let profile = try store.profile(with: profileId, in: context, createIfNeeded: true) else {
                    return .notTaken
                }
                try Self.retagSpacePinsBody(store, spaceId: spaceId, toProfile: profile, in: context)
                return .taken
            }

        case .profileDeleted(let profileId, let hiddenSpaceIds):
            return run(store) { store, context in
                try store.deleteProfileRowCascadeBody(profileId: profileId, hiddenSpaceIds: hiddenSpaceIds,
                                                      in: context)
                return .taken
            }

        case .profileRemovedForPairingReset(let profileId):
            return run(store) { store, context in
                try store.deleteProfileRowsForPairingResetBody(profileId: profileId, in: context)
                return .taken
            }
        }
    }

    // MARK: Bodies

    /// The Pin rows of a deleted Space: the Pin half of
    /// `deleteSpaceOwnedRowsBody`, whose bookmark rows the core owns.
    private static func deleteSpacePinsBody(spaceId: String, in context: ModelContext) throws {
        let pinnedRaw = TabDataType.pinnedTab.rawValue
        for row in try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.spaceId == spaceId && $0.type == pinnedRaw }
        )) {
            context.delete(row)
        }
    }

    /// The Pin rows of a Space bound to another Profile under the Space
    /// scope: the Pin half of `retagSpaceRowsBody`, whose bookmark rows the
    /// core owns.
    private static func retagSpacePinsBody(_ store: LocalStore, spaceId: String, toProfile newProfile: ProfileModel,
                                           in context: ModelContext) throws {
        guard try store.pinnedTabScope(in: context) == .space else { return }
        let pinnedRaw = TabDataType.pinnedTab.rawValue
        for row in try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.spaceId == spaceId && $0.type == pinnedRaw }
        )) {
            row.profileId = newProfile.profileId
            row.profile = newProfile
        }
    }

    /// The named rows go; the rest of each unit stays split when two or more
    /// panes remain. A nil place names the row exactly in the active scope.
    private static func deletePanesBody(_ store: LocalStore, ids: [String], place: PinPlace?,
                                        in context: ModelContext) throws -> PinBodyResult {
        var removedIds: [String] = []
        var survivors: [TabDataModel] = []
        for id in ids {
            let row: TabDataModel
            let rows: [TabDataModel]
            if let place {
                let scope = try store.pinnedTabScope(in: context)
                rows = try store.pinnedTabs(profileId: place.profileId, spaceId: place.spaceId,
                                            scope: scope, in: context)
                guard let resolved = try store.activePinnedTab(resolving: id, profileId: place.profileId,
                                                               spaceId: place.spaceId, in: context) else {
                    AppLogWarn("[LocalStore] Active pinned tab not found for removal: \(id)")
                    continue
                }
                row = resolved
            } else {
                // The agent API: the exact row, refused outside the active scope.
                let pinnedRaw = TabDataType.pinnedTab.rawValue
                let exact = try context.fetch(FetchDescriptor<TabDataModel>(
                    predicate: #Predicate { $0.guid == id && $0.type == pinnedRaw })).first
                rows = try store.nonDormantPinModels(in: context).filter {
                    $0.profileId == exact?.profileId && $0.spaceId == exact?.spaceId
                }
                if let exact {
                    survivors += Self.otherPanes(of: exact, in: rows)
                }
                try store.removeActivePinnedTabBody(guid: id, in: context)
                removedIds.append(id)
                continue
            }
            survivors += Self.otherPanes(of: row, in: rows)
            removedIds.append(row.guid)
            context.delete(row)
        }
        guard !removedIds.isEmpty else { return .notTaken }
        // The rest of each unit stays split when two or more panes remain.
        let remaining = survivors.filter { !removedIds.contains($0.guid) }
        var seen = Set<String>()
        let unique = remaining.filter { seen.insert($0.guid).inserted }
        if unique.count >= 2 {
            let layout = unique.lazy.compactMap(\.layout).first
            LocalStore.linkPinnedSplit(unique)
            unique.forEach { $0.layout = layout; $0.updatedDate = Date() }
        } else {
            try store.clearPinnedSplitBody(guids: unique.map(\.guid), in: context)
        }
        return PinBodyResult(taken: true, affected: removedIds)
    }

    /// A unit's rows in the legacy store: at an anchor, as the sidebar's
    /// `moveOrCreatePinnedTab` created them, or at an index, as the headless
    /// `createPinnedTab` did; then the split link and layout on every pane.
    private static func createUnitBody(_ store: LocalStore, ids: [String], unit: PinUnitContent, urls: [URL],
                                       place: PinPlace, position: PinPosition, in context: ModelContext) throws {
        switch position {
        case .after(let after):
            var anchor = after
            for (offset, pane) in unit.panes.enumerated() {
                try store.moveOrCreatePinnedTabBody(guid: ids[offset], lineageId: nil, title: pane.title,
                                                    url: urls[offset], after: anchor, profileId: place.profileId,
                                                    spaceId: place.spaceId, newGuid: ids[offset], in: context)
                anchor = ids[offset]
            }
        case .index(let index):
            for (offset, pane) in unit.panes.enumerated() {
                try store.createPinnedTabBody(guid: ids[offset], url: urls[offset], title: pane.title,
                                              profileId: place.profileId, spaceId: place.spaceId,
                                              index: index.map { $0 + offset }, lineageId: nil, createdDate: nil,
                                              source: 0, in: context)
            }
        }
        guard ids.count >= 2 else { return }
        let rows = try ids.compactMap { try pinRow($0, in: context) }
        guard rows.count == ids.count else { throw LocalStoreWriteError.rowNotFound }
        LocalStore.linkPinnedSplit(rows)
        let now = Date()
        rows.forEach {
            $0.layout = unit.layout
            $0.updatedDate = now
        }
    }

    /// The other panes of a row's unit among `rows`.
    private static func otherPanes(of row: TabDataModel, in rows: [TabDataModel]) -> [TabDataModel] {
        let unit = (try? LocalStore.pinnedTransferUnit(containing: row, memberGuidsHint: nil, in: rows)) ?? [row]
        return unit.filter { $0.guid != row.guid }
    }

    private static func pinRow(_ id: String, in context: ModelContext) throws -> TabDataModel? {
        let pinnedRaw = TabDataType.pinnedTab.rawValue
        return try context.fetch(FetchDescriptor<TabDataModel>(
            predicate: #Predicate { $0.guid == id && $0.type == pinnedRaw })).first
    }

    private static func parsedURL(_ raw: String) -> URL? {
        URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parsedURLs(_ panes: [PinContent]) -> [URL]? {
        guard (1...PinUnitContent.maximumPanes).contains(panes.count) else { return nil }
        let urls = panes.compactMap { parsedURL($0.url) }
        return urls.count == panes.count ? urls : nil
    }

    /// Queues `body` on the store's FIFO writer at once.
    private func run(_ store: LocalStore, ids: [String] = [], skipped: [Int] = [],
                     _ body: @escaping (LocalStore, ModelContext) throws -> PinBodyResult) -> PinWriteTicket {
        let ticket = PinWriteTicket(ids: ids)
        store.enqueueBackgroundWrite({ [weak store] context -> PinBodyResult in
            guard let store else { throw LocalStoreWriteError.storeUnavailable }
            return try body(store, context)
        }, completion: { result in
            switch result {
            case .success(let written) where written.taken:
                ticket.settle(.taken, remap: written.remap, affected: written.affected, skipped: skipped)
            case .success:
                ticket.settle(.refused(.notFound), skipped: skipped)
            case .failure(let error):
                AppLogError("[PinStore] write failed: \(error)")
                ticket.settle(.refused(Self.refusal(error)), skipped: skipped)
            }
        })
        return ticket
    }

    static func refusal(_ error: Error) -> PinWriteRefusal {
        switch error as? LocalStoreWriteError {
        case .rowNotFound?, .noCandidateSurvived?: return .notFound
        case .rowNotInActiveScope?: return .notInActiveScope
        case .invalidURL?: return .invalidURL
        case .migrationInFlight?: return .scopeApplicationBlocked
        case .storeUnavailable?: return .storeUnavailable
        default:
            if error is PinnedTabTransferError || error is BookmarkPinConversionError { return .notFound }
            return .failed(String(describing: error))
        }
    }
}

/// What a legacy body answers.
private struct PinBodyResult: Sendable {
    var taken: Bool
    var remap = PinIdRemap()
    var affected: [String] = []

    static let taken = PinBodyResult(taken: true)
    static let notTaken = PinBodyResult(taken: false)
}

extension PinWriteRefusal {
    /// The legacy store's error for a refusal, for callers whose throwing
    /// flow classifies `LocalStoreWriteError` (the scope follower).
    var legacyError: Error {
        switch self {
        case .scopeApplicationBlocked: return LocalStoreWriteError.migrationInFlight
        case .storeUnavailable: return LocalStoreWriteError.storeUnavailable
        case .invalidURL: return LocalStoreWriteError.invalidURL
        case .notFound: return LocalStoreWriteError.rowNotFound
        case .notInActiveScope: return LocalStoreWriteError.rowNotInActiveScope
        case .staleScope, .failed: return self
        }
    }
}

extension PinStore {
    /// `perform` for a throwing flow: a refusal is thrown.
    @discardableResult
    func performThrowing(_ write: PinWrite) async throws -> PinWriteAnswer {
        let answer = await perform(write)
        if case .refused(let refusal) = answer.outcome { throw refusal }
        return answer
    }
}
