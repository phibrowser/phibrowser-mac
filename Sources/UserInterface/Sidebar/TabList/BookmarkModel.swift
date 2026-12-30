// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine

class Bookmark: WebContentRepresentable {
    let guid: String
    let profileId: String?
    /// The Space the last context menu for this bookmark was opened from; its
    /// actions run against that Space's bookmarks (see `BookmarkModel+Sidebar`).
    weak var contextMenuOwnerState: BrowserState?
    @Published var title: String
    @Published var url: String?
    /// Second URL for a split-view bookmark. Non-nil means clicking the
    /// bookmark opens both URLs as a split. Mirrors `TabDataModel.secondaryUrl`.
    @Published var secondaryUrl: String?
    /// Display title for the secondary URL of a split-view bookmark. Optional
    /// even when `secondaryUrl` is set — callers fall back to the secondary
    /// URL's host when this is nil/empty.
    @Published var secondaryTitle: String?
    /// The panes after `secondaryUrl` of a split-view bookmark of three or
    /// four panes. Mirrors `TabDataModel.splitExtraPanes`.
    @Published var splitExtraPanes: [SplitBookmarkExtraPane] = []
    /// Layout restored when this split-view bookmark is opened. Nil for a
    /// regular bookmark; legacy split bookmarks default to side-by-side.
    @Published var layout: SplitLayout?
    /// Stable icon resource identifier persisted by `TabDataModel.icon`.
    @Published var folderIconName: String
    /// The folder's saved color; nil follows the theme.
    @Published var folderColor: String?
    /// Custom icons of a bookmark's pages and split; empty for a folder.
    @Published var icons: BookmarkIcons
    /// The one icon a split bookmark shows in place of its pages.
    var splitIcon: String? { splitPanes.isEmpty ? nil : icons.split }
    /// The view the context menu was opened on; the icon picker attaches to it.
    weak var contextMenuAnchorView: NSView?
    @Published var faviconUrl: String?
    @Published private(set) var cachedFaviconData: Data?
    @Published private(set) var liveFaviconData: Data?
    /// Whether this bookmark matches the currently focused tab.
    @Published var isActive: Bool = false
    /// Whether the folder is expanded in the UI.
    @Published var isExpanded: Bool = false
    /// Whether the bookmark is currently in inline-edit mode.
    @Published var isEditing: Bool = false
    @Published var lastSeen: Date?
    /// Persisted creation/modification times, mirroring `TabDataModel`.
    /// Not published — only read by the Netscape HTML export
    /// (ADD_DATE / LAST_MODIFIED), never rendered.
    var createdDate: Date?
    var updatedDate: Date?

    let isFolder: Bool
    
    weak var parent: Bookmark?
    
    /// Whether the bookmark currently has an opened Chromium tab.
    @Published var isOpened = false
    /// Associated Chromium tab guid, or `-1` when closed.
    var chromiumTabGuid: Int = -1
    /// Associated web-content wrapper for the opened tab.
    private(set) var webContentWrapper: (WebContentWrapper & NSObject)?
    private(set) var children: [Bookmark] = []
    private var cancellables = Set<AnyCancellable>()
    private var canonicalFaviconCancellables = Set<AnyCancellable>()
    private var faviconSnapshotUpdater: ((Data) -> Void)?
    
    init(guid: String = UUID().uuidString,
         title: String,
         url: String? = nil,
         secondaryUrl: String? = nil,
         secondaryTitle: String? = nil,
         splitExtraPanes: [SplitBookmarkExtraPane] = [],
         layout: SplitLayout? = nil,
         profileId: String? = nil,
         faviconData: Data? = nil,
         folderIconName: String = "default",
         folderColor: String? = nil,
         icons: BookmarkIcons = BookmarkIcons(),
         lastSeen: Date? = nil,
         createdDate: Date? = nil,
         updatedDate: Date? = nil,
         isFolder: Bool = false) {
        self.guid = guid
        self.profileId = profileId
        self.title = title
        self.url = url
        self.secondaryUrl = secondaryUrl
        self.secondaryTitle = secondaryTitle
        self.splitExtraPanes = splitExtraPanes
        self.layout = layout
        self.cachedFaviconData = faviconData
        self.folderIconName = folderIconName
        self.folderColor = folderColor
        self.icons = icons
        self.lastSeen = lastSeen
        self.createdDate = createdDate
        self.updatedDate = updatedDate
        self.isFolder = isFolder
    }
    
    convenience init(title: String, url: String) {
        self.init(title: title, url: url, isFolder: false)
    }
    
    convenience init(folderTitle: String) {
        self.init(title: folderTitle, isFolder: true)
    }
    
    convenience init(guid: String = UUID().uuidString, title: String, children: [Bookmark]) {
        self.init(guid: guid, title: title, isFolder: true)
        self.children = children
    }
    
    func addChild(_ bookmark: Bookmark) {
        guard isFolder else { return }
        bookmark.parent = self
        children.append(bookmark)
    }
    
    func insertChild(_ bookmark: Bookmark, at index: Int) {
        guard isFolder else { return }
        bookmark.parent = self
        children.insert(bookmark, at: min(index, children.count))
    }
    
    func removeChild(_ bookmark: Bookmark) {
        guard isFolder else { return }
        if let index = children.firstIndex(of: bookmark) {
            children.remove(at: index)
            bookmark.parent = nil
        }
    }
    
    func moveChild(from sourceIndex: Int, to destinationIndex: Int) {
        guard isFolder, sourceIndex < children.count else { return }
        let bookmark = children.remove(at: sourceIndex)
        children.insert(bookmark, at: min(destinationIndex, children.count))
    }

    fileprivate func replaceChildren(_ newChildren: [Bookmark]) {
        guard isFolder else { return }

        let newChildGUIDs = Set(newChildren.map(\.guid))
        for child in children where !newChildGUIDs.contains(child.guid) {
            child.parent = nil
        }

        children = newChildren
        for child in children {
            child.parent = self
        }
    }
    
    var hasChildren: Bool {
        return isFolder && !children.isEmpty
    }
    
    var depth: Int {
        var count = 0
        var current = parent
        while current != nil {
            count += 1
            current = current?.parent
        }
        return count
    }
    
    /// Stores the associated web-content wrapper for an opened bookmark tab.
    func setWebContentWrapper(_ wrapper: (WebContentWrapper & NSObject)?) {
        if wrapper == nil {
            clearCanonicalFaviconSource()
        }
        if let currentWrapper = webContentWrapper, let wrapper, currentWrapper === wrapper {
            return
        }
        if webContentWrapper == nil, wrapper == nil {
            return
        }
        self.webContentWrapper = wrapper
        setupObservers(for: wrapper)
        if let wrapper {
            setCanonicalFaviconSource(wrapper)
        }
    }

    func setCanonicalFaviconSource<Wrapper: WebContentWrapper & NSObject>(_ wrapper: Wrapper?) {
        clearCanonicalFaviconSource()

        guard let wrapper else { return }

        updateCachedFaviconDataIfNeeded(wrapper.favIconData, forWrapperURL: wrapper.urlString)

        wrapper.publisher(for: \.favIconData)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak wrapper] data in
                guard let self, let wrapper else { return }
                self.updateCachedFaviconDataIfNeeded(data, forWrapperURL: wrapper.urlString)
            }
            .store(in: &canonicalFaviconCancellables)

        wrapper.publisher(for: \.urlString)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak wrapper] urlString in
                guard let self, let wrapper else { return }
                self.updateCachedFaviconDataIfNeeded(wrapper.favIconData, forWrapperURL: urlString)
            }
            .store(in: &canonicalFaviconCancellables)
    }

    func clearCanonicalFaviconSource() {
        canonicalFaviconCancellables.forEach { $0.cancel() }
        canonicalFaviconCancellables.removeAll()
    }
    
    func setFaviconSnapshotUpdater(_ updater: @escaping (Data) -> Void) {
        faviconSnapshotUpdater = updater
    }
    
    func updateCachedFaviconData(_ data: Data?, persist: Bool = true) {
        guard let data, cachedFaviconData != data else { return }
        cachedFaviconData = data
        if persist {
            faviconSnapshotUpdater?(data)
        }
    }

    /// Mirrors the favicon stored on this bookmark's row without writing it back.
    func applyStoredFaviconData(_ data: Data?) {
        guard cachedFaviconData != data else { return }
        cachedFaviconData = data
    }
    
    private func setupObservers<Wrapper: WebContentWrapper & NSObject>(for wrapper: Wrapper?) {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        liveFaviconData = nil
        
        guard let wrapper else { return }
        
        wrapper.publisher(for: \.favIconURL)
            .receive(on: DispatchQueue.main)
            .assign(to: \.faviconUrl, on: self)
            .store(in: &cancellables)

        liveFaviconData = wrapper.favIconData

        wrapper.publisher(for: \.favIconData)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] data in
                self?.liveFaviconData = data
            }
            .store(in: &cancellables)
    }

    private func updateCachedFaviconDataIfNeeded(_ data: Data?, forWrapperURL wrapperURLString: String?) {
        guard let bookmarkURLString = canonicalFaviconURLString(url),
              canonicalFaviconURLString(wrapperURLString) == bookmarkURLString else { return }
        updateCachedFaviconData(data, persist: true)
    }
}

extension Bookmark: Equatable {
    static func == (lhs: Bookmark, rhs: Bookmark) -> Bool {
        return lhs.guid == rhs.guid
    }
}

extension Bookmark: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(guid)
    }
}

extension Bookmark: CustomDebugStringConvertible {
    var debugDescription: String {
        return "Bookmark: title: \(title), parent: \(parent?.title ?? ""), guid: \(guid), isFolder: \(isFolder)"
    }
}

class BookmarkManager: ObservableObject {
    @Published private(set) var rootFolder: Bookmark

    /// Whether the store has delivered its first bookmark payload for this
    /// window. True for an EMPTY payload too, and true from the start for
    /// windows that never subscribe (incognito) — anything keyed on this must
    /// not wait for a delivery that will never come.
    ///
    /// The sidebar's restore gate keys the tab list's first paint on it:
    /// until the payload lands, `BrowserState.updateNormalTabs` cannot tell
    /// which restored tabs are bookmark-backed and projects them as ordinary
    /// tabs. Flipped at the END of the subscription's work in both branches,
    /// after `syncAllBookmarksOpenedState()` has re-projected `normalTabs`,
    /// so a subscriber reading that projection at signal time already sees
    /// the post-absorption list rather than the one it replaces.
    @Published private(set) var didApplyFirstStoreDelivery = false

    /// Stable once the session is bound. An agent spare fills its profile
    /// before any store subscription or user interaction can occur.
    private(set) var scope: BookmarkManagementScope
    
    /// Lookup table for bookmark guid -> bookmark instance.
    private var bookmarkIndex: [String: Bookmark] = [:]
    
    /// Pending bookmark guid that should enter edit mode once UI is ready.
    private var pendingEditGuid: String?

    /// A folder created to be named inline. Its first rename is part of the
    /// Add Folder undo entry.
    private var inlineNamedFolderGuid: String?
    
    /// Expanded folder guids preserved across refreshes.
    private var expandedFolderGuids: Set<String> = []
    
    private var cancellables = Set<AnyCancellable>()
    
    private weak var browserState: BrowserState?
    private let subscribes: Bool
    
    private(set) weak var localStore: LocalStore?

    /// The ID of `rootFolder`, a placeholder for the store's root. It stays
    /// the same for the manager's life and resolves to the root in every
    /// write (`BookmarkParent.resolve`), so no write relies on the legacy
    /// store's fallback from a missing folder to the root.
    let rootFolderId: String

    /// The store's own root folder of this tree, from the latest delivery.
    /// The editor's folder picker offers it as "Bookmarks Bar".
    private(set) var storeRootId: String?

    /// Folders this manager created whose write has not answered yet. A
    /// write into such a folder waits for its answer (`whenFolderExists`).
    private var pendingFolderCreations: [String: BookmarkWriteTicket] = [:]

    /// The bookmark facade of the bound store.
    var bookmarkStore: BookmarkStore? { localStore?.bookmarkStore }

    /// The owner of this manager's tree.
    var owner: BookmarkOwner { BookmarkOwner(profileId: scope.profileId, spaceId: scope.spaceId) }

    convenience init(with browseState: BrowserState) {
        self.init(store: browseState.localStore,
                  scope: BookmarkManagementScope(browserState: browseState),
                  browserState: browseState, subscribes: !browseState.isIncognito)
    }

    /// Management surfaces use the same tree reconciliation without opening a window.
    init(store: LocalStore, scope: BookmarkManagementScope,
         browserState: BrowserState? = nil, subscribes: Bool = true) {
        self.browserState = browserState
        self.subscribes = subscribes
        self.localStore = store
        self.scope = scope
        let rootFolderId = BookmarkParent.makeSyntheticRootId()
        self.rootFolderId = rootFolderId
        self.rootFolder = Bookmark(guid: rootFolderId, title: "Bookmarks", children: [])
        guard browserState?.isAgentSpace != true || !scope.profileId.isEmpty else { return }
        bindStore()
    }

    func bindPrewarmedAgentProfile() {
        guard let browseState = browserState, browseState.isAgentSpace,
              scope.profileId.isEmpty, !browseState.profileId.isEmpty,
              browseState.windowController == nil else { return }
        scope = BookmarkManagementScope(browserState: browseState)
        bindStore()
    }

    private func bindStore() {
        guard subscribes, let store = localStore,
              scope.accountId == store.account.userID else {
            // Incognito never subscribes, so nothing would ever flip the
            // delivery signal. Report it satisfied instead of leaving every
            // consumer waiting on a payload that cannot arrive.
            didApplyFirstStoreDelivery = true
            return
        }
        Task { @MainActor [weak self, weak store] in
            guard let self, let store, self.localStore != nil else { return }
            store.bookmarkStore.treeUpdates(of: self.owner)
                .sink { [weak self] delivery in
                    guard let self, self.localStore != nil else { return }
                    let tree: BookmarkTree
                    switch delivery {
                    case .lastSeen(let dates):
                        self.applyLastSeenUpdates(dates)
                        return
                    case .tree(let delivered):
                        tree = delivered
                    }
                    self.storeRootId = tree.rootId
                    let bookmarks = self.mappedBookmarks(from: tree)
                    if self.hasSameSidebarTree(as: bookmarks) {
                        self.applyNonLayoutUpdates(from: bookmarks)
                    } else {
                        let deletedFolder = self.latestUndoableFolderRemoval()
                        self.saveExpandedState()
                        let reused = self.mappedBookmarks(from: tree, reusingExistingBookmarks: true)
                        self.rootFolder = Bookmark(guid: self.rootFolderId, title: "Bookmarks", children: reused)
                        self.rebuildIndex()
                        if let deletedFolder, self.bookmarkIndex[deletedFolder] == nil,
                           let state = self.browserState {
                            OverlayToastCenter.shared.showFolderDeletedConfirmation(in: state)
                        }
                    }
                    self.browserState?.unbindRestoredSplitsWhoseBookmarkIsGone()
                    self.browserState?.syncAllBookmarksOpenedState()
                    self.browserState?.pruneMultiSelectionBookmarks()
                    self.noteFirstStoreDelivery()
                }
                .store(in: &cancellables)
        }
        NotificationCenter.default.publisher(for: LocalStore.willCloseNotification, object: store)
            .sink { [weak self] _ in
                guard let self else { return }
                localStore = nil
                cancellables.removeAll()
                bookmarkIndex.removeAll()
                pendingFolderCreations.removeAll()
                storeRootId = nil
                rootFolder = Bookmark(guid: rootFolderId, title: "Bookmarks", children: [])
            }.store(in: &cancellables)
    }

    /// Records that the store's first payload has been applied. Called last
    /// in both branches above — never earlier — because the whole point of
    /// the signal is that `syncAllBookmarksOpenedState()` has already run:
    /// a consumer that paints on it must see the tab projection this
    /// delivery produced, not the one it corrects.
    private func noteFirstStoreDelivery() {
        guard !didApplyFirstStoreDelivery else { return }
        didApplyFirstStoreDelivery = true
    }

    /// Saves the set of currently expanded folders.
    private func saveExpandedState() {
        expandedFolderGuids.removeAll()
        for bookmark in getAllBookmarks() where bookmark.isFolder && bookmark.isExpanded {
            expandedFolderGuids.insert(bookmark.guid)
        }
    }
    
    /// Rebuilds the guid -> bookmark index after a refresh.
    private func rebuildIndex() {
        bookmarkIndex.removeAll()
        for bookmark in getAllBookmarks() {
            bookmarkIndex[bookmark.guid] = bookmark
            
            if bookmark.isFolder && expandedFolderGuids.contains(bookmark.guid) {
                bookmark.isExpanded = true
            }
        }
        
        if let pendingGuid = pendingEditGuid,
           let bookmark = bookmarkIndex[pendingGuid] {
            pendingEditGuid = nil
            NotificationCenter.default.post(name: .bookmarkStartEditing, object: bookmark)
        }
    }

    private func hasSameSidebarTree(as bookmarks: [Bookmark]) -> Bool {
        bookmarkTreesMatch(rootFolder.children, bookmarks)
    }

    private func bookmarkTreesMatch(_ lhs: [Bookmark], _ rhs: [Bookmark]) -> Bool {
        guard lhs.count == rhs.count else { return false }

        for (left, right) in zip(lhs, rhs) {
            guard left.guid == right.guid,
                  left.title == right.title,
                  left.url == right.url,
                  left.secondaryUrl == right.secondaryUrl,
                  left.secondaryTitle == right.secondaryTitle,
                  left.splitExtraPanes == right.splitExtraPanes,
                  left.profileId == right.profileId,
                  left.isFolder == right.isFolder,
                  bookmarkTreesMatch(left.children, right.children) else {
                return false
            }
        }

        return true
    }

    /// Keep Search Tabs recency current without mapping or comparing the sidebar tree.
    private func applyLastSeenUpdates(_ dates: [String: Date?]) {
        for (guid, date) in dates {
            guard let bookmark = bookmarkIndex[guid], !bookmark.isFolder else { continue }
            if bookmark.lastSeen != date { bookmark.lastSeen = date }
        }
    }

    // MARK: - Writes through the bookmark facade

    /// The parent a write names for a parent ID this manager's surfaces hold:
    /// nil, `rootFolder` and the store's root are the root.
    func parent(forGuid guid: String?) -> BookmarkParent {
        BookmarkParent.resolve(guid, storeRootId: storeRootId)
    }

    func destination(forParentGuid guid: String?) -> BookmarkDestination {
        BookmarkDestination(owner: owner, parent: parent(forGuid: guid))
    }

    /// Runs `body` at once, or, when `folderGuid` names a folder this manager
    /// created whose write has not answered, after that write was taken.
    /// So "create a folder, then put something into it" never depends on the
    /// writer's order alone (step F1, point ii).
    func whenFolderExists(_ folderGuid: String?, _ body: @escaping () -> Void) {
        guard let folderGuid, let ticket = pendingFolderCreations[folderGuid] else {
            body()
            return
        }
        Task { @MainActor in
            guard await ticket.answer().isTaken else {
                AppLogWarn("[BookmarkStore] folder \(folderGuid) was not created; the write into it is dropped")
                return
            }
            body()
        }
    }

    private func notePendingFolder(_ ticket: BookmarkWriteTicket) {
        guard let folderGuid = ticket.ids.first else { return }
        pendingFolderCreations[folderGuid] = ticket
        Task { @MainActor [weak self] in
            _ = await ticket.answer()
            self?.pendingFolderCreations[folderGuid] = nil
        }
    }

    /// Moves a bookmark into a folder that an editor named by ID, which may
    /// be a folder the editor just created, or the store's root.
    func moveBookmark(guid: String, toFolderGuid folderGuid: String?, index: Int? = nil) {
        guard let store = bookmarkStore else { return }
        let owner = self.owner
        let parent = self.parent(forGuid: folderGuid)
        whenFolderExists(folderGuid) {
            store.submit(.move(id: guid, owner: owner, to: parent, index: index))
        }
    }

    /// The folders of this tree for the bookmark editor's picker.
    @MainActor
    func editorFolderSource() -> BookmarkFolderSource? {
        bookmarkStore.map { BookmarkFolderSource(store: $0, owner: owner) }
    }

    private func applyNonLayoutUpdates(from bookmarks: [Bookmark]) {
        func traverse(_ bookmark: Bookmark) {
            if let existing = bookmarkIndex[bookmark.guid] {
                if existing.lastSeen != bookmark.lastSeen {
                    existing.lastSeen = bookmark.lastSeen
                }
                if existing.folderIconName != bookmark.folderIconName {
                    existing.folderIconName = bookmark.folderIconName
                }
                // A split's layout as the store holds it: also after a layout
                // write that the store did not take, which delivers the tree
                // again (docs/phi-data-core.md, "Refused writes").
                if existing.layout != bookmark.layout {
                    existing.layout = bookmark.layout
                }
                if existing.folderColor != bookmark.folderColor {
                    existing.folderColor = bookmark.folderColor
                }
                if existing.icons != bookmark.icons {
                    existing.icons = bookmark.icons
                }
                existing.applyStoredFaviconData(bookmark.cachedFaviconData)
            }
            bookmark.children.forEach(traverse)
        }

        bookmarks.forEach(traverse)
    }

    func updateFolderIcon(guid: String, iconName: String) {
        guard let bookmark = bookmarkIndex[guid], bookmark.isFolder else { return }
        guard bookmark.folderIconName != iconName else { return }
        let oldIconName = bookmark.folderIconName
        recordUndo {
            BookmarkEditUndoCommand(field: .folderIcon, guid: guid, oldValue: oldIconName,
                                    newValue: iconName, spaceId: $0)
        }
        bookmark.folderIconName = iconName
        bookmarkStore?.submit(.edit(id: guid, owner: owner, BookmarkEdit(icon: iconName)))
    }

    func updateFolderColor(guid: String, color: String?) {
        guard let bookmark = bookmarkIndex[guid], bookmark.isFolder else { return }
        guard bookmark.folderColor != color else { return }
        let oldColor = bookmark.folderColor
        recordUndo {
            BookmarkEditUndoCommand(field: .folderColor, guid: guid, oldValue: oldColor ?? "",
                                    newValue: color ?? "", spaceId: $0)
        }
        bookmark.folderColor = color
        bookmarkStore?.submit(.edit(id: guid, owner: owner, BookmarkEdit(folderColor: .some(color))))
    }

    func updateIcons(guid: String, to icons: BookmarkIcons) {
        guard let bookmark = bookmarkIndex[guid], !bookmark.isFolder, bookmark.icons != icons else { return }
        let oldIcons = bookmark.icons
        recordUndo { _ in BookmarkIconUndoCommand(guid: guid, from: oldIcons, to: icons) }
        bookmark.icons = icons
        bookmarkStore?.submit(.edit(id: guid, owner: owner, BookmarkEdit(icons: icons)))
        browserState?.applyBookmarkIconsToOpenTabs(bookmark)
    }

    func updateSplitLayout(guid: String, layout: SplitLayout) {
        guard let bookmark = bookmarkIndex[guid],
              bookmark.secondaryUrl?.isEmpty == false,
              bookmark.layout != layout else {
            return
        }
        bookmark.layout = layout
        bookmarkStore?.submit(.edit(id: guid, owner: owner, BookmarkEdit(layout: layout.rawValue)))
    }
    
    /// Where one pane of a split-view bookmark's new pane list comes from.
    enum SplitPaneSource {
        /// The pane currently saved at this index.
        case saved(Int)
        /// A page that was not saved in the bookmark before.
        case page(url: String, title: String, icon: String?)
    }

    /// Replaces the saved panes of a split-view bookmark with `panes`, two
    /// to four in slot order, to follow its live split after panes were
    /// reordered, replaced or removed. Ignored unless the bookmark currently
    /// saves `savedPaneCount` panes, so a split that is still opening its
    /// panes leaves the bookmark alone. Nothing navigates: the live panes
    /// already are what gets saved.
    func updateSplitPanes(guid: String, to panes: [SplitPaneSource], savedPaneCount: Int) {
        guard let bookmark = bookmarkIndex[guid], !bookmark.isFolder,
              let primaryURL = bookmark.url, !primaryURL.isEmpty,
              let secondaryURL = bookmark.secondaryUrl, !secondaryURL.isEmpty else {
            return
        }
        // A pane saved without a title repeats the first pane's.
        let primaryTitle = bookmark.title
        let saved: [(url: String, title: String)] =
            [(primaryURL, primaryTitle), (secondaryURL, bookmark.secondaryTitle ?? primaryTitle)]
            + bookmark.splitExtraPanes.map { ($0.url, $0.title ?? primaryTitle) }
        guard saved.count == savedPaneCount,
              (2...SplitGroup.maxPaneCount).contains(panes.count) else {
            return
        }
        var updated: [(url: String, title: String)] = []
        var icons: [String?] = []
        for pane in panes {
            switch pane {
            case .saved(let index):
                guard saved.indices.contains(index) else { return }
                updated.append(saved[index])
                icons.append(bookmark.icons.pane(index))
            case .page(let url, let title, let icon):
                updated.append((url, title.isEmpty ? url : title))
                icons.append(icon)
            }
        }
        let updatedIcons = BookmarkIcons(panes: icons, split: bookmark.icons.split)
        guard updated.map(\.url) != saved.map(\.url) || updated.map(\.title) != saved.map(\.title)
                || updatedIcons != bookmark.icons else {
            return
        }
        let title = updated[0].title
        func paneTitle(_ paneTitle: String) -> String? {
            paneTitle == title ? nil : paneTitle
        }
        let secondaryTitle = paneTitle(updated[1].title)
        let extraPanes = updated.dropFirst(2).map {
            SplitBookmarkExtraPane(url: $0.url, title: paneTitle($0.title))
        }
        bookmark.title = title
        bookmark.url = updated[0].url
        bookmark.secondaryUrl = updated[1].url
        bookmark.secondaryTitle = secondaryTitle
        bookmark.splitExtraPanes = extraPanes
        bookmark.icons = updatedIcons
        bookmarkStore?.submit(.edit(id: guid, owner: owner,
                                    BookmarkEdit(title: title, url: updated[0].url,
                                                 secondaryUrl: .some(updated[1].url),
                                                 secondaryTitle: .some(secondaryTitle),
                                                 extraPanes: extraPanes, icons: updatedIcons)))
    }

    func updateBookmark(guid: String,
                        title: String? = nil,
                        url: String? = nil,
                        secondaryUrl: String?? = nil,
                        secondaryTitle: String?? = nil,
                        splitExtraPanes: [SplitBookmarkExtraPane]? = nil) {
        guard let store = bookmarkStore else { return }
        let isInlineNaming = guid == inlineNamedFolderGuid
        if isInlineNaming { inlineNamedFolderGuid = nil }
        MainActor.assumeIsolated { SpaceUndoCenter.shared.beginGesture(BookmarkEditUndoCommand.editActionName) }
        if let title, !title.isEmpty, let oldTitle = bookmarkIndex[guid]?.title, oldTitle != title,
           !(isInlineNaming && isLatestUndoAddition(ofFolder: guid)) {
            recordUndo {
                BookmarkEditUndoCommand(field: .title, guid: guid, oldValue: oldTitle,
                                        newValue: title, spaceId: $0)
            }
        }
        if let newURL = localStore?.normalizedURL(from: url)?.absoluteString,
           let oldURL = bookmarkIndex[guid]?.url, oldURL != newURL {
            recordUndo {
                BookmarkEditUndoCommand(field: .url, guid: guid, oldValue: oldURL,
                                        newValue: newURL, spaceId: $0)
            }
        }
        MainActor.assumeIsolated { SpaceUndoCenter.shared.endGesture() }
        store.submit(.edit(id: guid, owner: owner,
                           BookmarkEdit(title: title, url: url, secondaryUrl: secondaryUrl,
                                        secondaryTitle: secondaryTitle, extraPanes: splitExtraPanes)))

        guard let state = browserState else { return }

        // A split-view bookmark drives its attached live split through
        // `splitBookmarkBindings` — its panes aren't bound via `guidInLocalDB`,
        // so editing either URL has to navigate the matching pane directly.
        if let splitId = state.splitBookmarkBindings[guid],
           let group = state.splits.first(where: { $0.id == splitId }) {
            let current = bookmarkIndex[guid]
            if let url,
               let newPrimary = state.localStore.normalizedURL(from: url)?.absoluteString,
               newPrimary != current?.url,
               let primaryTab = state.tabs.first(where: { $0.guid == group.tabIds[0] }) {
                navigateSplitPane(primaryTab, to: newPrimary)
            }
            if let secondaryUrlOpt = secondaryUrl, let rawSecondary = secondaryUrlOpt,
               !rawSecondary.isEmpty,
               let newSecondary = state.localStore.normalizedURL(from: rawSecondary)?.absoluteString,
               newSecondary != current?.secondaryUrl,
               let secondaryTab = state.tabs.first(where: { $0.guid == group.tabIds[1] }) {
                navigateSplitPane(secondaryTab, to: newSecondary)
            }
            // Panes after the first two sit at the same offset in the live
            // split as in the bookmark.
            let currentExtraPanes = current?.splitExtraPanes ?? []
            for (index, pane) in (splitExtraPanes ?? []).enumerated() {
                let paneIndex = index + 2
                guard paneIndex < group.tabIds.count,
                      let newURL = state.localStore.normalizedURL(from: pane.url)?.absoluteString,
                      index >= currentExtraPanes.count || newURL != currentExtraPanes[index].url,
                      let paneTab = state.tabs.first(where: { $0.guid == group.tabIds[paneIndex] }) else {
                    continue
                }
                navigateSplitPane(paneTab, to: newURL)
            }
            return
        }

        guard let url,
              let normalizedURL = state.localStore.normalizedURL(from: url)?.absoluteString else {
            return
        }

        if let currentURL = bookmarkIndex[guid]?.url, currentURL == normalizedURL {
            return
        }

        guard let tab = state.tabs.first(where: { $0.guidInLocalDB == guid }),
              let wrapper = tab.webContentWrapper else {
            return
        }

        DispatchQueue.main.async {
            wrapper.navigateInPlace(toURL: normalizedURL)
        }
    }
    
    /// Navigates one pane of a bookmarked split to `url`. The load stays in
    /// the pane even when `url` is on another site, as on the single-tab
    /// path above.
    private func navigateSplitPane(_ tab: Tab, to url: String) {
        guard let wrapper = tab.webContentWrapper else { return }
        DispatchQueue.main.async {
            wrapper.navigateInPlace(toURL: url)
        }
    }

    /// O(1) lookup for a bookmark by guid.
    func bookmark(withGuid guid: String) -> Bookmark? {
        return bookmarkIndex[guid]
    }
    
    func addBookmark(title: String,
                     url: String,
                     to parent: Bookmark? = nil,
                     targetIndex: Int? = nil,
                     faviconData: Data? = nil,
                     icon: String? = nil) {
        addBookmark(title: title,
                    url: url,
                    toParentGuid: parent?.guid,
                    targetIndex: targetIndex,
                    faviconData: faviconData,
                    icon: icon)
    }

    /// Adds a bookmark under a parent referenced by guid. Use when the parent
    /// was just created and may not yet be present in the in-memory index.
    func addBookmark(title: String,
                     url: String,
                     toParentGuid parentGuid: String?,
                     targetIndex: Int? = nil,
                     faviconData: Data? = nil,
                     icon: String? = nil) {
        guard let store = bookmarkStore else { return }
        let content = BookmarkContent(url: url, title: title,
                                      favicon: faviconDataForNewBookmark(url: url, explicitData: faviconData),
                                      icons: BookmarkIcons(panes: [icon]))
        let destination = self.destination(forParentGuid: parentGuid)
        whenFolderExists(parentGuid) { [weak self] in
            // The store answers the new row's ID at once; Undo records it.
            let ticket = store.submit(.createBookmark(content, at: destination, index: targetIndex))
            if let guid = ticket.ids.first {
                self?.recordAddition(guid: guid, parentGuid: parentGuid, index: targetIndex, isFolder: false)
            }
        }
    }

    /// Stores both panes of a split as a single bookmark. Clicking the saved
    /// bookmark later reopens the pair as a split via `BrowserState.openBookmark`.
    /// `secondaryTitle` should be the secondary pane's display title so the
    /// bookmark bar can render both names; pass nil if unknown.
    func addSplitBookmark(title: String,
                          primaryURL: String,
                          secondaryURL: String,
                          secondaryTitle: String?,
                          layout: SplitLayout = .vertical,
                          to parent: Bookmark? = nil,
                          targetIndex: Int? = nil,
                          primaryFaviconData: Data? = nil) {
        guard let store = bookmarkStore else { return }
        let content = BookmarkContent(url: primaryURL, title: title, secondaryUrl: secondaryURL,
                                      secondaryTitle: secondaryTitle, layout: layout.rawValue,
                                      favicon: faviconDataForNewBookmark(url: primaryURL,
                                                                         explicitData: primaryFaviconData))
        let ticket = store.submit(.createBookmark(content, at: destination(forParentGuid: parent?.guid), index: targetIndex))
        if let guid = ticket.ids.first {
            recordAddition(guid: guid, parentGuid: parent?.guid, index: targetIndex, isFolder: false)
        }
    }

    /// Creates a folder. The ticket answers the folder's ID at once; a write
    /// that names it through this manager waits for the folder's answer.
    @discardableResult
    func addFolder(title: String,
                   to parent: Bookmark? = nil,
                   targetIndex: Int? = nil,
                   namedInline: Bool = false) -> BookmarkWriteTicket? {
        guard let store = bookmarkStore else { return nil }
        let ticket = store.submit(.createFolder(title: title, at: destination(forParentGuid: parent?.guid),
                                                index: targetIndex))
        notePendingFolder(ticket)
        if let guid = ticket.ids.first {
            if namedInline { inlineNamedFolderGuid = guid }
            recordAddition(guid: guid, parentGuid: parent?.guid, index: targetIndex, isFolder: true)
        }
        return ticket
    }

    /// Creates a new folder and marks it for inline editing.
    func addFolderWithEditing(title: String, to parent: Bookmark? = nil) {
        guard let ticket = addFolder(title: title, to: parent, namedInline: true) else { return }
        pendingEditGuid = ticket.ids.first
    }

    /// Creates a folder and inserts the bookmark without triggering sidebar inline editing.
    func addFolderFromTabStrip(title: String,
                              to parent: Bookmark? = nil,
                              bookmarkTitle: String?,
                              bookmarkURL: String,
                              bookmarkFaviconData: Data? = nil,
                              bookmarkIcon: String? = nil,
                              completion: @escaping (Bool, String) -> Void) {
        guard let store = bookmarkStore else { return }
        let content = BookmarkContent(url: bookmarkURL, title: bookmarkTitle,
                                      favicon: faviconDataForNewBookmark(url: bookmarkURL,
                                                                         explicitData: bookmarkFaviconData),
                                      icons: BookmarkIcons(panes: [bookmarkIcon]))
        let ticket = store.submit(.createFolderWithBookmarks(title: title,
                                                             at: destination(forParentGuid: parent?.guid),
                                                             index: nil, bookmarks: [content]))
        notePendingFolder(ticket)
        let folderGuid = ticket.ids.first ?? ""
        if !folderGuid.isEmpty {
            recordAddition(guid: folderGuid, parentGuid: parent?.guid, index: nil, isFolder: true, childCount: 1)
        }
        Task { @MainActor in
            completion(await ticket.answer().isTaken, folderGuid)
        }
    }

    private func faviconDataForNewBookmark(url: String, explicitData: Data?) -> Data? {
        if let explicitData { return explicitData }
        guard let state = browserState,
              let targetURL = state.localStore.normalizedURL(from: url)?.absoluteString else {
            return nil
        }

        func matches(_ tab: Tab) -> Bool {
            guard let tabURL = tab.url,
                  let normalized = state.localStore.normalizedURL(from: tabURL)?.absoluteString else {
                return false
            }
            return normalized == targetURL
        }

        if let focusingTab = state.focusingTab, matches(focusingTab) {
            return focusingTab.liveFaviconData ?? focusingTab.cachedFaviconData
        }

        return state.tabs.first(where: matches).flatMap { tab in
            tab.liveFaviconData ?? tab.cachedFaviconData
        }
    }
    
    /// Triggers inline rename mode for the given bookmark.
    func triggerRename(for bookmark: Bookmark) {
        endInlineFolderNaming()
        NotificationCenter.default.post(name: .bookmarkStartEditing, object: bookmark)
    }

    /// A rename the user starts later is its own undo step, even when the
    /// inline naming kept the default name.
    func endInlineFolderNaming() {
        inlineNamedFolderGuid = nil
    }
    
    /// `recordingUndo` is false when the bookmark moves somewhere else
    /// (a pinned or ordinary tab) rather than being deleted.
    func removeBookmark(_ bookmark: Bookmark, recordingUndo: Bool = true) {
        guard let store = bookmarkStore else { return }
        if recordingUndo { recordRemoval(of: [bookmark]) }
        browserState?.closeOpenTabsForRemovedBookmark(bookmark)
        store.submit(.delete(ids: [bookmark.guid], owner: owner))
    }
    
    /// Records a user gesture in the window's Undo history. Replays of an undo
    /// or redo, Incognito, Kiosk and agent windows are not recorded, nor is Library,
    /// whose manager edits a Space the key window may not show.
    func recordUndo(_ makeCommand: @MainActor (_ spaceId: String) -> SpaceUndoCommand) {
        guard let browserState else { return }
        let spaceId = scope.spaceId
        MainActor.assumeIsolated {
            guard browserState.recordsSpaceUndo, !SpaceUndoCenter.shared.isApplying else { return }
            SpaceUndoCenter.shared.record(makeCommand(spaceId), in: browserState, spaceId: spaceId)
        }
    }

    @MainActor
    private func latestUndoableFolderRemoval() -> String? {
        guard let browserState,
              let entry = SpaceUndoCenter.shared.windowForState(browserState)?.undoHistory.undoStack.last,
              entry.spaceId == scope.spaceId,
              let command = entry.command as? BookmarkPresenceUndoCommand,
              let guid = command.removedFolderGuid, bookmarkIndex[guid] != nil else { return nil }
        return guid
    }

    /// The Add Folder entry keeps the title the folder has when it is undone.
    private func isLatestUndoAddition(ofFolder guid: String) -> Bool {
        guard let browserState else { return false }
        return MainActor.assumeIsolated {
            let center = SpaceUndoCenter.shared
            return (center.windowForState(browserState)?.undoHistory.undoStack.last?.command
                as? BookmarkPresenceUndoCommand)?.isAddition(ofFolder: guid, ids: center.ids) == true
        }
    }

    func recordRemoval(of bookmarks: [Bookmark]) {
        guard !bookmarks.isEmpty else { return }
        let profileId = scope.profileId
        let root = rootFolder
        recordUndo {
            BookmarkPresenceUndoCommand(removing: bookmarks, root: root, profileId: profileId, spaceId: $0)
        }
    }

    func recordMove(of bookmarks: [Bookmark]) {
        guard !bookmarks.isEmpty else { return }
        let profileId = scope.profileId
        let root = rootFolder
        recordUndo {
            BookmarkMoveUndoCommand(moving: bookmarks, root: root, profileId: profileId, spaceId: $0)
        }
    }

    func recordAddition(guid: String, parentGuid: String?, index: Int?, isFolder: Bool, childCount: Int = 0) {
        let profileId = scope.profileId
        recordUndo {
            BookmarkPresenceUndoCommand(addedGuid: guid, parentGuid: parentGuid, index: index, isFolder: isFolder,
                                        childCount: childCount, profileId: profileId, spaceId: $0)
        }
    }

    func findBookmark(byURL url: String) -> Bookmark? {
        guard let normalized = localStore?.normalizedURL(from: url)?.absoluteString else { return nil }
        return getAllBookmarks().first { !$0.isFolder && $0.url == normalized }
    }

    /// Finds an existing split-view bookmark whose primary pane matches `url`.
    /// Unlike `findBookmark(byURL:)`, this only matches bookmarks that carry a
    /// secondary URL, so a split's Cmd+D toggle won't collide with a plain
    /// single-page bookmark sharing the same primary URL.
    func findSplitBookmark(byPrimaryURL url: String) -> Bookmark? {
        guard let normalized = localStore?.normalizedURL(from: url)?.absoluteString else { return nil }
        return getAllBookmarks().first {
            !$0.isFolder && $0.url == normalized && $0.secondaryUrl?.isEmpty == false
        }
    }

    /// Moves one row; `index` counts the siblings after the row left them.
    /// `rootFolder` as the new parent is the root.
    func moveBookmark(_ bookmark: Bookmark, to newParent: Bookmark, at index: Int? = nil) {
        let currentParent = bookmark.parent ?? rootFolder
        let lastIndex = max(newParent.children.count - (currentParent === newParent ? 1 : 0), 0)
        if currentParent !== newParent || min(index ?? .max, lastIndex) != newParent.children.firstIndex(of: bookmark) {
            recordMove(of: [bookmark])
        }
        bookmarkStore?.submit(.move(id: bookmark.guid, owner: owner, to: parent(forGuid: newParent.guid),
                                    index: index))
    }

    func moveBookmarks(_ plan: BookmarkManagerDropPlan) {
        bookmarkStore?.submit(.moveSelection(ids: plan.orderedBookmarkGuids, owner: owner,
                                             to: parent(forGuid: plan.destinationParentGuid),
                                             index: plan.destinationIndex))
    }

    func getAllBookmarks() -> [Bookmark] {
        var allBookmarks: [Bookmark] = []
        
        func traverse(_ bookmark: Bookmark) {
            allBookmarks.append(bookmark)
            for child in bookmark.children {
                traverse(child)
            }
        }
        
        for child in rootFolder.children {
            traverse(child)
        }
        
        return allBookmarks
    }
    
    /// Returns all folders while preserving the folder-only hierarchy under the root.
    func getAllFolderWithHierarchy() -> [Bookmark] {
        func filterFolders(_ bookmark: Bookmark) -> Bookmark? {
            guard bookmark.isFolder else { return nil }
            
            let folderChildren = bookmark.children.compactMap { filterFolders($0) }
            let newFolder = Bookmark(
                guid: bookmark.guid,
                title: bookmark.title,
                folderIconName: bookmark.folderIconName,
                folderColor: bookmark.folderColor,
                isFolder: true
            )
            for child in folderChildren {
                newFolder.addChild(child)
            }
            return newFolder
        }
        
        return rootFolder.children.compactMap { filterFolders($0) }
    }
}

extension BookmarkManager {
    /// Maps a delivered tree to the sidebar's `Bookmark` tree: the rows at the
    /// root's level, each holding its children.
    func mappedBookmarks(from tree: BookmarkTree, reusingExistingBookmarks: Bool = false) -> [Bookmark] {
        var bookmarkMap: [String: Bookmark] = [:]
        for record in tree.rows {
            let bookmark = reusableBookmark(for: record, reusingExistingBookmarks: reusingExistingBookmarks)
                ?? Bookmark(record)
            bookmark.updateSidebarFields(from: record)
            bookmark.setFaviconSnapshotUpdater { [weak self, guid = record.id] data in
                self?.bookmarkStore?.submit(.setImage(id: guid, image: data, expectedURL: nil, onlyIfMissing: false))
            }
            bookmarkMap[record.id] = bookmark
        }

        for bookmark in bookmarkMap.values {
            bookmark.parent = nil
            if bookmark.isFolder {
                bookmark.replaceChildren([])
            }
        }

        var topLevel: [Bookmark] = []
        for record in tree.rows {
            guard let bookmark = bookmarkMap[record.id] else { continue }
            if let parentId = record.parentId {
                bookmarkMap[parentId]?.addChild(bookmark)
            } else {
                topLevel.append(bookmark)
            }
        }
        return topLevel
    }

    private func reusableBookmark(for record: BookmarkRecord, reusingExistingBookmarks: Bool) -> Bookmark? {
        guard reusingExistingBookmarks, let existing = bookmarkIndex[record.id] else { return nil }
        guard existing.isFolder == record.isFolder, existing.profileId == record.owner.profileId else { return nil }
        return existing
    }
}

extension Bookmark {
    /// Every pane of a split-view bookmark in slot order, two to four. Empty
    /// for a folder or a single-URL bookmark. A pane without a title falls
    /// back to its URL.
    var splitPanes: [(url: String, title: String)] {
        guard !isFolder,
              let url, !url.isEmpty,
              let secondaryUrl, !secondaryUrl.isEmpty else { return [] }
        return [(url, title), (secondaryUrl, secondaryTitle ?? secondaryUrl)]
            + splitExtraPanes.map { ($0.url, $0.title ?? $0.url) }
    }

    var splitPaneURLs: [String] { splitPanes.map(\.url) }

    /// How many tabs this bookmark opens.
    var representedTabCount: Int { max(1, splitPanes.count) }

    convenience init(_ record: BookmarkRecord) {
        let isFolder = record.isFolder
        let resolvedSecondary = isFolder ? nil : record.secondaryUrl
        self.init(guid: record.id,
                  title: record.displayTitle,
                  url: isFolder ? nil : record.url,
                  secondaryUrl: resolvedSecondary,
                  secondaryTitle: isFolder ? nil : record.secondaryTitle,
                  splitExtraPanes: resolvedSecondary == nil ? [] : record.extraPanes,
                  layout: resolvedSecondary == nil
                      ? nil
                      : record.layout.flatMap(SplitLayout.init(rawValue:)) ?? .vertical,
                  profileId: record.owner.profileId,
                  faviconData: record.favicon,
                  folderIconName: record.icon,
                  folderColor: record.folderColor,
                  icons: record.icons,
                  lastSeen: isFolder ? nil : record.lastSeen,
                  createdDate: record.createdDate,
                  updatedDate: record.updatedDate,
                  isFolder: isFolder)
    }

    fileprivate func updateSidebarFields(from record: BookmarkRecord) {
        title = record.displayTitle
        url = isFolder ? nil : record.url
        secondaryUrl = isFolder ? nil : record.secondaryUrl
        secondaryTitle = isFolder ? nil : record.secondaryTitle
        splitExtraPanes = secondaryUrl == nil ? [] : record.extraPanes
        layout = secondaryUrl == nil
            ? nil
            : record.layout.flatMap(SplitLayout.init(rawValue:)) ?? .vertical
        cachedFaviconData = record.favicon
        folderIconName = record.icon
        folderColor = record.folderColor
        icons = record.icons
        lastSeen = isFolder ? nil : record.lastSeen
        createdDate = record.createdDate
        updatedDate = record.updatedDate
    }
}
