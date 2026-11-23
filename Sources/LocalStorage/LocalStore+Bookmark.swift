// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData
import Combine
import CoreData

extension LocalStore {

    private static let folderPlaceholderURL: URL = {
        URL(string: "https://bookmark.phi/folder")!
    }()
    static let importedFromArcFolderTitle = NSLocalizedString("localData.bookmarks.importedFromArcFolderTitle", value: "Imported From Arc",
        comment: "Arc bookmarks import folder title"
    )
    static let importedFromDiaFolderTitle = NSLocalizedString("localData.bookmarks.importedFromDiaFolderTitle", value: "Imported From Dia",
        comment: "Bookmark folder - Wrapper created at the Space root to hold the bookmarks imported from Dia; its title must match the one the browser side writes"
    )
    
    /// Chromium's permanent bookmark bar node is the model root's first child.
    private static let chromiumBookmarkBarRootIndex = 0

}

// MARK: - Browser imports through the bookmark facade

extension LocalStore {
    /// A Chromium import as facade rows: the bookmark bar's children at the
    /// destination, each folder followed by its children in Chromium's order,
    /// with the titles and the `source` values that the legacy Chromium
    /// import gave its rows. Nil when there is nothing to import or no
    /// bookmark bar.
    static func chromiumImportRows(_ bookmarks: [BookmarkWrapper]) -> [BookmarkImportRow]? {
        guard !bookmarks.isEmpty else {
            AppLogWarn("No Chromium bookmarks to import: the bridge returned an empty tree")
            return nil
        }
        // Chromium titles its permanent bookmark bar node in the UI language,
        // so it is found by its model position.
        guard let bookmarksBar = bookmarks.first(where: { $0.indexInParent == chromiumBookmarkBarRootIndex }),
              bookmarksBar.isFolder else {
            AppLogError("Bookmark bar node not found in Chromium bookmarks "
                + "(\(bookmarks.count) root node(s)); nothing imported")
            return nil
        }
        var rows: [BookmarkImportRow] = []
        func add(_ wrapper: BookmarkWrapper, parent: Int?, inheritedSource: Int) {
            let title = (wrapper.title?.isEmpty == false) ? wrapper.title! : (wrapper.urlString ?? "Untitled")
            // The store's root carries no source, so a row at the root inherits 0.
            let source = importedBrowserSourceValue(forTitle: title, inheritedSource: inheritedSource,
                                                    isTopLevelImportFolder: parent == nil)
            let place = rows.count
            if wrapper.isFolder {
                rows.append(BookmarkImportRow(parent: parent, kind: .folder(title: title), source: source))
                for child in wrapper.children.sorted(by: { $0.indexInParent < $1.indexInParent }) {
                    add(child, parent: place, inheritedSource: source)
                }
            } else {
                rows.append(BookmarkImportRow(parent: parent,
                                              kind: .bookmark(url: wrapper.urlString ?? "", title: title,
                                                              secondaryUrl: nil, secondaryTitle: nil, layout: nil),
                                              source: source))
            }
        }
        for child in bookmarksBar.children.sorted(by: { $0.indexInParent < $1.indexInParent }) {
            add(child, parent: nil, inheritedSource: 0)
        }
        return rows
    }

    /// One Arc Space as facade rows, as the legacy Arc import wrote it: under an "Imported From Arc" folder and a Space-named folder inside
    /// it (the landing folders are rows of the import), or with
    /// `landingFolder` false at the destination itself. Empty when the Space
    /// has no bookmarks (no empty Space-named folder).
    static func arcImportRows(_ spaceRoot: ArcDataParserTool.Bookmark, landingFolder: Bool) -> [BookmarkImportRow] {
        guard !spaceRoot.children.isEmpty else { return [] }
        var rows: [BookmarkImportRow] = []
        var landing: Int?
        if landingFolder {
            rows.append(BookmarkImportRow(parent: nil, kind: .folder(title: importedFromArcFolderTitle), source: 3))
            let spaceTitle = spaceRoot.title ?? NSLocalizedString("oobe.importBrowserData.arc.untitledSpaceName",
                value: "Untitled Space", comment: "Arc import - fallback name for an Arc Space with no title")
            rows.append(BookmarkImportRow(parent: 0, kind: .folder(title: spaceTitle), source: 3))
            landing = 1
        }
        func add(_ bookmark: ArcDataParserTool.Bookmark, parent: Int?) {
            let title = (bookmark.title?.isEmpty ?? true) ? "Untitled" : (bookmark.title ?? "Untitled")
            let place = rows.count
            if bookmark.isFolder {
                rows.append(BookmarkImportRow(parent: parent, kind: .folder(title: title), source: 3))
                bookmark.children.forEach { add($0, parent: place) }
            } else {
                rows.append(BookmarkImportRow(parent: parent,
                                              kind: .bookmark(url: bookmark.url ?? "", title: title,
                                                              secondaryUrl: bookmark.split?.secondaryURL,
                                                              secondaryTitle: bookmark.split?.secondaryTitle,
                                                              layout: bookmark.split?.layout),
                                              source: 3))
            }
        }
        spaceRoot.children.forEach { add($0, parent: landing) }
        return rows
    }

}

// MARK: - Bookmark Root (the legacy guest data migration's writer; docs/phi-data-core.md, "The legacy store's writers")
extension LocalStore {

    /// Resolves the hidden root folder for `(profileId, spaceId)`.
    ///
    /// For the default Space, the root is shared with `ProfileModel.bookmarkRoot`
    /// so pre-Spaces data stays reachable without migration data movement —
    /// when a default-space root is materialized we link it on both
    /// `space.bookmarkRoot` and `profile.bookmarkRoot`. For non-default Spaces
    /// a fresh `TabDataModel` folder is created and linked only on the
    /// Space; the Profile-level link is left alone so the default space's
    /// behavior is unchanged.
    func bookmarkRoot(profileId: String,
                      spaceId: String,
                      in context: ModelContext,
                      createIfNeeded: Bool) throws -> TabDataModel? {
        guard let profile = try profile(with: profileId, in: context, createIfNeeded: createIfNeeded) else {
            return nil
        }
        let spaceDescriptor = FetchDescriptor<SpaceModel>(
            predicate: #Predicate { $0.spaceId == spaceId && $0.profileId == profileId }
        )
        let space = try context.fetch(spaceDescriptor).first

        // Prefer the explicit per-Space root if already linked.
        if let existing = space?.bookmarkRoot {
            return existing
        }
        // Legacy compat: for the default Space, treat the Profile's existing
        // bookmarkRoot as the Space's root and back-link if the Space row
        // is around to receive the pointer.
        if spaceId == Self.defaultSpaceId, let profileRoot = profile.bookmarkRoot {
            space?.bookmarkRoot = profileRoot
            return profileRoot
        }
        // Heal-on-read: an earlier call may have created a root but failed
        // to set the back-link (e.g. because `space` was nil at the time,
        // or because two BookmarkManagers initialised concurrently for
        // the same (profileId, spaceId) — now possible since a Space can
        // host a window in multiple slots simultaneously). Without this
        // recovery, every call here creates ANOTHER orphan root, and the
        // bookmarks publisher returns all of them — visible to the user
        // as duplicate "Bookmarks" folders in non-default Spaces.
        // Reclaim the first matching un-parented bookmarkFolder for this
        // (profileId, spaceId) instead of stamping out a new one. We
        // fetch by the simplest predicate the macro supports (just
        // `type == folder`) and post-filter in Swift to keep the
        // expression checkable — same pattern the publisher uses.
        let folderRaw = TabDataType.bookmarkFolder.rawValue
        let folderDescriptor = FetchDescriptor<TabDataModel>(
            predicate: #Predicate<TabDataModel> { $0.type == folderRaw },
            sortBy: [SortDescriptor(\.createdDate)]
        )
        let candidateFolders = try context.fetch(folderDescriptor)
        let orphanRoots = candidateFolders.filter {
            $0.parent == nil &&
            $0.spaceId == spaceId &&
            $0.profileId == profileId &&
            $0.isCreatedByChromium == false
        }
        if let primary = orphanRoots.first {
            // Re-link to the SpaceModel so subsequent calls hit the fast
            // `space?.bookmarkRoot` branch above and stop fetching here.
            space?.bookmarkRoot = primary
            // If earlier races stamped out more than one orphan root,
            // collapse them: reparent every duplicate root's children
            // under the primary, then delete the duplicate. We keep the
            // oldest (createdDate ascending) so any references that
            // already point at the primary stay valid.
            if orphanRoots.count > 1 {
                for duplicate in orphanRoots.dropFirst() {
                    let dupGuid = duplicate.guid
                    let childDescriptor = FetchDescriptor<TabDataModel>(
                        predicate: #Predicate<TabDataModel> { $0.parent?.guid == dupGuid }
                    )
                    // Reparent before deleting. Use `try` (not `try?`): if the
                    // fetch fails we must NOT delete the duplicate, or its
                    // children would be orphaned (SwiftData nullifies their
                    // `parent`) and the bookmarks silently lost. The enclosing
                    // function throws, so the error propagates and the write is
                    // abandoned with the duplicate intact.
                    for child in try context.fetch(childDescriptor) {
                        child.parent = primary
                    }
                    context.delete(duplicate)
                }
            }
            return primary
        }
        guard createIfNeeded else { return nil }
        let now = Date()
        let root = TabDataModel(title: NSLocalizedString("localData.bookmarks.rootFolderTitle", value: "Bookmarks", comment: "Default root bookmarks folder title"),
                                guid: UUID().uuidString,
                                index: 0,
                                url: Self.folderPlaceholderURL,
                                favicon: nil as Data?,
                                createdDate: now,
                                updatedDate: now)
        root.dataType = TabDataType.bookmarkFolder
        root.profileId = profileId
        root.spaceId = spaceId
        root.isCreatedByChromium = false
        context.insert(root)
        root.profile = profile
        space?.bookmarkRoot = root
        // Mirror onto the Profile only when this is the first time the
        // default Space materializes; non-default spaces must not pollute
        // the profile-wide pointer or imports/legacy lookups will jump
        // spaces unexpectedly.
        if spaceId == Self.defaultSpaceId, profile.bookmarkRoot == nil {
            profile.bookmarkRoot = root
        }
        return root
    }

}

// MARK: - Helpers
private extension LocalStore {
    
    static func importedBrowserSourceValue(
        forTitle title: String,
        inheritedSource: Int,
        isTopLevelImportFolder: Bool
    ) -> Int {
        guard isTopLevelImportFolder else {
            return inheritedSource == 0 ? 1 : inheritedSource
        }

        switch importedBrowserFolderRank(for: title, source: inheritedSource) {
        case 0:  // Chrome
            return 1
        case 3:  // Safari
            return 2
        default:
            return inheritedSource == 0 ? 1 : inheritedSource
        }
    }

    /// Where an imported-browser folder sorts among its kind at the Space root:
    /// Chrome 0, Arc 1, Dia 2, Safari 3 — the order of the import window's
    /// rows. Nil for any other folder.
    static func importedBrowserFolderRank(for title: String, source: Int) -> Int? {
        if source == 3 || title == importedFromArcFolderTitle {
            return 1
        }
        if title == importedFromDiaFolderTitle {
            return 2
        }

        let lowercasedTitle = title.lowercased()
        if lowercasedTitle.contains("chrome") {
            return 0
        }
        if lowercasedTitle.contains("safari") {
            return 3
        }
        return nil
    }
    
}


extension LocalStore {
    func normalizedURL(from raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        return URL(string: "https://\(raw)")
    }
}
