// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import SwiftData
import XCTest
@testable import DataCoreAdapter

/// The system's SQLite, which Core Data uses. The names linked into this
/// binary are those of the core library's own copy, and two copies on one file
/// in one process break each other's locks.
private struct SystemSQLite {
    typealias Row = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                                    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    let open: @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> Int32
    let exec: @convention(c) (OpaquePointer?, UnsafePointer<CChar>, Row?, UnsafeMutableRawPointer?,
                              UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    let close: @convention(c) (OpaquePointer?) -> Int32

    init() throws {
        let library = try XCTUnwrap(dlopen("/usr/lib/libsqlite3.dylib", RTLD_NOW | RTLD_LOCAL))
        func function<T>(_ name: String, as type: T.Type) throws -> T {
            unsafeBitCast(try XCTUnwrap(dlsym(library, name)), to: type)
        }
        open = try function("sqlite3_open", as: type(of: open))
        exec = try function("sqlite3_exec", as: type(of: exec))
        close = try function("sqlite3_close", as: type(of: close))
    }
}

/// A zip as no tool writes it: any name, and links.
private enum CraftedZip {
    struct Entry {
        var name: String
        var contents: String
        var link: Bool
        init(_ name: String, _ contents: String, link: Bool = false) {
            (self.name, self.contents, self.link) = (name, contents, link)
        }
    }

    static func data(_ entries: [Entry]) -> Data {
        var files = Data(), directory = Data()
        for entry in entries {
            let (name, contents) = (Data(entry.name.utf8), Data(entry.contents.utf8))
            // Stored, no date; checksum, both sizes, the name's length.
            let common = le16(0) + le16(0) + le16(0) + le16(0x21) + le32(crc(contents))
                + le32(UInt32(contents.count)) + le32(UInt32(contents.count)) + le16(UInt16(name.count)) + le16(0)
            let mode: UInt32 = entry.link ? 0o120777 : 0o100644
            directory += le32(0x0201_4B50) + le16(0x031E) + le16(20) + common + le16(0) + le16(0) + le16(0)
                + le32(mode << 16) + le32(UInt32(files.count)) + name
            files += le32(0x0403_4B50) + le16(20) + common + name + contents
        }
        return files + directory + le32(0x0605_4B50) + le16(0) + le16(0) + le16(UInt16(entries.count))
            + le16(UInt16(entries.count)) + le32(UInt32(directory.count)) + le32(UInt32(files.count)) + le16(0)
    }

    private static func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
    private static func le32(_ value: UInt32) -> Data { le16(UInt16(value & 0xFFFF)) + le16(UInt16(value >> 16)) }
    private static func crc(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { sum, byte in
            (0..<8).reduce(sum ^ UInt32(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 }
        }
    }
}

/// The backup and the restore of the data folder (docs/phi-data-core.md,
/// "Backup and restore of the data folder"), on synthetic folders.
final class BackupRestoreTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private let files = FileManager.default

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("data-core-backup-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try files.removeItem(at: root) }

    private func write(_ text: String, _ path: String, in folder: URL? = nil) throws {
        let url = (folder ?? root).appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ path: String, in folder: URL? = nil) -> String? {
        (try? Data(contentsOf: (folder ?? root).appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: At rest

    func testAFolderIsAtRestOnlyWithoutUnfinishedWork() throws {
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root), "no folder")
        try write("{}", "users/legacy/localDB/LocalStore.sqlite")
        try write("{}", "users/one/core/claim.json")
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))
        let core = root.appendingPathComponent("users/two/core", isDirectory: true)

        // A cleanup: open while its barrier has no receipt or while it is to
        // be sent again; the record itself stays after a finished one.
        let cleanup = DataCoreCleanupRecord(fileURL: core.appendingPathComponent(DataCoreCleanupRecord.fileName))
        try cleanup.update { $0.barrier = .init(reference: "a", epoch: 3) }
        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)
        try cleanup.update { $0.receipts = ["a"] }
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))
        try cleanup.update { $0.pending = 1 }
        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)
        try cleanup.update { $0.pending = nil }
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))

        // A replace, before and after the core's answer.
        let replace = DataCoreReplaceRecord(fileURL: core.appendingPathComponent(DataCoreReplaceRecord.fileName))
        for replaced in [false, true] {
            try replace.write(.init(operation: UUID(), profiles: ["Default"], replaced: replaced))
            XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)
        }
        try replace.remove()
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))

        // A Profile's deletion; the file stays with no entry.
        let deletions = DataCoreProfileDeletionRecord(
            fileURL: core.appendingPathComponent(DataCoreProfileDeletionRecord.fileName))
        try deletions.put(.init(profile: "Profile 1", operation: UUID(), spaces: []))
        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)
        try deletions.remove("Profile 1")
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))

        // A record that cannot be read proves nothing.
        for name in [DataCoreCleanupRecord.fileName, DataCoreProfileDeletionRecord.fileName] {
            let url = core.appendingPathComponent(name)
            let kept = try Data(contentsOf: url)
            try Data("torn".utf8).write(to: url)
            XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished, name)
            try kept.write(to: url)
        }
        XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: root))

        // An account's removal whose directory is already gone.
        let gone = root.appendingPathComponent("users/gone", isDirectory: true)
        try DataCoreAccountRemovalMarker(accountDirectory: gone).record(reference: "r")
        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: root), .unfinished)
    }

    func testASetupUnderWayIsNotAtRest() {
        func state(_ stage: Phi_Host_V1_SetupStage, busy: Bool = false) -> Phi_Host_V1_SetupState {
            var state = Phi_Host_V1_SetupState()
            state.stage = stage
            state.busy = busy
            return state
        }
        for stage in [Phi_Host_V1_SetupStage.notBegun, .joinRequired, .revoked, .paired] {
            XCTAssertFalse(DataCoreFolderRest.settingUp(state(stage)), "\(stage)")
            XCTAssertTrue(DataCoreFolderRest.settingUp(state(stage, busy: true)), "\(stage)")
        }
        for stage in [Phi_Host_V1_SetupStage.recoveryCode, .confirmRecovery, .keysConfirmed, .joined, .pairingStaged,
                      .awaitingApproval, .startOverPending, .UNRECOGNIZED(99)] {
            XCTAssertTrue(DataCoreFolderRest.settingUp(state(stage)), "\(stage)")
        }
    }

    // MARK: The copy

    /// The shell store stays open in the app: its copy holds the rows that
    /// are still in the write-ahead log.
    func testTheCopyHoldsTheFilesAndTheOpenShellStore() throws {
        let phi = root.appendingPathComponent("Phi", isDirectory: true)
        try write("data", "users/a/core/store/data.sqlite", in: phi)
        try write("wal", "users/a/core/store/data.sqlite-wal", in: phi)
        try write("log", "PhiLogs/today.log", in: phi)
        try files.createSymbolicLink(at: phi.appendingPathComponent("link"),
                                     withDestinationURL: XCTUnwrap(URL(string: "nowhere")))
        try files.createSymbolicLink(at: phi.appendingPathComponent("users/a/logs"),
                                     withDestinationURL: phi.appendingPathComponent("PhiLogs"))
        let shell = phi.appendingPathComponent("users/a/core/\(DataCoreAdmission.legacyShellName)", isDirectory: true)
        try files.createDirectory(at: shell, withIntermediateDirectories: true)
        func container(_ directory: URL) throws -> ModelContainer {
            try ModelContainer(
                for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
                BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
                TabArchiveActivityModel.self, migrationPlan: TabDataModelMigrationPlan.self,
                configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
        }
        let live = try container(shell)
        let context = ModelContext(live)
        for index in 0..<200 {
            context.insert(ProfileModel(guid: "guid-\(index)", profileId: "Profile \(index)", displayName: "P"))
        }
        try context.save()
        XCTAssertGreaterThan((try files.attributesOfItem(
            atPath: shell.appendingPathComponent("LocalStore.sqlite-wal").path)[.size] as? Int) ?? 0, 0)

        let copy = root.appendingPathComponent("Copy", isDirectory: true)
        XCTAssertEqual(try DataCoreFolderCopy.copy(from: phi, to: copy), 2)
        XCTAssertEqual(text("users/a/core/store/data.sqlite", in: copy), "data")
        XCTAssertEqual(text("users/a/core/store/data.sqlite-wal", in: copy), "wal")
        XCTAssertEqual(text("PhiLogs/today.log", in: copy), "log")
        XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("link").path))
        XCTAssertNil(try? files.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("users/a/logs").path))
        // Core Data made the shell's copy: a copy of its files would bring the
        // running store's index along.
        let index = "users/a/core/\(DataCoreAdmission.legacyShellName)/LocalStore.sqlite-shm"
        XCTAssertTrue(files.fileExists(atPath: phi.appendingPathComponent(index).path))
        XCTAssertFalse(files.fileExists(atPath: copy.appendingPathComponent(index).path))
        XCTAssertTrue(DataCoreBackupArchive.measure(copy).onlyFiles, "a restore takes what a backup made")

        // The running store goes on; the copy does not see it.
        context.insert(ProfileModel(guid: "later", profileId: "Later", displayName: "P"))
        try context.save()
        let copied = try container(copy.appendingPathComponent("users/a/core/\(DataCoreAdmission.legacyShellName)"))
        XCTAssertEqual(try ModelContext(copied).fetchCount(FetchDescriptor<ProfileModel>()), 200)
        XCTAssertEqual(try ModelContext(live).fetchCount(FetchDescriptor<ProfileModel>()), 201)
        XCTAssertThrowsError(try DataCoreFolderCopy.copy(from: phi, to: copy), "never into a folder that exists")
    }

    /// The shell store may be written while it is copied: every copy is one
    /// state of it. A copy of its files one after the other is not, once a
    /// checkpoint falls between them.
    func testTheCopyOfTheShellStoreIsConsistentWhileItIsWritten() throws {
        let sqlite = try SystemSQLite()
        let shell = root.appendingPathComponent(DataCoreAdmission.legacyShellName, isDirectory: true)
        try files.createDirectory(at: shell, withIntermediateDirectories: true)
        func open(_ directory: URL) throws -> OpaquePointer {
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite.open(directory.appendingPathComponent("LocalStore.sqlite").path, &handle), 0)
            return try XCTUnwrap(handle)
        }
        func answer(_ database: OpaquePointer, _ query: String) -> String? {
            var text: String?
            _ = withUnsafeMutablePointer(to: &text) {
                sqlite.exec(database, query, { result, count, values, _ in
                    guard count > 0, let value = values?[0] else { return 0 }
                    result?.assumingMemoryBound(to: String?.self).pointee = String(cString: value)
                    return 0
                }, $0, nil)
            }
            return text
        }
        let rows = 2000
        let live = try open(shell)
        defer { sqlite.close(live) }
        let fill = "WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows - 1)) "
        XCTAssertEqual(sqlite.exec(live, """
            PRAGMA journal_mode=WAL; PRAGMA synchronous=OFF;
            CREATE TABLE a(x INTEGER PRIMARY KEY, g INTEGER, b BLOB);
            CREATE TABLE b(x INTEGER PRIMARY KEY, g INTEGER, b BLOB);
            INSERT INTO a \(fill) SELECT i, 0, randomblob(3000) FROM n;
            INSERT INTO b SELECT x, 0, randomblob(3000) FROM a;
            PRAGMA wal_checkpoint(TRUNCATE);
            """, nil, nil, nil), 0)
        // One transaction gives a row the same number in both tables.
        let ended = DispatchSemaphore(value: 0)
        let running = NSLock()
        var stopped = false
        Thread.detachNewThread {
            var turn = 0
            while !running.withLock({ stopped }) {
                turn += 1
                let set = "SET g = \(turn), b = randomblob(3000) WHERE x % 100 = \(Int.random(in: 0..<100))"
                sqlite.exec(live, "BEGIN; UPDATE a \(set); UPDATE b \(set); COMMIT;", nil, nil, nil)
                if turn % 3 == 0 { sqlite.exec(live, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) }
            }
            ended.signal()
        }
        defer {
            running.withLock { stopped = true }
            ended.wait()
        }
        for turn in 0..<60 {
            let copy = root.appendingPathComponent("copy-\(turn)", isDirectory: true)
            try DataCoreFolderCopy.copy(from: shell, to: copy)
            let copied = try open(copy)
            defer { sqlite.close(copied) }
            let whole = answer(copied, "PRAGMA integrity_check")
            let apart = answer(copied, "SELECT count(*) FROM a JOIN b USING (x) WHERE a.g <> b.g")
            let count = answer(copied, "SELECT count(*) FROM a")
            guard whole == "ok", apart == "0", count == "\(rows)" else {
                return XCTFail("copy \(turn): \(whole ?? "unreadable"), \(apart ?? "?") rows apart, \(count ?? "?") rows")
            }
            try files.removeItem(at: copy)
        }
    }

    // MARK: The archive

    private func manifest(dataSchema: UInt32 = 13, bundle: String = "app.example") -> DataCoreBackupManifest {
        DataCoreBackupManifest(appVersion: "1.2", appBuild: "34", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                               bundleIdentifier: bundle, coreVersion: "0.8.0", dataSchema: dataSchema,
                               profiles: [.init(id: "Default", name: "Person 1", agentOnly: false,
                                                birthNanoseconds: 1_700_000_000_123_456_789)])
    }

    private func inspect(_ directory: URL) throws -> DataCoreBackupArchive {
        try DataCoreBackupArchive.inspect(directory, dataSchema: 13, bundleIdentifier: "app.example")
    }

    private func assertRefused(_ directory: URL, _ refusal: DataCoreBackupArchive.Refusal, line: UInt = #line) {
        XCTAssertThrowsError(try inspect(directory), line: line) {
            XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, refusal, line: line)
        }
    }

    func testAnArchiveIsJudgedBeforeItIsUsed() throws {
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        try files.createDirectory(at: archive, withIntermediateDirectories: true)
        assertRefused(archive, .noDataFolder)
        // `Phi` as a file, and as a link to a folder.
        try write("x", "Phi", in: archive)
        assertRefused(archive, .noDataFolder)
        let phi = archive.appendingPathComponent("Phi", isDirectory: true)
        try files.removeItem(at: phi)
        try files.createDirectory(at: root.appendingPathComponent("elsewhere/users"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: phi, withDestinationURL: root.appendingPathComponent("elsewhere"))
        assertRefused(archive, .damaged)
        try files.removeItem(at: phi)
        // A folder of that name with something else in it.
        try write("x", "Phi/readme.txt", in: archive)
        assertRefused(archive, .damaged)

        try write("legacy", "Phi/users/a/localDB/LocalStore.sqlite", in: archive)
        XCTAssertEqual(try inspect(archive), .legacy)

        // The core's files without the manifest: a torn archive.
        try write("{}", "Phi/users/b/core/claim.json", in: archive)
        assertRefused(archive, .damaged)

        try manifest().write(to: archive)
        XCTAssertEqual(try inspect(archive), .core(manifest()))
        try manifest(dataSchema: 12).write(to: archive)
        XCTAssertEqual(try inspect(archive), .core(manifest(dataSchema: 12)), "an older schema is migrated by the core")
        try manifest(dataSchema: 14).write(to: archive)
        assertRefused(archive, .newerVersion)
        try manifest(bundle: "app.example.canary").write(to: archive)
        assertRefused(archive, .otherEdition)
        // A later format may say anything else in another way.
        try write("{\"format\": 2}", DataCoreBackupManifest.fileName, in: archive)
        assertRefused(archive, .newerVersion)
        try write("{\"format\": 1}", DataCoreBackupManifest.fileName, in: archive)
        assertRefused(archive, .damaged)
        try write("torn", DataCoreBackupManifest.fileName, in: archive)
        assertRefused(archive, .damaged)

        // One of a store's two files.
        try manifest().write(to: archive)
        try write("data", "Phi/users/b/core/store/data.sqlite", in: archive)
        assertRefused(archive, .damaged)
        try write("control", "Phi/users/b/core/store/control.sqlite", in: archive)
        XCTAssertEqual(try inspect(archive), .core(manifest()))
        try files.removeItem(at: phi.appendingPathComponent("users/b/core/store/data.sqlite"))
        assertRefused(archive, .damaged)
    }

    /// An archive may be crafted: no link, wherever it stands, reaches the
    /// restored folder, and nothing is read through it first.
    func testAnUnpackedTreeWithAnythingButFilesAndDirectoriesIsRefused() throws {
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        try write("{}", "Phi/users/a/core/claim.json", in: archive)
        try write("data", "Phi/users/a/core/store/data.sqlite", in: archive)
        try write("control", "Phi/users/a/core/store/control.sqlite", in: archive)
        try manifest().write(to: archive)
        XCTAssertEqual(try inspect(archive), .core(manifest()))
        try write("secret", "outside/file")
        try write("data", "outside/users/a/core/store/data.sqlite")
        try write("control", "outside/users/a/core/store/control.sqlite")
        let outside = root.appendingPathComponent("outside", isDirectory: true)

        /// Refused with `target` linked in the place of `path`, and taken
        /// again without.
        func assertLinkRefused(_ path: String, to target: URL, line: UInt = #line) throws {
            let place = archive.appendingPathComponent(path)
            let kept = root.appendingPathComponent("kept")
            let existed = files.fileExists(atPath: place.path)
            if existed { try files.moveItem(at: place, to: kept) }
            try files.createSymbolicLink(at: place, withDestinationURL: target)
            assertRefused(archive, .damaged, line: line)
            try files.removeItem(at: place)
            if existed { try files.moveItem(at: kept, to: place) }
            XCTAssertEqual(try inspect(archive), .core(manifest()), line: line)
        }
        try assertLinkRefused("Phi/users/a/note", to: outside.appendingPathComponent("file"))
        try assertLinkRefused("Phi/users", to: outside.appendingPathComponent("users"))
        try assertLinkRefused("Phi/users/a/core/store/extra", to: outside)
        try assertLinkRefused("Phi/users/a/core/store/data.sqlite",
                              to: outside.appendingPathComponent("users/a/core/store/data.sqlite"))
        try assertLinkRefused("Phi/users/a/dangling", to: outside.appendingPathComponent("nothing"))
        try assertLinkRefused("beside", to: outside)
        let copy = root.appendingPathComponent("manifest.json")
        try files.copyItem(at: archive.appendingPathComponent(DataCoreBackupManifest.fileName), to: copy)
        try assertLinkRefused(DataCoreBackupManifest.fileName, to: copy)

        let pipe = archive.appendingPathComponent("Phi/pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        assertRefused(archive, .damaged)
        try files.removeItem(at: pipe)

        // A directory whose contents cannot be seen proves nothing.
        let closed = archive.appendingPathComponent("Phi/users/closed", isDirectory: true)
        try files.createDirectory(at: closed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0])
        assertRefused(archive, .damaged)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.path)
        XCTAssertEqual(try inspect(archive), .core(manifest()))
    }

    private func zip(_ entries: [CraftedZip.Entry], _ name: String = "crafted.zip") throws -> URL {
        let url = root.appendingPathComponent(name)
        try CraftedZip.data(entries).write(to: url)
        return url
    }

    /// Unpacks into a new directory inside a box of its own and answers it.
    private func unpack(_ archive: URL, _ limits: DataCoreBackupUnpacker.Limits = .init()) throws -> URL {
        let staging = root.appendingPathComponent("box-\(UUID().uuidString)/staging", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            XCTAssertEqual(try? files.contentsOfDirectory(atPath: staging.deletingLastPathComponent().path), ["staging"],
                           "nothing beside the staging directory")
        }
        try DataCoreBackupUnpacker.unpack(archive, into: staging, limits: limits)
        return staging
    }

    func testACraftedArchiveIsRefusedAndWritesNothingOutsideItsDirectory() throws {
        let good = CraftedZip.Entry("Phi/users/a/localDB/LocalStore.sqlite", "legacy")
        XCTAssertEqual(try inspect(unpack(zip([good]))), .legacy)

        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        func assertUnpackRefused(_ entries: [CraftedZip.Entry], line: UInt = #line) throws {
            XCTAssertThrowsError(try unpack(zip([good] + entries)), line: line) {
                XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, .damaged, line: line)
            }
        }
        try assertUnpackRefused([.init("../escaped", "x")])
        try assertUnpackRefused([.init("Phi/users/../../../escaped", "x")])
        try assertUnpackRefused([.init("..\\escaped", "x")])
        try assertUnpackRefused([.init(outside.appendingPathComponent("absolute").path, "x")])
        // Names are refused before anything is unpacked.
        for name in ["../escaped", outside.appendingPathComponent("absolute").path] {
            let staging = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            XCTAssertThrowsError(try DataCoreBackupUnpacker.unpack(zip([good, .init(name, "x")]), into: staging))
            XCTAssertEqual(try files.contentsOfDirectory(atPath: staging.path), [], name)
        }
        // A link first, and then a file through it.
        try assertUnpackRefused([.init("Phi/link", outside.path, link: true), .init("Phi/link/through", "x")])
        // The same name twice: `unzip` would ask.
        try assertUnpackRefused([.init(good.name, "other")])
        // Two dots inside a name are a name.
        XCTAssertEqual(try inspect(unpack(zip([good, .init("Phi/users/a/x..y", "x")]))), .legacy)

        // A link alone unpacks, and the result is refused.
        for (name, target) in [("Phi/users/a/note", "/etc/hosts"), ("Phi/users/b", outside.path),
                               ("Phi/users/a/localDB/more", "../../../../..")] {
            let staging = try unpack(zip([good, .init(name, target, link: true)]))
            assertRefused(staging, .damaged)
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("escaped").path))

        try Data("no archive".utf8).write(to: root.appendingPathComponent("torn.zip"))
        XCTAssertThrowsError(try unpack(root.appendingPathComponent("torn.zip"))) {
            XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, .damaged)
        }
        // Only into a directory that holds nothing yet.
        let used = try unpack(zip([good]))
        XCTAssertThrowsError(try DataCoreBackupUnpacker.unpack(zip([good]), into: used)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteFileExists)
        }
    }

    func testUnpackingStopsAtItsLimits() throws {
        let good = CraftedZip.Entry("Phi/users/a", "legacy")
        XCTAssertThrowsError(try unpack(zip([good, .init("Phi/b", "x")]), .init(entries: 1))) {
            XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, .damaged)
        }
        XCTAssertThrowsError(try unpack(zip([good]), .init(freeBytes: .max))) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace)
        }

        // Half a gigabyte of zeros in half a megabyte is stopped on its way.
        let full: UInt64 = 512 << 20
        let source = root.appendingPathComponent("source", isDirectory: true)
        try write("", "Phi/zeros", in: source)
        let zeros = try FileHandle(forWritingTo: source.appendingPathComponent("Phi/zeros"))
        try zeros.truncate(atOffset: full)
        try zeros.close()
        let bomb = root.appendingPathComponent("bomb.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-r", "-q", "-1", bomb.path, "Phi"]
        zip.currentDirectoryURL = source
        try zip.run()
        zip.waitUntilExit()
        let staging = root.appendingPathComponent("bombed", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DataCoreBackupUnpacker.unpack(bomb, into: staging, limits: .init(bytes: 1 << 20))) {
            XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, .damaged)
        }
        XCTAssertLessThan(DataCoreBackupArchive.measure(staging).bytes, Int64(full))
    }

    // MARK: The swap

    private func names() throws -> [String] { try files.contentsOfDirectory(atPath: root.path).sorted() }

    func testTheSwapKeepsTheOldFolderAsTheOneSafetyCopy() throws {
        let current = root.appendingPathComponent("Phi", isDirectory: true)
        let staging = root.appendingPathComponent(DataCoreFolderSwap.importPrefix + "1", isDirectory: true)
        try write("old", "users/a", in: current)
        try write("new", "users/a", in: staging.appendingPathComponent("Phi"))
        try write("older", "Phi Data Before Import 2026-01-01 00.00.00/users/a")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let name = DataCoreFolderSwap.safetyName(date, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(name, "Phi Data Before Import 2027-01-15 08.00.00")
        try DataCoreFolderSwap.replace(current, with: staging.appendingPathComponent("Phi"),
                                       safety: root.appendingPathComponent(name))
        XCTAssertEqual(text("Phi/users/a"), "new")
        XCTAssertEqual(text("\(name)/users/a"), "old")
        XCTAssertEqual(try names(), [staging.lastPathComponent, "Phi", name].sorted())
        XCTAssertEqual(DataCoreFolderSwap.leftovers(in: root).map(\.lastPathComponent), [staging.lastPathComponent],
                       "neither the data nor the safety copy is a leftover")
    }

    func testAFailedSwapLeavesEverythingWhereItWas() throws {
        let current = root.appendingPathComponent("Phi", isDirectory: true)
        let prepared = root.appendingPathComponent("prepared/Phi", isDirectory: true)
        try write("old", "users/a", in: current)
        try write("new", "users/a", in: prepared)
        let earlier = "Phi Data Before Import 2026-01-01 00.00.00"
        try write("older", "\(earlier)/users/a")

        // The safety copy's name is taken: nothing is overwritten.
        XCTAssertThrowsError(try DataCoreFolderSwap.replace(current, with: prepared,
                                                            safety: root.appendingPathComponent(earlier)))
        XCTAssertEqual(text("\(earlier)/users/a"), "older")
        XCTAssertEqual(text("Phi/users/a"), "old")
        XCTAssertEqual(text("prepared/Phi/users/a"), "new")

        // Not even an empty folder of that name.
        let empty = root.appendingPathComponent("Phi Data Before Import empty", isDirectory: true)
        try files.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertThrowsError(try DataCoreFolderSwap.replace(current, with: prepared, safety: empty))
        XCTAssertEqual(text("Phi/users/a"), "old")
        try files.removeItem(at: empty)

        // The exchange itself fails after the first step: the running folder
        // cannot take another name (it is locked).
        try files.setAttributes([.immutable: true], ofItemAtPath: current.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: current.path) }
        XCTAssertThrowsError(try DataCoreFolderSwap.replace(
            current, with: prepared, safety: root.appendingPathComponent("Phi Data Before Import now")))
        XCTAssertEqual(text("Phi/users/a"), "old")
        XCTAssertEqual(text("prepared/Phi/users/a"), "new")
        XCTAssertEqual(text("\(earlier)/users/a"), "older", "the earlier safety copy stays")
        XCTAssertEqual(try names(), ["Phi", earlier, "prepared"].sorted())
    }

    /// A real store of the core, through the whole way: copied after its
    /// close, changed afterwards, and put back. The core opens the older pair
    /// of files at another place's name and has the data of the copy.
    func testACoreStoreGoesBackToTheStateOfTheBackup() async throws {
        let phi = root.appendingPathComponent("Phi", isDirectory: true)
        let store = "users/a/core/store"
        func open() async throws -> AccountSession {
            try await TemporaryStore(in: phi.appendingPathComponent(store, isDirectory: true)).session
        }
        func titles(_ session: AccountSession) async throws -> Set<String> {
            Set(try await session.refresh(.spaces).spaces.spaces.map(\.name))
        }
        let first = try await TemporaryStore(in: phi.appendingPathComponent(store, isDirectory: true))
        try await first.writeFirstRows()
        var session = first.session
        _ = try await session.execute(operation: UUID(), createSpace("Before"))
        var report = try await session.close()
        XCTAssertEqual(report, .clean)

        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        try manifest().write(to: staging)
        try DataCoreFolderCopy.copy(from: phi, to: staging.appendingPathComponent("Phi"))
        XCTAssertEqual(try inspect(staging), .core(manifest()))

        session = try await open()
        _ = try await session.execute(operation: UUID(), createSpace("After"))
        var seen = try await titles(session)
        XCTAssertTrue(seen.isSuperset(of: ["Before", "After"]), "\(seen)")
        report = try await session.close()
        XCTAssertEqual(report, .clean)

        try DataCoreFolderSwap.replace(phi, with: staging.appendingPathComponent("Phi"),
                                       safety: root.appendingPathComponent("Phi Data Before Import now"))
        session = try await open()
        seen = try await titles(session)
        XCTAssertTrue(seen.contains("Before"), "\(seen)")
        XCTAssertFalse(seen.contains("After"), "\(seen)")
        _ = try await session.close()
    }

    // MARK: The native Profiles

    private typealias Profile = DataCoreBackupManifest.Profile
    private typealias Mismatch = DataCoreRestoreProfiles.Mismatch

    private func profile(_ id: String, _ name: String = "", agent: Bool = false, born: Int64? = nil) -> Profile {
        Profile(id: id, name: name, agentOnly: agent, birthNanoseconds: born)
    }

    private let home = DataCoreBackupManifest.Profile(id: "Default", name: "Home", agentOnly: false, birthNanoseconds: 1)

    private func mismatches(_ backup: [Profile], _ native: [Profile]) -> [Mismatch] {
        DataCoreRestoreProfiles.mismatches(backup: [home] + backup, native: [home] + native)
    }

    func testACoreArchiveGoesBackToTheProfilesItWasMadeWith() {
        XCTAssertEqual(mismatches([], []), [])
        XCTAssertEqual(mismatches([profile("Profile 1", "Work", born: 2), profile("Profile 2", "Bot", agent: true, born: 3)],
                                  [profile("Profile 2", "Bot", agent: true, born: 3), profile("Profile 1", "Office", born: 2)]),
                       [], "another name and another order are the same Profiles")
    }

    func testACoreArchiveIsRefusedWithoutOneOfItsProfiles() {
        XCTAssertEqual(mismatches([profile("Profile 1", "Work", born: 2), profile("Profile 12", " ", born: 3)], []),
                       [.deleted(name: "Work"), .deleted(name: "Profile 12")])
    }

    func testAnotherProfileUnderTheIDIsNotTheOneOfTheArchive() {
        XCTAssertEqual(mismatches([profile("Profile 1", "Work", born: 2)], [profile("Profile 1", "Work", born: 9)]),
                       [.deleted(name: "Work"), .created(name: "Work")], "the name proves nothing")
        // Agents' Profiles too: the archive's records can name the old one.
        XCTAssertEqual(mismatches([profile("Profile 1", "Bot", agent: true, born: 2)],
                                  [profile("Profile 1", "Bot", agent: true, born: 9)]),
                       [.deleted(name: "Bot")])
        // A directory that cannot be read is not shown to be the same one.
        XCTAssertEqual(mismatches([profile("Profile 1", "Work")], [profile("Profile 1", "Work")]),
                       [.deleted(name: "Work"), .created(name: "Work")])
    }

    func testAUsersProfileMadeSinceRefusesAndAnAgentsDoesNot() {
        XCTAssertEqual(mismatches([], [profile("Profile 1", "Work", born: 2)]), [.created(name: "Work")])
        XCTAssertEqual(mismatches([], [profile("Profile 1", "Bot", agent: true, born: 2)]), [])
    }

    func testAnAgentsProfileThatIsGoneDoesNotRefuse() {
        XCTAssertEqual(mismatches([profile("Profile 1", "Bot", agent: true, born: 2)], []), [])
    }

    func testAProfileThatChangedItsKindRefuses() {
        XCTAssertEqual(mismatches([profile("Profile 1", "Work", born: 2)], [profile("Profile 1", "Work", agent: true, born: 2)]),
                       [.converted(name: "Work")])
        XCTAssertEqual(mismatches([profile("Profile 1", "Bot", agent: true, born: 2)], [profile("Profile 1", "Work", born: 2)]),
                       [.converted(name: "Work")])
    }

    func testAnotherDefaultIsAnotherInstallationAndSaysNothingElse() {
        let other = Profile(id: "Default", name: "Home", agentOnly: false, birthNanoseconds: 9)
        let work = profile("Profile 1", "Work", born: 2)
        XCTAssertEqual(DataCoreRestoreProfiles.mismatches(backup: [home], native: [other]), [.otherInstallation])
        XCTAssertEqual(DataCoreRestoreProfiles.mismatches(backup: [home, work], native: [other]), [.otherInstallation])
        XCTAssertEqual(DataCoreRestoreProfiles.mismatches(backup: [work], native: [home, work]), [.otherInstallation])
    }

    func testAnArchiveFromBeforeTheCoreIsComparedByNamesOnly() {
        let taken = DataCoreRestoreProfiles.taken(
            expected: [profile("Default"), profile("Profile 1", " work "), profile("Profile 2", "Home"), profile("Profile 7", "Gone")],
            native: [profile("Default", "A", born: 1), profile("Profile 1", "Work", born: 2),
                     profile("Profile 2", "Other", born: 3), profile("Profile 3", "New", born: 4)])
        XCTAssertEqual(taken.map(\.expected.id), ["Profile 2"], "an unknown name, a missing and a new Profile do not count")
        XCTAssertEqual(taken.map(\.native.name), ["Other"])
    }
}

/// What the core does with a store that comes back to other native Profiles:
/// the reasons for the rules of `DataCoreRestoreProfiles.mismatches`.
final class RestoredProfilesTests: ProfileMountTestCase {
    /// Why an archive of another installation is refused: the core's record
    /// of a rename names the physical `Default`, and every later rename is
    /// refused. When this fails, the core takes another `Default`, and the
    /// refusal can be reconsidered.
    func testARenamedDefaultOfAnotherInstallationCannotBeRenamed() async throws {
        let first = try await mountWithFirstRows(try FakeProfiles(names: [("Default", "Person 1")]))
        let before = await first.writer.rename(profile: "Default", to: "Home")
        XCTAssertEqual(before, .renamed(name: "Home"))
        await first.close()

        let other = try FakeProfiles(names: [("Default", "Home")])
        let next = try await ProfileMount(try request(), fake: other,
                                          record: directory.appendingPathComponent("other.json"))
        let after = await next.writer.rename(profile: "Default", to: "Desk")
        XCTAssertNotEqual(after, .renamed(name: "Desk"))
        XCTAssertEqual(other.names["Default"], "Home")
        await next.close()
    }

    /// Why an agents' Profile that is gone does not refuse: it is absent, its
    /// Space is kept, and Profiles can be made and renamed as before.
    func testAnAgentsProfileThatIsGoneIsAbsentAndHoldsNothingUp() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let first = try await mountWithFirstRows(fake)
        try fake.make("Profile 7", "Agent")
        fake.deviceOnlyProfiles = ["Profile 7"]
        let made = await first.writer.add(name: "Work")
        XCTAssertEqual(made, .added(profile: "Profile 1", name: "Work"))
        let created = try await first.createdSpace(of: "Profile 7")
        let space = try XCTUnwrap(created)
        await first.close()

        try fake.remove("Profile 7")
        let next = try await ProfileMount(try request(), fake: fake, record: record)
        // The store follows the native list by itself after the mount.
        var row = try await next.row("Profile 7")
        for _ in 0..<200 where row?.available != false {
            try await Task.sleep(for: .milliseconds(25))
            row = try await next.row("Profile 7")
        }
        let added = await next.writer.add(name: "Play")
        XCTAssertEqual(added, .added(profile: "Profile 2", name: "Play"))
        let renamed = await next.writer.rename(profile: "Profile 1", to: "Desk")
        XCTAssertEqual(renamed, .renamed(name: "Desk"))
        XCTAssertEqual(row?.available, false)
        XCTAssertEqual(row?.deviceOnly, true)
        let kept = try await next.spaceRow(space)
        XCTAssertEqual(kept?.profileAvailable, false)
        await next.close()
    }
}
