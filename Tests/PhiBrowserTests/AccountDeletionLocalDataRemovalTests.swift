// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class AccountDeletionLocalDataRemovalTests: XCTestCase {
    // MARK: - Deadline race

    func testAwaitWithDeadlineReportsCompletionWhenTheOperationFinishesInTime() async {
        let finished = await AccountDeletionLocalDataRemoval.awaitWithDeadline(seconds: 5) {}

        XCTAssertTrue(finished)
    }

    func testAwaitWithDeadlineGivesUpOnAStalledOperation() async {
        let finished = await AccountDeletionLocalDataRemoval.awaitWithDeadline(seconds: 0.05) {
            // A callback that never arrives and ignores cancellation — the
            // shape of a stalled WebKit storage sweep. A task-group
            // implementation would hang here (the group drains its
            // children on exit), which is exactly what this test pins.
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        }

        XCTAssertFalse(finished)
    }

    // MARK: - Sync device key

    /// A throwaway service, never the default: the default service holds the
    /// developer's real device keys.
    private func makeTestDeviceKeyService() -> String {
        "com.phibrowser.sync.device-key.test.\(UUID().uuidString)"
    }

    func testRemoveSyncDeviceKeyDeletesOnlyTheDeletedAccountsItem() throws {
        let service = makeTestDeviceKeyService()
        let deleted = DeviceKeyStore(service: service, accountId: "auth0|deleted")
        let other = DeviceKeyStore(service: service, accountId: "auth0|other")
        let legacy = DeviceKeyStore(service: service, accountId: nil)
        defer { try? deleted.deleteItem(); try? other.deleteItem(); try? legacy.deleteItem() }
        // Account items first so each mints its own key instead of copying
        // the legacy one; then the legacy item.
        let deletedId = try deleted.deviceKeyId()
        let otherId = try other.deviceKeyId()
        let legacyId = try legacy.deviceKeyId()

        AccountDeletionLocalDataRemoval.removeSyncDeviceKey(auth0Sub: "auth0|deleted") {
            DeviceKeyStore(service: service, accountId: $0)
        }

        XCTAssertEqual(try other.deviceKeyId(), otherId, "Another account's item stays")
        XCTAssertEqual(try legacy.deviceKeyId(), legacyId, "The legacy item is never deleted")
        let reloadedId = try deleted.deviceKeyId()
        XCTAssertNotEqual(reloadedId, deletedId, "The deleted account's item is gone")
        XCTAssertEqual(reloadedId, legacyId, "A fresh enrollment copies the legacy key")
    }

    func testRemoveSyncDeviceKeyWithoutSubjectIsANoOp() throws {
        let service = makeTestDeviceKeyService()
        let legacy = DeviceKeyStore(service: service, accountId: nil)
        defer { try? legacy.deleteItem() }
        let legacyId = try legacy.deviceKeyId()
        var madeStores = 0

        AccountDeletionLocalDataRemoval.removeSyncDeviceKey(auth0Sub: nil) {
            madeStores += 1
            return DeviceKeyStore(service: service, accountId: $0)
        }
        AccountDeletionLocalDataRemoval.removeSyncDeviceKey(auth0Sub: "") {
            madeStores += 1
            return DeviceKeyStore(service: service, accountId: $0)
        }

        XCTAssertEqual(madeStores, 0)
        XCTAssertEqual(try legacy.deviceKeyId(), legacyId)
    }

    func testForgetSyncCursorOnlyMatchesTheDeletedAccount() throws {
        let suite = "AccountDeletionLocalDataRemovalTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PhiChromiumCoordinator.phiSyncCursorOwnerKey
        defaults.set("auth0|deleted", forKey: key)

        AccountDeletionLocalDataRemoval.forgetSyncCursor(auth0Sub: "auth0|other", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: key), "auth0|deleted")

        AccountDeletionLocalDataRemoval.forgetSyncCursor(auth0Sub: "auth0|deleted", defaults: defaults)
        XCTAssertNil(defaults.string(forKey: key))
    }

    // MARK: - Account directory

    private func makeLocations() throws -> (root: URL, locations: AccountDeletionLocalDataRemoval.DataLocations) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountDeletionLocalDataRemovalTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let locations = AccountDeletionLocalDataRemoval.DataLocations(
            phiDataURL: root.appendingPathComponent("Data/Phi", isDirectory: true),
            timeMachineSnapshotsURL: root.appendingPathComponent("TimeMachine/Snapshots", isDirectory: true)
        )
        for file in Self.deletedAccountFiles + Self.keptFiles {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return (root, locations)
    }

    private static let deletedAccountFiles = [
        "Data/Phi/users/auth0|deleted/localDB/store.sqlite",
        "TimeMachine/Snapshots/one/ApplicationSupport/com.phibrowser.test/Phi/users/auth0|deleted/localDB/store.sqlite",
        "TimeMachine/Snapshots/two/ApplicationSupport/com.phibrowser.test/Phi/users/auth0|deleted/localDB/store.sqlite",
    ]

    private static let keptFiles = [
        "Data/Default/Cookies",
        "Data/Local State",
        "Data/Phi/launch_info.json",
        "Data/Phi/users/auth0|deleted-not/localDB/store.sqlite",
        "Data/Phi/users/auth0|other/localDB/store.sqlite",
        "Data/Phi/users/default-account-id/localDB/store.sqlite",
        "TimeMachine/Snapshots/one/ApplicationSupport/com.phibrowser.test/Default/Cookies",
        "TimeMachine/Snapshots/one/ApplicationSupport/com.phibrowser.test/Phi/users/auth0|other/localDB/store.sqlite",
        "TimeMachine/Snapshots/one/manifest.json",
        "TimeMachine/catalog.json",
    ]

    private func files(under root: URL) throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path, isDirectory: &isDirectory)
            return !isDirectory.boolValue
        })
    }

    func testRemovalKeepsEverythingOutsideTheDeletedAccount() throws {
        let (root, locations) = try makeLocations()

        AccountDeletionLocalDataRemoval.moveAccountDataAside(auth0Sub: "auth0|deleted", in: locations)

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: locations.phiDataURL.appendingPathComponent("users/auth0|deleted").path))
        XCTAssertEqual(
            try files(under: locations.pendingRemovalURL).count, Self.deletedAccountFiles.count,
            "The open store's files must survive until the exit")

        AccountDeletionLocalDataRemoval.deleteMovedAsideData(in: locations)

        XCTAssertEqual(try files(under: root), Set(Self.keptFiles))
        XCTAssertFalse(FileManager.default.fileExists(atPath: locations.pendingRemovalURL.path))
    }

    func testMoveAccountDataAsideWithoutSubjectMovesNothing() throws {
        let (root, locations) = try makeLocations()

        AccountDeletionLocalDataRemoval.moveAccountDataAside(auth0Sub: nil, in: locations)
        AccountDeletionLocalDataRemoval.moveAccountDataAside(auth0Sub: "", in: locations)

        XCTAssertEqual(try files(under: root), Set(Self.deletedAccountFiles + Self.keptFiles))
    }

    func testDeleteMovedAsideDataTouchesNothingElse() throws {
        let (root, locations) = try makeLocations()
        let leftover = locations.pendingRemovalURL.appendingPathComponent("leftover/localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: leftover.appendingPathComponent("store.sqlite"))

        AccountDeletionLocalDataRemoval.deleteMovedAsideData(in: locations)

        XCTAssertEqual(try files(under: root), Set(Self.deletedAccountFiles + Self.keptFiles))
    }
}
