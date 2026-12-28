// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

/// Chromium's side of closing and reopening tabs, shared by a profile's windows.
@MainActor
private final class FakeRecentlyClosed {
    var states: [ReopenTestState] = []
    /// The closed ids each open or closed tab stands for, besides its own.
    var marks: [Int: Set<Int>] = [:]
    var queries: [[Int]] = []
    /// False for a framework without the query.
    var answersQueries = true
    /// False when a close reports no entry, as for a whole split or group, or
    /// when the entry has left the list.
    var hasEntries = true
    private var lastId = 1000

    func newId(standingFor closedId: Int?) -> Int {
        lastId += 1
        if let closedId { marks[lastId] = marks[closedId, default: []].union([closedId]) }
        return lastId
    }

    func openTabs(for closedIds: [Int]) -> [Int: Int] {
        queries.append(closedIds)
        guard answersQueries else { return [:] }
        var open: [Int: Int] = [:]
        for tab in states.flatMap(\.tabs) {
            for id in marks[tab.guid, default: []].union([tab.guid]) where closedIds.contains(id) {
                open[id] = tab.guid
            }
        }
        return open
    }
}

private final class ReopenTestState: BrowserState {
    var browser: FakeRecentlyClosed!
    var closeRequests: [[Int]] = []
    var restoreOrders: [[[AnyHashable: Any]]] = []
    var restoreGroups: [[[AnyHashable: Any]]] = []

    /// Chromium opens no tab for an address that isn't valid.
    private static func opens(_ url: String?) -> Bool {
        url.flatMap { URL(string: $0)?.scheme } != nil
    }

    override func closeTabs(_ tabs: [Tab], recordsUndo: Bool = true) {
        MainActor.assumeIsolated {
            if recordsUndo { expectUndoableClose(of: tabs) }
            closeRequests.append(tabs.map(\.guid))
            let removed = Set(tabs.map(\.guid))
            let listed = tabs.filter { browser.hasEntries && Self.opens($0.url) }.map(\.guid)
            let entries = Dictionary(uniqueKeysWithValues: listed.map { ($0, $0) })
            recordClosedTabs(removed, restoreEntryIds: entries)
            self.tabs.removeAll { removed.contains($0.guid) }
            splits.removeAll { !removed.isDisjoint(with: $0.tabIds) }
            for token in groups.keys where !self.tabs.contains(where: { $0.groupToken == token }) {
                groups[token] = nil
            }
            settle()
        }
    }

    override func reopenedTabs(closedTabIds tabIds: [Int]) -> [Int: Int] {
        MainActor.assumeIsolated { browser.openTabs(for: tabIds) }
    }

    override func restoreTabs(order: [[AnyHashable: Any]],
                              groups: [[AnyHashable: Any]],
                              splits: [[AnyHashable: Any]],
                              loadInBackground: Bool = false) -> [String: Int] {
        MainActor.assumeIsolated {
            restoreOrders.append(order)
            restoreGroups.append(groups)
            var restored: [String: Int] = [:]
            var index = 0
            for entry in order {
                if let id = entry["tabId"] as? Int {
                    if let anchor = tabs.firstIndex(where: { $0.guid == id }) { index = anchor + 1 }
                    continue
                }
                let url = entry["url"] as? String
                guard let key = entry["key"] as? String, Self.opens(url) else { continue }
                let tab = Tab(guid: browser.newId(standingFor: entry["entryId"] as? Int),
                              url: url, isActive: false, index: 0)
                tabs.insert(tab, at: index)
                index += 1
                restored[key] = tab.guid
            }
            for group in groups {
                let token = group["tokenHex"] as? String ?? "group-\(browser.newId(standingFor: nil))"
                if self.groups[token] == nil {
                    self.groups[token] = WebContentGroupInfo(token: token, title: "Group", color: .blue, isCollapsed: false)
                }
                for key in group["keys"] as? [String] ?? [] {
                    tabs.first { $0.guid == restored[key] }?.groupToken = token
                }
            }
            for split in splits {
                let panes = (split["keys"] as? [String] ?? []).compactMap { restored[$0] }
                addSplit(panes)
            }
            settle()
            return restored
        }
    }

    @MainActor
    func addSplit(_ panes: [Int]) {
        splits.append(SplitGroup(id: "split-\(panes)", tabIds: panes, layout: .vertical,
                                 fractions: [0.5, 0.5], isPinned: false))
    }

    /// Reopen Closed Tab: `closed` come back at `index` under new ids.
    @MainActor
    @discardableResult
    func reopen(_ closed: [Tab], at index: Int, group: String? = nil, split: Bool = false) -> [Int] {
        let reopened = closed.map { tab in
            let tab = Tab(guid: browser.newId(standingFor: tab.guid), url: tab.url, isActive: false, index: 0)
            tab.groupToken = group
            return tab
        }
        if let group {
            groups[group] = WebContentGroupInfo(token: group, title: "Group", color: .blue, isCollapsed: false)
        }
        tabs.insert(contentsOf: reopened, at: index)
        if split { addSplit(reopened.map(\.guid)) }
        settle()
        return reopened.map(\.guid)
    }

    @MainActor
    func settle() {
        updateNormalTabs()
        reorderTabs(Dictionary(uniqueKeysWithValues: tabs.enumerated().map { ($1.guid, $0) }))
    }

    /// The numbers of the open pages in order.
    var pages: String { normalTabs.compactMap { $0.url?.split(separator: "/").last.map(String.init) }.joined() }
}

/// Undo after a closed page came back through Reopen Closed Tab or History.
@MainActor
final class SpaceUndoReopenedTabTests: XCTestCase {
    private var directory: URL!
    private var store: LocalStore!
    private var browser: FakeRecentlyClosed!
    private var state: ReopenTestState!
    private var otherSpace: ReopenTestState!
    private var otherWindow: ReopenTestState!
    private var window: TestUndoWindow!
    private var secondWindow: TestUndoWindow!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        browser = FakeRecentlyClosed()
        state = makeState(windowId: 1, spaceId: "a")
        otherSpace = makeState(windowId: 2, spaceId: "b")
        otherWindow = makeState(windowId: 3, spaceId: "a")
        browser.states = [state, otherSpace, otherWindow]
        state.tabs = (1...4).map { Tab(guid: $0, url: "https://e.test/\($0)", isActive: false, index: $0 - 1) }
        state.settle()
        window = TestUndoWindow([state, otherSpace])
        secondWindow = TestUndoWindow([otherWindow])
        TestUndoWindow.install([window, secondWindow])
    }

    override func tearDown() async throws {
        TestUndoWindow.uninstall()
        browser.states = []
        window = nil
        secondWindow = nil
        state = nil
        otherSpace = nil
        otherWindow = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeState(windowId: Int, spaceId: String) -> ReopenTestState {
        let state = ReopenTestState(windowId: windowId, localStore: store, profileId: "Default", spaceId: spaceId)
        state.browser = browser
        return state
    }

    private func tabs(_ ids: [Int], in state: ReopenTestState? = nil) -> [Tab] {
        ids.compactMap { (state ?? self.state).resolveTab($0) }
    }

    @discardableResult
    private func close(_ ids: [Int], in state: ReopenTestState? = nil) -> [Tab] {
        let closing = tabs(ids, in: state)
        (state ?? self.state).closeTabs(closing)
        return closing
    }

    private func undo(in window: TestUndoWindow? = nil) async {
        await SpaceUndoCenter.shared.perform(redo: false, in: window ?? self.window)
        await Task.yield()
    }

    private var undoTitle: String? { SpaceUndoCenter.shared.menuTitle(redo: false, in: window) }
    private var canUndo: Bool { SpaceUndoCenter.shared.canPerform(redo: false, in: window) }

    func testReopenedCloseIsSkippedForTheStepBeforeIt() async {
        close([4])
        state.reopen(close([3]), at: 2)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.restoreOrders.count, 1)
        XCTAssertFalse(canUndo)
        XCTAssertEqual(window.undoHistory.redoStack.count, 1)
    }

    func testEveryReopenedCloseOnTopIsSkipped() async {
        close([4])
        state.reopen(close([3]), at: 2)
        state.reopen(close([2]), at: 1)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.restoreOrders.count, 1)
    }

    func testMenuOffersNothingWhenEveryCloseWasReopenedAndLeavesTheHistoryAlone() async {
        state.reopen(close([3]), at: 2)
        XCTAssertFalse(canUndo)
        XCTAssertNil(undoTitle)
        XCTAssertEqual(window.undoHistory.undoStack.count, 1)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertTrue(state.restoreOrders.isEmpty)
    }

    func testMenuNamesTheStepThatRuns() async {
        close([1, 2])
        state.reopen(close([3]), at: 0)
        XCTAssertEqual(undoTitle, "Undo Close Tabs")

        await undo()
        XCTAssertEqual(state.pages, "1234")
    }

    func testOnlyPagesNotReopenedComeBack() async {
        close([1])
        let closed = close([2, 3, 4])
        state.reopen([closed[1]], at: 0)

        await undo()
        XCTAssertEqual(state.pages, "234")
        XCTAssertEqual(state.restoreOrders.count, 1)
        XCTAssertEqual(state.restoreOrders[0].compactMap { $0["key"] as? String }, ["2", "4"])

        await undo()
        XCTAssertEqual(state.pages, "1234")
    }

    func testPageNotReopenedJoinsTheGroupOfTheReopenedOne() async {
        for tab in tabs([2, 3]) { tab.groupToken = "old" }
        state.groups["old"] = WebContentGroupInfo(token: "old", title: "Group", color: .blue, isCollapsed: false)
        let closed = close([2, 3])
        state.reopen([closed[1]], at: 1, group: "new")

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.restoreGroups.last?.count, 1)
        XCTAssertEqual(state.restoreGroups.last?.first?["tokenHex"] as? String, "new")
        XCTAssertEqual(Array(state.groups.keys), ["new"])
    }

    func testEarlierMoveIsUndoneOnTheReopenedTab() async {
        let reorder = state.tabReorderSnapshot([3])
        state.moveNormalTabsLocally(tabIds: [3], to: 0, syncChromiumOrder: false)
        state.recordTabReorder(since: reorder)
        XCTAssertEqual(state.pages, "3124")
        state.tabs = state.normalTabs
        let reopened = state.reopen(close([3]), at: 0)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.normalTabs[2].guid, reopened[0])
        XCTAssertTrue(state.restoreOrders.isEmpty)
    }

    func testTabClosedAgainWithoutAnEntryComesBackOnce() async {
        let reopened = state.reopen(close([3]), at: 2)
        browser.hasEntries = false
        close(reopened)

        await undo()
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.restoreOrders.count, 1)
    }

    func testSplitClosedAgainAfterReopeningComesBackOnce() async {
        browser.hasEntries = false
        state.addSplit([2, 3])
        let reopened = state.reopen(close([2, 3]), at: 1, split: true)
        close(reopened)

        await undo()
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.splits.count, 1)
    }

    func testGroupClosedAgainAfterReopeningComesBackOnce() async {
        browser.hasEntries = false
        for tab in tabs([2, 3]) { tab.groupToken = "first" }
        state.groups["first"] = WebContentGroupInfo(token: "first", title: "Group", color: .blue, isCollapsed: false)
        let reopened = state.reopen(close([2, 3]), at: 1, group: "second")
        close(reopened)

        await undo()
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.groups.count, 1)
    }

    func testSplitClosedAgainInAnotherWindowComesBackOnce() async {
        browser.hasEntries = false
        state.addSplit([2, 3])
        let reopened = state.reopen(close([2, 3]), at: 1, split: true)
        // Moved to the other window, where it closes again.
        otherWindow.tabs = tabs(reopened)
        otherWindow.addSplit(reopened)
        otherWindow.settle()
        state.tabs.removeAll { reopened.contains($0.guid) }
        state.splits = []
        state.settle()
        close(reopened, in: otherWindow)

        await undo(in: secondWindow)
        XCTAssertEqual(otherWindow.pages, "23")
        await undo()
        XCTAssertEqual(state.pages, "14")
        XCTAssertTrue(state.restoreOrders.isEmpty)
        XCTAssertEqual(otherWindow.splits.count, 1)
    }

    func testClosingSeveralTabsAsksOnce() {
        close([4])
        browser.queries = []
        close([1, 2, 3])
        XCTAssertEqual(browser.queries.count, 1)
    }

    func testFirstCloseAsksNothing() {
        close([1, 2, 3])
        XCTAssertTrue(browser.queries.isEmpty)
    }

    func testSkippingGoesOnToAnotherSpaceWithoutShowingTheReopenedOne() async {
        otherSpace.tabs = [Tab(guid: 11, url: "https://e.test/8", isActive: false, index: 0),
                           Tab(guid: 12, url: "https://e.test/9", isActive: false, index: 1)]
        otherSpace.settle()
        close([12], in: otherSpace)
        state.reopen(close([3]), at: 2)
        XCTAssertEqual(undoTitle, "Undo Close Tab (Space b)")

        await undo()
        XCTAssertEqual(window.switches, ["b"])
        XCTAssertEqual(otherSpace.pages, "89")
        XCTAssertEqual(state.pages, "1234")
    }

    func testGestureOfReopenedClosesIsSkippedWhole() async {
        close([4])
        SpaceUndoCenter.shared.beginGesture("Close Both")
        let closed = close([2]) + close([3])
        SpaceUndoCenter.shared.endGesture()
        state.reopen(closed, at: 1)
        XCTAssertEqual(undoTitle, "Undo Close Tab")

        await undo()
        XCTAssertEqual(state.pages, "1234")
    }

    /// Known gap: a gesture's close that Redo left alone no longer counts as
    /// reopened, so the gesture takes one Undo that changes nothing.
    func testGestureReopenedInTwoRoundsTakesOneUndoAndKeepsEarlierSteps() async {
        close([4])
        SpaceUndoCenter.shared.beginGesture("Close Both")
        let firstClosed = close([3])
        close([2])
        SpaceUndoCenter.shared.endGesture()
        state.reopen(firstClosed, at: 1)
        await undo()
        XCTAssertEqual(state.pages, "123")
        let restored = state.normalTabs[1]
        await SpaceUndoCenter.shared.perform(redo: true, in: window)
        XCTAssertEqual(state.pages, "13")
        state.reopen([restored], at: 1)

        await undo()
        XCTAssertEqual(state.pages, "123")
        XCTAssertEqual(state.restoreOrders.count, 1)
        XCTAssertTrue(canUndo)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertFalse(canUndo)
    }

    func testReopenedCloseInsideAMixedGestureCountsAsDone() async {
        SpaceUndoCenter.shared.beginGesture("Move and Close")
        let reorder = state.tabReorderSnapshot([1])
        state.moveNormalTabsLocally(tabIds: [1], to: 2, syncChromiumOrder: false)
        state.recordTabReorder(since: reorder)
        state.tabs = state.normalTabs
        let closed = close([4])
        SpaceUndoCenter.shared.endGesture()
        state.reopen(closed, at: 3)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertTrue(state.restoreOrders.isEmpty)
        XCTAssertEqual(window.undoHistory.redoStack.count, 1)
    }

    func testReopenedTabStaysOpenThroughRedoAndUndoOfAMixedGesture() async {
        SpaceUndoCenter.shared.beginGesture("Move and Close")
        let reorder = state.tabReorderSnapshot([1])
        state.moveNormalTabsLocally(tabIds: [1], to: 2, syncChromiumOrder: false)
        state.recordTabReorder(since: reorder)
        state.tabs = state.normalTabs
        let moved = state.pages
        let closed = close([4])
        SpaceUndoCenter.shared.endGesture()
        let reopened = state.reopen(closed, at: 3)
        XCTAssertNotEqual(moved, "1234")

        await undo()
        XCTAssertEqual(state.pages, "1234")

        await SpaceUndoCenter.shared.perform(redo: true, in: window)
        XCTAssertEqual(state.pages, moved)
        XCTAssertEqual(window.undoHistory.undoStack.count, 1)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.normalTabs.last?.guid, reopened[0])
        XCTAssertEqual(state.closeRequests, [[4]])
        XCTAssertTrue(state.restoreOrders.isEmpty)
        XCTAssertFalse(canUndo)
        XCTAssertEqual(window.undoHistory.redoStack.count, 1)
    }

    /// Closes 4, then 2 with a tab Chromium can't open again; 2 is reopened.
    private func closePartlyReopened(address: String) -> Tab? {
        state.tabs.append(Tab(guid: 5, url: address, isActive: false, index: 4))
        state.settle()
        close([4])
        state.reopen([close([2, 5])[0]], at: 1)
        return state.normalTabs.first { $0.url == "https://e.test/2" }
    }

    private func assertPartlyReopenedCloseFinishes(address: String) async {
        let reopened = closePartlyReopened(address: address)

        await undo()
        XCTAssertEqual(state.pages, "123")
        XCTAssertEqual(window.undoHistory.undoStack.count, 1)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertTrue(state.normalTabs.contains { $0 === reopened })
        XCTAssertFalse(canUndo)
    }

    func testPartlyReopenedCloseFinishesWhenTheRestHasAnInvalidAddress() async {
        await assertPartlyReopenedCloseFinishes(address: "not an address")
    }

    func testClosingAnAddresslessTabLeavesThePreviousUndoOnTop() async {
        state.tabs.append(Tab(guid: 5, url: "", isActive: false, index: 4))
        state.settle()
        close([4])
        close([5])

        XCTAssertEqual(window.undoHistory.undoStack.count, 1)
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.normalTabs.count, 4)
        XCTAssertFalse(canUndo)
    }

    func testClosingAnAddresslessTabWithAboutBlankRestoresOnlyAboutBlank() async {
        state.tabs.append(Tab(guid: 5, url: "", isActive: false, index: 4))
        state.tabs.append(Tab(guid: 6, url: "about:blank", isActive: false, index: 5))
        state.settle()
        close([5, 6])

        await undo()
        XCTAssertEqual(state.normalTabs.count, 5)
        XCTAssertEqual(state.normalTabs.last?.url, "about:blank")
        XCTAssertEqual(state.restoreOrders.first?.compactMap { $0["url"] as? String }, ["about:blank"])
    }

    func testReopenedCloseWithAnAddresslessTabSkipsToThePreviousUndo() async {
        let reopened = closePartlyReopened(address: "")
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertTrue(state.normalTabs.contains { $0 === reopened })
        XCTAssertFalse(canUndo)
    }

    func testRedoAfterNothingWasRestoredLeavesTheReopenedTabOpen() async {
        let reopened = closePartlyReopened(address: "not an address")
        await undo()
        let requests = state.closeRequests.count

        let outcome = await SpaceUndoCenter.shared.perform(redo: true, in: window)
        XCTAssertEqual(outcome, .invalid)
        XCTAssertEqual(state.pages, "123")
        XCTAssertTrue(state.normalTabs.contains { $0 === reopened })
        XCTAssertEqual(state.closeRequests.count, requests)
        XCTAssertTrue(window.undoHistory.redoStack.isEmpty)

        await undo()
        XCTAssertEqual(state.pages, "1234")
    }

    func testCloseWithNothingOpenOrRestoredIsKept() async {
        state.tabs.append(Tab(guid: 5, url: "not an address", isActive: false, index: 4))
        state.settle()
        close([5])

        let outcome = await SpaceUndoCenter.shared.perform(redo: false, in: window)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(window.undoHistory.undoStack.count, 1)
    }

    func testReopenedCloseLeftInTheStackStaysOutOfTheWayOfANewStep() async {
        let reopened = state.reopen(close([3]), at: 2)
        XCTAssertFalse(canUndo)
        XCTAssertEqual(window.undoHistory.undoStack.count, 1)

        close([4])
        XCTAssertTrue(canUndo)
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertTrue(state.normalTabs.contains { $0.guid == reopened[0] })
        XCTAssertEqual(state.restoreOrders.count, 1)
        XCTAssertFalse(canUndo)

        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertEqual(state.restoreOrders.count, 1)
    }

    func testReopenedTabClosedWithoutAnEntryComesBackOnce() async {
        let reopened = state.reopen(close([3]), at: 2)
        XCTAssertFalse(canUndo)
        state.closeTabs(tabs(reopened), recordsUndo: false)
        XCTAssertEqual(state.pages, "124")

        XCTAssertTrue(canUndo)
        await undo()
        XCTAssertEqual(state.pages, "1234")
        XCTAssertFalse(canUndo)
    }

    func testAnotherTabOnTheSamePageDoesNotStandIn() async {
        state.tabs.append(Tab(guid: 5, url: "https://e.test/3", isActive: false, index: 4))
        state.settle()
        close([3])

        await undo()
        XCTAssertEqual(state.pages, "12343")
    }

    func testFrameworkWithoutTheQueryRestoresAsBefore() async {
        browser.answersQueries = false
        state.reopen(close([3]), at: 2)
        XCTAssertTrue(canUndo)

        await undo()
        XCTAssertEqual(state.restoreOrders.count, 1)
        XCTAssertEqual(state.normalTabs.count, 5)
    }
}
