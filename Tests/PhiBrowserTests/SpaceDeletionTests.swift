// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Combine
import SwiftData
import XCTest
@testable import Phi

@MainActor
final class SpaceDeletionTests: XCTestCase {
    private var account: Account!
    private var directory: URL!
    private var manager: SpaceManager!
    private var slots: [SpaceWindowSlot] = []
    private var subscriptions = Set<AnyCancellable>()
    private var previousLayout: Any?
    private var previousBoundAccount: Any?
    private var nextWindowId = 123457000

    override func setUp() async throws {
        previousLayout = UserDefaults.standard.object(forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
        PhiPreferences.GeneralSettings.saveLayoutMode(.performance)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        account = Account(userID: "space-deletion-test-\(UUID().uuidString)")
        account.localStorage = LocalStore(account: account, storeDirectoryURL: directory,
                                          presentsCompatibilityAlerts: false)
        let context = try XCTUnwrap(account.localStorage.getMainContext())
        for (index, id) in [LocalStore.defaultSpaceId, "second"].enumerated() {
            context.insert(SpaceModel(spaceId: id, profileId: "Default", name: id,
                                      colorHex: "#123456", iconName: "circle", sortOrder: index))
        }
        try context.save()
        manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: account)
        await drain()
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        manager.discardSpacePrewarm()
        for slot in slots { slot.closeShellIfPresent() }
        slots.removeAll()
        await drain()
        manager = nil
        try await account.localStorage.closeForAccountDirectoryRemoval()
        for url in [directory, account.userDataStorage].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        account = nil
        UserDefaults.standard.set(previousLayout, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    func testRegularDeletionHidesPipButRetainsDataUntilEveryWindowSettles() async throws {
        let first = try makeSlot(showing: "second")
        let second = try makeSlot(showing: "second")
        let deleted = expectation(description: "Space deleted after both retreats")
        manager.$spaces.filter { !$0.contains(where: { $0.spaceId == "second" }) }.prefix(1)
            .sink { _ in deleted.fulfill() }.store(in: &subscriptions)

        manager.deleteSpace(spaceId: "second")
        XCTAssertTrue(manager.pendingDeletionSpaceIds.contains("second"))
        XCTAssertFalse(first.presentedSpaces.contains { $0.spaceId == "second" })
        XCTAssertTrue(manager.spaces.contains { $0.spaceId == "second" })
        XCTAssertTrue(account.localStorage.getAllSpaces().contains { $0.spaceId == "second" })
        XCTAssertNotNil(first.windowController(for: "second"))
        XCTAssertNotNil(second.windowController(for: "second"))
        // A second delete cannot retire the last surviving regular Space.
        manager.deleteSpace(spaceId: LocalStore.defaultSpaceId)
        XCTAssertFalse(manager.pendingDeletionSpaceIds.contains(LocalStore.defaultSpaceId))

        await fulfillment(of: [deleted], timeout: 5)
        for slot in [first, second] {
            XCTAssertEqual(slot.visibleController?.spaceId, LocalStore.defaultSpaceId)
            XCTAssertNil(slot.windowController(for: "second"))
        }
        XCTAssertFalse(account.localStorage.getAllSpaces().contains { $0.spaceId == "second" })
    }

    private func undoDeletion(switchSucceeds: Bool = true) async throws
        -> (SpaceUndoCenter, TestUndoWindow, SpaceDeletionUndoCommand, String) {
        let snapshot = try XCTUnwrap(manager.snapshot(ofSpace: "second"))
        let deleted = await withCheckedContinuation { continuation in
            manager.deleteSpace(spaceId: "second", recordingUndo: false) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(deleted)
        let state = BrowserState(windowId: nextWindowId, localStore: account.localStorage,
                                 profileId: "Default", spaceId: LocalStore.defaultSpaceId)
        let window = TestUndoWindow([state])
        window.switchSucceeds = switchSucceeds
        // Give the test window a session for each new Space and simulate retreat on deletion.
        manager.$spaces.sink { [weak self, weak window] spaces in
            guard let self, let window else { return }
            window.states = spaces.map { space in
                if let existing = window.browserState(forSpace: space.spaceId) { return existing }
                self.nextWindowId += 1
                return BrowserState(windowId: self.nextWindowId, localStore: self.account.localStorage,
                                    profileId: space.profileId, spaceId: space.spaceId)
            }
            if let shown = window.shownSpaceId, !window.spaceExists(shown) {
                window.shownSpaceId = state.spaceId
            }
        }.store(in: &subscriptions)
        let center = SpaceUndoCenter()
        TestUndoWindow.install([window], in: center)
        let command = SpaceDeletionUndoCommand(snapshot: snapshot, manager: manager)
        center.record(command, in: state)
        let outcome = await center.perform(redo: false, in: window)
        XCTAssertEqual(outcome, .applied)
        await account.localStorage.performBackgroundWriteAndWait { _ in }
        await drain()
        let restoredId = try XCTUnwrap(command.restoredSpace?.spaceId)
        XCTAssertNotEqual(restoredId, "second")
        return (center, window, command, restoredId)
    }

    func testUndoActivatesRestoredSpaceAndFollowsItThroughCancelRedoAndUndo() async throws {
        let (center, window, command, restoredId) = try await undoDeletion()
        XCTAssertEqual(window.shownSpaceId, restoredId)
        XCTAssertEqual(window.undoHistory.redoStack.last?.spaceId, restoredId)
        var prompts = [String]()
        window.confirmDeletion = { [unowned center] space in
            XCTAssertFalse(center.isApplying)
            prompts.append(space.spaceId)
            return prompts.count == 2
        }
        let cancelled = await center.perform(redo: true, in: window)
        XCTAssertNil(cancelled)
        XCTAssertEqual(prompts, [restoredId])
        XCTAssertEqual(window.shownSpaceId, restoredId)
        XCTAssertTrue(window.undoHistory.redoStack.last?.command === command)
        XCTAssertTrue(window.undoHistory.undoStack.isEmpty)
        XCTAssertTrue(account.localStorage.getAllSpaces().contains { $0.spaceId == restoredId })

        let confirmed = await center.perform(redo: true, in: window)
        XCTAssertEqual(confirmed, .applied)
        XCTAssertEqual(prompts, [restoredId, restoredId])
        XCTAssertFalse(manager.pendingDeletionSpaceIds.contains(restoredId))
        XCTAssertEqual(account.localStorage.getAllSpaces().map(\.spaceId), [LocalStore.defaultSpaceId])
        XCTAssertTrue(window.undoHistory.redoStack.isEmpty)
        XCTAssertTrue(window.undoHistory.undoStack.last?.command === command)
        XCTAssertEqual(window.undoHistory.undoStack.last?.spaceId, LocalStore.defaultSpaceId)

        let undo = await center.perform(redo: false, in: window)
        XCTAssertEqual(undo, .applied)
        let restored = try XCTUnwrap(command.restoredSpace)
        XCTAssertNotEqual(restored.spaceId, restoredId)
        XCTAssertEqual(restored.name, "second")
        XCTAssertEqual(window.shownSpaceId, restored.spaceId)
        XCTAssertEqual(window.switches, [restoredId, restored.spaceId])
    }

    func testFailedActivationDoesNotOfferToRecreateTheSpaceTwice() async throws {
        let (center, window, _, restoredId) = try await undoDeletion(switchSucceeds: false)
        let repeated = await center.perform(redo: false, in: window)
        XCTAssertNil(repeated)
        XCTAssertEqual(window.switches, [restoredId])
        XCTAssertEqual(window.shownSpaceId, LocalStore.defaultSpaceId)
        XCTAssertEqual(window.undoHistory.redoStack.last?.spaceId, restoredId)
        XCTAssertEqual(manager.userSpaces.map(\.spaceId), [LocalStore.defaultSpaceId, restoredId])
    }

    func testRedoKeepsRestoredSpaceAndEntryWhenRetreatFails() async throws {
        let (center, window, command, restoredId) = try await undoDeletion()
        // No live replacement and no Chromium bridge: the retreat will fail.
        slots.append(manager.createSlot(initialSpaceId: restoredId))
        window.confirmDeletion = { _ in true }
        let outcome = await center.perform(redo: true, in: window)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(command.restoredSpace?.spaceId, restoredId)
        XCTAssertTrue(window.undoHistory.redoStack.last?.command === command)
        XCTAssertTrue(window.undoHistory.undoStack.isEmpty)
        XCTAssertFalse(manager.pendingDeletionSpaceIds.contains(restoredId))
        XCTAssertTrue(account.localStorage.getAllSpaces().contains { $0.spaceId == restoredId })
    }

    func testConfirmationCannotDeleteAfterTheRedoEntryIsCleared() async throws {
        let (center, window, _, restoredId) = try await undoDeletion()
        window.confirmDeletion = { [unowned window] _ in
            window.undoHistory.removeAll()
            return true
        }
        let outcome = await center.perform(redo: true, in: window)
        XCTAssertNil(outcome)
        XCTAssertTrue(window.undoHistory.isEmpty)
        XCTAssertTrue(account.localStorage.getAllSpaces().contains { $0.spaceId == restoredId })
    }

    func testIncognitoDescriptorSurvivesUntilRetreatCompletes() async throws {
        let id = manager.createIncognitoSpace()
        let slot = try makeSlot(showing: id)
        let deleted = expectation(description: "Incognito descriptor removed after retreat")
        manager.$spaces.filter { !$0.contains(where: { $0.spaceId == id }) }.prefix(1)
            .sink { _ in deleted.fulfill() }.store(in: &subscriptions)
        manager.closeIncognitoSpace(spaceId: id)
        XCTAssertTrue(manager.pendingDeletionSpaceIds.contains(id))
        XCTAssertFalse(slot.presentedSpaces.contains { $0.spaceId == id })
        XCTAssertTrue(manager.spaces.contains { $0.spaceId == id })
        XCTAssertNotNil(slot.windowController(for: id))
        // Repeated close requests must not settle or restart the first retreat.
        manager.closeIncognitoSpace(spaceId: id)
        XCTAssertNotNil(slot.windowController(for: id))
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertEqual(slot.visibleController?.spaceId, LocalStore.defaultSpaceId)
        XCTAssertNil(slot.windowController(for: id))
        XCTAssertFalse(manager.pendingDeletionSpaceIds.contains(id))
    }

    func testFailedRetreatRestoresPipAndPreservesSpace() async throws {
        let slot = manager.createSlot(initialSpaceId: "second")
        slots.append(slot)
        // No live replacement and no Chromium bridge: cold activation fails.
        let restored = expectation(description: "Failed retreat restores presentation")
        manager.$pendingDeletionSpaceIds.dropFirst().filter { $0.isEmpty }.prefix(1)
            .sink { _ in restored.fulfill() }.store(in: &subscriptions)
        manager.deleteSpace(spaceId: "second")
        XCTAssertTrue(manager.pendingDeletionSpaceIds.contains("second"))
        await fulfillment(of: [restored], timeout: 5)
        XCTAssertTrue(slot.presentedSpaces.contains { $0.spaceId == "second" })
        XCTAssertTrue(account.localStorage.getAllSpaces().contains { $0.spaceId == "second" })
    }

    func testDeletingDefaultRetreatsBeforeHandingOffDefaultRole() async throws {
        let slot = try makeSlot(showing: LocalStore.defaultSpaceId, target: "second")
        let deleted = expectation(description: "Default deleted")
        manager.$spaces.filter { !$0.contains(where: { $0.spaceId == LocalStore.defaultSpaceId }) }.prefix(1)
            .sink { _ in deleted.fulfill() }.store(in: &subscriptions)
        manager.deleteSpace(spaceId: LocalStore.defaultSpaceId)
        XCTAssertNotNil(slot.windowController(for: LocalStore.defaultSpaceId))
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertEqual(slot.visibleController?.spaceId, "second")
        XCTAssertEqual(manager.currentDefaultSpaceId, "second")
    }

    func testWindowlessIncognitoClosesImmediately() {
        let id = manager.createIncognitoSpace()
        manager.closeIncognitoSpace(spaceId: id)
        XCTAssertFalse(manager.spaces.contains { $0.spaceId == id })
        XCTAssertTrue(manager.pendingDeletionSpaceIds.isEmpty)
    }

    func testOmniboxOffersTheOtherSpacesByName() async throws {
        let slot = try makeSlot(showing: "second")
        let state = try XCTUnwrap(slot.visibleController?.browserState)
        let id = "space." + LocalStore.defaultSpaceId
        let item = try XCTUnwrap(state.omniboxCommands(matching: "").last)
        XCTAssertEqual(item.id, id)
        XCTAssertEqual(item.title, "Switch to Space \(LocalStore.defaultSpaceId)")
        XCTAssertEqual(item.iconName, "circle")
        XCTAssertEqual(state.omniboxCommands(matching: "default").map(\.id), [id], "A Space is found by its name")
        XCTAssertEqual(state.omniboxShortcut(ofCommand: id), Shortcuts.key(for: .PHI_SELECT_SPACE_0)?.displayString)
        let entry = try XCTUnwrap(state.omniboxCommandCatalog().entities.last)
        XCTAssertEqual(entry.commandID, id)
        XCTAssertFalse(entry.canBeDefault, "Searching for a Space's name must not switch to it")
        XCTAssertFalse(state.scheduleOmniboxCommand("space.second"), "The current Space is not offered")
        XCTAssertFalse(state.scheduleOmniboxCommand("space.unknown"))

        XCTAssertTrue(state.scheduleOmniboxCommand(id))
        await drain()
        XCTAssertEqual(slot.activeSpaceId, LocalStore.defaultSpaceId)
    }

    private func makeSlot(showing source: String, target: String = LocalStore.defaultSpaceId) throws -> SpaceWindowSlot {
        let slot = manager.createSlot(initialSpaceId: source)
        slots.append(slot)
        slot.ensureShell(initialFrame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        for id in [source, target] {
            nextWindowId += 1
            let state = BrowserState(windowId: nextWindowId, localStore: account.localStorage,
                                     profileId: "Default", spaceId: id)
            state.tabs = [Tab(guid: nextWindowId, url: "https://example.test", isActive: true,
                              index: 0, title: id)]
            state.updateNormalTabs()
            let session = SpaceSessionWindowController(window: slot.shell!.window, windowId: nextWindowId,
                profileId: state.profileId, spaceId: id, account: account, slot: slot,
                browserState: state, dormant: true)
            slot.registerWindow(session, for: id)
            if id == source { slot.presentRequestedSession(session, activate: false) }
        }
        let split = try XCTUnwrap(slot.shell?.split)
        split.setSidebarGeometry(width: 240, collapsed: false)
        split.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(slot.visibleController?.spaceId, source)
        return slot
    }

    private func drain() async {
        let drained = expectation(description: "Drain UI updates")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
    }
}
