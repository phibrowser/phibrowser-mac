// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import AppKit

enum SpaceUndoOutcome: Equatable {
    case applied
    /// The target changed since the action ran; the entry is dropped.
    case invalid
    /// A write failed and may succeed later; the entry stays where it was.
    case failed
}

/// Where an undo or redo runs: the Space it acts in and the window that
/// shows it. Bookmark windows have no `BrowserState`.
struct SpaceUndoContext {
    let spaceId: String
    let profileId: String
    let browserState: BrowserState?
    let bookmarkManager: BookmarkManager?
    let window: SpaceUndoWindow?

    init(browserState: BrowserState, window: SpaceUndoWindow? = nil) {
        spaceId = browserState.spaceId
        profileId = browserState.profileId
        self.browserState = browserState
        bookmarkManager = browserState.bookmarkManager
        self.window = window
    }

    init(spaceId: String, profileId: String, bookmarkManager: BookmarkManager? = nil) {
        self.spaceId = spaceId
        self.profileId = profileId
        browserState = nil
        self.bookmarkManager = bookmarkManager
        window = nil
    }
}

/// One user gesture that can be undone and redone. Commands are reference
/// types because the same entry moves between the undo and redo stacks and
/// remaps the ids of what it recreates.
@MainActor
protocol SpaceUndoCommand: AnyObject {
    var actionName: String { get }
    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome
    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome
    /// The Space the entry belongs to once it ran, when that is not the Space
    /// it ran in, such as the Space a tab moved back to.
    func landingSpaceId(redo: Bool) -> String?
}

extension SpaceUndoCommand {
    func landingSpaceId(redo: Bool) -> String? { nil }

    /// The tab closes this command undoes, a gesture's steps included.
    var tabCloses: [CloseTabsUndoCommand] {
        if let gesture = self as? CompositeUndoCommand { return gesture.steps.flatMap { $0.tabCloses } }
        return (self as? CloseTabsUndoCommand).map { [$0] } ?? []
    }

    var onlyClosesTabs: Bool {
        if let gesture = self as? CompositeUndoCommand { return gesture.steps.allSatisfy { $0.onlyClosesTabs } }
        return self is CloseTabsUndoCommand
    }
}

/// Steps one gesture recorded together. Undo runs them last to first, redo
/// first to last. A step that no longer applies is skipped. A step that fails
/// keeps the entry where it is, and the next try resumes at that step.
@MainActor
final class CompositeUndoCommand: SpaceUndoCommand {
    let actionName: String
    let steps: [SpaceUndoCommand]
    /// Where an undo or redo stopped at a failed step.
    private var resume: (redo: Bool, step: Int)?

    init(actionName: String, steps: [SpaceUndoCommand]) {
        self.actionName = actionName
        self.steps = steps
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await run(redo: false, in: context)
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        await run(redo: true, in: context)
    }

    func landingSpaceId(redo: Bool) -> String? {
        steps.lazy.compactMap { $0.landingSpaceId(redo: redo) }.first
    }

    private func run(redo: Bool, in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        let ordered = redo ? steps : steps.reversed()
        let start = resume.flatMap { $0.redo == redo ? $0.step : nil } ?? 0
        resume = nil
        var applied = start > 0
        for index in start..<ordered.count {
            let step = ordered[index]
            switch redo ? await step.redo(in: context) : await step.undo(in: context) {
            case .applied:
                applied = true
            case .failed:
                resume = (redo, index)
                return .failed
            case .invalid:
                break
            }
        }
        return applied ? .applied : .invalid
    }
}

/// A browser window as Undo sees it: its history and the Spaces it shows.
@MainActor
protocol SpaceUndoWindow: AnyObject {
    var undoHistory: WindowUndoHistory { get }
    var shownSpaceId: String? { get }
    func browserState(forSpace spaceId: String) -> BrowserState?
    func spaceName(_ spaceId: String) -> String?
    func spaceExists(_ spaceId: String) -> Bool
    func confirmSpaceDeletion(_ space: Space) async -> Bool
    /// Shows `spaceId`; false when the window could not switch to it.
    func show(spaceId: String) async -> Bool
}

/// One window's linear history. Each entry belongs to the Space it acts in.
@MainActor
final class WindowUndoHistory {
    struct Entry {
        let command: SpaceUndoCommand
        var spaceId: String
        /// Counts the entries recorded in every window; see `UndoIdMap.prune`.
        var serial = 0
    }

    static let limit = 50

    private(set) var undoStack: [Entry] = []
    private(set) var redoStack: [Entry] = []

    /// A new gesture: it clears the redo stack.
    func record(_ command: SpaceUndoCommand, spaceId: String, serial: Int = 0) {
        pushUndo(Entry(command: command, spaceId: spaceId, serial: serial))
        redoStack.removeAll()
    }

    func pushUndo(_ entry: Entry) {
        undoStack.append(entry)
        if undoStack.count > Self.limit {
            undoStack.removeFirst(undoStack.count - Self.limit)
        }
    }

    func pushRedo(_ entry: Entry) {
        redoStack.append(entry)
    }

    func top(redo: Bool) -> Entry? {
        redo ? redoStack.last : undoStack.last
    }

    func popTop(redo: Bool) -> Entry? {
        redo ? redoStack.popLast() : undoStack.popLast()
    }

    func removeEntries(spaceId: String) {
        undoStack.removeAll { $0.spaceId == spaceId }
        redoStack.removeAll { $0.spaceId == spaceId }
    }

    func removeAll() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    var isEmpty: Bool { undoStack.isEmpty && redoStack.isEmpty }
}

/// Undo and redo recreate tabs and bookmarks under new ids; older entries
/// still name the old ones.
@MainActor
final class UndoIdMap {
    private var aliases: [String: (id: String, serial: Int)] = [:]
    /// The serial of the newest history entry.
    private(set) var serial = 0

    var count: Int { aliases.count }

    func alias(_ oldId: String, to newId: String) {
        guard oldId != newId else { return }
        aliases[oldId] = (newId, serial)
    }

    func nextSerial() -> Int {
        serial += 1
        return serial
    }

    /// Drops the ids no history entry can name any more: an id is replaced for
    /// good, so entries recorded later name the new one. The entry right after
    /// a replacement may be of the same gesture and still name the old one.
    func prune(oldestEntry: Int?) {
        guard let oldestEntry else { return aliases.removeAll() }
        aliases = aliases.filter { $0.value.serial >= oldestEntry - 1 }
    }

    func removeAll() {
        aliases.removeAll()
    }

    /// Follows recreations to the id the entity has now.
    func resolve(_ id: String) -> String {
        var current = id
        var seen: Set<String> = [id]
        while let next = aliases[current]?.id, seen.insert(next).inserted { current = next }
        return current
    }
}

/// Undo/Redo for tab, pin, bookmark and Space gestures, one history per
/// window. See docs/space-undo.md.
@MainActor
final class SpaceUndoCenter {
    static let shared = SpaceUndoCenter()
    static let defaultWindowForState: @MainActor (BrowserState) -> SpaceUndoWindow? = {
        SpaceManager.shared.slot(forWindowId: $0.windowId)
    }
    static let defaultAllWindows: @MainActor () -> [SpaceUndoWindow] = { SpaceManager.shared.slots }

    let ids = UndoIdMap()
    /// True while an undo or redo runs; the gestures it replays are not recorded.
    private(set) var isApplying = false
    /// The window whose history a `BrowserState`'s gestures go to.
    var windowForState = SpaceUndoCenter.defaultWindowForState
    var allWindows = SpaceUndoCenter.defaultAllWindows

    /// Records a gesture made in `state`, for `spaceId` when it acted in another Space.
    func record(_ command: SpaceUndoCommand, in state: BrowserState, spaceId: String? = nil) {
        guard !isApplying, recordingPauses == 0, let window = windowForState(state) else { return }
        let spaceId = spaceId ?? state.spaceId
        if gestureDepth > 0 {
            gestureSteps.append((command, window, spaceId))
        } else {
            addEntry(command, spaceId: spaceId, to: window)
        }
    }

    private func addEntry(_ command: SpaceUndoCommand, spaceId: String, to window: SpaceUndoWindow) {
        window.undoHistory.record(command, spaceId: spaceId, serial: ids.nextSerial())
        pruneIds()
    }

    private func pruneIds() {
        // A running entry and the steps of an open gesture are in no stack.
        guard !isApplying, gestureDepth == 0 else { return }
        let entries = allWindows().flatMap { $0.undoHistory.undoStack + $0.undoHistory.redoStack }
        ids.prune(oldestEntry: entries.map(\.serial).min())
    }

    private var recordingPauses = 0

    /// Runs `body` without recording, for edits made outside a browser
    /// window, such as in Library.
    func withoutRecording<T>(_ body: () -> T) -> T {
        recordingPauses += 1
        defer { recordingPauses -= 1 }
        return body()
    }

    private var gestureDepth = 0
    private var gestureName: String?
    private var gestureSteps: [(command: SpaceUndoCommand, window: SpaceUndoWindow, spaceId: String)] = []

    /// Everything recorded until the matching `endGesture` becomes one entry
    /// named `actionName`. A gesture inside another joins the outer one; one
    /// recorded step keeps its own entry, and a gesture that records nothing
    /// leaves none.
    func beginGesture(_ actionName: String) {
        gestureDepth += 1
        if gestureDepth == 1 { gestureName = actionName }
    }

    func endGesture() {
        guard gestureDepth > 0 else { return }
        gestureDepth -= 1
        guard gestureDepth == 0 else { return }
        let steps = gestureSteps
        let name = gestureName
        gestureSteps = []
        gestureName = nil
        guard let first = steps.first else { return }
        guard steps.count > 1, let name,
              steps.allSatisfy({ $0.window === first.window && $0.spaceId == first.spaceId }) else {
            for step in steps { addEntry(step.command, spaceId: step.spaceId, to: step.window) }
            return
        }
        let commands = BookmarkPresenceUndoCommand.mergingRemovals(in: steps.map(\.command))
        addEntry(CompositeUndoCommand(actionName: name, steps: commands), spaceId: first.spaceId, to: first.window)
    }

    /// A deleted Space takes its entries out of every window.
    func removeEntries(spaceId: String) {
        for window in allWindows() { window.undoHistory.removeEntries(spaceId: spaceId) }
        pruneIds()
    }

    /// The tabs open now for `closes`' pages, by the id each page closed with.
    /// Follows `ids` first, then asks Chromium, in one query, which tabs were
    /// reopened outside Undo.
    func openTabs(for closes: [CloseTabsUndoCommand], in state: BrowserState) -> [Int: Int] {
        let current = Dictionary(closes.flatMap { $0.closed.keys }.map { ($0, Int(ids.resolve(String($0))) ?? $0) },
                                 uniquingKeysWith: { first, _ in first })
        guard !current.isEmpty else { return [:] }
        let open = state.reopenedTabs(closedTabIds: Array(Set(current.values)))
        return current.compactMapValues { open[$0] }
    }

    /// Called before `closing` close in `state`: ties the pages earlier closes
    /// took, in any window, to the tabs reopened for them. Once those tabs are
    /// closed, Undo may open them from their addresses, and Chromium can't tell
    /// whose pages they are any more.
    func followReopenedTabs(closing: Set<Int>, in state: BrowserState) {
        let closes = allWindows().flatMap { $0.undoHistory.undoStack }.flatMap { $0.command.tabCloses }
        for (closedId, liveId) in openTabs(for: closes, in: state) where closing.contains(liveId) {
            ids.alias(ids.resolve(String(closedId)), to: String(liveId))
        }
    }

    /// The closes at the top of the window's Undo stack whose pages are all
    /// open again: undoing them would open every page twice. Newest first, each
    /// with the tabs open now. Changes nothing.
    private func reopenedCloses(in window: SpaceUndoWindow) -> [(command: SpaceUndoCommand, open: [Int: Int], state: BrowserState)] {
        let stack = window.undoHistory.undoStack
        var openByProfile: [String: [Int: Int]] = [:]
        var reopened: [(command: SpaceUndoCommand, open: [Int: Int], state: BrowserState)] = []
        for entry in stack.reversed() {
            guard entry.command.onlyClosesTabs,
                  let state = window.browserState(forSpace: ids.resolve(entry.spaceId)) else { break }
            let open = openByProfile[state.profileId]
                ?? openTabs(for: stack.flatMap { $0.command.tabCloses }, in: state)
            openByProfile[state.profileId] = open
            let closes = entry.command.tabCloses
            guard closes.allSatisfy({ !$0.closed.isEmpty && $0.closed.keys.allSatisfy { open[$0] != nil } }) else { break }
            reopened.append((entry.command, open, state))
        }
        return reopened
    }

    /// The entry Undo or Redo would run.
    private func nextEntry(redo: Bool, in window: SpaceUndoWindow) -> WindowUndoHistory.Entry? {
        redo ? window.undoHistory.top(redo: true)
            : window.undoHistory.undoStack.dropLast(reopenedCloses(in: window).count).last
    }

    func canPerform(redo: Bool, in window: SpaceUndoWindow) -> Bool {
        !isApplying && nextEntry(redo: redo, in: window) != nil
    }

    func menuTitle(redo: Bool, in window: SpaceUndoWindow) -> String? {
        guard !isApplying, let entry = nextEntry(redo: redo, in: window) else { return nil }
        var actionName = entry.command.actionName
        let spaceId = ids.resolve(entry.spaceId)
        if spaceId != window.shownSpaceId, let spaceName = window.spaceName(spaceId) {
            let format = NSLocalizedString("spaceUndo.action.inSpace", value: "%1$@ (%2$@)", comment: "Edit menu - Undo/Redo action name for an action made in another Space; %1$@ is the action name, such as Close Tab, %2$@ is the Space name")
            actionName = String(format: format, actionName, spaceName)
        }
        let format = redo
            ? NSLocalizedString("spaceUndo.menu.redo", value: "Redo %@", comment: "Edit menu - Redo a Space action; %@ is the action name, such as Close Tab")
            : NSLocalizedString("spaceUndo.menu.undo", value: "Undo %@", comment: "Edit menu - Undo a Space action; %@ is the action name, such as Close Tab")
        return String(format: format, actionName)
    }

    /// Runs the window's top entry, after switching the window to its Space.
    @discardableResult
    func perform(redo: Bool, in window: SpaceUndoWindow) async -> SpaceUndoOutcome? {
        guard !isApplying else { return nil }
        if !redo {
            for reopened in reopenedCloses(in: window) {
                for close in reopened.command.tabCloses { close.follow(reopened.open, in: reopened.state) }
                _ = window.undoHistory.popTop(redo: false)
            }
        }
        guard let entry = window.undoHistory.top(redo: redo) else { return nil }
        let command = entry.command
        // Ask before switching Spaces or suppressing recording in other windows.
        // A gesture made while the sheet is up can replace the pending entry.
        let deletion = redo ? command as? SpaceDeletionUndoCommand : nil
        let target = deletion?.restoredSpace
        if let space = target {
            guard await window.confirmSpaceDeletion(space), !isApplying,
                  window.undoHistory.top(redo: true)?.command === command else { return nil }
        }
        _ = window.undoHistory.popTop(redo: redo)
        isApplying = true
        let spaceId = ids.resolve(entry.spaceId)
        var state: BrowserState?
        // A Space that is gone, such as a closed Incognito Space, takes its entries with it.
        let valid = window.spaceExists(spaceId) && (deletion == nil || target != nil)
        var outcome = valid ? SpaceUndoOutcome.failed : .invalid
        var shown = valid && window.shownSpaceId == spaceId
        if !shown, outcome == .failed { shown = await window.show(spaceId: spaceId) }
        if shown {
            state = window.browserState(forSpace: spaceId)
            if let state {
                let context = SpaceUndoContext(browserState: state, window: window)
                outcome = redo ? await command.redo(in: context) : await command.undo(in: context)
            }
        }
        isApplying = false
        switch outcome {
        case .applied:
            let landed = WindowUndoHistory.Entry(command: command,
                                                 spaceId: command.landingSpaceId(redo: redo) ?? spaceId,
                                                 serial: entry.serial)
            if redo { window.undoHistory.pushUndo(landed) } else { window.undoHistory.pushRedo(landed) }
        case .failed:
            if redo { window.undoHistory.pushRedo(entry) } else { window.undoHistory.pushUndo(entry) }
            AppLogWarn("[SpaceUndo] \(redo ? "Redo" : "Undo") of \(command.actionName) failed; kept")
        case .invalid:
            AppLogInfo("[SpaceUndo] \(redo ? "Redo" : "Undo") of \(command.actionName) no longer applies; dropped")
            if let state {
                OverlayToastCenter.shared.showSpaceUndoUnavailable(actionName: command.actionName,
                                                                   redo: redo, in: state)
            } else {
                NSSound.beep()
            }
        }
        return outcome
    }
}

extension SpaceUndoCenter {
    /// The key browser window, or nil when Undo belongs to a text editor or
    /// the window has no history to act on. An omnibox with no typing left to
    /// undo or redo gives the key up. `newTabPageDeferred`: the new tab
    /// page has the keyboard and reported that its search box has nothing left
    /// to undo or redo.
    static func keyWindow(redo: Bool, newTabPageDeferred: Bool = false) -> SpaceUndoWindow? {
        guard ApplicationState.shared.canUseBrowser,
              !BrowserWindowControllersManager.shared.isGuestTransitionInteractionBlocked,
              let window = NSApp.keyWindow else { return nil }
        if let editor = window.firstResponder as? NSTextView {
            guard OmniBoxTextField.hasNothingToReplay(in: editor, redo: redo) else { return nil }
        } else if !newTabPageDeferred, (window.firstResponder as? NSView)?.inputContext != nil {
            return nil
        }
        guard let session = BrowserWindowControllersManager.shared.findControllerWith(window: window),
              let slot = session.slot else { return nil }
        let state = session.browserState
        guard !state.isKioskWindow, !AgentSpaceManager.shared.isAgentOwned(state.spaceId) else { return nil }
        if newTabPageDeferred, !isNewTabPage(state.focusingTab, holding: window.firstResponder) { return nil }
        return slot
    }

    static func isNewTabPage(_ tab: Tab?, holding responder: NSResponder?) -> Bool {
        guard let tab, tab.isNTP, let page = tab.webContentView, let view = responder as? NSView else { return false }
        return view.isDescendant(of: page)
    }

    /// Runs the key window's Undo or Redo. Returns false when the key window
    /// has no entry for it, so the caller can pass it on.
    @discardableResult
    func performInKeyWindow(redo: Bool, newTabPageDeferred: Bool = false) -> Bool {
        guard let window = Self.keyWindow(redo: redo, newTabPageDeferred: newTabPageDeferred) else { return false }
        // A busy history still owns the key, so a repeat does not reach the page.
        let shownState = window.shownSpaceId.flatMap(window.browserState(forSpace:))
        if isApplying || shownState?.isRestoringClosedTabs == true { return true }
        guard canPerform(redo: redo, in: window) else { return false }
        Task { @MainActor in await self.perform(redo: redo, in: window) }
        return true
    }
}
