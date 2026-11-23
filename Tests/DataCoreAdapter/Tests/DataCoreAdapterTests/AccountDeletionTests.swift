// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The account deletion through the core (ABI 1.50) on real sessions: the
/// two effects answered from an in-memory key storage and a marker in a
/// temporary directory. No test touches the Keychain or a real data folder.
final class AccountDeletionTests: XCTestCase {
    private func device() async throws -> (SyncDevice, Curve25519.KeyAgreement.PrivateKey) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        return (try await SyncDevice(names: [("Default", "Person 1")], key: key), key)
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// The deletion runs to its end: the store is sealed, the account's key
    /// item is gone, the removal of the account's directory is recorded
    /// before the work answers, and after the close the recorded removal
    /// takes the directory and then its own marker.
    func testTheDeletionRemovesTheKeyItemsAndRecordsTheRemovalBeforeItAnswers() async throws {
        let (device, key) = try await device()
        let marker = device.removalMarker
        addTeardownBlock { try? FileManager.default.removeItem(at: marker.fileURL) }
        XCTAssertNotNil(device.keys.activeKey)
        XCTAssertFalse(marker.isRecorded)

        let outcome = try await device.session.deleteAccountData()
        XCTAssertEqual(outcome, .deleted)
        XCTAssertNil(device.keys.activeKey)
        XCTAssertTrue(marker.isRecorded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: device.directory.path),
                      "the directory stays until the mount is closed")
        // No key and no reference in a note.
        let notes = device.notes.all.joined(separator: "\n")
        XCTAssertTrue(notes.contains("[DataCoreAccountDeletion] data removal recorded"))
        XCTAssertFalse(notes.contains(hex(key.rawRepresentation)))
        XCTAssertFalse(notes.contains(hex(key.publicKey.rawRepresentation)))
        let recorded = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: marker.fileURL))
        let reference = try XCTUnwrap(recorded["reference"])
        XCTAssertFalse(reference.isEmpty)
        XCTAssertFalse(notes.contains(reference))
        // The same work again answers the same and asks for nothing new.
        let again = try await device.session.deleteAccountData()
        XCTAssertEqual(again, .deleted)

        await device.close(keepingFiles: true)
        XCTAssertTrue(try marker.finishRemoval())
        XCTAssertFalse(FileManager.default.fileExists(atPath: device.directory.path))
        XCTAssertFalse(marker.isRecorded)
        XCTAssertFalse(try marker.finishRemoval())
    }

    /// A key storage that cannot be read leaves the deletion pending with
    /// nothing recorded; the same work resumes it to its end.
    func testAKeyStorageThatCannotBeReadLeavesTheDeletionPendingAndTheSameWorkResumesIt() async throws {
        let (device, _) = try await device()
        let marker = device.removalMarker
        addTeardownBlock { try? FileManager.default.removeItem(at: marker.fileURL) }
        device.keys.failNextAccountItems = true
        let first = try await device.session.deleteAccountData()
        XCTAssertEqual(first, .pending)
        XCTAssertFalse(marker.isRecorded, "no removal is recorded before the key items are proved absent")
        let second = try await device.session.deleteAccountData()
        XCTAssertEqual(second, .deleted)
        XCTAssertNil(device.keys.activeKey)
        XCTAssertTrue(marker.isRecorded)
        await device.close()
    }

    /// A removal that cannot be recorded is not accepted: the work stays
    /// pending and the directory is not removed; once the record can be
    /// written the same work ends.
    func testARemovalThatCannotBeRecordedIsNotAccepted() async throws {
        let (device, _) = try await device()
        let marker = device.removalMarker
        addTeardownBlock { try? FileManager.default.removeItem(at: marker.fileURL) }
        // A directory stands where the marker's file would be written.
        try FileManager.default.createDirectory(at: marker.fileURL.appendingPathComponent("blocked"),
                                                withIntermediateDirectories: true)
        let first = try await device.session.deleteAccountData()
        XCTAssertEqual(first, .pending)
        XCTAssertNil(device.keys.activeKey, "the key items are removed before the root is asked for")
        XCTAssertTrue(device.notes.all.contains { $0.contains("data removal not recorded") })
        try FileManager.default.removeItem(at: marker.fileURL)
        XCTAssertFalse(marker.isRecorded)
        let second = try await device.session.deleteAccountData()
        XCTAssertEqual(second, .deleted)
        XCTAssertTrue(marker.isRecorded)
        await device.close()
    }

    /// The recorded removal takes the account's directory and nothing beside
    /// it, and nothing is removed without a record.
    func testARecordedRemovalTakesOnlyTheAccountsDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-removal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = root.appendingPathComponent("users/account-a", isDirectory: true)
        let other = root.appendingPathComponent("users/account-b", isDirectory: true)
        for directory in [account, other] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("core"),
                                                    withIntermediateDirectories: true)
            try Data("x".utf8).write(to: directory.appendingPathComponent("core/data.sqlite"))
        }
        let marker = DataCoreAccountRemovalMarker(accountDirectory: account)
        XCTAssertEqual(marker.fileURL.deletingLastPathComponent().path, account.deletingLastPathComponent().path)
        XCTAssertFalse(try marker.finishRemoval())
        XCTAssertTrue(FileManager.default.fileExists(atPath: account.path))

        try marker.record(reference: "r-1")
        XCTAssertTrue(marker.isRecorded)
        XCTAssertTrue(try marker.finishRemoval())
        XCTAssertFalse(FileManager.default.fileExists(atPath: account.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.appendingPathComponent("core/data.sqlite").path))
        XCTAssertFalse(marker.isRecorded)

        // An interruption after the directory went and before the marker did:
        // the next call only clears the marker.
        try marker.record(reference: "r-2")
        XCTAssertTrue(try marker.finishRemoval())
        XCTAssertFalse(marker.isRecorded)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
}
