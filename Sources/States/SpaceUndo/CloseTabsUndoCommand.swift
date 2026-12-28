// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Foundation

/// The pages one close gesture removed, with the order, groups and splits
/// needed to put them back. Only confirmed removals are restored, so a close
/// a page refused (beforeunload) never comes back as a duplicate.
struct ClosedTabsSnapshot {
    struct Page {
        let id: Int
        let url: String
        let title: String
        let customTitle: String?
        let customIcon: String?
        let group: String?
    }
    struct Group {
        let token: String
        let title: String
        let color: String
        let collapsed: Bool
    }
    let pages: [Page]
    let order: [Int]
    let groups: [Group]
    let splits: [SplitGroup]
    let activeTabId: Int?

    @MainActor
    init(tabs: [Tab], state: BrowserState) {
        // A navigation that never committed can leave an empty URL. Chromium
        // always rejects it, so recording that close would block every older undo.
        // Keep the existing nil fallback and real about:blank pages.
        let tabs = tabs.filter { $0.url != "" }
        pages = tabs.map {
            Page(id: $0.guid, url: $0.url ?? "about:blank", title: $0.title,
                 customTitle: $0.storedTitle, customIcon: $0.customIcon, group: $0.groupToken)
        }
        order = state.normalTabs.map(\.guid)
        let tokens = Set(tabs.compactMap(\.groupToken))
        groups = state.groups.values.filter { tokens.contains($0.token) }.map {
            Group(token: $0.token, title: $0.title, color: $0.color.rawValue, collapsed: $0.isCollapsed)
        }
        let ids = Set(tabs.map(\.guid))
        // A split is recorded only when every pane is being closed.
        splits = state.splits.filter { $0.tabIds.allSatisfy(ids.contains) }
        activeTabId = state.focusingTab.flatMap { ids.contains($0.guid) ? $0.guid : nil }
    }
}

@MainActor
final class CloseTabsUndoCommand: SpaceUndoCommand {
    enum Kind {
        case closeTabs
        case clearAll
    }

    let kind: Kind
    private(set) var snapshot: ClosedTabsSnapshot
    /// Pages Chromium confirmed closed, with the recently-closed entry each
    /// one left behind when Chromium reported it.
    private(set) var closed: [Int: Int?] = [:]
    /// Tabs the last undo brought back; redo closes exactly these.
    private(set) var restoredTabIds: [Int] = []
    /// Set once the gesture is in the history; later removals only add pages.
    var isRecorded = false

    init(kind: Kind, tabs: [Tab], state: BrowserState) {
        self.kind = kind
        snapshot = ClosedTabsSnapshot(tabs: tabs, state: state)
    }

    var actionName: String {
        switch kind {
        case .clearAll:
            return BrowserState.clearTabsActionTitle
        case .closeTabs:
            return snapshot.pages.count == 1
                ? NSLocalizedString("spaceUndo.action.closeTab", value: "Close Tab", comment: "Edit menu - Undo/Redo action name after closing one tab")
                : NSLocalizedString("spaceUndo.action.closeTabs", value: "Close Tabs", comment: "Edit menu - Undo/Redo action name after closing several tabs")
        }
    }

    func markClosed(_ tabId: Int, restoreEntryId: Int?) {
        closed[tabId] = restoreEntryId
    }

    /// Points earlier entries at the tabs in `open`, and the groups they are
    /// in, that stand for this close's pages now.
    func follow(_ open: [Int: Int], in state: BrowserState) {
        let history = SpaceUndoCenter.shared.ids
        for page in snapshot.pages where closed[page.id] != nil {
            guard let liveId = open[page.id] else { continue }
            history.alias(history.resolve(String(page.id)), to: String(liveId))
            if let group = page.group.map(history.resolve), state.groups[group] == nil,
               let liveGroup = state.groupToken(ofTab: liveId) {
                history.alias(group, to: liveGroup)
            }
        }
    }

    /// Restores the pages that are not open again already; those only place the
    /// others. Chromium inserts every page, group and split in one batch and reports
    /// the final strip once, so the sidebar never passes through intermediate orders.
    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .invalid }
        state.pendingUndoableClosures = state.pendingUndoableClosures.filter { $0.value !== self }
        guard !closed.isEmpty else { return .invalid }
        let history = SpaceUndoCenter.shared.ids
        let open = SpaceUndoCenter.shared.openTabs(for: [self], in: state)
        follow(open, in: state)
        let pages = Dictionary(uniqueKeysWithValues: snapshot.pages
            .filter { closed[$0.id] != nil && open[$0.id] == nil }.map { ($0.id, $0) })
        guard !pages.isEmpty else {
            restoredTabIds = []
            closed = [:]
            return .applied
        }

        let order: [[AnyHashable: Any]] = snapshot.order.compactMap { id in
            if let page = pages[id] {
                var entry: [AnyHashable: Any] = ["key": String(id), "url": page.url, "title": page.title]
                if let entryId = closed[id] ?? nil { entry["entryId"] = entryId }
                if let customTitle = page.customTitle, !customTitle.isEmpty {
                    entry["customTitle"] = customTitle
                }
                if let customIcon = page.customIcon {
                    entry["customIcon"] = customIcon
                }
                return entry
            }
            // A neighbor an earlier undo brought back has a new id.
            guard let liveId = Int(history.resolve(String(id))), state.resolveTab(liveId) != nil else { return nil }
            return ["tabId": liveId]
        }
        let groups: [[AnyHashable: Any]] = snapshot.groups.compactMap { group in
            let keys = snapshot.pages.filter { $0.group == group.token && pages[$0.id] != nil }.map { String($0.id) }
            guard !keys.isEmpty else { return nil }
            let token = history.resolve(group.token)
            if state.groups[token] != nil { return ["keys": keys, "tokenHex": token] }
            return ["keys": keys, "title": group.title, "color": group.color, "collapsed": group.collapsed]
        }
        // `keys` are the panes in slot order, `fractions` their shares — the
        // shape `restoreTabs(withWindowId:order:groups:splits:)` takes.
        let splits: [[AnyHashable: Any]] = snapshot.splits.compactMap { split in
            guard split.tabIds.allSatisfy({ pages[$0] != nil }) else { return nil }
            return ["keys": split.tabIds.map { String($0) },
                    "layout": split.layout.rawValue, "fractions": split.fractions,
                    "title": split.title ?? "", "icon": split.icon ?? ""]
        }

        state.isRestoringClosedTabs = true
        let restored = state.restoreTabs(order: order, groups: groups, splits: splits)
        // The inserted-tabs snapshot reaches this state on a later main-actor turn.
        Task { @MainActor [weak state] in state?.isRestoringClosedTabs = false }
        guard !restored.isEmpty else {
            AppLogWarn("[SpaceUndo] Restoring \(pages.count) closed tabs failed")
            // Pages reopened outside Undo are back, so the step is done.
            guard !open.isEmpty else { return .failed }
            restoredTabIds = []
            closed = [:]
            return .applied
        }
        if restored.count < pages.count {
            AppLogWarn("[SpaceUndo] Restored \(restored.count) of \(pages.count) tabs")
        }
        restoredTabIds = snapshot.order.compactMap { restored[String($0)] }
        for (key, tabId) in restored { history.alias(key, to: String(tabId)) }
        closed = [:]
        if let active = snapshot.activeTabId, let tabId = restored[String(active)] {
            EventBus.shared.enqueue { [weak state] in
                state?.tabs.first { $0.guid == tabId }?.makeSelfActive()
            }
        }
        return .applied
    }

    /// Closes the tabs the undo brought back. Clear All keeps its rule that
    /// the page on screen stays open.
    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        guard let state = context.browserState else { return .invalid }
        var protected = Set<Int>()
        if kind == .clearAll {
            if let foreground = state.focusingTab { protected.insert(foreground.guid) }
            if let peek = state.visiblePeek(focusingTab: state.focusingTab) { protected.insert(peek.tab.guid) }
            protected = state.tabCloseUnits(containing: protected)
        }
        let tabs = restoredTabIds.compactMap { state.resolveTab($0) }
            .filter { !protected.contains($0.guid) && !state.isBookmarkBackedTab($0) }
        guard !tabs.isEmpty else { return .invalid }
        snapshot = ClosedTabsSnapshot(tabs: tabs, state: state)
        restoredTabIds = []
        for page in snapshot.pages { state.pendingUndoableClosures[page.id] = self }
        state.closeTabs(tabs, recordsUndo: false)
        return .applied
    }
}

@MainActor
extension BrowserState {
    /// Remembers a user close of `tabs`; it becomes one history entry when
    /// Chromium confirms the first removal. Pinned and bookmark tabs keep
    /// their entry when closed, so their closes are not recorded.
    func expectUndoableClose(of tabs: [Tab], kind: CloseTabsUndoCommand.Kind = .closeTabs) {
        guard !SpaceUndoCenter.shared.isApplying, recordsCloseUndo else { return }
        let pinnedGuids = Set(pinnedTabs.compactMap(\.guidInLocalDB))
        let closing = tabs.filter { tab in
            !tab.isPinned && !pinnedGuids.contains(tab.guidInLocalDB ?? "") && !isBookmarkBackedTab(tab)
        }
        guard !closing.isEmpty else { return }
        SpaceUndoCenter.shared.followReopenedTabs(closing: Set(closing.map(\.guid)), in: self)
        let command = CloseTabsUndoCommand(kind: kind, tabs: closing, state: self)
        for page in command.snapshot.pages { pendingUndoableClosures[page.id] = command }
    }

    func expectUndoableGroupClose(token: String) {
        expectUndoableClose(of: normalTabs.filter { $0.groupToken == token })
    }

    /// `movedIds` left for another window or Space; they were not closed.
    func recordClosedTabs(_ removedIDs: Set<Int>, restoreEntryIds: [Int: Int] = [:], movedIds: Set<Int> = []) {
        for id in removedIDs {
            guard let command = pendingUndoableClosures.removeValue(forKey: id),
                  !movedIds.contains(id) else { continue }
            command.markClosed(id, restoreEntryId: restoreEntryIds[id])
            guard !command.isRecorded else { continue }
            command.isRecorded = true
            SpaceUndoCenter.shared.record(command, in: self)
            if command.kind == .clearAll {
                OverlayToastCenter.shared.showClearedTabsConfirmation(in: self)
            }
        }
    }
}
