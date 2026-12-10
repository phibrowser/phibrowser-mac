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
              let row = state.localStore.getTab(by: guid), row.url != page.url else { return }
        let overrideTitle = row.overrideTitle.flatMap { $0.isEmpty ? nil : $0 }
        let oldTitle = target == .bookmark ? overrideTitle ?? row.title : row.title
        let command = ReplaceSavedPageUndoCommand(
            target: target, guid: guid,
            before: SavedPageReplacement.Values(url: row.url, title: includingTitle ? oldTitle : nil),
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

    private func apply(_ value: SavedPageReplacement.Values, replacing expected: SavedPageReplacement.Values, in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .failed }
        let store = state.localStore
        let guid = SpaceUndoCenter.shared.ids.resolve(guid)
        let profileId = context.profileId
        let spaceId = context.spaceId
        var pin: Tab?
        if target == .pinnedTab, let db = store.mainContext,
           let active = try? store.activePinnedTab(resolving: guid, profileId: profileId, spaceId: spaceId, in: db) {
            pin = state.pinnedTabs.first { $0.guidInLocalDB == active.guid }
        }
        // Store notifications can include older snapshots before this write is published.
        let destination = value.url.absoluteString
        pin?.pendingSavedURLReplacements.append(destination)
        var applied = false
        defer {
            if !applied, let index = pin?.pendingSavedURLReplacements.lastIndex(of: destination) {
                pin?.pendingSavedURLReplacements.remove(at: index)
            }
        }
        do {
            applied = try await store.replaceSavedPage(target, guid: guid, profileId: profileId, spaceId: spaceId,
                                                     expected: expected, replacement: value)
            return applied ? .applied : .invalid
        } catch {
            AppLogError("Failed to replace saved page: \(error)")
            return .failed
        }
    }
}
