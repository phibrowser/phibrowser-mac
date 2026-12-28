// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CoreData
import Darwin
import Foundation
import PhiDataCore

/// The parts of "Back Up Phi User Data" and "Import Phi User Data" that need
/// no app (docs/phi-data-core.md, "Backup and restore of the data folder"):
/// when the data folder is at rest, its consistent copy, and the manifest of
/// an archive. The core's store files are opaque here: they are found by
/// name and copied, never opened.

/// Whether work on the data folder is unfinished, so that a copy would hold
/// it half done and a restore would run it again.
enum DataCoreFolderRest {
    enum Busy: Equatable, Sendable {
        /// The import of an account's legacy data runs, or a browser import.
        case importing
        /// A sync setup, a join or a request to start sync over is under way.
        case settingUp
        /// A removal of this device, a reset, a new setup, a replace of the
        /// local data, a deletion of a Profile or of an account has not
        /// finished.
        case unfinished
    }

    /// What the app's own records in `dataRoot` say, over every account
    /// directory. A record that cannot be read counts as unfinished.
    ///
    /// The mere file is not the proof for two of them: `sync-cleanup.json`
    /// stays after a finished removal (its barrier holds until this device
    /// is set up again) and `profile-deletions.json` stays with no entry.
    static func recorded(dataRoot: URL, fileManager: FileManager = .default) -> Busy? {
        let users = dataRoot.appendingPathComponent("users", isDirectory: true)
        for entry in (try? fileManager.contentsOfDirectory(atPath: users.path)) ?? [] {
            // Beside the account's directory, which may be gone already.
            if entry.hasSuffix(DataCoreAccountRemovalMarker.suffix) { return .unfinished }
            let core = users.appendingPathComponent(entry, isDirectory: true)
                .appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
            guard fileManager.fileExists(atPath: core.path) else { continue }
            let cleanup = DataCoreCleanupRecord(fileURL: core.appendingPathComponent(DataCoreCleanupRecord.fileName))
            guard let contents = try? cleanup.read(), !unfinished(contents) else { return .unfinished }
            let replace = DataCoreReplaceRecord(fileURL: core.appendingPathComponent(DataCoreReplaceRecord.fileName))
            if fileManager.fileExists(atPath: replace.fileURL.path) { return .unfinished }
            let deletions = DataCoreProfileDeletionRecord(
                fileURL: core.appendingPathComponent(DataCoreProfileDeletionRecord.fileName))
            guard let open = try? deletions.read(), open.entries.isEmpty else { return .unfinished }
        }
        return nil
    }

    /// A cleanup is unfinished while the record keeps it to be sent again, or
    /// while its barrier holds without the receipt of the artifact removal,
    /// which the core needs before it can finish.
    static func unfinished(_ cleanup: DataCoreCleanupRecord.Contents) -> Bool {
        if cleanup.pending != nil { return true }
        guard let barrier = cleanup.barrier else { return false }
        return !cleanup.receipts.contains(barrier.reference)
    }

    /// Whether a setup is under way in a mounted store, from the core's
    /// answer. An answer that this app does not know counts as under way.
    static func settingUp(_ state: Phi_Host_V1_SetupState) -> Bool {
        if state.busy { return true }
        switch state.stage {
        case .notBegun, .joinRequired, .revoked, .paired: return false
        default: return true
        }
    }
}

/// The app's copy of the data folder while no mount holds a core store.
enum DataCoreFolderCopy {
    /// Copies the folder `source` to `destination`, which must not exist, as
    /// clones where the volume can. The account's legacy-format shell stays
    /// open in the app, so its database is copied by Core Data, under
    /// SQLite's own locks; everything else is copied file by file. A file
    /// that its writer removed meanwhile is left out.
    static func copy(from source: URL, to destination: URL, fileManager: FileManager = .default) throws {
        try copyDirectory(source, to: destination, fileManager)
    }

    private static func copyDirectory(_ source: URL, to destination: URL, _ files: FileManager) throws {
        try files.createDirectory(at: destination, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        var names = try files.contentsOfDirectory(atPath: source.path)
        if source.lastPathComponent == DataCoreAdmission.legacyShellName, names.contains(shellStore) {
            try copyShellStore(source.appendingPathComponent(shellStore),
                               to: destination.appendingPathComponent(shellStore))
            names.removeAll { $0.hasPrefix(shellStore) }
        }
        for name in names {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            var info = stat()
            guard lstat(from.path, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try copyDirectory(from, to: to, files)
            case S_IFREG, S_IFLNK:
                do {
                    try files.copyItem(at: from, to: to)
                } catch {
                    guard lstat(from.path, &info) != 0 else { throw error }
                    try? files.removeItem(at: to)
                }
            default:
                continue // a socket or a pipe holds nothing to keep
            }
        }
    }

    private static let shellStore = "LocalStore.sqlite"

    private static func copyShellStore(_ source: URL, to destination: URL) throws {
        try NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
            .replacePersistentStore(at: destination, destinationOptions: nil,
                                    withPersistentStoreFrom: source, sourceOptions: nil, type: .sqlite)
    }
}

/// The file at the top of an archive that says what wrote it. Everything in
/// it beside the versions is a property of the device's Profiles that the
/// folder holds as well; it names no account.
struct DataCoreBackupManifest: Codable, Equatable, Sendable {
    static let fileName = "phi-backup.json"
    static let currentFormat = 1

    /// A native Profile of the device at the backup.
    struct Profile: Codable, Equatable, Sendable {
        /// The native ID ("Default", "Profile 1"), by which the stores name it.
        var id: String
        var name: String
        /// It belongs to the device's agents.
        var agentOnly: Bool
        /// When its directory was made, in nanoseconds since 1970: what tells
        /// it from another Profile under the same ID. Unlike the file number
        /// it survives a move of the data to another disk.
        var birthNanoseconds: Int64?
    }

    var format = currentFormat
    var appVersion: String
    var appBuild: String
    var createdAt: Date
    var bundleIdentifier: String
    var coreVersion: String
    var dataSchema: UInt32
    var profiles: [Profile]

    func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

/// What an unpacked archive is, judged before anything of the running data is
/// touched.
enum DataCoreBackupArchive: Equatable {
    /// Written by a version before the core: the data is imported at the
    /// next launch as at a first one.
    case legacy
    case core(DataCoreBackupManifest)

    enum Refusal: Error, Equatable {
        /// No `Phi` folder at the top.
        case noDataFolder
        /// Torn, or not made by a backup of this app.
        case damaged
        /// Written by a version whose format or data schema this one does not
        /// know.
        case newerVersion
        /// Written by another edition of the app (its bundle identifier).
        case otherEdition
    }

    static let folderName = "Phi"

    /// Judges the archive unpacked in `directory`.
    static func inspect(_ directory: URL, dataSchema: UInt32, bundleIdentifier: String,
                        fileManager: FileManager = .default) throws -> DataCoreBackupArchive {
        let folder = directory.appendingPathComponent(folderName, isDirectory: true)
        guard isDirectory(folder) else { throw Refusal.noDataFolder }
        guard isDirectory(folder.appendingPathComponent("users", isDirectory: true)) else { throw Refusal.damaged }
        let manifestURL = directory.appendingPathComponent(DataCoreBackupManifest.fileName)
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            // A backup of a version with the core always has its manifest.
            guard !DataCoreDeviceDefaultsSeal.branchMounted(dataRoot: folder, fileManager: fileManager) else {
                throw Refusal.damaged
            }
            return .legacy
        }
        struct Format: Decodable { let format: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: manifestURL),
              let format = try? decoder.decode(Format.self, from: data).format else { throw Refusal.damaged }
        guard format <= DataCoreBackupManifest.currentFormat else { throw Refusal.newerVersion }
        guard let manifest = try? decoder.decode(DataCoreBackupManifest.self, from: data) else { throw Refusal.damaged }
        guard manifest.bundleIdentifier == bundleIdentifier else { throw Refusal.otherEdition }
        guard manifest.dataSchema <= dataSchema else { throw Refusal.newerVersion }
        guard storesAreWhole(folder, fileManager) else { throw Refusal.damaged }
        return .core(manifest)
    }

    /// A core store is its data file with its control file: one alone is a
    /// torn copy.
    private static func storesAreWhole(_ folder: URL, _ files: FileManager) -> Bool {
        let users = folder.appendingPathComponent("users", isDirectory: true)
        return ((try? files.contentsOfDirectory(atPath: users.path)) ?? []).allSatisfy { entry in
            let store = users.appendingPathComponent(entry)
                .appendingPathComponent(DataCoreAdmission.directoryName)
                .appendingPathComponent(DataCoreAdmission.storeDirectoryName)
            return files.fileExists(atPath: store.appendingPathComponent(DataCoreAdmission.dataFileName).path)
                == files.fileExists(atPath: store.appendingPathComponent("control.sqlite").path)
        }
    }

    /// A real directory; a symbolic link to one is not.
    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
}
