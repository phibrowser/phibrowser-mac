// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// A bookmark or folder with everything needed to create it again.
struct BookmarkSnapshot {
    let guid: String
    let title: String
    let url: String?
    let secondaryUrl: String?
    let secondaryTitle: String?
    let splitExtraPanes: [SplitBookmarkExtraPane]
    let layout: SplitLayout?
    let folderIconName: String
    let folderColor: String?
    let icons: BookmarkIcons
    let favicon: Data?
    let isFolder: Bool
    let children: [BookmarkSnapshot]

    @MainActor
    init(_ bookmark: Bookmark) {
        guid = bookmark.guid
        title = bookmark.title
        url = bookmark.url
        secondaryUrl = bookmark.secondaryUrl
        secondaryTitle = bookmark.secondaryTitle
        splitExtraPanes = bookmark.splitExtraPanes
        layout = bookmark.layout
        folderIconName = bookmark.folderIconName
        folderColor = bookmark.folderColor
        icons = bookmark.icons
        favicon = bookmark.cachedFaviconData
        isFolder = bookmark.isFolder
        children = bookmark.children.map(BookmarkSnapshot.init)
    }
}

/// The in-memory root stands for the Space root, which the store addresses as nil.
@MainActor
func bookmarkPlace(of bookmark: Bookmark, root: Bookmark) -> (parentGuid: String?, index: Int?) {
    let parent = bookmark.parent ?? root
    return (parent === root ? nil : parent.guid, parent.children.firstIndex { $0 === bookmark })
}

/// Adding or deleting bookmarks: one undoes the other. Recreated bookmarks
/// get the new IDs the bookmark store answers, and the Undo id map maps the
/// old IDs to them.
@MainActor
final class BookmarkPresenceUndoCommand: SpaceUndoCommand {
    enum Change {
        case added
        case removed
    }

    struct Item {
        var guid: String
        let parentGuid: String?
        var index: Int?
        var snapshot: BookmarkSnapshot?
    }

    let change: Change
    private var items: [Item]
    private let isFolder: Bool
    /// Children an added folder was created with. Undo leaves a folder that
    /// has gained more alone, so it never deletes bookmarks moved into it.
    private let addedChildCount: Int
    private let profileId: String
    private let spaceId: String

    var actionName: String {
        switch change {
        case .added:
            return isFolder
                ? NSLocalizedString("spaceUndo.action.addFolder", value: "Add Folder", comment: "Edit menu - Undo/Redo action name after creating a bookmark folder")
                : NSLocalizedString("spaceUndo.action.addBookmark", value: "Add Bookmark", comment: "Edit menu - Undo/Redo action name after adding a bookmark")
        case .removed:
            return items.count == 1
                ? NSLocalizedString("spaceUndo.action.deleteBookmark", value: "Delete Bookmark", comment: "Edit menu - Undo/Redo action name after deleting one bookmark or folder")
                : NSLocalizedString("spaceUndo.action.deleteBookmarks", value: "Delete Bookmarks", comment: "Edit menu - Undo/Redo action name after deleting several bookmarks")
        }
    }

    /// A bookmark about to be created under `parentGuid`.
    init(addedGuid guid: String, parentGuid: String?, index: Int?, isFolder: Bool = false,
         childCount: Int = 0, profileId: String, spaceId: String) {
        change = .added
        items = [Item(guid: guid, parentGuid: parentGuid, index: index, snapshot: nil)]
        self.isFolder = isFolder
        addedChildCount = childCount
        self.profileId = profileId
        self.spaceId = spaceId
    }

    /// Bookmarks about to be deleted, captured while they are still in the tree.
    init(removing bookmarks: [Bookmark], root: Bookmark, profileId: String, spaceId: String) {
        change = .removed
        isFolder = bookmarks.count == 1 && bookmarks[0].isFolder
        addedChildCount = 0
        items = bookmarks.map { bookmark in
            let place = bookmarkPlace(of: bookmark, root: root)
            return Item(guid: bookmark.guid, parentGuid: place.parentGuid, index: place.index,
                        snapshot: BookmarkSnapshot(bookmark))
        }
        self.profileId = profileId
        self.spaceId = spaceId
    }

    private init(mergingRemovals removals: [BookmarkPresenceUndoCommand]) {
        change = .removed
        items = removals.flatMap(\.items)
        isFolder = false
        addedChildCount = 0
        profileId = removals[0].profileId
        spaceId = removals[0].spaceId
    }

    /// Bookmarks one gesture deletes one by one are all captured against the
    /// tree before its update lands, so they only come back in place when
    /// recreated together. Merges them into the slot of the last one.
    static func mergingRemovals(in steps: [SpaceUndoCommand]) -> [SpaceUndoCommand] {
        let removals = steps.compactMap { $0 as? BookmarkPresenceUndoCommand }.filter { $0.change == .removed }
        guard removals.count > 1, let last = removals.last else { return steps }
        let merged = BookmarkPresenceUndoCommand(mergingRemovals: removals)
        return steps.compactMap { step in
            guard let removal = step as? BookmarkPresenceUndoCommand, removal.change == .removed else { return step }
            return removal === last ? merged : nil
        }
    }

    var removedFolderGuid: String? {
        change == .removed && isFolder ? items.first?.guid : nil
    }

    func isAddition(ofFolder guid: String, ids: UndoIdMap) -> Bool {
        change == .added && isFolder && items.count == 1 && ids.resolve(items[0].guid) == guid
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .added ? delete(in: context) : recreate(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        change == .added ? recreate(in: context) : delete(in: context)
    }

    private func delete(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let manager = context.bookmarkManager, let store = manager.localStore else { return .failed }
        let history = SpaceUndoCenter.shared.ids
        var deleted = false
        var pending = false
        for index in items.indices {
            let guid = history.resolve(items[index].guid)
            guard let bookmark = manager.bookmark(withGuid: guid) else {
                // Written but not yet in the tree: try again later.
                pending = pending || store.isWritten(guid, inSpace: spaceId)
                continue
            }
            if change == .added, bookmark.children.count > addedChildCount { return .invalid }
            items[index].guid = guid
            items[index].snapshot = BookmarkSnapshot(bookmark)
            items[index].index = bookmarkPlace(of: bookmark, root: manager.rootFolder).index
            // Undoing an add keeps a page the bookmark had open as an ordinary tab.
            store.bookmarkStore.submit(.delete(ids: [guid], owner: owner))
            deleted = true
        }
        return deleted ? .applied : (pending ? .failed : .invalid)
    }

    private func recreate(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let store = context.bookmarkManager?.localStore else { return .failed }
        let history = SpaceUndoCenter.shared.ids
        // Lowest index first, so every sibling lands back in its own slot.
        let order = items.indices.sorted { (items[$0].index ?? .max) < (items[$1].index ?? .max) }
        var created = false
        for index in order {
            guard let snapshot = items[index].snapshot else { continue }
            let parentGuid = items[index].parentGuid.map(history.resolve)
            guard let guid = Self.create(snapshot, parentGuid: parentGuid, index: items[index].index,
                                         store: store, owner: owner, history: history) else { continue }
            items[index].guid = guid
            created = true
        }
        return created ? .applied : .invalid
    }

    private var owner: BookmarkOwner { BookmarkOwner(profileId: profileId, spaceId: spaceId) }

    /// Creates `snapshot` again through the bookmark store and answers its
    /// new ID. The store answers each ID at submission and runs the writes in
    /// order, so a folder exists before its children land. `history` maps
    /// the snapshot's IDs to the new ones.
    @discardableResult
    static func create(_ snapshot: BookmarkSnapshot, parentGuid: String?, index: Int?,
                       store: LocalStore, owner: BookmarkOwner, history: UndoIdMap?) -> String? {
        let destination = BookmarkDestination(owner: owner, parent: BookmarkParent.resolve(parentGuid, storeRootId: nil))
        let write: BookmarkWrite
        if snapshot.isFolder {
            write = .createFolder(title: snapshot.title, at: destination, index: index)
        } else {
            guard let url = snapshot.url else { return nil }
            write = .createBookmark(BookmarkContent(url: url, title: snapshot.title,
                                                    secondaryUrl: snapshot.secondaryUrl,
                                                    secondaryTitle: snapshot.secondaryTitle,
                                                    extraPanes: snapshot.splitExtraPanes,
                                                    layout: snapshot.layout?.rawValue,
                                                    favicon: snapshot.favicon, icons: snapshot.icons),
                                    at: destination, index: index)
        }
        guard let guid = store.bookmarkStore.submit(write).ids.first else { return nil }
        history?.alias(snapshot.guid, to: guid)
        if snapshot.isFolder {
            if snapshot.folderIconName != "default" || snapshot.folderColor != nil {
                store.bookmarkStore.submit(.edit(id: guid, owner: owner,
                                                 BookmarkEdit(icon: snapshot.folderIconName,
                                                              folderColor: .some(snapshot.folderColor))))
            }
            for (childIndex, child) in snapshot.children.enumerated() {
                create(child, parentGuid: guid, index: childIndex, store: store, owner: owner, history: history)
            }
        }
        return guid
    }
}

/// A rename, or a folder icon or color change. Undo applies only while the bookmark
/// still shows the value the edit left.
@MainActor
final class BookmarkEditUndoCommand: SpaceUndoCommand {
    enum Field {
        case title
        case url
        case folderIcon
        /// An empty value follows the theme.
        case folderColor
    }

    static var editActionName: String {
        NSLocalizedString("spaceUndo.action.editBookmark", value: "Edit Bookmark", comment: "Edit menu - Undo/Redo action name after changing a bookmark's address, or several of its fields at once in the Edit Bookmark dialog")
    }

    let field: Field
    private let guid: String
    private let oldValue: String
    private let newValue: String
    private let spaceId: String

    init(field: Field, guid: String, oldValue: String, newValue: String, spaceId: String) {
        self.field = field
        self.guid = guid
        self.oldValue = oldValue
        self.newValue = newValue
        self.spaceId = spaceId
    }

    var actionName: String {
        switch field {
        case .title:
            return NSLocalizedString("spaceUndo.action.renameBookmark", value: "Rename", comment: "Edit menu - Undo/Redo action name after renaming a bookmark or folder")
        case .url:
            return Self.editActionName
        case .folderIcon:
            return NSLocalizedString("spaceUndo.action.changeFolderIcon", value: "Change Icon", comment: "Edit menu - Undo/Redo action name after changing a bookmark folder's icon")
        case .folderColor:
            return NSLocalizedString("spaceUndo.action.changeFolderColor", value: "Change Color", comment: "Edit menu - Undo/Redo action name after changing or resetting a bookmark folder's color")
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(oldValue, replacing: newValue, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(newValue, replacing: oldValue, in: context)
    }

    private func apply(_ value: String, replacing expected: String, in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let manager = context.bookmarkManager else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(guid)
        guard let bookmark = manager.bookmark(withGuid: guid) else { return .invalid }
        switch field {
        case .title:
            guard bookmark.title == expected else { return .invalid }
            manager.updateBookmark(guid: guid, title: value)
        case .url:
            guard bookmark.url == expected else { return .invalid }
            manager.updateBookmark(guid: guid, url: value)
        case .folderIcon:
            guard bookmark.folderIconName == expected else { return .invalid }
            manager.updateFolderIcon(guid: guid, iconName: value)
        case .folderColor:
            guard bookmark.folderColor ?? "" == expected else { return .invalid }
            manager.updateFolderColor(guid: guid, color: value.isEmpty ? nil : value)
        }
        return .applied
    }
}

/// Changing a custom icon of a bookmark, for one of its pages or for its whole split.
@MainActor
final class BookmarkIconUndoCommand: SpaceUndoCommand {
    private let guid: String
    private let from: BookmarkIcons
    private let to: BookmarkIcons

    init(guid: String, from: BookmarkIcons, to: BookmarkIcons) {
        self.guid = guid
        self.from = from
        self.to = to
    }

    var actionName: String {
        NSLocalizedString("spaceUndo.action.changeBookmarkIcon", value: "Change Icon",
                          comment: "Edit menu - Undo/Redo action name after changing the icon of a bookmark")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(from, replacing: to, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        apply(to, replacing: from, in: context)
    }

    private func apply(_ icons: BookmarkIcons, replacing expected: BookmarkIcons,
                       in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let manager = context.bookmarkManager else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(guid)
        guard let bookmark = manager.bookmark(withGuid: guid), bookmark.icons == expected else { return .invalid }
        manager.updateIcons(guid: guid, to: icons)
        return .applied
    }
}

/// Reordering bookmarks or moving them to another folder in the same Space.
/// Undo and redo both move the bookmarks back to the places they were taken
/// from, and remember where they were for the next move.
@MainActor
final class BookmarkMoveUndoCommand: SpaceUndoCommand {
    struct Place {
        let guid: String
        let parentGuid: String?
        let index: Int
    }

    private var places: [Place]
    private let profileId: String
    private let spaceId: String

    /// Captures where the bookmarks are before they move.
    init(moving bookmarks: [Bookmark], root: Bookmark, profileId: String, spaceId: String) {
        places = bookmarks.compactMap { bookmark in
            let place = bookmarkPlace(of: bookmark, root: root)
            return place.index.map { Place(guid: bookmark.guid, parentGuid: place.parentGuid, index: $0) }
        }
        self.profileId = profileId
        self.spaceId = spaceId
    }

    var actionName: String {
        places.count == 1
            ? NSLocalizedString("spaceUndo.action.moveBookmark", value: "Move Bookmark", comment: "Edit menu - Undo/Redo action name after moving or reordering one bookmark or folder")
            : NSLocalizedString("spaceUndo.action.moveBookmarks", value: "Move Bookmarks", comment: "Edit menu - Undo/Redo action name after moving several bookmarks")
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        moveBack(in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        moveBack(in: context)
    }

    private func moveBack(in context: SpaceUndoContext) -> SpaceUndoOutcome {
        guard let manager = context.bookmarkManager, let store = manager.localStore else { return .failed }
        let history = SpaceUndoCenter.shared.ids
        let root = manager.rootFolder
        var targets: [Place] = []
        var current: [Place] = []
        for place in places {
            let guid = history.resolve(place.guid)
            let parentGuid = place.parentGuid.map(history.resolve)
            guard let bookmark = manager.bookmark(withGuid: guid),
                  parentGuid.map({ manager.bookmark(withGuid: $0)?.isFolder == true }) ?? true else {
                return .invalid
            }
            let now = bookmarkPlace(of: bookmark, root: root)
            guard let index = now.index else { return .invalid }
            targets.append(Place(guid: guid, parentGuid: parentGuid, index: place.index))
            current.append(Place(guid: guid, parentGuid: now.parentGuid, index: index))
        }

        // The store moves one bookmark at a time, so replay the moves on a copy
        // of the tree to find each insertion index.
        var children: [String?: [String]] = [:]
        func list(_ parentGuid: String?) -> [String] {
            if let list = children[parentGuid] { return list }
            let folder = parentGuid.flatMap(manager.bookmark(withGuid:)) ?? root
            return folder.children.map(\.guid)
        }
        var pending = Set(targets.map(\.guid))
        for (target, now) in zip(targets, current).sorted(by: { $0.0.index < $1.0.index }) {
            children[now.parentGuid] = list(now.parentGuid).filter { $0 != target.guid }
            pending.remove(target.guid)
            var siblings = list(target.parentGuid)
            let settled = siblings.filter { !pending.contains($0) }
            let insertion = target.index < settled.count
                ? siblings.firstIndex(of: settled[target.index]) ?? siblings.count
                : siblings.count
            siblings.insert(target.guid, at: insertion)
            children[target.parentGuid] = siblings
            store.bookmarkStore.submit(.move(id: target.guid, owner: BookmarkOwner(profileId: profileId, spaceId: spaceId),
                                             to: manager.parent(forGuid: target.parentGuid),
                                             index: insertion))
        }
        places = current
        return .applied
    }
}

extension LocalStore {
    /// Whether the bookmark or Pin `guid` is stored in `spaceId` but may not
    /// be listed yet, read from the account's bookmark and Pin facades. A Pin
    /// of the Profile or the app belongs to every Space.
    @MainActor
    func isWritten(_ guid: String, inSpace spaceId: String) -> Bool {
        if let bookmark = bookmarkStore.record(id: guid) {
            return bookmark.owner.spaceId == spaceId
        }
        guard let pin = pinStore.record(id: guid) else { return false }
        if case .space(_, let pinSpaceId) = pin.owner { return pinSpaceId == spaceId }
        return true
    }
}
