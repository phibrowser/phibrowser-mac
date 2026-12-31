// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation

// The bookmark facade (docs/phi-data-core.md, "The bookmark facade"). Every
// bookmark row the app reads or writes goes through `BookmarkStore`. Its one
// implementation is the data core's adapter (`DataCoreBookmarkStore`, since step
// B2), in every build; the legacy implementation was removed when the
// open-source build moved to the core. Nothing here names SwiftData or the
// core, so the hostless adapter package and the harnesses compile it as it is.

/// The owner of one bookmark tree: a Space of a Profile. `spaceId` is the
/// legacy `default-space` for the Profile's default tree, which the core
/// names `SpaceRef.default_space`.
struct BookmarkOwner: Hashable, Sendable {
    let profileId: String
    let spaceId: String
}

/// The parent a write names. The root is its own intent and never stands in
/// for a missing folder (the core's `BookmarkDestination.parent`).
enum BookmarkParent: Hashable, Sendable {
    case root
    case folder(String)

    private static let syntheticRootPrefix = "phi-synthetic-root:"

    /// A new ID for an app-side placeholder of a root, such as
    /// `BookmarkManager.rootFolder`. Each placeholder has its own ID, so two
    /// trees never look alike, and every such ID resolves to the root.
    static func makeSyntheticRootId() -> String {
        syntheticRootPrefix + UUID().uuidString
    }

    static func isSyntheticRootId(_ id: String) -> Bool {
        id.hasPrefix(syntheticRootPrefix)
    }

    /// Resolves a parent ID that an app surface holds: nil, a placeholder's
    /// ID and the store's root of the tree are the root; any other ID is a
    /// folder.
    static func resolve(_ id: String?, storeRootId: String?) -> BookmarkParent {
        guard let id, !id.isEmpty, !isSyntheticRootId(id), id != storeRootId else { return .root }
        return .folder(id)
    }

    var folderId: String? {
        if case .folder(let id) = self { return id }
        return nil
    }
}

/// Where a creation or a move lands.
struct BookmarkDestination: Hashable, Sendable {
    let owner: BookmarkOwner
    let parent: BookmarkParent
}

/// Custom icons of a bookmark, as IconPicker storage values; nil shows the
/// favicon. Device-local data of the row, which the core does not sync.
struct BookmarkIcons: Equatable, Sendable {
    /// One per page in slot order, without trailing nils.
    private(set) var panes: [String?]
    /// Stands for a whole split in place of its panes.
    var split: String?

    init(panes: [String?] = [], split: String? = nil) {
        self.panes = panes
        self.split = split
        dropTrailingNils()
    }

    var isEmpty: Bool { panes.isEmpty && split == nil }

    func pane(_ index: Int) -> String? {
        panes.indices.contains(index) ? panes[index] : nil
    }

    mutating func setPane(_ index: Int, to icon: String?) {
        while panes.count <= index { panes.append(nil) }
        panes[index] = icon
        dropTrailingNils()
    }

    private mutating func dropTrailingNils() {
        while let last = panes.last, last == nil { panes.removeLast() }
    }
}

/// What a new bookmark holds. `url` and the pane URLs are what a user typed or
/// a tab shows; the store normalizes them. `layout` is the raw split layout.
/// `favicon` is the primary pane's image (the core's local asset).
struct BookmarkContent: Equatable, Sendable {
    var url: String
    var title: String?
    var secondaryUrl: String?
    var secondaryTitle: String?
    var extraPanes: [SplitBookmarkExtraPane]
    var layout: String?
    var favicon: Data?
    var icons: BookmarkIcons

    init(url: String, title: String?, secondaryUrl: String? = nil, secondaryTitle: String? = nil,
         extraPanes: [SplitBookmarkExtraPane] = [], layout: String? = nil, favicon: Data? = nil,
         icons: BookmarkIcons = BookmarkIcons()) {
        self.url = url
        self.title = title
        self.secondaryUrl = secondaryUrl
        self.secondaryTitle = secondaryTitle
        self.extraPanes = extraPanes
        self.layout = layout
        self.favicon = favicon
        self.icons = icons
    }
}

/// An edit of one row. A nil member keeps its value. An empty `title` is
/// ignored, as the app's editors always ignored it. `secondaryUrl` and
/// `secondaryTitle` are `.none` to keep, `.some("")` to clear; clearing the
/// second URL also clears its title. `layout` applies to a split bookmark only.
/// `icon` and `folderColor` (`.some(nil)` clears it) apply to a folder, `icons`
/// to a bookmark; without `icons`, each icon follows its page.
struct BookmarkEdit: Equatable, Sendable {
    var title: String?
    var url: String?
    var secondaryUrl: String??
    var secondaryTitle: String??
    var extraPanes: [SplitBookmarkExtraPane]?
    var layout: String?
    var icon: String?
    var folderColor: String??
    var icons: BookmarkIcons?

    init(title: String? = nil, url: String? = nil, secondaryUrl: String?? = nil,
         secondaryTitle: String?? = nil, extraPanes: [SplitBookmarkExtraPane]? = nil,
         layout: String? = nil, icon: String? = nil, folderColor: String?? = nil,
         icons: BookmarkIcons? = nil) {
        self.title = title
        self.url = url
        self.secondaryUrl = secondaryUrl
        self.secondaryTitle = secondaryTitle
        self.extraPanes = extraPanes
        self.layout = layout
        self.icon = icon
        self.folderColor = folderColor
        self.icons = icons
    }
}

/// A row as the store delivers it.
struct BookmarkRecord: Equatable, Sendable {
    let id: String
    /// The folder that holds the row; nil when the row stands directly under
    /// its owner's root, and for the root itself.
    let parentId: String?
    let owner: BookmarkOwner
    let isFolder: Bool
    /// The owner's root folder. A tree never lists it among its rows.
    let isRoot: Bool
    let title: String
    let overrideTitle: String?
    let url: String
    let icon: String
    let secondaryUrl: String?
    let secondaryTitle: String?
    let extraPanes: [SplitBookmarkExtraPane]
    let layout: String?
    let lastSeen: Date?
    /// The primary pane's image. The core keeps images apart from the rows
    /// (`ReadRowImages`); its adapter resolves them, cached by the row's
    /// revision, before it delivers a tree.
    let favicon: Data?
    /// The creation and the last write of this device (the core's rows
    /// carry both since ABI 1.35); the HTML export writes them.
    let createdDate: Date?
    let updatedDate: Date?
    /// The folder's color as "#RRGGBB"; nil follows the theme.
    var folderColor: String?
    /// The custom icons of a bookmark; empty for a folder, whose icon is `icon`.
    var icons = BookmarkIcons()

    /// The title the app shows: the override when it is not empty.
    var displayTitle: String {
        if let overrideTitle, !overrideTitle.isEmpty { return overrideTitle }
        return title
    }
}

/// The tree of one owner.
struct BookmarkTree: Equatable, Sendable {
    let owner: BookmarkOwner
    /// The store's root folder of the owner; nil while the owner has none.
    let rootId: String?
    /// Every row but the root, in pre-order: a parent before its children,
    /// siblings in their order.
    let rows: [BookmarkRecord]

    static func empty(_ owner: BookmarkOwner) -> BookmarkTree {
        BookmarkTree(owner: owner, rootId: nil, rows: [])
    }

    func record(_ id: String) -> BookmarkRecord? {
        rows.first { $0.id == id }
    }

    /// The rows directly under a folder, or under the root for nil.
    func children(of parentId: String?) -> [BookmarkRecord] {
        rows.filter { $0.parentId == parentId }
    }

    /// The row's position among its siblings.
    func siblingIndex(of id: String) -> Int? {
        guard let row = record(id) else { return nil }
        return children(of: row.parentId).firstIndex { $0.id == id }
    }

    /// The folders in pre-order with their depth below the root (0 for a
    /// folder directly under the root).
    func folderOutline() -> [(folder: BookmarkRecord, depth: Int)] {
        var depthById: [String: Int] = [:]
        var outline: [(folder: BookmarkRecord, depth: Int)] = []
        for row in rows where row.isFolder {
            let depth = row.parentId.flatMap { depthById[$0].map { $0 + 1 } } ?? 0
            depthById[row.id] = depth
            outline.append((row, depth))
        }
        return outline
    }

    /// The parent a write names for a folder ID that an app surface holds.
    func parent(forFolderId id: String?) -> BookmarkParent {
        BookmarkParent.resolve(id, storeRootId: rootId)
    }

    /// A store row as the legacy store holds it, before the tree is built.
    struct StoredRow: Equatable {
        var record: BookmarkRecord
        /// The row's stored parent, the root included.
        var storedParentId: String?
        var index: Int
    }

    /// Builds the tree the app has always shown from the rows of one owner.
    /// The root is the first folder without a parent; a row under the root,
    /// without a parent, or whose parent is not among the rows stands at the
    /// top; a row under a bookmark that is not a folder is not shown.
    /// Siblings follow their stored index.
    static func build(owner: BookmarkOwner, rows: [StoredRow]) -> BookmarkTree {
        let sorted = rows.sorted { lhs, rhs in
            let lhsParent = lhs.storedParentId ?? ""
            let rhsParent = rhs.storedParentId ?? ""
            if lhsParent != rhsParent { return lhsParent < rhsParent }
            if lhs.index != rhs.index { return lhs.index < rhs.index }
            return lhs.record.id < rhs.record.id
        }
        let rootId = sorted.first { $0.storedParentId == nil && $0.record.isFolder }?.record.id
        var byId: [String: StoredRow] = [:]
        for row in sorted where byId[row.record.id] == nil { byId[row.record.id] = row }

        var topLevel: [StoredRow] = []
        var childrenByParent: [String: [StoredRow]] = [:]
        for row in sorted where row.record.id != rootId {
            guard let parentId = row.storedParentId, parentId != rootId, let parent = byId[parentId] else {
                topLevel.append(row)
                continue
            }
            if parent.record.isFolder { childrenByParent[parentId, default: []].append(row) }
        }

        var emitted: [BookmarkRecord] = []
        var seen = Set<String>()
        func emit(_ row: StoredRow, parentId: String?) {
            guard seen.insert(row.record.id).inserted else { return }
            emitted.append(row.record.with(parentId: parentId, isRoot: false))
            for child in childrenByParent[row.record.id] ?? [] {
                emit(child, parentId: row.record.id)
            }
        }
        topLevel.forEach { emit($0, parentId: nil) }
        return BookmarkTree(owner: owner, rootId: rootId, rows: emitted)
    }

    /// A row of a copy in the core's form (`CloneBookmarks`): the source rows
    /// in pre-order, a folder copied with every descendant marked `whole`.
    struct ClonedRow: Equatable, Sendable {
        let id: String
        let whole: Bool
    }

    /// The rows a copy of `ids` lists, as the legacy copy chooses them: a
    /// folder selected with some of its descendants is a shell that holds
    /// only those, a folder selected by itself is copied whole, and a row
    /// that is not in the tree is left out. The core's adapter sends this
    /// list and refuses a list longer than `cloneLimit` (decision D).
    func cloneRows(for ids: [String]) -> [ClonedRow] {
        let selected = Set(ids)
        var hasSelectedDescendant = Set<String>()
        for row in rows where selected.contains(row.id) {
            var parentId = row.parentId
            while let current = parentId, let parent = record(current) {
                hasSelectedDescendant.insert(current)
                parentId = parent.parentId
            }
        }
        // An unselected folder between a shell and a selected row is not
        // copied: the row's copy goes under the shell's copy, as the legacy
        // copy puts it, and as the core puts a row under the copy of its
        // nearest listed ancestor.
        var listed: [ClonedRow] = []
        var wholeAncestors = Set<String>()
        for row in rows {
            let insideWhole = row.parentId.map { wholeAncestors.contains($0) } ?? false
            guard insideWhole || selected.contains(row.id) else { continue }
            let whole = row.isFolder && (insideWhole || !hasSelectedDescendant.contains(row.id))
            listed.append(ClonedRow(id: row.id, whole: whole))
            if whole { wholeAncestors.insert(row.id) }
        }
        return listed
    }

    static let cloneLimit = 1_000
}

extension BookmarkRecord {
    func with(parentId: String?, isRoot: Bool) -> BookmarkRecord {
        BookmarkRecord(id: id, parentId: parentId, owner: owner, isFolder: isFolder, isRoot: isRoot,
                       title: title, overrideTitle: overrideTitle, url: url, icon: icon,
                       secondaryUrl: secondaryUrl, secondaryTitle: secondaryTitle, extraPanes: extraPanes,
                       layout: layout, lastSeen: lastSeen, favicon: favicon,
                       createdDate: createdDate, updatedDate: updatedDate,
                       folderColor: folderColor, icons: icons)
    }
}

/// What a tree subscription delivers: the whole tree, or only the last-seen
/// times of some bookmarks by ID, nil for a time that was cleared (the legacy
/// store's light path; the core always delivers the tree).
enum BookmarkTreeDelivery {
    case tree(BookmarkTree)
    case lastSeen([String: Date?])
}

/// A write, one for each core command or work that the core's adapter sends.
/// Writes run in the order they are submitted.
enum BookmarkWrite: Equatable, Sendable {
    /// `CreateFolder`. Answers one ID.
    case createFolder(title: String, at: BookmarkDestination, index: Int?)
    /// `CreateBookmark`. Answers one ID.
    case createBookmark(BookmarkContent, at: BookmarkDestination, index: Int?)
    /// `CreateFolderWithBookmarks`. Answers the folder's ID, then one for each
    /// bookmark in order.
    case createFolderWithBookmarks(title: String, at: BookmarkDestination, index: Int?,
                                   bookmarks: [BookmarkContent])
    /// `EditBookmark`, or `RenameBookmark` when only the title changes; then
    /// the device-local work `SetRowIcons` for a folder's color and a
    /// bookmark's icons.
    case edit(id: String, owner: BookmarkOwner, BookmarkEdit)
    /// `MoveBookmarks` of one row inside its owner. `index` counts the
    /// siblings after the row left them (the app's drag coordinates); nil
    /// appends. The core's adapter translates it (`BookmarkMoveIndex.beforeRemoval`).
    case move(id: String, owner: BookmarkOwner, to: BookmarkParent, index: Int?)
    /// `MoveBookmarkSelection(SELECTION)`: nested rows filtered as the native
    /// drag filters them; `index` counts the siblings before the rows leave;
    /// nil appends. A row of another owner is left where it is.
    case moveSelection(ids: [String], owner: BookmarkOwner, to: BookmarkParent, index: Int?)
    /// `MoveBookmarkSelection(SPACE_BATCH)` to another Space.
    case moveToSpace(ids: [String], from: BookmarkOwner, to: BookmarkDestination, index: Int?)
    /// `DeleteBookmarks`. A row that is gone already, or of another owner, is
    /// left out; the others go in one transaction.
    case delete(ids: [String], owner: BookmarkOwner)
    /// `CloneBookmarks` to the end of another owner's root. Answers the
    /// copies' IDs where the store knows them.
    case clone(ids: [String], from: BookmarkOwner, to: BookmarkOwner)
    /// `CloneBookmarks` of the rows that the caller listed from the source
    /// tree (`BookmarkTree.cloneRows`) to a folder at `index` (nil appends),
    /// planned at submission like a creation. Answers one ID for each listed
    /// row, in order, so the first is the copy of the first row. A list that
    /// is empty or longer than `BookmarkTree.cloneLimit` is refused. The
    /// sidebar's Duplicate of a folder sends it.
    case copy(rows: [BookmarkTree.ClonedRow], from: BookmarkOwner, to: BookmarkDestination, index: Int?)
    /// The work `MarkRowSeen`.
    case markSeen(id: String, at: Date)
    /// The work `SetRowImages` for the primary pane. `expectedURL` limits the
    /// write to a row whose URL is still that page; `onlyIfMissing` to a row
    /// without an image.
    case setImage(id: String, image: Data, expectedURL: String?, onlyIfMissing: Bool)
    /// `ImportBookmarks`: one chunk of a browser import, all its rows in one
    /// transaction. Answers one ID for each row of the chunk, skipped or not,
    /// and the chunk's skipped rows. Callers use `BookmarkStore.importBookmarks`.
    case importBookmarks(BookmarkImportChunk, at: BookmarkDestination)
    /// The legacy import's last step: the imported browsers' folders at the
    /// root of an owner sorted by browser, ahead of the other rows. The core
    /// has no such command; the core's adapter sends `MoveBookmarks` computed
    /// from the tree and the rows' import sources (`DataCoreImportedFolders`).
    case reorderImportedFolders(owner: BookmarkOwner)
}

/// Why a write was not taken.
enum BookmarkWriteRefusal: Error, Equatable, Sendable {
    case invalidURL
    case notFound
    case root
    case targetNotWritable
    /// More rows than one command takes (decision D: a copy of more than
    /// 1,000 rows is refused, and the window shows an alert).
    case tooManyRows(limit: Int)
    case storeUnavailable
    case failed(String)
}

/// The answer to one write.
struct BookmarkWriteAnswer: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case taken
        case refused(BookmarkWriteRefusal)
    }

    let outcome: Outcome
    /// The IDs of what the write creates, in the order the write names them.
    let ids: [String]
    /// For an import chunk: the rows that were not written, by their place
    /// in the chunk (a bookmark whose URL cannot be read).
    var skipped: [Int] = []

    var isTaken: Bool { outcome == .taken }
}

/// A submitted write. A creation's IDs are known at once, before the write is
/// durable: the legacy store mints them here, the core plans them (open point
/// 19, decision C: one fixed operation without an expected revision, so a
/// planned ID never changes). A caller binds these IDs and no others.
final class BookmarkWriteTicket: @unchecked Sendable {
    let ids: [String]
    private let lock = NSLock()
    private var outcome: BookmarkWriteAnswer.Outcome?
    private var skipped: [Int] = []
    private var waiters: [CheckedContinuation<BookmarkWriteAnswer, Never>] = []

    init(ids: [String] = []) {
        self.ids = ids
    }

    /// A ticket whose answer is already known.
    static func settled(ids: [String] = [], _ outcome: BookmarkWriteAnswer.Outcome) -> BookmarkWriteTicket {
        let ticket = BookmarkWriteTicket(ids: ids)
        ticket.settle(outcome)
        return ticket
    }

    /// Records the answer; only the first one counts.
    func settle(_ outcome: BookmarkWriteAnswer.Outcome, skipped: [Int] = []) {
        lock.lock()
        guard self.outcome == nil else {
            lock.unlock()
            return
        }
        self.outcome = outcome
        self.skipped = skipped
        let resumed = waiters
        waiters = []
        lock.unlock()
        let answer = BookmarkWriteAnswer(outcome: outcome, ids: ids, skipped: skipped)
        resumed.forEach { $0.resume(returning: answer) }
    }

    /// The answer, once the write ran.
    var settledAnswer: BookmarkWriteAnswer? {
        lock.lock()
        defer { lock.unlock() }
        return outcome.map { BookmarkWriteAnswer(outcome: $0, ids: ids, skipped: skipped) }
    }

    func answer() async -> BookmarkWriteAnswer {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome {
                let answer = BookmarkWriteAnswer(outcome: outcome, ids: ids, skipped: skipped)
                lock.unlock()
                continuation.resume(returning: answer)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}

// MARK: - Browser imports

/// One row of a browser import (the core's `ImportedRow`), in the import's
/// pre-order: a row's parent is a folder on the path of the row before it.
struct BookmarkImportRow: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case folder(title: String)
        /// The URL as the browser stored it; a bookmark whose URL cannot be
        /// read is skipped and reported, a second page whose URL cannot be
        /// read is dropped and the bookmark kept.
        case bookmark(url: String, title: String, secondaryUrl: String?, secondaryTitle: String?, layout: String?)
    }

    /// The place of the parent folder among the rows that hold this row: in
    /// a whole import, the import's rows; in a chunk, the chunk's rows. Nil:
    /// the row stands at the destination.
    var parent: Int?
    var kind: Kind
    /// The legacy store's `source` column: 1 Chromium, 2 Safari, 3 Arc,
    /// which is the core's `ImportedRow.source` too.
    var source: Int

    var isFolder: Bool {
        if case .folder = kind { return true }
        return false
    }
}

/// One chunk of an import, as one `importBookmarks` write sends it.
struct BookmarkImportChunk: Equatable, Sendable {
    /// The chunk's rows; their `parent` counts within the chunk.
    var rows: [BookmarkImportRow]
    /// The place of each row in the whole import.
    var importIndices: [Int]
    /// The import row of the folder this chunk lands in, which an earlier
    /// chunk wrote; nil: the import's own destination.
    var landsIn: Int?
    /// Where the chunk's rows at its destination start; nil appends.
    var index: Int?
}

enum BookmarkImportChunking {
    /// The most rows one `ImportBookmarks` takes.
    static let limit = 1_000

    /// Whether every row's parent is a folder on the path of the row before
    /// it, as the core requires.
    static func isPreOrder(_ rows: [BookmarkImportRow]) -> Bool {
        var path: [Int] = []
        for (offset, row) in rows.enumerated() {
            if let parent = row.parent {
                guard let depth = path.lastIndex(of: parent) else { return false }
                path.removeSubrange((depth + 1)...)
            } else {
                path.removeAll()
            }
            if row.isFolder { path.append(offset) }
        }
        return true
    }

    /// Splits an import into chunks of at most `limit` rows in the import's
    /// order. A chunk holds only rows that stand at its destination or under
    /// a folder of the chunk, so a row whose parent an earlier chunk wrote
    /// starts a chunk that lands in that folder. Rows at the import's
    /// destination keep following each other from `index`. Nil when the rows
    /// are not in pre-order.
    static func chunks(_ rows: [BookmarkImportRow], index: Int?, limit: Int = limit) -> [BookmarkImportChunk]? {
        guard limit > 0, isPreOrder(rows) else { return nil }
        var chunks: [BookmarkImportChunk] = []
        var placedAtDestination = 0
        var local: [Int: Int] = [:]
        for (offset, row) in rows.enumerated() {
            let fits: Bool = {
                guard let current = chunks.last, current.rows.count < limit else { return false }
                return row.parent == current.landsIn || row.parent.map { local[$0] != nil } == true
            }()
            if !fits {
                local = [:]
                let start = row.parent == nil ? index.map { $0 + placedAtDestination } : nil
                chunks.append(BookmarkImportChunk(rows: [], importIndices: [], landsIn: row.parent, index: start))
            }
            var chunkRow = row
            chunkRow.parent = row.parent.flatMap { local[$0] }
            local[offset] = chunks[chunks.count - 1].rows.count
            chunks[chunks.count - 1].rows.append(chunkRow)
            chunks[chunks.count - 1].importIndices.append(offset)
            if row.parent == nil { placedAtDestination += 1 }
        }
        return chunks
    }
}

/// What a whole import wrote.
struct BookmarkImportOutcome: Equatable, Sendable {
    /// One ID for each import row, skipped or not.
    let ids: [String]
    /// The import rows that were not written.
    let skipped: [Int]
    /// The bookmarks written, folders not counted.
    let bookmarksWritten: Int
}

extension BookmarkStore {
    /// Writes a browser import chunk by chunk, each after the one before was
    /// taken, so a chunk can land in a folder an earlier chunk wrote. Nil
    /// when the rows are not in pre-order or a chunk was not taken; what
    /// earlier chunks wrote stays, as the legacy import kept what landed.
    func importBookmarks(_ rows: [BookmarkImportRow], at destination: BookmarkDestination,
                         index: Int?) async -> BookmarkImportOutcome? {
        guard let chunks = BookmarkImportChunking.chunks(rows, index: index) else { return nil }
        var ids = [String](repeating: "", count: rows.count)
        var skipped: [Int] = []
        for chunk in chunks {
            let parent: BookmarkParent
            if let landsIn = chunk.landsIn {
                guard !ids[landsIn].isEmpty else { return nil }
                parent = .folder(ids[landsIn])
            } else {
                parent = destination.parent
            }
            let answer = await submit(.importBookmarks(
                chunk, at: BookmarkDestination(owner: destination.owner, parent: parent))).answer()
            guard answer.isTaken, answer.ids.count == chunk.rows.count else { return nil }
            for (place, importIndex) in chunk.importIndices.enumerated() { ids[importIndex] = answer.ids[place] }
            skipped += answer.skipped.map { chunk.importIndices[$0] }
        }
        let skippedSet = Set(skipped)
        let written = rows.indices.filter { !rows[$0].isFolder && !skippedSet.contains($0) }.count
        return BookmarkImportOutcome(ids: ids, skipped: skipped, bookmarksWritten: written)
    }
}

/// Index rules between the app's drag coordinates and the core's.
enum BookmarkMoveIndex {
    /// The core's index for a single-row move (`MoveBookmarks` counts the
    /// siblings before the row leaves them) from the app's index after the
    /// row left them. `currentIndex` is the row's position when it already
    /// stands in the destination folder. Nil or `Int.max` appends.
    static func beforeRemoval(afterRemoval index: Int?, currentIndex: Int?) -> Int? {
        guard let index, index != Int.max else { return nil }
        let clamped = max(index, 0)
        if let currentIndex, currentIndex <= clamped { return clamped + 1 }
        return clamped
    }
}

/// The bookmark facade. Reads happen on the main actor; writes are submitted
/// on the main thread, and their answers come from any thread.
protocol BookmarkStore: AnyObject {
    /// The tree of an owner as it stands.
    @MainActor func tree(of owner: BookmarkOwner) -> BookmarkTree
    /// The tree of an owner now and after every change, delivered on the
    /// main queue; the first delivery comes on subscription.
    @MainActor func treeUpdates(of owner: BookmarkOwner) -> AnyPublisher<BookmarkTreeDelivery, Never>
    /// One row of any owner, the root included.
    @MainActor func record(id: String) -> BookmarkRecord?
    /// Submits a write. Writes run in the order of submission, so a write
    /// that names a folder a creation before it answered sees that folder.
    @discardableResult
    func submit(_ write: BookmarkWrite) -> BookmarkWriteTicket
    /// The work `ReadRowImages`: the primary pane's image of each row that has one.
    func images(of ids: [String]) async -> [String: Data]
}

extension BookmarkStore {
    func perform(_ write: BookmarkWrite) async -> BookmarkWriteAnswer {
        await submit(write).answer()
    }
}
