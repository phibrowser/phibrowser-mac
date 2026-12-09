// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

struct SavedPageReplacement {
    enum Target {
        case bookmark, pinnedTab
    }

    struct Values {
        let url: URL
        /// nil leaves the saved title untouched, including edits made after replacing the URL.
        let title: String?
    }

    let url: URL
    let replacementTitle: String?

    init(url: URL, title: String?, savedTitle: String?) {
        self.url = url
        let text = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        replacementTitle = text.isEmpty || text == savedTitle || Self.isAddress(text, of: url) ? nil : text
    }

    private static func isAddress(_ text: String, of url: URL) -> Bool {
        if text == url.absoluteString { return true }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? "") else { return false }
        // Chromium's display title can omit the scheme, www and root slash.
        parts.scheme = nil
        parts.user = nil
        parts.password = nil
        if parts.path == "/", parts.query == nil, parts.fragment == nil { parts.path = "" }
        func matches(_ parts: URLComponents) -> Bool {
            guard let address = parts.string?.dropFirst(2) else { return false }
            return text == address || text == address.replacingOccurrences(of: "%20", with: " ")
        }
        if matches(parts) { return true }
        guard let host = parts.host, host.hasPrefix("www.") else { return false }
        parts.host = String(host.dropFirst(4))
        return matches(parts)
    }
}

/// A replacement changes only the saved destination. Replaying it must also
/// work after the page is closed or has navigated somewhere else.
@MainActor
final class ReplaceSavedPageUndoCommand: SpaceUndoCommand {
    private let target: SavedPageReplacement.Target
    private let guid: String
    private let before: SavedPageReplacement.Values
    private let after: SavedPageReplacement.Values

    var actionName: String {
        if after.title != nil {
            return NSLocalizedString("spaceUndo.action.replaceSavedURLAndTitle", value: "Replace URL and Title", comment: "Undo/Redo menu after replacing a bookmark or pinned tab address and title together")
        }
        return NSLocalizedString("spaceUndo.action.replaceSavedURL", value: "Replace URL", comment: "Undo/Redo menu after replacing a bookmark or pinned tab address")
    }

    private init(target: SavedPageReplacement.Target, guid: String, before: SavedPageReplacement.Values, after: SavedPageReplacement.Values) {
        self.target = target
        self.guid = guid
        self.before = before
        self.after = after
    }

    static func replace(_ target: SavedPageReplacement.Target, guid: String, page: SavedPageReplacement, includingTitle: Bool, in state: BrowserState) async {
        guard !includingTitle || page.replacementTitle != nil,
              let saved = savedValues(target, guid: guid, in: state),
              saved.url != page.url else { return }
        let command = ReplaceSavedPageUndoCommand(
            target: target, guid: guid,
            before: SavedPageReplacement.Values(url: saved.url, title: includingTitle ? saved.title : nil),
            after: SavedPageReplacement.Values(url: page.url, title: includingTitle ? page.replacementTitle : nil)
        )
        if await command.redo(in: SpaceUndoContext(browserState: state)) == .applied {
            SpaceUndoCenter.shared.record(command, in: state)
        }
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await apply(before, replacing: after, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await apply(after, replacing: before, in: context)
    }

    /// The saved address and title of the bookmark or Pin, read from the
    /// account's bookmark and Pin facades; nil for a row that a replacement
    /// does not take (a folder, a split, a row of another Space).
    private static func savedValues(_ target: SavedPageReplacement.Target, guid: String,
                                    in state: BrowserState) -> SavedPageReplacement.Values? {
        switch target {
        case .bookmark:
            guard let row = state.localStore.bookmarkStore.record(id: guid),
                  row.owner == state.bookmarkOwner, !row.isFolder, (row.secondaryUrl ?? "").isEmpty,
                  let url = URL(string: row.url) else { return nil }
            return SavedPageReplacement.Values(url: url, title: row.displayTitle)
        case .pinnedTab:
            guard let row = state.pinStore.record(id: guid),
                  row.splitPartnerId == nil, row.splitPaneIds.isEmpty,
                  let url = URL(string: row.url) else { return nil }
            return SavedPageReplacement.Values(url: url, title: row.title)
        }
    }

    /// Checks that the row still holds `expected`, then writes `value`
    /// through the facade, so a replay never overwrites a later edit. The
    /// writes of one facade run in order of submission.
    private func apply(_ value: SavedPageReplacement.Values, replacing expected: SavedPageReplacement.Values, in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let guid = SpaceUndoCenter.shared.ids.resolve(guid)
        guard let saved = Self.savedValues(target, guid: guid, in: state),
              saved.url == expected.url, expected.title == nil || saved.title == expected.title else {
            return .invalid
        }
        let pin = target == .pinnedTab ? state.pinnedTabs.first { $0.guidInLocalDB == guid } : nil
        // Store notifications can include older snapshots before this write is published.
        let destination = value.url.absoluteString
        pin?.pendingSavedURLReplacements.append(destination)
        let taken: Bool
        switch target {
        case .bookmark:
            taken = await state.localStore.bookmarkStore.perform(
                .edit(id: guid, owner: state.bookmarkOwner, BookmarkEdit(title: value.title, url: destination))).isTaken
        case .pinnedTab:
            taken = await state.pinStore.perform(
                .edit(id: guid, at: state.pinPlace, PinEdit(url: destination, title: value.title))).isTaken
        }
        if !taken, let index = pin?.pendingSavedURLReplacements.lastIndex(of: destination) {
            pin?.pendingSavedURLReplacements.remove(at: index)
        }
        return taken ? .applied : .invalid
    }
}
