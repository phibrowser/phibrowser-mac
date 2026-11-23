// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import XCTest
@testable import Phi

@MainActor
final class LaunchDataDirectoryTests: XCTestCase {
    private func resolve(_ arguments: [String] = [], environment: [String: String] = [:],
                         launch: String = "launch-one") -> String? {
        FileSystemUtils.resolveLaunchUserDataDirectory(
            arguments: ["Phi"] + arguments, environment: environment,
            temporaryDirectory: "/tmp", launchIdentifier: launch)
    }

    func testOrdinaryLaunchKeepsExistingStorageLocation() {
        XCTAssertNil(resolve())
        XCTAssertNil(resolve(environment: ["XCTestConfigurationFilePath": ""]))
    }

    func testExplicitProfileUsesSameDirectoryAcrossRestarts() {
        let arguments = ["--user-data-dir=/tmp/Phi isolated profile"]
        XCTAssertEqual(resolve(arguments, launch: "one"), "/tmp/Phi isolated profile")
        XCTAssertEqual(resolve(arguments, launch: "two"), resolve(arguments, launch: "one"))
    }

    func testSeparatedSwitchAndLastOverrideWin() {
        XCTAssertEqual(resolve(["--user-data-dir", "/tmp/first", "--user-data-dir=/tmp/second"]),
                       "/tmp/second")
        XCTAssertEqual(resolve(["--user-data-dir=/tmp/first", "--user-data-dir", "/tmp/second"]),
                       "/tmp/second")
    }

    func testArgumentsAfterTerminatorDoNotRedirectStorage() {
        XCTAssertNil(resolve(["--", "--user-data-dir=/tmp/ignored"]))
    }

    func testTestHostsAutomaticallyGetUniqueDirectories() {
        for key in ["XCTestConfigurationFilePath", "XCTestBundlePath"] {
            XCTAssertEqual(resolve(environment: [key: "/tmp/tests"]), "/tmp/PhiTests-launch-one")
            XCTAssertNotEqual(resolve(environment: [key: "/tmp/tests"], launch: "one"),
                              resolve(environment: [key: "/tmp/tests"], launch: "two"))
        }
        XCTAssertEqual(resolve(["-uitest", "1"]), "/tmp/PhiTests-launch-one")
    }

    func testExplicitProfileTakesPrecedenceInTestHosts() {
        XCTAssertEqual(resolve(["--user-data-dir=/tmp/chosen", "-uitest", "1"],
                               environment: ["XCTestBundlePath": "/tmp/tests"]), "/tmp/chosen")
    }

    func testEmptyTestOverrideCannotFallBackToRealData() {
        XCTAssertEqual(resolve(["--user-data-dir="], environment: ["XCTestBundlePath": "/tmp/tests"]),
                       "/tmp/PhiTests-launch-one")
        XCTAssertEqual(resolve(["--user-data-dir", "-uitest", "1"]), "/tmp/PhiTests-launch-one")
    }

    func testHostRoutesAccountSnapshotWritesAndColdStartReadsToIsolatedRoot() throws {
        // This assertion runs in the actual app host, after its startup. A
        // pure resolver test alone would miss a launch that never uses it.
        let root = try XCTUnwrap(FileSystemUtils.launchUserDataDirectory)
        let canonicalRoot = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask)[0]
            .appendingPathComponent(FileSystemUtils.bundleId).standardizedFileURL.path
        XCTAssertNotEqual(URL(fileURLWithPath: root).standardizedFileURL.path, canonicalRoot)
        guard root != canonicalRoot else { return }
        XCTAssertEqual(FileSystemUtils.applicationSupportDirctory(), root)

        let account = Account(userID: "launch-isolation-\(UUID().uuidString)")
        let expectedDirectory = URL(fileURLWithPath: root)
            .appendingPathComponent("Phi/users/\(account.userID)")
        XCTAssertEqual(account.userDataStorage.standardizedFileURL, expectedDirectory.standardizedFileURL)
        defer { try? FileManager.default.removeItem(at: account.userDataStorage) }

        let snapshot: [[String: Any]] = [[
            "activeSpaceId": "first", "isLandingEntry": true,
            "windowMap": ["101": "first", "102": "second"]
        ]]
        XCTAssertTrue(account.userDefaults.set(snapshot, forKey: .slotsRestoreSnapshot))
        let restored = try XCTUnwrap(AccountUserDefaults.storedObject(
            forKey: .slotsRestoreSnapshot, ofAccountWithUserID: account.userID) as? [[String: Any]])
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?["windowMap"] as? [String: String],
                       ["101": "first", "102": "second"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: AccountUserDefaults.storeURL(for: account).path))
    }

    /// The Spaces come back from the core's store of a reopened account
    /// (step T: seeded through the core, which gives each Space its ID) and
    /// the window mapping from the account's defaults.
    func testReopenedAccountRestoresTwoSpacesIntoOneWindowSlot() async throws {
        _ = try XCTUnwrap(FileSystemUtils.launchUserDataDirectory)
        let core = try await CoreBackedStore.make()
        let account = core.account
        let ids = try await core.seedSpaces(["first", "second"], colorHex: "#123456", iconName: "circle")
        let first = try XCTUnwrap(ids["first"]), second = try XCTUnwrap(ids["second"])
        XCTAssertTrue(account.userDefaults.set([[
            "activeSpaceId": first, "isLandingEntry": true,
            "windowMap": ["101": first, "102": second]
        ]], forKey: .slotsRestoreSnapshot))
        XCTAssertTrue(FileManager.default.fileExists(atPath: core.core.accountDirectory.path))
        await core.core.close().value

        // Use new Account/AccountUserDefaults instances so both the Space
        // list and the window mapping must come back from disk.
        let reopened = Account(userID: account.userID)
        reopened.localStorage = core.store
        let previousBoundAccount = UserDefaults.standard.object(forKey: SpaceManager.lastBoundAccountUserIDKey)
        defer { UserDefaults.standard.set(previousBoundAccount, forKey: SpaceManager.lastBoundAccountUserIDKey) }
        let manager = SpaceManager(observeAccountChanges: false)
        manager.bind(to: reopened)
        try await CoreBackedStore.waitUntilShown([first, second], by: manager)
        let claimedFirst = try XCTUnwrap(manager.claimRestoredWindow(
            forRestoredFromWindowId: 101, profileId: "Default", arrivingWindowId: 201))
        let claimedSecond = try XCTUnwrap(manager.claimRestoredWindow(
            forRestoredFromWindowId: 102, profileId: "Default", arrivingWindowId: 202))
        XCTAssertTrue(claimedFirst.slot === claimedSecond.slot,
                      "Restored backing windows must share one visible window slot")
        XCTAssertEqual(claimedFirst.spaceId, first)
        XCTAssertEqual(claimedSecond.spaceId, second)
        XCTAssertEqual(manager.slots.count, 1)
        manager.markTerminating()
        manager.discardSpacePrewarm()
        await core.close()
        try? FileManager.default.removeItem(at: account.userDataStorage)
    }
}
