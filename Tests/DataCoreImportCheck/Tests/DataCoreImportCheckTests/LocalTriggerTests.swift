// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import SwiftData
import XCTest

@testable import DataCoreImportCheck

/// The DEBUG local trigger (docs/data-core-import-check.md, "Local testing"):
/// which launch arguments ask for a run, and a run that ignores the remote
/// switch and the memory, writes its event to a file and keeps every guard of
/// the user's data. The stores are synthetic, as in `ImportCheckTests`.
final class LocalTriggerTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    private let workRoot = URL(fileURLWithPath: "/tmp/caches/data-core-import-check", isDirectory: true)

    // MARK: The decision

    func testOnlyTheArgumentAsksForARun() {
        typealias T = DataCoreImportCheckLocalTrigger
        let local = T.Request(output: workRoot.appendingPathComponent("local-event.json"))
        XCTAssertEqual(T.request(argumentDomain: ["PhiDataCoreImportCheckNow": "YES"], workRoot: workRoot), local)
        XCTAssertEqual(T.request(argumentDomain: ["PhiDataCoreImportCheckNow": NSNumber(value: true)],
                                 workRoot: workRoot), local)
        XCTAssertNil(T.request(argumentDomain: [:], workRoot: workRoot))
        XCTAssertNil(T.request(argumentDomain: ["PhiDataCoreImportCheckNow": "NO"], workRoot: workRoot))
        XCTAssertNil(T.request(argumentDomain: ["PhiDataCoreImportCheckOutput": "/tmp/x.json"], workRoot: workRoot),
                     "an output path alone asks for nothing")
        XCTAssertEqual(T.request(argumentDomain: ["PhiDataCoreImportCheckNow": "YES",
                                                  "PhiDataCoreImportCheckOutput": "/tmp/run/event.json"],
                                 workRoot: workRoot),
                       T.Request(output: URL(fileURLWithPath: "/tmp/run/event.json")))
        XCTAssertEqual(T.request(argumentDomain: ["PhiDataCoreImportCheckNow": "YES",
                                                  "PhiDataCoreImportCheckOutput": "~/event.json"],
                                 workRoot: workRoot)?.output.path,
                       (NSHomeDirectory() as NSString).appendingPathComponent("event.json"))
    }

    // MARK: A local run

    private struct Device {
        let root: URL
        let dataRoot: URL
        let workRoot: URL
        let accountID: String
        let directory: URL
        let defaults: UserDefaults
        let suite: String
    }

    private func device() throws -> Device {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-import-check-local-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let dataRoot = root.appendingPathComponent("Application Support/Phi", isDirectory: true)
        let accountID = "auth0|synthetic-account-5678"
        let directory = dataRoot.appendingPathComponent("users/\(accountID)", isDirectory: true)
        let localDB = directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: localDB, withIntermediateDirectories: true)
        let suite = "data-core-import-check-local-\(UUID().uuidString)"
        suites.append(suite)
        // A minimal legacy store: the default Profile, Space and settings row.
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: localDB.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1")
        profile.createdDate = Date(timeIntervalSinceReferenceDate: 780_000_001)
        context.insert(profile)
        context.insert(SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space", colorHex: "#808080",
                                  iconName: "default", sortOrder: 0,
                                  createdDate: Date(timeIntervalSinceReferenceDate: 780_000_002),
                                  updatedDate: Date(timeIntervalSinceReferenceDate: 780_000_003)))
        context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "space"))
        try context.save()
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":15,\"backups\":[]}".utf8)
            .write(to: localDB.appendingPathComponent("LocalStoreCompatibility.json"))
        return Device(root: root, dataRoot: dataRoot,
                      workRoot: root.appendingPathComponent("Caches/data-core-import-check", isDirectory: true),
                      accountID: accountID, directory: directory, defaults: UserDefaults(suiteName: suite)!,
                      suite: suite)
    }

    private func tree(_ directory: URL) -> [String: String] {
        var out: [String: String] = [:]
        for entry in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
            let url = directory.appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            out[entry] = isDirectory.boolValue ? "directory"
                : (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        }
        return out
    }

    /// The live environment's shape with the remote switch off and the
    /// capture failing the test: only the trigger may change both.
    private func localCheck(_ device: Device, output: URL, notes: NSMutableArray, guestPending: Bool = false,
                            free: Int64 = 1 << 40) -> DataCoreImportCheck {
        var driver = DataCoreImportCheckDriver.Configuration()
        driver.copyRetryDelays = [0]
        let base = DataCoreImportCheck.Environment(
            defaults: device.defaults,
            capture: { _, _ in XCTFail("a local run never sends to PostHog") },
            isRemotelyEnabled: { false },
            guestMigrationPending: { guestPending },
            availableCapacity: { _ in free },
            devicePersistentDomain: { [suite = device.suite] in UserDefaults().persistentDomain(forName: suite) },
            backend: "staging", appBuild: "1.2.3 (456)", workRoot: device.workRoot,
            note: { notes.add($0) }, driver: driver)
        return DataCoreImportCheck(environment: DataCoreImportCheckLocalTrigger.environment(
            base, request: .init(output: output)))
    }

    private func event(at url: URL) throws -> (String, [String: Any]) {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["event", "properties"])
        return (try XCTUnwrap(object["event"] as? String), try XCTUnwrap(object["properties"] as? [String: Any]))
    }

    func testALocalRunWritesTheEventIgnoresTheSwitchAndTheMemoryAndKeepsTheGuards() throws {
        let device = try device()
        let before = tree(device.dataRoot)
        let output = device.root.appendingPathComponent("out/event.json")
        let notes = NSMutableArray()
        let check = localCheck(device, output: output, notes: notes)
        for run in 1...2 {
            try? FileManager.default.removeItem(at: output)
            XCTAssertEqual(check.perform(accountID: device.accountID, accountDirectory: device.directory,
                                         dataRoot: device.dataRoot, isCancelled: { false }),
                           .reported(outcome: "would_import"), "run \(run) is not taken for done")
            let (name, properties) = try event(at: output)
            XCTAssertEqual(name, "data_core_import_check_finished")
            var stable = properties
            XCTAssertNotNil(stable.removeValue(forKey: "duration_seconds") as? Double)
            let info = try CoreClient.info()
            XCTAssertEqual(stable.removeValue(forKey: "core_abi") as? String, "\(info.abiMajor).\(info.abiMinor)")
            XCTAssertEqual(stable as NSDictionary, [
                "outcome": "would_import", "check_version": 2, "core_revision": "a64c90f90df6",
                "store_size_bucket": "lt_1mb", "copy_attempts": 1, "store_format": 15,
                "rows_profile": 1, "rows_space": 1, "rows_data_settings": 1,
                "rows_tab_archive": 0, "rows_tab_archive_preference": 0, "rows_tab_archive_activity": 0,
                "other_sync_entries": 0, "has_sync_state": false, "settings_proven": false,
                "device_seal_source": "simulated_trusted",
                "refusal_details": [String](), "refusal_details_truncated": false,
                "dispositions": [String](), "dispositions_truncated": false,
                "shown_differences": [String](), "shown_difference_total": 0,
            ] as NSDictionary)
        }
        XCTAssertNil(device.defaults.object(forKey: DataCoreImportCheck.defaultsKey), "no memory is recorded")
        XCTAssertEqual(tree(device.dataRoot), before, "the data root is byte for byte as it was")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: device.workRoot.path)) ?? [], [],
                       "the run's directory is gone")
        let logged = notes.compactMap { $0 as? String }.filter { $0.contains("local run finished") }
        XCTAssertEqual(logged.count, 2)
        XCTAssertTrue(logged.allSatisfy { $0.contains("\"outcome\" : \"would_import\"") }, "\(logged)")
        XCTAssertFalse(notes.compactMap { $0 as? String }.contains { $0.contains("synthetic-account") },
                       "the log never names the account")
    }

    /// Without an output argument the event goes to the check's Caches
    /// directory, where the next launch's cleanup keeps it and removes run
    /// directories only.
    func testTheDefaultFileIsInTheWorkRootAndSurvivesTheStaleCleanup() throws {
        let device = try device()
        let request = try XCTUnwrap(DataCoreImportCheckLocalTrigger.request(
            argumentDomain: ["PhiDataCoreImportCheckNow": "YES"], workRoot: device.workRoot))
        let notes = NSMutableArray()
        XCTAssertEqual(localCheck(device, output: request.output, notes: notes)
            .perform(accountID: device.accountID, accountDirectory: device.directory, dataRoot: device.dataRoot,
                     isCancelled: { false }), .reported(outcome: "would_import"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: device.workRoot.path), ["local-event.json"])
        let stale = device.workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        DataCoreImportCheck.removeStaleWork(in: device.workRoot)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: device.workRoot.path), ["local-event.json"])
        XCTAssertEqual(try event(at: request.output).0, "data_core_import_check_finished")
    }

    /// The trigger lifts only the remote switch and the memory: the guest
    /// migration and the free-space guard still hold.
    func testALocalRunStillObeysTheGuards() throws {
        let device = try device()
        let before = tree(device.dataRoot)
        let output = device.root.appendingPathComponent("event.json")
        let notes = NSMutableArray()
        XCTAssertEqual(localCheck(device, output: output, notes: notes, guestPending: true)
            .perform(accountID: device.accountID, accountDirectory: device.directory, dataRoot: device.dataRoot,
                     isCancelled: { false }), .silent("guest_migration_pending"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(localCheck(device, output: output, notes: notes, free: 0)
            .perform(accountID: device.accountID, accountDirectory: device.directory, dataRoot: device.dataRoot,
                     isCancelled: { false }), .reported(outcome: "skipped"))
        XCTAssertEqual(try event(at: output).1["skip_reason"] as? String, "low_disk_space")
        XCTAssertEqual(tree(device.dataRoot), before)
        XCTAssertNil(device.defaults.object(forKey: DataCoreImportCheck.defaultsKey))
    }
}
