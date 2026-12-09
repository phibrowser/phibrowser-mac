// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import Cocoa

@MainActor
extension BrowserState {
    static var clearTabsActionTitle: String {
        NSLocalizedString("tabs.clearAll.title", value: "Clear All Tabs", comment: "Tab cleanup command - Close ordinary tabs that are not currently displayed")
    }

    var canClearAllTabs: Bool {
        // A split counts as one tab.
        let ids = Set(normalTabs.map(\.guid))
        let mergedPanes = splits
            .filter { $0.tabIds.allSatisfy(ids.contains) }
            .reduce(0) { $0 + $1.paneCount - 1 }
        return normalTabs.count - mergedPanes > 1
            && !isKioskWindow && !isRestoringClosedTabs
            && !AgentSpaceManager.shared.isAgentOwned(spaceId)
    }

    var clearAllTabsCandidates: [Tab] {
        // A transient focus gap must not close the entire Space and destroy
        // the window that owns this Undo history.
        guard let foreground = focusingTab ?? tabs.first(where: \.isActive) else { return [] }
        var visible: Set<Int> = [foreground.guid]
        if let peek = visiblePeek(focusingTab: focusingTab) { visible.insert(peek.tab.guid) }
        let protected = tabCloseUnits(containing: visible)
        return ordinaryTabCloseCandidates.filter { !protected.contains($0.guid) && !isBookmarkBackedTab($0) }
    }

    /// Redo of a clear closes the tabs its undo brought back, not whatever is
    /// in the background then; see `CloseTabsUndoCommand`.
    func clearAllTabs() {
        guard canClearAllTabs else { return }
        let candidates = clearAllTabsCandidates
        guard !candidates.isEmpty else { return }
        expectUndoableClose(of: candidates, kind: .clearAll)
        closeTabs(candidates, recordsUndo: false)
    }
}
