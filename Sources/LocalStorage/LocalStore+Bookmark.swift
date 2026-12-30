// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import SwiftData
import Combine
import CoreData

extension LocalStore {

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
