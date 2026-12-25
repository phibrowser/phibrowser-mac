// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import XCTest
@testable import Phi

/// A browser window for Undo tests: it shows one of its states at a time.
@MainActor
final class TestUndoWindow: SpaceUndoWindow {
    let undoHistory = WindowUndoHistory()
    var states: [BrowserState]
    var shownSpaceId: String?
    var switchSucceeds = true
    var confirmDeletion: (Space) -> Bool = { _ in false }
    private(set) var switches: [String] = []

    init(_ states: [BrowserState]) {
        self.states = states
        shownSpaceId = states.first?.spaceId
    }

    func owns(_ state: BrowserState) -> Bool {
        states.contains { $0 === state }
    }

    func browserState(forSpace spaceId: String) -> BrowserState? {
        states.first { $0.spaceId == spaceId }
    }

    func spaceName(_ spaceId: String) -> String? {
        "Space \(spaceId)"
    }

    func spaceExists(_ spaceId: String) -> Bool {
        browserState(forSpace: spaceId) != nil
    }

    func confirmSpaceDeletion(_ space: Space) async -> Bool {
        confirmDeletion(space)
    }

    func show(spaceId: String) async -> Bool {
        switches.append(spaceId)
        guard switchSucceeds, browserState(forSpace: spaceId) != nil else { return false }
        shownSpaceId = spaceId
        return true
    }

    /// Routes `center`'s recording to these windows.
    static func install(_ windows: [TestUndoWindow], in center: SpaceUndoCenter = .shared) {
        center.windowForState = { state in windows.first { $0.owns(state) } }
        center.allWindows = { windows }
        center.ids.removeAll()
    }

    static func uninstall(from center: SpaceUndoCenter = .shared) {
        center.windowForState = SpaceUndoCenter.defaultWindowForState
        center.allWindows = SpaceUndoCenter.defaultAllWindows
        center.ids.removeAll()
    }
}

@MainActor
private final class FakeUndoCommand: SpaceUndoCommand {
    let actionName: String
    var undoOutcome: SpaceUndoOutcome = .applied
    var redoOutcome: SpaceUndoOutcome = .applied
    var landing: String?
    private(set) var log: [String] = []

    init(_ name: String) {
        actionName = name
    }

    func undo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        log.append("undo@\(context.spaceId)")
        return undoOutcome
    }

    func redo(in context: SpaceUndoContext) async -> SpaceUndoOutcome {
        log.append("redo@\(context.spaceId)")
        return redoOutcome
    }

    func landingSpaceId(redo: Bool) -> String? {
        landing
    }
}

@MainActor
final class SpaceUndoHistoryTests: XCTestCase {
    private var center: SpaceUndoCenter!
    private var directory: URL!
    private var store: LocalStore!
    private var a1: BrowserState!
    private var b1: BrowserState!
    private var a2: BrowserState!
    private var first: TestUndoWindow!
    private var second: TestUndoWindow!

    override func setUp() async throws {
        center = SpaceUndoCenter()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LocalStore(account: Account(userID: UUID().uuidString), storeDirectoryURL: directory)
        a1 = BrowserState(windowId: 1, localStore: store, profileId: "profile", spaceId: "a")
        b1 = BrowserState(windowId: 2, localStore: store, profileId: "profile", spaceId: "b")
        a2 = BrowserState(windowId: 3, localStore: store, profileId: "profile", spaceId: "a")
        first = TestUndoWindow([a1, b1])
        second = TestUndoWindow([a2])
        TestUndoWindow.install([first, second], in: center)
    }

    override func tearDown() async throws {
        a1 = nil
        b1 = nil
        a2 = nil
        try await store.closeForAccountDirectoryRemoval()
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func gesture(_ name: String, _ body: () -> Void) {
        center.beginGesture(name)
        body()
        center.endGesture()
    }

    func testWindowsKeepIndependentHistoriesForTheSameSpace() async {
        let a = FakeUndoCommand("A")
        let b = FakeUndoCommand("B")
        center.record(a, in: a1)
        center.record(b, in: a2)
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === a)
        await center.perform(redo: false, in: first)
        XCTAssertEqual(a.log, ["undo@a"])
        XCTAssertEqual(b.log, [])
        XCTAssertTrue(second.undoHistory.top(redo: false)?.command === b)
    }

    func testOnlyTheNewTabPageHoldingTheKeyboardCanDeferUndo() {
        let page = NSView()
        let webView = NSView()
        page.addSubview(webView)
        let wrapper = BookmarkLayoutTestWebContentWrapper(urlString: "chrome://newtab/")
        wrapper.nativeView = page
        let newTab = Tab(guid: 1, url: "chrome://newtab/", isActive: true, index: 0, webContentView: wrapper)
        let websiteWrapper = BookmarkLayoutTestWebContentWrapper(urlString: "https://example.com/")
        websiteWrapper.nativeView = page
        let website = Tab(guid: 2, url: "https://example.com/", isActive: true, index: 0, webContentView: websiteWrapper)

        XCTAssertTrue(SpaceUndoCenter.isNewTabPage(newTab, holding: webView))
        XCTAssertFalse(SpaceUndoCenter.isNewTabPage(newTab, holding: NSView()))
        XCTAssertFalse(SpaceUndoCenter.isNewTabPage(newTab, holding: nil))
        XCTAssertFalse(SpaceUndoCenter.isNewTabPage(website, holding: webView))
        XCTAssertFalse(SpaceUndoCenter.isNewTabPage(nil, holding: webView))
    }

    func testUndoThenRedoMovesTheEntryBetweenStacks() async {
        let a = FakeUndoCommand("A")
        center.record(a, in: a1)
        await center.perform(redo: false, in: first)
        XCTAssertFalse(center.canPerform(redo: false, in: first))
        XCTAssertTrue(first.undoHistory.top(redo: true)?.command === a)
        await center.perform(redo: true, in: first)
        XCTAssertEqual(a.log, ["undo@a", "redo@a"])
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === a)
    }

    func testNewGestureInAnySpaceClearsTheWindowRedoStack() async {
        center.record(FakeUndoCommand("A"), in: a1)
        await center.perform(redo: false, in: first)
        XCTAssertEqual(first.undoHistory.redoStack.count, 1)
        center.record(FakeUndoCommand("B"), in: b1)
        XCTAssertTrue(first.undoHistory.redoStack.isEmpty)
    }

    func testEntryOfAnotherSpaceSwitchesTheWindowFirst() async {
        let b = FakeUndoCommand("B")
        center.record(b, in: b1)
        XCTAssertEqual(first.shownSpaceId, "a")
        XCTAssertEqual(center.menuTitle(redo: false, in: first), "Undo B (Space b)")
        await center.perform(redo: false, in: first)
        XCTAssertEqual(first.switches, ["b"])
        XCTAssertEqual(b.log, ["undo@b"])
        XCTAssertEqual(center.menuTitle(redo: true, in: first), "Redo B")
    }

    func testFailedSwitchKeepsTheEntryWithoutRunningIt() async {
        let b = FakeUndoCommand("B")
        center.record(b, in: b1)
        first.switchSucceeds = false
        let outcome = await center.perform(redo: false, in: first)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(b.log, [])
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === b)
    }

    func testAppliedEntryMovesToItsLandingSpace() async {
        let move = FakeUndoCommand("Move")
        move.landing = "b"
        center.record(move, in: a1)
        await center.perform(redo: false, in: first)
        XCTAssertEqual(first.undoHistory.top(redo: true)?.spaceId, "b")
    }

    func testInvalidEntryIsDroppedAndFailedEntryStays() async {
        let invalid = FakeUndoCommand("Invalid")
        invalid.undoOutcome = .invalid
        let failed = FakeUndoCommand("Failed")
        failed.undoOutcome = .failed
        center.record(invalid, in: a1)
        center.record(failed, in: a1)
        await center.perform(redo: false, in: first)
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === failed)
        XCTAssertFalse(center.canPerform(redo: true, in: first))
        failed.undoOutcome = .applied
        await center.perform(redo: false, in: first)
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === invalid)
        await center.perform(redo: false, in: first)
        XCTAssertFalse(center.canPerform(redo: false, in: first))
        XCTAssertEqual(first.undoHistory.redoStack.count, 1)
    }

    func testHistoryKeepsTheNewestEntries() {
        let history = WindowUndoHistory()
        let commands = (0..<(WindowUndoHistory.limit + 5)).map { FakeUndoCommand("\($0)") }
        for command in commands { history.record(command, spaceId: "a") }
        XCTAssertEqual(history.undoStack.count, WindowUndoHistory.limit)
        XCTAssertTrue(history.undoStack.first?.command === commands[5])
    }

    func testReplacedIdsLeaveWithTheEntriesThatNameThem() {
        for id in 0..<(WindowUndoHistory.limit * 3) {
            center.record(FakeUndoCommand("\(id)"), in: a1)
            center.ids.alias("old-\(id)", to: "new-\(id)")
        }
        // The entries left, plus the one step of slack `prune` keeps.
        XCTAssertLessThanOrEqual(center.ids.count, WindowUndoHistory.limit + 2)
        XCTAssertEqual(center.ids.resolve("old-0"), "old-0")
        let newest = WindowUndoHistory.limit * 3 - 1
        XCTAssertEqual(center.ids.resolve("old-\(newest)"), "new-\(newest)")
    }

    func testAnotherWindowsOlderEntryKeepsReplacedIds() {
        center.record(FakeUndoCommand("A"), in: a2)
        center.ids.alias("old", to: "new")
        for id in 0..<(WindowUndoHistory.limit * 2) { center.record(FakeUndoCommand("\(id)"), in: a1) }
        XCTAssertEqual(center.ids.resolve("old"), "new")
    }

    func testMenuTitleNamesTheTopAction() {
        center.record(FakeUndoCommand("Close Tab"), in: a1)
        XCTAssertEqual(center.menuTitle(redo: false, in: first), "Undo Close Tab")
        XCTAssertNil(center.menuTitle(redo: true, in: first))
    }

    func testDeletedSpaceLeavesEveryWindow() {
        center.record(FakeUndoCommand("A"), in: a1)
        center.record(FakeUndoCommand("B"), in: b1)
        center.record(FakeUndoCommand("A"), in: a2)
        center.removeEntries(spaceId: "a")
        XCTAssertEqual(first.undoHistory.undoStack.map(\.spaceId), ["b"])
        XCTAssertTrue(second.undoHistory.isEmpty)
    }

    func testNestedGestureIsOneEntry() async {
        let a = FakeUndoCommand("A")
        let b = FakeUndoCommand("B")
        gesture("Move") {
            center.record(a, in: a1)
            gesture("Inner") { center.record(b, in: a1) }
        }
        XCTAssertEqual(first.undoHistory.undoStack.count, 1)
        XCTAssertEqual(first.undoHistory.top(redo: false)?.command.actionName, "Move")

        await center.perform(redo: false, in: first)
        XCTAssertEqual(a.log, ["undo@a"])
        XCTAssertEqual(b.log, ["undo@a"])
        XCTAssertTrue(center.canPerform(redo: true, in: first))
    }

    func testGestureWithOneStepKeepsThatStep() {
        let a = FakeUndoCommand("A")
        gesture("Move") { center.record(a, in: a1) }
        XCTAssertTrue(first.undoHistory.top(redo: false)?.command === a)
    }

    func testCompositeResumesAtTheFailedStep() async {
        let a = FakeUndoCommand("A")
        let b = FakeUndoCommand("B")
        b.undoOutcome = .failed
        gesture("Move") {
            center.record(a, in: a1)
            center.record(b, in: a1)
        }

        await center.perform(redo: false, in: first)
        XCTAssertEqual(b.log, ["undo@a"])
        XCTAssertEqual(a.log, [])
        XCTAssertTrue(center.canPerform(redo: false, in: first))

        b.undoOutcome = .applied
        await center.perform(redo: false, in: first)
        XCTAssertEqual(b.log, ["undo@a", "undo@a"])
        XCTAssertEqual(a.log, ["undo@a"])
        XCTAssertTrue(center.canPerform(redo: true, in: first))
    }

    func testCompositeDoesNotRerunStepsAppliedBeforeAFailure() async {
        let a = FakeUndoCommand("A")
        a.undoOutcome = .failed
        let b = FakeUndoCommand("B")
        gesture("Move") {
            center.record(a, in: a1)
            center.record(b, in: a1)
        }

        await center.perform(redo: false, in: first)
        XCTAssertEqual(b.log, ["undo@a"])
        a.undoOutcome = .applied
        await center.perform(redo: false, in: first)
        XCTAssertEqual(b.log, ["undo@a"])
        XCTAssertEqual(a.log, ["undo@a", "undo@a"])
        XCTAssertTrue(center.canPerform(redo: true, in: first))
    }
}
