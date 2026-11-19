// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import Foundation
import PhiDataCore

// The pure half of the core's bookmark adapter (docs/phi-data-core.md, "The
// core's bookmark adapter"): owners, the rows of the Bookmarks family as the
// facade's trees, the command of each facade write, the answers, and the rule
// that sorts imported folders. Step B1: nothing in the app uses it yet.

/// An owner of a bookmark tree in the facade's and in the core's terms.
struct DataCoreBookmarkOwners: Sendable {
    /// `LocalStore.defaultSpaceId`: the facade's name of `SpaceRef.default_space`.
    let defaultSpace: String

    func owner(_ owner: Phi_Host_V1_SpaceOwner) -> BookmarkOwner {
        switch owner.space.kind {
        case .space(let id)?: return BookmarkOwner(profileId: owner.profile, spaceId: id)
        case .defaultSpace?, nil: return BookmarkOwner(profileId: owner.profile, spaceId: defaultSpace)
        }
    }

    func spaceRef(_ spaceId: String) -> Phi_Host_V1_SpaceRef {
        var ref = Phi_Host_V1_SpaceRef()
        if spaceId == defaultSpace {
            ref.defaultSpace = Phi_Host_V1_Empty()
        } else {
            ref.space = spaceId
        }
        return ref
    }

    func spaceOwner(_ owner: BookmarkOwner) -> Phi_Host_V1_SpaceOwner {
        var value = Phi_Host_V1_SpaceOwner()
        value.profile = owner.profileId
        value.space = spaceRef(owner.spaceId)
        return value
    }

    /// The core's destination. The root and an app placeholder of it are
    /// `use_root`; any other ID names that folder (the owner's own root ID
    /// included, which the core takes as the root).
    func destination(_ owner: BookmarkOwner, _ parent: BookmarkParent) -> Phi_Host_V1_BookmarkDestination {
        var destination = Phi_Host_V1_BookmarkDestination()
        destination.owner = spaceOwner(owner)
        if let id = parent.folderId, !BookmarkParent.isSyntheticRootId(id) {
            destination.folder = id
        } else {
            destination.useRoot = Phi_Host_V1_Empty()
        }
        return destination
    }
}

/// Panes 3 and 4 of a split bookmark (decision A): the one place that reads
/// and writes them. The pinned core (ABI 1.33) has no member for them, so a
/// row delivers none and a write drops them. Step B2 needs the core of branch
/// `m5-wide-splits`: the repeated member of `BookmarkRow`, `extra` on the
/// second pane of the creation commands and the `extra_panes` patch of
/// `EditBookmark`; then `carried` becomes true and these three functions
/// read and write those members (`DataCoreBookmarkAdapterTests`
/// `testExtraPanesRoundTrip` is ready for it).
enum DataCoreBookmarkExtraPanes {
    static let carried = false

    /// The panes after the second of a row.
    static func panes(of row: Phi_Host_V1_BookmarkRow) -> [SplitBookmarkExtraPane] {
        []
    }

    /// Writes the panes of a creation into its second pane. Whether some
    /// were dropped.
    static func write(_ panes: [SplitBookmarkExtraPane], into secondary: inout Phi_Host_V1_SecondaryBookmark) -> Bool {
        !panes.isEmpty
    }

    /// Writes an edit of the panes. Whether it was dropped.
    static func write(_ panes: [SplitBookmarkExtraPane], into edit: inout Phi_Host_V1_EditBookmark) -> Bool {
        true
    }
}

/// The images of a row as the facade carries them: the primary pane's
/// encoded bytes. A BGRA image and an image over 1 MiB (`too_large`) are none.
enum DataCoreBookmarkImages {
    /// The most rows that one `ReadRowImages` takes.
    static let readLimit = 100

    static func primary(_ row: Phi_Host_V1_RowImagesRow) -> Data? {
        guard row.found, row.hasPrimary, case .image(let asset)? = row.primary.kind,
              case .encoded(let bytes)? = asset.kind else { return nil }
        return bytes
    }
}

/// Every tree of the Bookmarks family as the facade's values, with each row
/// by ID (the roots too).
struct DataCoreBookmarkForest: Equatable {
    var trees: [BookmarkOwner: BookmarkTree]
    var records: [String: BookmarkRecord]

    /// The owner's tree; an owner without a root (a Profile without its
    /// default tree, a hidden or unknown Space) has an empty one.
    func tree(of owner: BookmarkOwner) -> BookmarkTree {
        trees[owner] ?? .empty(owner)
    }

    /// The trees of a snapshot. The core lists each root followed by its
    /// subtree, siblings in their order; each row's place among its siblings
    /// is its place in that list, and the tree is built as the legacy rows
    /// are (`BookmarkTree.build`). `favicon` is the primary image of a
    /// bookmark row.
    static func build(_ snapshot: Phi_Host_V1_BookmarksSnapshot, owners: DataCoreBookmarkOwners,
                      favicon: (Phi_Host_V1_BookmarkRow) -> Data? = { _ in nil }) -> DataCoreBookmarkForest {
        var stored: [BookmarkOwner: [BookmarkTree.StoredRow]] = [:]
        var places: [String: Int] = [:]
        for row in snapshot.bookmarks {
            let owner = owners.owner(row.owner)
            let parent = row.hasParent ? row.parent : nil
            let key = parent ?? ""
            let place = places[key, default: 0]
            places[key] = place + 1
            stored[owner, default: []].append(BookmarkTree.StoredRow(
                record: record(row, owner: owner, favicon: row.folder ? nil : favicon(row)),
                storedParentId: parent, index: place))
        }
        var trees: [BookmarkOwner: BookmarkTree] = [:]
        var records: [String: BookmarkRecord] = [:]
        for (owner, rows) in stored {
            let tree = BookmarkTree.build(owner: owner, rows: rows)
            trees[owner] = tree
            for row in tree.rows { records[row.id] = row }
            if let rootId = tree.rootId, let root = rows.first(where: { $0.record.id == rootId }) {
                records[rootId] = root.record.with(parentId: nil, isRoot: true)
            }
        }
        return DataCoreBookmarkForest(trees: trees, records: records)
    }

    /// One row as the facade's value. Empty optional strings are none, as
    /// the legacy rows store them. The core keeps no dates for the app
    /// (open question E).
    static func record(_ row: Phi_Host_V1_BookmarkRow, owner: BookmarkOwner, favicon: Data?) -> BookmarkRecord {
        func text(_ has: Bool, _ value: String) -> String? { has && !value.isEmpty ? value : nil }
        let secondaryUrl = text(row.hasSecondaryURL, row.secondaryURL)
        return BookmarkRecord(
            id: row.id, parentId: row.hasParent ? row.parent : nil, owner: owner, isFolder: row.folder,
            isRoot: false, title: row.title, overrideTitle: row.hasOverrideTitle ? row.overrideTitle : nil,
            url: row.url, icon: row.icon, secondaryUrl: secondaryUrl,
            secondaryTitle: text(row.hasSecondaryTitle, row.secondaryTitle),
            extraPanes: secondaryUrl == nil ? [] : DataCoreBookmarkExtraPanes.panes(of: row),
            layout: text(row.hasLayout, row.layout),
            lastSeen: row.hasLastSeenMs ? Date(timeIntervalSince1970: Double(row.lastSeenMs) / 1000) : nil,
            favicon: favicon, createdDate: nil, updatedDate: nil)
    }

    /// The folder a write names inside `tree`: nil for the root (the root
    /// itself, a placeholder of it, or the tree's root ID), the folder's ID
    /// for a folder of the tree, and `.missing` for anything else; the
    /// adapter refuses a missing parent (the legacy store fell back to the
    /// root).
    enum Resolved: Equatable {
        case root
        case folder(String)
        case missing
    }

    static func resolve(_ parent: BookmarkParent, in tree: BookmarkTree) -> Resolved {
        guard let id = parent.folderId, !BookmarkParent.isSyntheticRootId(id), id != tree.rootId else {
            return tree.rootId == nil ? .missing : .root
        }
        guard let folder = tree.record(id), folder.isFolder else { return .missing }
        return .folder(id)
    }
}

/// The command of each facade write. Each returns the fill of one command.
enum DataCoreBookmarkCommands {
    typealias Fill = DataCoreSpaceCommands.Fill

    /// What a user typed or a tab shows; the core normalizes it as the app's
    /// input did.
    static func userText(_ text: String) -> Phi_Host_V1_UrlInput {
        var input = Phi_Host_V1_UrlInput()
        input.userText = text
        return input
    }

    /// The facade's index as the core's: nil appends, a negative index is 0;
    /// the core clamps a large one.
    static func index(_ index: Int?) -> Int64? {
        index.map { Int64(clamping: max($0, 0)) }
    }

    static func createFolder(title: String, at destination: Phi_Host_V1_BookmarkDestination, index: Int?) -> Fill {
        let index = Self.index(index)
        return { command in
            command.createFolder.title = title
            command.createFolder.destination = destination
            if let index { command.createFolder.index = index }
        }
    }

    /// The second pane of a new bookmark, or nil for a single page. A layout
    /// and extra panes go only with a second URL, as the legacy store kept
    /// them. `dropped` is set when extra panes could not be carried.
    static func secondary(_ content: BookmarkContent, dropped: inout Bool) -> Phi_Host_V1_SecondaryBookmark? {
        guard let url = content.secondaryUrl else { return nil }
        var secondary = Phi_Host_V1_SecondaryBookmark()
        secondary.url = userText(url)
        if let title = content.secondaryTitle, !title.isEmpty { secondary.title = title }
        if let layout = content.layout { secondary.layout = layout }
        if DataCoreBookmarkExtraPanes.write(content.extraPanes, into: &secondary) { dropped = true }
        return secondary
    }

    static func createBookmark(_ content: BookmarkContent, at destination: Phi_Host_V1_BookmarkDestination,
                               index: Int?, dropped: inout Bool) -> Fill {
        var bookmark = Phi_Host_V1_CreateBookmark()
        bookmark.url = userText(content.url)
        if let title = content.title { bookmark.title = title }
        bookmark.emptyTitle = .useURL
        if let secondary = secondary(content, dropped: &dropped) { bookmark.secondary = secondary }
        if let favicon = content.favicon { bookmark.asset.encoded = favicon }
        bookmark.destination = destination
        if let index = Self.index(index) { bookmark.index = index }
        let value = bookmark
        return { $0.createBookmark = value }
    }

    static func createFolderWithBookmarks(title: String, at destination: Phi_Host_V1_BookmarkDestination,
                                          index: Int?, bookmarks: [BookmarkContent], dropped: inout Bool) -> Fill {
        let members = bookmarks.map { content -> Phi_Host_V1_FolderBookmark in
            var bookmark = Phi_Host_V1_FolderBookmark()
            bookmark.url = userText(content.url)
            if let title = content.title { bookmark.title = title }
            bookmark.emptyTitle = .useURL
            if let secondary = secondary(content, dropped: &dropped) { bookmark.secondary = secondary }
            if let favicon = content.favicon { bookmark.asset.encoded = favicon }
            return bookmark
        }
        return AccountSession.folderWithBookmarks(title: title, destination: destination,
                                                  index: Self.index(index), bookmarks: members)
    }

    /// One chunk of an import. The titles are the host's already (the
    /// legacy fallbacks are applied when the rows are made), so they are
    /// kept as sent.
    static func importChunk(_ chunk: BookmarkImportChunk, at destination: Phi_Host_V1_BookmarkDestination) -> Fill {
        let rows = chunk.rows.map { row -> Phi_Host_V1_ImportedRow in
            var imported = Phi_Host_V1_ImportedRow()
            if let parent = row.parent { imported.parent = UInt32(parent) }
            imported.source = Int64(row.source)
            switch row.kind {
            case .folder(let title):
                imported.folder = title
            case .bookmark(let url, let title, let secondaryUrl, let secondaryTitle, let layout):
                var bookmark = Phi_Host_V1_ImportedBookmark()
                bookmark.url = userText(url)
                bookmark.title = title
                bookmark.emptyTitle = .preserve
                if let secondaryUrl {
                    var secondary = Phi_Host_V1_SecondaryBookmark()
                    secondary.url = userText(secondaryUrl)
                    if let secondaryTitle, !secondaryTitle.isEmpty { secondary.title = secondaryTitle }
                    if let layout { secondary.layout = layout }
                    bookmark.secondary = secondary
                }
                imported.bookmark = bookmark
            }
            return imported
        }
        return AccountSession.importBookmarks(rows, destination: destination, index: index(chunk.index))
    }

    /// The command of an edit of `row`, or nil when it changes nothing that
    /// the core keeps. The rules are the legacy store's: an empty title is
    /// ignored; clearing the second URL clears its title (and, in the core,
    /// its layout and image); a layout applies only to a row that has a
    /// second URL after the edit; an icon only to a folder (the core ignores
    /// it for a bookmark, as the legacy store did). A title alone is
    /// `RenameBookmark`. `dropped` is set when extra panes could not be
    /// carried.
    static func edit(_ edit: BookmarkEdit, of row: BookmarkRecord, owner: Phi_Host_V1_SpaceOwner,
                     dropped: inout Bool) -> Fill? {
        var command = Phi_Host_V1_EditBookmark()
        command.id = row.id
        command.owner = owner
        command.emptyTitle = .useURL
        var changesMore = false
        let title = edit.title.flatMap { $0.isEmpty ? nil : $0 }
        if let url = edit.url {
            command.url = userText(url)
            changesMore = true
        }
        var hasSecondary = row.secondaryUrl != nil
        var clearsSecondary = false
        if let secondary = edit.secondaryUrl {
            if let url = secondary, !url.isEmpty {
                command.secondaryURL.set = userText(url)
                hasSecondary = true
            } else {
                command.secondaryURL.clear = Phi_Host_V1_Empty()
                hasSecondary = false
                clearsSecondary = true
            }
            changesMore = true
        }
        if !clearsSecondary, let secondaryTitle = edit.secondaryTitle {
            if let value = secondaryTitle, !value.isEmpty {
                command.secondaryTitle.set = value
            } else {
                command.secondaryTitle.clear = Phi_Host_V1_Empty()
            }
            changesMore = true
        }
        if let layout = edit.layout, hasSecondary {
            command.layout.set = layout
            changesMore = true
        }
        if let panes = edit.extraPanes, hasSecondary, panes != row.extraPanes {
            if DataCoreBookmarkExtraPanes.write(panes, into: &command) {
                dropped = true
            } else {
                changesMore = true
            }
        }
        if let icon = edit.icon {
            command.icon = icon
            changesMore = true
        }
        if !changesMore {
            guard let title else { return nil }
            var rename = Phi_Host_V1_RenameBookmark()
            rename.id = row.id
            rename.owner = owner
            rename.title = title
            rename.emptyTitle = .useURL
            let value = rename
            return { $0.renameBookmark = value }
        }
        if let title { command.title = title }
        let value = command
        return { $0.editBookmark = value }
    }

    /// The strict move of rows of one owner; `index` counts the siblings
    /// before the rows leave them.
    static func move(ids: [String], source: Phi_Host_V1_SpaceOwner, destination: Phi_Host_V1_BookmarkDestination,
                     index: Int?) -> Fill {
        let index = Self.index(index)
        return { command in
            command.moveBookmarks.ids = ids
            command.moveBookmarks.source = source
            command.moveBookmarks.destination = destination
            if let index { command.moveBookmarks.index = index }
        }
    }

    static func moveSelection(_ gesture: Phi_Host_V1_MoveGesture, ids: [String], sourceProfile: String,
                              sourceSpace: Phi_Host_V1_SpaceRef, destination: Phi_Host_V1_BookmarkDestination,
                              index: Int?) -> Fill {
        let index = Self.index(index)
        return { command in
            command.moveBookmarkSelection.gesture = gesture
            command.moveBookmarkSelection.ids = ids
            command.moveBookmarkSelection.sourceProfile = sourceProfile
            command.moveBookmarkSelection.sourceSpace = sourceSpace
            command.moveBookmarkSelection.destination = destination
            if let index { command.moveBookmarkSelection.index = index }
        }
    }

    static func delete(ids: [String], owner: Phi_Host_V1_SpaceOwner) -> Fill {
        { command in
            command.deleteBookmarks.ids = ids
            command.deleteBookmarks.owner = owner
        }
    }

    static func clone(_ rows: [BookmarkTree.ClonedRow], source: Phi_Host_V1_SpaceOwner,
                      destination: Phi_Host_V1_BookmarkDestination) -> Fill {
        AccountSession.copyBookmarks(rows.map { ($0.id, $0.whole) }, source: source, destination: destination)
    }
}

/// The core's answers as the facade's.
enum DataCoreBookmarkAnswers {
    /// A rejection as the facade's refusal. A row or folder that is not
    /// there, or is of another owner, is `notFound`, as the legacy store
    /// answered it; an owner that takes no writes (an unavailable Profile, a
    /// hidden or deleted Space) is `targetNotWritable`; `STALE_REVISION`
    /// after the last attempt, `INVALID_STATE` (a bound, a gesture the core
    /// refuses), a cycle and the Pin repair gates are `failed` with the
    /// code's name.
    static func refusal(_ code: Phi_Host_V1_RejectionCode) -> BookmarkWriteRefusal {
        switch code {
        case .invalidURL: return .invalidURL
        case .notFound, .wrongOwner, .invalidParent: return .notFound
        case .protectedRoot: return .root
        case .unavailableOwner: return .targetNotWritable
        default: return .failed("\(code)")
        }
    }

    /// A command's outcome: `changed`, `created` and `unchanged` (the core
    /// held it already) are taken.
    static func outcome(_ outcome: Phi_Host_V1_Outcome) -> BookmarkWriteAnswer.Outcome {
        switch outcome.kind {
        case .rejected(let rejection)?: return .refused(refusal(rejection.code))
        case .changed?, .created?, .unchanged?: return .taken
        default: return .refused(.failed("unexpected outcome"))
        }
    }

    /// The revision of a command that changed the store, nil otherwise.
    static func changedRevision(_ outcome: Phi_Host_V1_Outcome) -> Int64? {
        switch outcome.kind {
        case .changed?, .created?: return outcome.revision
        default: return nil
        }
    }
}

/// The legacy import's last step (`reorderImportedBrowserFoldersBody`) as a
/// rule over the tree: at the root of an owner, the folders that are not an
/// import's, then the imported browsers' folders by browser (Chrome, Arc,
/// Dia, Safari; equal ranks keep their order), then the bookmarks. The core
/// has no such command; the adapter sends it as one `MoveBookmarks` of the
/// root's folders, in that order, to index 0.
struct DataCoreImportedFolders: Sendable {
    /// The legacy store's localized landing folder titles.
    let arcTitle: String
    let diaTitle: String

    /// `LocalStore.importedBrowserFolderRank`.
    func rank(title: String, source: Int) -> Int? {
        if source == 3 || title == arcTitle { return 1 }
        if title == diaTitle { return 2 }
        let lowercased = title.lowercased()
        if lowercased.contains("chrome") { return 0 }
        if lowercased.contains("safari") { return 3 }
        return nil
    }

    /// The root's folders in their new order, or nil when no folder is an
    /// import's or the order already holds. `sources` are the import sources
    /// that the adapter knows (the core's rows do not carry them).
    func order(rootChildren: [BookmarkRecord], sources: [String: Int]) -> [String]? {
        let ranked = rootChildren.enumerated().compactMap { offset, row -> (rank: Int, offset: Int, id: String)? in
            guard row.isFolder, let rank = rank(title: row.title, source: sources[row.id] ?? 0) else { return nil }
            return (rank, offset, row.id)
        }
        guard !ranked.isEmpty else { return nil }
        let imported = Set(ranked.map(\.id))
        let sorted = ranked.sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }.map(\.id)
        let folders = rootChildren.filter { $0.isFolder && !imported.contains($0.id) }.map(\.id) + sorted
        return rootChildren.prefix(folders.count).map(\.id) == folders ? nil : folders
    }
}
#endif
