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

/// Every record in the data folder that a launch, a mount or a sign-in goes on
/// with by itself. One list for both sides: a backup waits for the work that
/// is `refused` (`DataCoreFolderRest`), and an import takes an archive with
/// none of it (`DataCoreBackupArchive`). A new record of such work is a new
/// case here; `ResumableWorkTests` fails while a record of the app's sources
/// is in no list.
enum DataCoreResumableWork: CaseIterable, Sendable {
    /// Ends the deletion of an account by removing its directory.
    case accountRemoval
    /// Removes this device, resets the account's synced data, or clears the
    /// sync setup.
    case syncCleanup
    /// Replaces the local data at a pairing.
    case pairingReplace
    /// Deletes Profiles with their Spaces.
    case profileDeletions
    /// Moves a guest's data into the account of a sign-in from Guest Mode and
    /// deletes the guest's directory.
    case guestTransfer
    /// Sends the feedback reports that were not delivered yet, each with the
    /// files that its manifest names.
    case feedbackReports
    /// Archives the conversations of deleted Profiles in the account.
    case chatArchives
    /// Ends a move of a guest's data into an account by an earlier version:
    /// closes Guest Mode, binds the next sign-in to that account, moves what
    /// was not moved and deletes the guest's directory. It can wait for good
    /// for an account that is not used here any more.
    case guestMigration
    /// Deletes the directory of a guest whose data `guestTransfer` moved. The
    /// next move does it when the app ended meanwhile.
    case guestRemoval
    /// Renames native Profiles after a restore. An import writes its own.
    case restoredProfiles
    /// Goes on with the import of an account's legacy data.
    case legacyImport

    enum Handling: Equatable, Sendable {
        /// A backup waits until it ended, so an archive with it is no backup.
        case refused
        /// A backup can hold it, and an import leaves it out.
        case leftOut
        /// The same, but only in an archive from before the core. In another
        /// one the record belongs to a store in use.
        case leftOutOfLegacy
    }

    var handling: Handling {
        switch self {
        case .accountRemoval, .syncCleanup, .pairingReplace, .profileDeletions, .guestTransfer: .refused
        case .feedbackReports, .chatArchives, .guestMigration, .guestRemoval, .restoredProfiles: .leftOut
        case .legacyImport: .leftOutOfLegacy
        }
    }

    /// The records of this work in `dataRoot` that hold any, over every
    /// account directory. One that cannot be read counts.
    func records(in dataRoot: URL, fileManager: FileManager = .default) -> [URL] {
        let users = dataRoot.appendingPathComponent("users", isDirectory: true)
        let entries = ((try? fileManager.contentsOfDirectory(atPath: users.path)) ?? [])
            .map { users.appendingPathComponent($0, isDirectory: true) }
        func present(_ urls: [URL]) -> [URL] { urls.filter { fileManager.fileExists(atPath: $0.path) } }
        func inCore(_ name: String) -> [URL] {
            present(entries.map {
                $0.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
                    .appendingPathComponent(name)
            })
        }
        /// The directories of guests that wait for their deletion.
        func staged(_ kind: String) -> [URL] {
            entries.filter {
                let name = $0.lastPathComponent.lowercased()
                return name.hasPrefix(".") && name.contains(kind) && name.hasSuffix(".pending-delete")
            }
        }
        switch self {
        case .accountRemoval:
            // Beside the account's directory, which may be gone already; and
            // looked up as a mount does it, because the volume may take
            // another spelling of the name for the same file.
            return entries.filter { $0.lastPathComponent.hasSuffix(DataCoreAccountRemovalMarker.suffix) }
                + entries.filter { DataCoreAccountRemovalMarker(accountDirectory: $0).isRecorded }
        case .syncCleanup:
            // The mere file is no proof: it stays after a finished removal
            // (its barrier holds until this device is set up again).
            return inCore(DataCoreCleanupRecord.fileName).filter {
                (try? DataCoreCleanupRecord(fileURL: $0).read()).map(DataCoreFolderRest.unfinished) ?? true
            }
        case .pairingReplace:
            return inCore(DataCoreReplaceRecord.fileName)
        case .profileDeletions:
            // The file stays with no entry.
            return inCore(DataCoreProfileDeletionRecord.fileName).filter {
                (try? DataCoreProfileDeletionRecord(fileURL: $0).read())?.entries.isEmpty != true
            }
        case .feedbackReports: // `FeedbackOutbox`
            return present(entries.map { $0.appendingPathComponent("feedbackOutbox", isDirectory: true) })
        case .chatArchives: // `ProfileManager.chatArchiveJournal`
            return present(entries.map { $0.appendingPathComponent("chat-profile-archive", isDirectory: true) })
        case .guestTransfer:
            // Nothing goes on with a transfer whose guest Guest Mode opened
            // again: the account's next mount only drops the record.
            let transfer = DataCoreGuestTransferRecords(dataDirectory: dataRoot)
            return present([transfer.fileURL]).filter { _ in transfer.read()?.phase != .reopened }
        case .guestMigration:
            // The journal's whole directory (`DataCoreLegacyGuestJournals`),
            // and the directories that it was about to delete. The earlier
            // version staged one only after its rows and screenshots had moved.
            return present([dataRoot.appendingPathComponent("guestDataMigration", isDirectory: true)])
                + staged(".guest-migration-")
        case .guestRemoval: // `DataCoreGuestDirectory`
            return staged(".guest-transfer-")
        case .restoredProfiles:
            return present([dataRoot.appendingPathComponent(DataCoreRestoredProfiles.fileName)])
        case .legacyImport:
            return present(entries.map { $0.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true) })
        }
    }
}

/// Whether work on the data folder is unfinished, so that a copy would hold
/// it half done and a restore would run it again.
enum DataCoreFolderRest {
    enum Busy: Equatable, Sendable {
        /// The import of an account's legacy data runs, or a browser import.
        case importing
        /// A sync setup, a join or a request to start sync over is under way.
        case settingUp
        /// A removal of this device, a reset, a new setup, a replace of the
        /// local data, a deletion of a Profile or of an account, or the move
        /// of a guest's data into an account has not finished.
        case unfinished
    }

    /// What the app's own records in `dataRoot` say (`DataCoreResumableWork`).
    static func recorded(dataRoot: URL, fileManager: FileManager = .default) -> Busy? {
        DataCoreResumableWork.allCases.contains {
            $0.handling == .refused && !$0.records(in: dataRoot, fileManager: fileManager).isEmpty
        } ? .unfinished : nil
    }

    /// A cleanup is unfinished while the record keeps it to be sent again, or
    /// while its barrier holds without the receipt of the artifact removal,
    /// which the core needs before it can finish.
    static func unfinished(_ cleanup: DataCoreCleanupRecord.Contents) -> Bool {
        if cleanup.pending != nil || cleanup.named != nil { return true }
        guard let barrier = cleanup.barrier else { return false }
        return !cleanup.receipts.contains(barrier.reference)
    }

    /// The work that a mounted store's setup has under way, from the core's
    /// answers, or nil. A stage of a setup refuses at once; one that this app
    /// does not know counts as under way.
    ///
    /// `busy` alone does not say that something is set up: the core answers it
    /// while any request to the key service waits, so also while the Sync page
    /// reads the device list or the join requests. Those end by themselves, a
    /// step of a setup changes the stage. So it is asked again, every
    /// `interval` and at most `rereads` times. What is busy still then is not
    /// cut off: it can be the first step of a setup.
    static func settingUp(rereads: Int = 20, interval: Duration = .milliseconds(100),
                          inspect: () async throws -> Phi_Host_V1_SetupState) async throws -> Busy? {
        var state = try await inspect()
        for _ in 0..<rereads where state.busy && calm(state.stage) {
            try await Task.sleep(for: interval)
            state = try await inspect()
        }
        guard calm(state.stage) else { return .settingUp }
        guard state.busy else { return nil }
        return state.stage == .paired ? .unfinished : .settingUp
    }

    /// A stage in which no setup, join, approval or start-over is under way.
    private static func calm(_ stage: Phi_Host_V1_SetupStage) -> Bool {
        switch stage {
        case .notBegun, .joinRequired, .revoked, .paired: true
        default: false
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
    ///
    /// The copy holds real files and directories only, which is all that a
    /// restore accepts (`DataCoreBackupArchive`). Nothing in the app or the
    /// core makes a link in the folder; one that somebody put there is left
    /// out. Answers how many were.
    @discardableResult
    static func copy(from source: URL, to destination: URL, fileManager: FileManager = .default) throws -> Int {
        var links = 0
        try copyDirectory(source, to: destination, fileManager, &links)
        return links
    }

    private static func copyDirectory(_ source: URL, to destination: URL, _ files: FileManager,
                                      _ links: inout Int) throws {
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
                try copyDirectory(from, to: to, files, &links)
            case S_IFREG:
                do {
                    try files.copyItem(at: from, to: to)
                } catch {
                    guard lstat(from.path, &info) != 0 else { throw error }
                    try? files.removeItem(at: to)
                }
            case S_IFLNK:
                links += 1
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
/// it beside the versions is a property of the device's Profiles or of its
/// sync keys; it names an account only as the folder does, by its directory.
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
        /// Only of `Default` and agents' Profiles: as what the core's records
        /// know this physical Profile
        /// (`DataCoreProfileContents.Profile.incarnation`), random bytes that
        /// name nothing else.
        var incarnation: Data?
    }

    /// An account that this device has a sync key of, and the device that the
    /// key stands for. The account's store can be bound to that key, which is
    /// never in a backup.
    struct SyncDevice: Codable, Equatable, Sendable {
        /// The account's directory under `users`.
        var directory: String
        /// The device's ID at the key service, made from its public key
        /// (`DataCoreDeviceKey.id(of:)`). Nil when the key could not be read.
        var device: String?
    }

    /// The accounts of `dataRoot`, not the guest, that have a store of the
    /// core and a sync key here (`own`). Whether a store is bound to the key
    /// cannot be asked: one that was removed from the account still is.
    static func syncDevices(in dataRoot: URL, fileManager: FileManager = .default,
                            own: (String) -> DataCoreOwnDevice) -> [SyncDevice] {
        let users = dataRoot.appendingPathComponent("users", isDirectory: true)
        let accounts = ((try? fileManager.contentsOfDirectory(atPath: users.path)) ?? []).sorted().filter {
            $0 != DataCoreMountOwner.guestStorageID && fileManager.fileExists(
                atPath: users.appendingPathComponent($0).appendingPathComponent(DataCoreAdmission.directoryName)
                    .appendingPathComponent(DataCoreAdmission.storeDirectoryName)
                    .appendingPathComponent(DataCoreAdmission.dataFileName).path)
        }
        return accounts.compactMap { account in
            switch own(account) {
            case .missing: nil
            case .known(let device): SyncDevice(directory: account, device: device)
            case .unreadable: SyncDevice(directory: account, device: nil)
            }
        }
    }

    var format = currentFormat
    var appVersion: String
    var appBuild: String
    var createdAt: Date
    var bundleIdentifier: String
    var coreVersion: String
    var dataSchema: UInt32
    var profiles: [Profile]
    /// The highest number that this device is known to have given a Profile
    /// ("Profile 7"), of one that is gone as well.
    var highestProfileNumber: Int?
    /// Nil in a backup from before the field.
    var syncDevices: [SyncDevice]?

    func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

/// Unpacks an archive that the user chose. Anybody may have made the file, so
/// neither its names nor the sizes that it declares are believed.
enum DataCoreBackupUnpacker {
    struct Limits {
        /// What the unpacked files may take together.
        var bytes: Int64 = 64 << 30
        var entries = 1_000_000
        /// What stays free on the volume.
        var freeBytes: Int64 = 1 << 30
    }

    /// Unpacks `archive` into `directory`, a new and empty one of the caller,
    /// who removes it when this throws. A `DataCoreBackupArchive.Refusal`
    /// says that the file is no backup, a `CocoaError` that the volume is
    /// full.
    ///
    /// `unzip` writes nothing outside `directory`: it drops `..` and a
    /// leading `/` from a name and writes through no link, neither of which a
    /// backup holds, so an archive with such a name is refused before it is
    /// unpacked. What came out is judged by `DataCoreBackupArchive.inspect`.
    static func unpack(_ archive: URL, into directory: URL, limits: Limits = Limits()) throws {
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw CocoaError(.fileWriteFileExists)
        }
        try requireNames(of: archive, atMost: limits.entries)
        // An entry can write more than it declares, so the files are measured
        // while they are written.
        try requireSpace(directory, limits)
        let unzip = try start(["-q", archive.path, "-d", directory.path], output: FileHandle.nullDevice)
        do {
            while unzip.isRunning {
                let started = Date()
                try requireSpace(directory, limits)
                // A large tree takes a while to measure.
                Thread.sleep(forTimeInterval: max(0.02, 4 * Date().timeIntervalSince(started)))
            }
        } catch {
            stop(unzip)
            throw error
        }
        unzip.waitUntilExit()
        try requireSpace(directory, limits)
        switch unzip.terminationStatus {
        case 0: return
        case 50: throw CocoaError(.fileWriteOutOfSpace) // its own code for a full disk
        default: throw DataCoreBackupArchive.Refusal.damaged
        }
    }

    private static func requireNames(of archive: URL, atMost entries: Int) throws {
        let output = Pipe()
        let unzip = try start(["-Z1", archive.path], output: output)
        var listing = Data()
        while let part = try output.fileHandleForReading.read(upToCount: 1 << 16), !part.isEmpty {
            listing.append(part)
            // A path has at most 1024 bytes.
            guard listing.count <= entries * 1024 else {
                stop(unzip)
                throw DataCoreBackupArchive.Refusal.damaged
            }
        }
        unzip.waitUntilExit()
        let names = listing.split(separator: UInt8(ascii: "\n"))
        guard unzip.terminationStatus == 0, names.count <= entries, names.allSatisfy({ name in
            name.first != UInt8(ascii: "/")
                && !name.split(whereSeparator: { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") })
                    .contains { $0.elementsEqual("..".utf8) }
        }) else { throw DataCoreBackupArchive.Refusal.damaged }
    }

    private static func requireSpace(_ directory: URL, _ limits: Limits) throws {
        guard DataCoreBackupArchive.measure(directory).bytes <= limits.bytes else {
            throw DataCoreBackupArchive.Refusal.damaged
        }
        var volume = statfs()
        guard statfs(directory.path, &volume) == 0,
              Int64(volume.f_bavail) * Int64(volume.f_bsize) >= limits.freeBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }

    /// Without an input, so that `unzip` cannot wait for an answer: it asks
    /// when a name comes twice, and then ends with an error.
    private static func start(_ arguments: [String], output: Any) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func stop(_ process: Process) {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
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
        /// Torn, not made by a backup of this app, or with anything in it
        /// that is neither a file nor a directory.
        case damaged
        /// Written by a version whose format or data schema this one does not
        /// know.
        case newerVersion
        /// Written by another edition of the app (its bundle identifier).
        case otherEdition
    }

    static let folderName = "Phi"

    /// Judges the archive unpacked in `directory`. First of all, before any
    /// file is opened, the whole tree must hold only regular files and real
    /// directories: a link would let the restored folder reach outside
    /// itself.
    ///
    /// A folder with a record of work that a backup waits for is refused. A
    /// backup never holds one (`DataCoreResumableWork`), and the app would carry the work out
    /// by itself: remove this device, reset the account, delete Profiles, an
    /// account's directory or the local data.
    static func inspect(_ directory: URL, dataSchema: UInt32, bundleIdentifier: String,
                        fileManager: FileManager = .default) throws -> DataCoreBackupArchive {
        guard measure(directory).onlyFiles else { throw Refusal.damaged }
        let folder = directory.appendingPathComponent(folderName, isDirectory: true)
        guard isDirectory(folder) else { throw Refusal.noDataFolder }
        guard isDirectory(folder.appendingPathComponent("users", isDirectory: true)) else { throw Refusal.damaged }
        guard DataCoreFolderRest.recorded(dataRoot: folder, fileManager: fileManager) == nil else {
            throw Refusal.damaged
        }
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

    /// Removes from the unpacked folder the work that a genuine backup can
    /// hold (`DataCoreResumableWork`), so that it is no reason to refuse one.
    /// Throws when something of it stays.
    ///
    /// - What was delivered to the service after the backup would be sent
    ///   again.
    /// - A guest's data that a move had brought into the account is there
    ///   already; before that, the guest's directory still holds it.
    /// - An archive from before the core holds `core/` when a version with the
    ///   core tried to import the account and could not, and the user went
    ///   back. The import starts anew from the legacy data beside it.
    func removeResumableWork(from folder: URL, fileManager: FileManager = .default) throws {
        for work in DataCoreResumableWork.allCases {
            guard work.handling == .leftOut || (work.handling == .leftOutOfLegacy && self == .legacy) else { continue }
            for record in work.records(in: folder, fileManager: fileManager) {
                try fileManager.removeItem(at: record)
            }
            guard work.records(in: folder, fileManager: fileManager).isEmpty else { throw Refusal.damaged }
        }
    }

    /// The size of all files under `directory`, and whether it holds nothing
    /// but regular files and directories that can be read. Follows no link.
    static func measure(_ directory: URL) -> (bytes: Int64, onlyFiles: Bool) {
        var bytes: Int64 = 0
        var onlyFiles = true
        let path = strdup(directory.path)
        defer { free(path) }
        guard let tree = fts_open([path, nil], FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return (0, false) }
        defer { fts_close(tree) }
        errno = 0
        while let entry = fts_read(tree) {
            switch Int32(entry.pointee.fts_info) {
            case FTS_D, FTS_DP: break
            case FTS_F: bytes += Int64(entry.pointee.fts_statp.pointee.st_size)
            default: onlyFiles = false
            }
        }
        return (bytes, onlyFiles && errno == 0)
    }

    /// A core store is its data file with its control file: one alone is a
    /// torn copy. The directory of a guest whose data moved is left out of the
    /// restored folder, and its deletion can have begun.
    private static func storesAreWhole(_ folder: URL, _ files: FileManager) -> Bool {
        let users = folder.appendingPathComponent("users", isDirectory: true)
        let leaving = DataCoreResumableWork.guestRemoval.records(in: folder, fileManager: files).map(\.lastPathComponent)
        return ((try? files.contentsOfDirectory(atPath: users.path)) ?? []).allSatisfy { entry in
            if leaving.contains(entry) { return true }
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
