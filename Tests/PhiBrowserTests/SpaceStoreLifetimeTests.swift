// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import XCTest
@testable import Phi

/// The lifetime of the Spaces a `SpaceManager` shows across stores. On this
/// branch the Spaces and the rules come from each account's core store
/// (step T: seeded through the core); a store's identity is its
/// `LocalStore` instance (`Space.storeIdentifier`).
@MainActor
final class SpaceStoreLifetimeTests: XCTestCase {
    private var cores: [CoreBackedStore] = []
    private var subscriptions = Set<AnyCancellable>()
    private var previousBoundAccount: Any?

    override func setUp() {
        previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    override func tearDown() async throws {
        subscriptions.removeAll()
        for core in cores {
            await core.close()
            try? FileManager.default.removeItem(at: core.account.userDataStorage)
        }
        cores.removeAll()
        UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey)
    }

    func testSameStoreUpdatesObservableObjectAndTargetStoreReplacesIt() async throws {
        let source = try await makeAccount(name: "Guest")
        let manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: source.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        let original = try XCTUnwrap(manager.spaces.first)

        let changed = expectation(description: "Observable Space changes")
        original.$content.dropFirst().filter { $0.name == "Renamed" }.prefix(1)
            .sink { _ in changed.fulfill() }.store(in: &subscriptions)
        try await source.editSpace(original.spaceId, name: "Renamed")
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertTrue(manager.spaces.first === original)
        XCTAssertEqual(original.name, "Renamed")

        let target = try await makeAccount(name: "Target")
        manager.bind(to: target.account)
        try await CoreBackedStore.waitUntil("the target's Spaces") {
            manager.spaces.first?.storeIdentifier == target.store.identifier
        }
        let replacement = try XCTUnwrap(manager.spaces.first)
        XCTAssertEqual(original.spaceId, replacement.spaceId)
        XCTAssertFalse(original === replacement)
        XCTAssertEqual(original.name, "Renamed")
        XCTAssertEqual(replacement.name, "Target")
        XCTAssertEqual(replacement.profileId, "Target-profile")
        try await CoreBackedStore.waitUntil("the target's rules") { manager.allRules.first?.host == "target.example" }
    }

    func testReopenedAccountUsesNewPresentationAndRejectsRetiredActions() async throws {
        let core = try await makeAccount(name: "Guest")
        let manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: core.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        let original = try XCTUnwrap(manager.spaces.first)
        // Rollback can give the same Account instance a new store.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let reopened = LocalStore(account: core.account, storeDirectoryURL: directory,
                                  presentsCompatibilityAlerts: false)
        core.account.localStorage = reopened
        manager.bind(to: core.account)
        try await CoreBackedStore.waitUntil("the reopened store's Spaces") {
            manager.spaces.first?.storeIdentifier == reopened.identifier
        }
        let replacement = try XCTUnwrap(manager.spaces.first)
        XCTAssertFalse(original === replacement)
        XCTAssertNotEqual(original.storeIdentifier, replacement.storeIdentifier)
        XCTAssertEqual(replacement.name, "Guest")
        XCTAssertFalse(manager.acceptsStoreAction(from: original.storeIdentifier))
        XCTAssertTrue(manager.acceptsStoreAction(from: replacement.storeIdentifier))
        try? await reopened.closeForAccountDirectoryRemoval()
    }

    func testOldActionsCannotModifySameIDInReplacementStore() async throws {
        let source = try await makeAccount(name: "Guest")
        let target = try await makeAccount(name: "Target")
        let manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: source.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)
        let oldSpace = try XCTUnwrap(manager.spaces.first)
        manager.bind(to: target.account)
        try await CoreBackedStore.waitUntil("the target's Spaces") {
            manager.spaces.first?.storeIdentifier == target.store.identifier
        }
        XCTAssertFalse(manager.acceptsStoreAction(from: oldSpace.storeIdentifier))
        manager.renameSpace(spaceId: oldSpace.spaceId, to: "Stale write",
                            expectedStoreIdentifier: oldSpace.storeIdentifier)
        do {
            try await manager.applyRuleEdits(upserts: [], deletedIds: ["rule"],
                                             expectedStoreIdentifier: oldSpace.storeIdentifier)
            XCTFail("Expected the retired store action to be rejected.")
        } catch {
            XCTAssertEqual(error as? LocalStoreWriteError, .storeUnavailable)
        }
        XCTAssertEqual(target.core.readModel?.spaces?.spaces.first?.name, "Target")
        XCTAssertEqual(target.ruleHosts.first, "target.example")

        manager.renameSpace(spaceId: oldSpace.spaceId, to: "Current write",
                            expectedStoreIdentifier: target.store.identifier)
        try await target.waitUntil("the current write") { model in
            model.spaces?.spaces.first?.name == "Current write"
        }
    }

    /// A change of the source store that its mount delivers after the
    /// manager moved to another account never reaches the new presentation.
    func testALateSourceChangeCannotReplaceNewAccountPresentation() async throws {
        let source = try await makeAccount(name: "Guest")
        let target = try await makeAccount(name: "Target")
        let manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: source.account)
        try await CoreBackedStore.waitUntilShown([LocalStore.defaultSpaceId], by: manager)

        manager.bind(to: target.account)
        try await source.editSpace(LocalStore.defaultSpaceId, name: "Late old value")
        try await CoreBackedStore.waitUntil("the target's Spaces") {
            manager.spaces.first?.storeIdentifier == target.store.identifier
        }
        await Task.yield()
        XCTAssertEqual(manager.spaces.map(\.name), ["Target"])
        XCTAssertTrue(manager.spaces.allSatisfy { $0.storeIdentifier == target.store.identifier })
    }

    /// A mounted account store whose default Space is named `name` and owned
    /// by the Profile `<name>-profile`, with one rule for `<name>.example`.
    private func makeAccount(name: String) async throws -> CoreBackedStore {
        let core = try await CoreBackedStore.make(profiles: [("\(name)-profile", name)])
        cores.append(core)
        try await core.editSpace(LocalStore.defaultSpaceId, name: name, colorHex: "#123456", iconName: "circle")
        try await core.addRule(host: "\(name.lowercased()).example")
        return core
    }
}
