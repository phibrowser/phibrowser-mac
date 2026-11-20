// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import SwiftData

extension LocalStore {
    /// The bookmark facade of this store's account. On the data core's
    /// integration branch (step B2) it is the core's adapter of the account
    /// (`AccountDataCore.bookmarkStore`), the guest's as an account's, and
    /// nothing reachable reads or writes a legacy bookmark row; the open-source
    /// build keeps the legacy store until its guards go.
    var bookmarkStore: BookmarkStore {
        #if PHI_OSS_BUILD
        LegacyBookmarkStore(store: self)
        #else
        account.dataCore.bookmarkStore
        #endif
    }
}

/// The bookmark facade over the legacy store (step F1). Each write runs the
/// legacy body that the old fire-and-forget entry ran, on the same FIFO writer,
/// in one transaction that a throw rolls back. Creations mint their IDs here,
/// before the write is queued, as the core plans them. Since step B2 only the
/// open-source build uses it; on the integration branch it stays, unreachable,
/// as the reference of the M6 import.
final class LegacyBookmarkStore: BookmarkStore {
    private weak var store: LocalStore?

    init(store: LocalStore) {
        self.store = store
    }

    // MARK: Reads

    @MainActor
    func tree(of owner: BookmarkOwner) -> BookmarkTree {
        guard let store, let models = store.legacyBookmarkModels(of: owner) else { return .empty(owner) }
        return Self.tree(owner, models)
    }

    @MainActor
    func treeUpdates(of owner: BookmarkOwner) -> AnyPublisher<BookmarkTreeDelivery, Never> {
        guard let store else { return Just(.tree(.empty(owner))).eraseToAnyPublisher() }
        // The legacy store makes a tree's root on first use (the manager did it before
        // subscribing); the core makes roots with the account and the Space.
        store.createDefaultRootDir(profileId: owner.profileId, spaceId: owner.spaceId)
        let lastSeen = PassthroughSubject<BookmarkTreeDelivery, Never>()
        let trees = store.bookmarksPublisher(profileId: owner.profileId, spaceId: owner.spaceId,
                                             onLastSeenChange: { rows in
            var seen: [String: Date?] = [:]
            for row in rows { seen[row.guid] = .some(row.lastSeen) }
            if !seen.isEmpty { lastSeen.send(.lastSeen(seen)) }
        })
        return trees
            .map { BookmarkTreeDelivery.tree(Self.tree(owner, $0)) }
            .merge(with: lastSeen)
            .eraseToAnyPublisher()
    }

    @MainActor
    func record(id: String) -> BookmarkRecord? {
        guard let model = store?.getTab(by: id),
              model.dataType == .bookmark || model.dataType == .bookmarkFolder else { return nil }
        let owner = BookmarkOwner(profileId: model.profileId ?? model.profile?.profileId ?? "",
                                  spaceId: model.spaceId ?? LocalStore.defaultSpaceId)
        let isRoot = model.parent == nil && model.dataType == .bookmarkFolder
        let parentId = model.parent.flatMap { $0.parent == nil ? nil : $0.guid }
        return Self.record(model, owner: owner).with(parentId: parentId, isRoot: isRoot)
    }

    func images(of ids: [String]) async -> [String: Data] {
        let store = self.store
        return await MainActor.run {
            var images: [String: Data] = [:]
            for id in ids {
                guard let model = store?.getTab(by: id), model.dataType == .bookmark,
                      let favicon = model.favicon else { continue }
                images[id] = favicon
            }
            return images
        }
    }

    static func tree(_ owner: BookmarkOwner, _ models: [TabDataModel]) -> BookmarkTree {
        let rows = models
            .filter { $0.dataType == .bookmark || $0.dataType == .bookmarkFolder }
            .map { BookmarkTree.StoredRow(record: record($0, owner: owner),
                                          storedParentId: $0.parent?.guid, index: $0.index) }
        return BookmarkTree.build(owner: owner, rows: rows)
    }

    private static func record(_ model: TabDataModel, owner: BookmarkOwner) -> BookmarkRecord {
        let isFolder = model.dataType == .bookmarkFolder
        return BookmarkRecord(id: model.guid, parentId: model.parent?.guid, owner: owner,
                              isFolder: isFolder, isRoot: false, title: model.title,
                              overrideTitle: model.overrideTitle, url: model.url.absoluteString,
                              icon: model.icon, secondaryUrl: model.secondaryUrl?.absoluteString,
                              secondaryTitle: model.secondaryTitle,
                              extraPanes: model.secondaryUrl == nil ? [] : model.decodedSplitExtraPanes,
                              layout: model.layout, lastSeen: model.lastSeen, favicon: model.favicon,
                              createdDate: model.createdDate, updatedDate: model.updatedDate)
    }

    // MARK: Writes

    @discardableResult
    func submit(_ write: BookmarkWrite) -> BookmarkWriteTicket {
        guard let store else { return .settled(.refused(.storeUnavailable)) }
        switch write {
        case .createFolder(let title, let destination, let index):
            let id = UUID().uuidString
            return run(store, ids: [id]) { store, context in
                Self.noteRootFallback(destination, store: store, in: context)
                _ = try store.createDirectoryBody(title: title, profileId: destination.owner.profileId,
                                                  parentId: destination.parent.folderId, index: index,
                                                  guid: id, spaceId: destination.owner.spaceId, syncId: nil,
                                                  createdDate: nil, strictParent: false, in: context)
                return true
            }

        case .createBookmark(let content, let destination, let index):
            let id = UUID().uuidString
            guard let url = try? store.userInputBookmarkURL(from: content.url) else {
                AppLogError("Invalid bookmark url: \(content.url)")
                return .settled(ids: [id], .refused(.invalidURL))
            }
            // A nil second URL is a single-page bookmark; an unreadable one is refused,
            // never turned into a single-page bookmark.
            var secondary: URL?
            if let raw = content.secondaryUrl {
                guard let parsed = try? store.userInputBookmarkURL(from: raw) else {
                    AppLogError("Invalid bookmark secondary url: \(raw)")
                    return .settled(ids: [id], .refused(.invalidURL))
                }
                secondary = parsed
            }
            return run(store, ids: [id]) { store, context in
                Self.noteRootFallback(destination, store: store, in: context)
                _ = try store.createBookmarkBody(url: url, title: content.title,
                                                 profileId: destination.owner.profileId,
                                                 parentId: destination.parent.folderId, index: index, guid: id,
                                                 spaceId: destination.owner.spaceId, secondaryUrl: secondary,
                                                 secondaryTitle: content.secondaryTitle,
                                                 splitExtraPanes: content.extraPanes, layout: content.layout,
                                                 favicon: content.favicon, syncId: nil, createdDate: nil,
                                                 allowsEmptyTitle: false, strictParent: false, in: context)
                return true
            }

        case .createFolderWithBookmarks(let title, let destination, let index, let bookmarks):
            let folderId = UUID().uuidString
            let bookmarkIds = bookmarks.map { _ in UUID().uuidString }
            var urls: [(primary: URL, secondary: URL?)] = []
            for content in bookmarks {
                guard let primary = store.normalizedURL(from: content.url) else {
                    AppLogError("Invalid bookmark url: \(content.url)")
                    return .settled(ids: [folderId] + bookmarkIds, .refused(.invalidURL))
                }
                var secondary: URL?
                if let raw = content.secondaryUrl {
                    guard let parsed = store.normalizedURL(from: raw) else {
                        AppLogError("Invalid bookmark secondary url: \(raw)")
                        return .settled(ids: [folderId] + bookmarkIds, .refused(.invalidURL))
                    }
                    secondary = parsed
                }
                urls.append((primary, secondary))
            }
            return run(store, ids: [folderId] + bookmarkIds) { store, context in
                Self.noteRootFallback(destination, store: store, in: context)
                guard let parent = try store.resolveParent(for: destination.parent.folderId,
                                                           profileId: destination.owner.profileId,
                                                           spaceId: destination.owner.spaceId, in: context) else {
                    throw LocalStoreWriteError.rowNotFound
                }
                let now = Date()
                let folder = try store.insertDirectoryNode(title: title, profileId: destination.owner.profileId,
                                                           parent: parent, index: index, guid: folderId,
                                                           spaceId: parent.spaceId, now: now, in: context)
                for (offset, content) in bookmarks.enumerated() {
                    let node = try store.insertBookmarkNode(title: content.title,
                                                            profileId: destination.owner.profileId,
                                                            url: urls[offset].primary, parent: folder, index: offset,
                                                            guid: bookmarkIds[offset], spaceId: folder.spaceId,
                                                            secondaryUrl: urls[offset].secondary,
                                                            secondaryTitle: content.secondaryTitle,
                                                            layout: content.layout, favicon: content.favicon,
                                                            now: now, in: context)
                    node.decodedSplitExtraPanes = content.extraPanes
                }
                return true
            }

        case .edit(let id, let owner, let edit):
            return run(store) { store, context in
                let changesFields = edit.title != nil || edit.url != nil || edit.secondaryUrl != nil
                    || edit.secondaryTitle != nil || edit.extraPanes != nil || edit.icon != nil
                if changesFields {
                    // The editors ignore an empty title.
                    let title = (edit.title?.isEmpty == false) ? edit.title : nil
                    try store.updateBookmarkBody(id, profileId: owner.profileId, title: title, url: edit.url,
                                                 secondaryUrl: edit.secondaryUrl,
                                                 secondaryTitle: edit.secondaryTitle,
                                                 splitExtraPanes: edit.extraPanes, allowsEmptyTitle: false,
                                                 iconName: edit.icon, expectedSpaceId: owner.spaceId,
                                                 in: context)
                }
                if let layout = edit.layout,
                   let node = try store.bookmarkNode(with: id, in: context),
                   node.secondaryUrl != nil, node.layout != layout {
                    // Only a split bookmark keeps a layout.
                    node.layout = layout
                    node.updatedDate = Date()
                }
                return true
            }

        case .move(let id, let owner, let parent, let index):
            return run(store) { store, context in
                Self.noteRootFallback(BookmarkDestination(owner: owner, parent: parent), store: store, in: context)
                try store.moveBookmarkBody(id, profileId: owner.profileId, toParentGuid: parent.folderId,
                                           toSpaceId: nil, index: index ?? Int.max, strictParent: false,
                                           recordsLocationEdit: true, in: context)
                return true
            }

        case .moveSelection(let ids, let owner, let parent, let index):
            return run(store) { store, context in
                try store.moveSelectedBookmarksBody(ids, profileId: owner.profileId, to: parent.folderId,
                                                    newIndex: index, expectedSpaceId: owner.spaceId,
                                                    in: context)
            }

        case .moveToSpace(let ids, let source, let destination, let index):
            return run(store) { store, context in
                try store.moveBookmarksBody(ids, sourceProfileId: source.profileId,
                                            toSpaceId: destination.owner.spaceId,
                                            targetProfileId: destination.owner.profileId,
                                            readOnlyTargetRoot: false, recordsLocationEdit: true,
                                            sourceSpaceId: source.spaceId,
                                            targetParentId: destination.parent.folderId,
                                            destinationIndex: index, in: context)
                return true
            }

        case .delete(let ids, let owner):
            return run(store) { store, context in
                var deleted = false
                for id in ids {
                    do {
                        try store.deleteBookmarkBody(id, profileId: owner.profileId,
                                                     expectedSpaceId: owner.spaceId, in: context)
                        deleted = true
                    } catch LocalStoreWriteError.rowNotFound, LocalStoreWriteError.rowIsRoot {
                        // Gone already (inside a folder deleted before it), of another owner, or a root.
                        continue
                    }
                }
                return deleted
            }

        case .clone(let ids, let source, let target):
            return run(store) { store, context in
                try store.cloneBookmarksBody(ids, sourceProfileId: source.profileId, toSpaceId: target.spaceId,
                                             targetProfileId: target.profileId, in: context)
            }

        case .markSeen(let id, let date):
            return run(store) { store, context in
                guard let node = try store.bookmarkNode(with: id, in: context),
                      node.dataType == .bookmark else { return false }
                node.lastSeen = date
                node.updatedDate = date
                return true
            }

        case .setImage(let id, let image, let expectedURL, let onlyIfMissing):
            return run(store) { store, context in
                guard let node = try store.bookmarkNode(with: id, in: context),
                      node.dataType == .bookmark else { return false }
                if let expectedURL {
                    guard let stored = canonicalFaviconURLString(node.url.absoluteString),
                          canonicalFaviconURLString(expectedURL) == stored else { return false }
                }
                if onlyIfMissing, node.favicon != nil { return false }
                guard node.favicon != image else { return false }
                node.favicon = image
                node.updatedDate = Date()
                return true
            }

        case .importBookmarks(let chunk, let destination):
            let ids = chunk.rows.map { _ in UUID().uuidString }
            let ticket = BookmarkWriteTicket(ids: ids)
            store.enqueueBackgroundWrite({ [weak store] context -> (skipped: [Int], failure: String?) in
                guard let store else { throw LocalStoreWriteError.storeUnavailable }
                return try store.importBookmarkChunkBody(chunk, at: destination, ids: ids, in: context)
            }, completion: { result in
                switch result {
                case .success(let written):
                    ticket.settle(written.failure.map { .refused(.failed($0)) } ?? .taken, skipped: written.skipped)
                case .failure(let error):
                    AppLogError("[BookmarkStore] import chunk failed: \(error)")
                    ticket.settle(.refused(Self.refusal(error)))
                }
            })
            return ticket

        case .reorderImportedFolders(let owner):
            return run(store) { store, context in
                try store.reorderImportedBrowserFoldersBody(profileId: owner.profileId, spaceId: owner.spaceId,
                                                            in: context)
                return true
            }
        }
    }

    /// Queues `body` on the store's FIFO writer at once. A body that answers
    /// false wrote nothing (the legacy entry dropped the write there) and is
    /// answered as refused.
    private func run(_ store: LocalStore, ids: [String] = [],
                     _ body: @escaping (LocalStore, ModelContext) throws -> Bool) -> BookmarkWriteTicket {
        let ticket = BookmarkWriteTicket(ids: ids)
        store.enqueueBackgroundWrite({ [weak store] context -> Bool in
            guard let store else { throw LocalStoreWriteError.storeUnavailable }
            return try body(store, context)
        }, completion: { result in
            switch result {
            case .success(true):
                ticket.settle(.taken)
            case .success(false):
                ticket.settle(.refused(.notFound))
            case .failure(let error):
                AppLogError("[BookmarkStore] write failed: \(error)")
                ticket.settle(.refused(Self.refusal(error)))
            }
        })
        return ticket
    }

    private static func refusal(_ error: Error) -> BookmarkWriteRefusal {
        switch error as? LocalStoreWriteError {
        case .rowNotFound?, .noCandidateSurvived?: return .notFound
        case .rowIsRoot?: return .root
        case .invalidURL?: return .invalidURL
        case .targetNotWritable?: return .targetNotWritable
        case .storeUnavailable?: return .storeUnavailable
        default: return .failed(String(describing: error))
        }
    }

    /// The legacy store still puts a write that names a missing folder under
    /// the owner's root; the core refuses it. Every caller names the root
    /// explicitly since F1, so this logs what would change in B2.
    private static func noteRootFallback(_ destination: BookmarkDestination, store: LocalStore,
                                         in context: ModelContext) {
        guard let folderId = destination.parent.folderId else { return }
        let folder = try? store.bookmarkNode(with: folderId, in: context)
        if folder?.dataType != .bookmarkFolder {
            AppLogWarn("[BookmarkStore] folder \(folderId) is missing; the legacy store falls back to the root")
        }
    }
}

extension LocalStore {
    /// The bookmark rows of one owner on the main context, as `bookmarksPublisher` reads them.
    @MainActor
    func legacyBookmarkModels(of owner: BookmarkOwner) -> [TabDataModel]? {
        guard let context = mainContext else { return nil }
        let profileId = owner.profileId
        let spaceId = owner.spaceId
        let bookmarkRaw = TabDataType.bookmark.rawValue
        let folderRaw = TabDataType.bookmarkFolder.rawValue
        let descriptor = FetchDescriptor<TabDataModel>(
            predicate: #Predicate<TabDataModel> {
                ($0.type == bookmarkRaw || $0.type == folderRaw)
                    && $0.profile?.profileId == profileId
                    && $0.spaceId == spaceId
            },
            sortBy: [SortDescriptor(\.createdDate)]
        )
        do {
            return try context.fetch(descriptor)
        } catch {
            AppLogError("Failed to fetch bookmarks of \(profileId)/\(spaceId): \(error)")
            return nil
        }
    }
}
