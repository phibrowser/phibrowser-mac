// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import XCTest
@testable import DataCoreAdapter

/// The one list of the records that the app goes on with by itself
/// (`DataCoreResumableWork`): each is found, a backup waits for it or an
/// import leaves it out, and the app's sources write no record that nobody
/// decided about.
final class ResumableWorkTests: XCTestCase {
    private let files = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try files.removeItem(at: root) }

    /// Every record that holds work of this kind, in a data folder.
    private func examples(_ work: DataCoreResumableWork) -> [(path: String, contents: String)] {
        switch work {
        case .accountRemoval: [("users/a.core-removal.json", "{}"), ("users/gone.core-removal.json", "{}")]
        case .syncCleanup: [("users/a/core/sync-cleanup.json", "{\"receipts\":[],\"pending\":3}")]
        case .pairingReplace: [("users/a/core/pairing-replace.json", "{}")]
        case .profileDeletions: [("users/a/core/profile-deletions.json", "torn")]
        case .guestTransfer:
            [("guestTransfer/pending.json",
              "{\"format\":1,\"transfer\":\"0B0C0000-0000-4000-8000-000000000000\",\"accountID\":\"a\",\"phase\":\"owed\"}"),
             ("guestTransfer/pending.json",
              "{\"format\":1,\"transfer\":\"0B0C0000-0000-4000-8000-000000000000\",\"accountID\":\"a\",\"phase\":\"sent\"}"),
             ("guestTransfer/pending.json", "torn")]
        case .guestRemoval:
            // Its deletion had begun: the store's data file is gone.
            [("users/.default-user.guest-transfer-0b0c.pending-delete/core/store/control.sqlite", "guest")]
        case .feedbackReports: [("users/a/feedbackOutbox/job/manifest.json", "{}")]
        case .chatArchives: [("users/a/chat-profile-archive/pending.json", "[]")]
        case .guestMigration:
            [("guestDataMigration/pending.json", "{}"),
             ("users/.default-user.guest-migration-0b0c.pending-delete/localDB/LocalStore.sqlite", "guest"),
             // Nothing but the staged directory, as after a torn journal.
             ("users/.Default-User.Guest-Migration-0b0c.PENDING-DELETE/localDB/LocalStore.sqlite", "guest")]
        case .restoredProfiles: [("phi-restored-profiles.json", "{\"profiles\":[]}")]
        case .legacyImport: [("users/a/core/migration/marker.json", "{}")]
        }
    }

    /// What ends in time is waited for. What can stand for good (a delivery
    /// that fails, an earlier version's move of a guest into an account that
    /// is not used any more) must not keep the user from a backup. A guest's
    /// transfer ends with the account's next mount or with Guest Mode.
    private func handling(_ work: DataCoreResumableWork) -> DataCoreResumableWork.Handling {
        switch work {
        case .accountRemoval, .syncCleanup, .pairingReplace, .profileDeletions, .guestTransfer: .refused
        case .feedbackReports, .chatArchives, .guestMigration, .guestRemoval, .restoredProfiles: .leftOut
        case .legacyImport: .leftOutOfLegacy
        }
    }

    private func write(_ text: String, _ path: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// An unpacked archive that holds nothing but an account's data and
    /// `record`.
    private func archive(core: Bool, with record: (path: String, contents: String)?) throws -> URL {
        let archive = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = archive.appendingPathComponent("Phi", isDirectory: true)
        try write("legacy", "users/a/localDB/LocalStore.sqlite", in: folder)
        try write("guest", "users/default-user/localDB/LocalStore.sqlite", in: folder)
        if core {
            try write("{}", "users/a/core/claim.json", in: folder)
            try DataCoreBackupManifest(appVersion: "1", appBuild: "1", createdAt: Date(timeIntervalSince1970: 0),
                                       bundleIdentifier: "test", coreVersion: "0", dataSchema: 1, profiles: [])
                .write(to: archive)
        }
        if let record { try write(record.contents, record.path, in: folder) }
        return archive
    }

    func testEveryKindOfWorkIsFoundAndAnswered() throws {
        for work in DataCoreResumableWork.allCases {
            XCTAssertEqual(work.handling, handling(work), "\(work)")
            for example in examples(work) {
                for core in [true, false] {
                    let archive = try archive(core: core, with: example)
                    let folder = archive.appendingPathComponent("Phi", isDirectory: true)
                    let note = "\(work) \(example.path) core: \(core)"
                    XCTAssertFalse(work.records(in: folder).isEmpty, note)
                    func inspect() throws -> DataCoreBackupArchive {
                        try DataCoreBackupArchive.inspect(archive, dataSchema: 1, bundleIdentifier: "test")
                    }
                    guard work.handling != .refused else {
                        // The two sides agree: a backup waits, an import refuses.
                        XCTAssertEqual(DataCoreFolderRest.recorded(dataRoot: folder), .unfinished, note)
                        XCTAssertThrowsError(try inspect(), note) {
                            XCTAssertEqual($0 as? DataCoreBackupArchive.Refusal, .damaged, note)
                        }
                        continue
                    }
                    XCTAssertNil(DataCoreFolderRest.recorded(dataRoot: folder), note)
                    try inspect().removeResumableWork(from: folder)
                    let kept = core && work.handling == .leftOutOfLegacy
                    XCTAssertEqual(work.records(in: folder).isEmpty, !kept, note)
                    XCTAssertEqual(files.fileExists(atPath: folder.appendingPathComponent(example.path).path), kept, note)
                    for path in ["users/a/localDB/LocalStore.sqlite", "users/default-user/localDB/LocalStore.sqlite"] {
                        XCTAssertTrue(files.fileExists(atPath: folder.appendingPathComponent(path).path), note)
                    }
                }
            }
        }
        // Nothing is found where nothing is.
        let folder = try archive(core: true, with: nil).appendingPathComponent("Phi", isDirectory: true)
        for work in DataCoreResumableWork.allCases where work != .legacyImport {
            XCTAssertEqual(work.records(in: folder), [], "\(work)")
        }
    }

    // MARK: The sources

    /// What a source file names in the data folder, or as a JSON or property
    /// list file anywhere.
    private enum Record {
        /// Nothing goes on with it by itself, or not in the data folder.
        case no(String)
        case work(DataCoreResumableWork)
    }

    /// Every Swift file of the app that names the data folder or an account's
    /// directory, or such a file, with the names. **A new row or name here is
    /// a decision**: if a launch, a mount or a sign-in goes on with the record
    /// without asking, it is a case of `DataCoreResumableWork`.
    private static let sources: [String: (names: Set<String>, records: [Record])] = [
        "AccountController/Account.swift": (["users"], [.no("the directories of the accounts")]),
        "AccountController/AccountUserDefaults.swift": (["account_defaults.plist", "defaults"], [.no("preferences")]),
        "Application/AppControlle+LaunchInfo.swift": (["launch_info.json"], [.no("facts of the last launch")]),
        "Application/AppController+Debug.swift": ([], [.no("shows the directory")]),
        "Application/AppController+Menu.swift":
            (["PhiLogExport-\\(UUID().uuidString)", "PhiLogs", "SentinelLogs"], [.no("logs")]),
        "Application/AppController+UserDataBackup.swift":
            ([".\\(destinationZIP.lastPathComponent).\\(UUID().uuidString).tmp", "Phi-data.zip",
              "PhiAIDataZip-\\(UUID().uuidString)", "PhiDataExport-\\(UUID().uuidString)", "localDB", "users"],
             [.no("the backup itself")]),
        "Application/PhiUserDataFolder.swift": ([], [.no("the backup itself")]),
        "Application/SentinelLanguagePreferenceSync.swift":
            (["app-language-preference-canary.plist", "app-language-preference.plist"], [.no("outside the folder")]),
        "Application/SentinelTelemetryConsentSync.swift":
            (["telemetry-consent-canary.plist", "telemetry-consent-dev.plist", "telemetry-consent.plist"],
             [.no("outside the folder")]),
        "Application/TimeMachine/TimeMachineModels.swift": (["manifest.json"], [.no("outside the folder")]),
        "Application/TimeMachine/TimeMachinePaths.swift":
            (["catalog.json", "pending-sentry-traces.json", "restore-journal.json"], [.no("outside the folder")]),
        "Application/TimeMachine/TimeMachineRestoreCoordinator.swift":
            (["ApplicationSupport", "Contents", "Contents/Info.plist", "Helpers", "Phi", "Preferences",
              "\\(paths.bundleIdentifier).plist", "install-plan.json"], [.no("outside the folder")]),
        "Application/TimeMachine/TimeMachineSnapshotManager.swift":
            (["ApplicationSupport", "Phi", "Preferences", "\\(paths.bundleIdentifier).plist"],
             [.no("outside the folder")]),
        "Application/Uninstall/PhiUninstallCore.swift":
            (["Contents/Info.plist", "\\(channel.browserBundleID).plist", "\\(channel.sentinelBundleID).plist",
              "uninstall-plan.json"], [.no("outside the folder")]),
        "ChromiumBridge/PhiChromiumCoordinator+OmniboxV2.swift": ([], [.no("omnibox learning")]),
        "DataCore/AccountDataCore.swift": ([], [.no("names the records of the files below")]),
        "DataCore/Backup/DataCoreBackup.swift":
            (["chat-profile-archive", "control.sqlite", "feedbackOutbox", "guestDataMigration", "phi-backup.json",
              "users"], [.no("the list itself, and the manifest beside the folder")]),
        "DataCore/Backup/DataCoreRestore.swift": (["phi-restored-profiles.json"], [.work(.restoredProfiles)]),
        "DataCore/DataCoreAccountDeletion.swift": ([".core-removal.json"], [.work(.accountRemoval)]),
        "DataCore/DataCoreChromiumProfiles.swift": ([], [.no("names the record of the native Profiles")]),
        "DataCore/DataCoreDataGuards.swift": ([], [.no("reads the claim")]),
        "DataCore/DataCoreGuestSignIn.swift": (["Media"], [.no("the screenshots that go with a guest's data")]),
        "DataCore/DataCoreGuestTransfer.swift":
            (["guestTransfer", "pending.json"], [.work(.guestTransfer), .work(.guestRemoval)]),
        "DataCore/DataCoreLegacyGuestJournal.swift": (["pending.json"], [.work(.guestMigration)]),
        "DataCore/DataCoreMountOwner.swift":
            (["claim.json", "core"], [.no("who owns the directory; the store's own journals are the core's")]),
        "DataCore/DataCoreProfileDeletion.swift": (["profile-deletions.json"], [.work(.profileDeletions)]),
        "DataCore/DataCoreProfileRecord.swift":
            (["Phi Native Profiles.json"], [.no("which native Profile is which; read when the core asks")]),
        "DataCore/DataCoreReplace.swift": (["pairing-replace.json"], [.work(.pairingReplace)]),
        "DataCore/DataCoreSyncCleanup.swift": (["sync-cleanup.json"], [.work(.syncCleanup)]),
        "DataCore/DataCoreTestIsolation.swift":
            (["phi-hosted-tests-\\(ProcessInfo.processInfo.processIdentifier)-\\(UUID().uuidString)", "users"],
             [.no("tests only")]),
        "DataCore/LegacyExport/DataCoreArchiveCarryOver.swift": ([], [.no("copies archived tabs into the store")]),
        "DataCore/LegacyExport/DataCoreLegacyExport.swift":
            (["LocalStoreCompatibility.json", "bookmarks-cursors.json", "core-device-defaults.plist",
              "device-defaults.plist", "localDB", "marker.json", "pins-cursors.json", "sync", "urlrules-cursors.json",
              "users"], [.no("the legacy data that an import reads, and the seal that a restore distrusts")]),
        "DataCore/LegacyExport/DataCoreMigrationDriver.swift":
            ([".plist", "account-defaults-\\(hex(fileDigest)).plist", "account_defaults.plist", "defaults",
              "device-defaults-\\(hex(fileDigest)).plist", "export", "manifest.bin", "marker.json", "migration",
              "report.json", "sealed"], [.work(.legacyImport)]),
        "LocalStorage/Compatibility/LocalStoreCompatibilityConfiguration.swift":
            (["LocalStoreCompatibility.json"], [.no("a resource of the app")]),
        "LocalStorage/LocalStore.swift": (["LocalStore.sqlite", "localDB"], [.no("the legacy store")]),
        "LocalStorage/OmniboxLearningStore.swift": (["OmniboxLearning-\\(name).json"], [.no("omnibox learning")]),
        "States/BrowserState+Omnibox.swift": ([], [.no("omnibox learning")]),
        "States/MemoryManagement/SiteMemoryService.swift": (["defaults/site_memory.json"], [.no("preferences")]),
        "States/ProfileManager.swift": (["chat-profile-archive", "pending.json"], [.work(.chatArchives)]),
        "States/ScreenshotMediaStore.swift":
            ([".\\(id.uuidString)\\(Self.deletedSuffix)", "Media", "MediaExport", "document.json", "flattened.png",
              "original.png", "thumbnail.png"],
             [.no("screenshots; it ends only its own deletions, which are in the names of its directories")]),
        "UserInterface/AboutWindow/AboutView.swift":
            (["Phi Framework.framework/Versions/Current/Resources/Info.plist"], [.no("outside the folder")]),
        "UserInterface/Feedback/FeedbackOutbox.swift":
            (["FeedbackZip-\\(UUID().uuidString)", "PhiLogs", "collection-manifest.json", "feedbackOutbox", "files",
              "images", "logs", "manifest.json", "prepared", "previous-session-crash.log"], [.work(.feedbackReports)]),
        "UserInterface/Onboarding/AuthManager.swift":
            (["Missing 'Domain' or 'Audience' in Auth0.plist"], [.no("a marker beside the folder")]),
        "UserInterface/Onboarding/Importer/BrowserDataImporter.swift":
            (["Library/Application Support/Arc/StorableSidebar.json", "containers.json"], [.no("other browsers")]),
        "UserInterface/Onboarding/Welcome/HolographicCardMaterials.swift":
            (["seal-\\(ornament.rawValue).plist"], [.no("a resource of the app")]),
        "UserInterface/Preferences/Shortcuts/ShortcutConfiguration.swift": ([".json"], [.no("preferences")]),
        "UserInterface/Preferences/Shortcuts/Shortcuts+Custom.swift": (["CustomShortcuts.json"], [.no("preferences")]),
        "UserInterface/WebContent/AIChatSidebarStateStore.swift":
            (["ai_chat_sidebar_state_v1.json"], [.no("the sidebar's state")]),
        "Utilities/DefaultExtensionManifestWriter.swift":
            (["com.1password.1password.json", "com.apple.passwordmanager.json"], [.no("outside the folder")]),
        "Utilities/FileSystemUtils.swift":
            (["/\\(bundleId).plist", "Library/Application Support", "Phi", "PhiTests-\\(launchIdentifier)",
              "Preferences"], [.no("the folder itself")]),
        "Utilities/Logging/Logging.swift": (["PhiLogs"], [.no("logs")]),
        "Utilities/SharedAuth0Config.swift":
            (["auth0-config-canary.plist", "auth0-config.plist"], [.no("outside the folder")]),
    ]

    func testTheSourcesNameNoRecordThatIsInNoList() throws {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repository.deleteLastPathComponent() }
        let sources = repository.appendingPathComponent("Sources", isDirectory: true).resolvingSymlinksInPath()
        let folder = try NSRegularExpression(pattern:
            #"userDataStorage|phiBrowserDataDirectory\(\)|\bdataRoot\b|accountDirectory|DataCoreAdmission\.directoryName|PhiUserDataFolder\.url"#)
        let file = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*\.(?:json|plist))""#)
        let component = try NSRegularExpression(pattern:
            #"(?:appendingPathComponent\(\s*|static let (?:fileName|directoryName|suffix) = )"((?:[^"\\\n]|\\.)*)""#)
        var found: [String: Set<String>] = [:]
        let all = try XCTUnwrap(files.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in all where url.pathExtension == "swift" {
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(sources.path.count + 1))
            // Of the development line; not compiled here.
            guard !path.contains("ImportCheck") else { continue }
            let text = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
            let whole = NSRange(text.startIndex..., in: text)
            func names(_ expression: NSRegularExpression) -> Set<String> {
                Set(expression.matches(in: text, range: whole).compactMap {
                    Range($0.range(at: 1), in: text).map { String(text[$0]) }
                })
            }
            let inFolder = folder.firstMatch(in: text, range: whole) != nil
            let named = names(file).union(inFolder ? names(component) : [])
            if inFolder || !named.isEmpty { found[path] = named }
        }
        XCTAssertGreaterThan(found.count, 40, "the sources are not where this test looks")
        for path in Set(found.keys).union(Self.sources.keys).sorted() {
            XCTAssertEqual(found[path], Self.sources[path]?.names, """
                \(path): the names in the data folder changed. If a launch, a mount or a sign-in goes on with such a \
                record by itself, add it to DataCoreResumableWork; then list it here.
                """)
        }
        for work in DataCoreResumableWork.allCases {
            XCTAssertTrue(Self.sources.values.contains { $0.records.contains {
                if case .work(work) = $0 { true } else { false }
            } }, "\(work) has no source")
        }
    }
}
