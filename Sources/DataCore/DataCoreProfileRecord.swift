// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Darwin
import Foundation

/// What tells two physical directories apart: the file number of the
/// Profile's directory and its birth time. A Profile that is deleted and made
/// again under the same basename has a new directory, so another identity.
struct DataCoreDirectoryIdentity: Codable, Equatable, Sendable {
    let fileNumber: UInt64
    /// The birth time in nanoseconds since 1970.
    let birthNanoseconds: Int64

    /// The identity of the directory at `url`, or nil when it cannot be read.
    static func read(_ url: URL) -> DataCoreDirectoryIdentity? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &info)
        }
        guard status == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let birth = Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000
            + Int64(info.st_birthtimespec.tv_nsec)
        return DataCoreDirectoryIdentity(fileNumber: UInt64(info.st_ino), birthNanoseconds: birth)
    }
}

/// The app's record of the native Profiles of this device and of the work
/// that it ran on them for the data core (docs/phi-data-core.md, "The
/// native Profile record"). One file per device, beside Chromium's own data,
/// shared by every account's core: the native Profiles belong to the device.
struct DataCoreProfileContents: Codable, Equatable, Sendable {
    /// The format of the file. A reader refuses another value.
    static let currentVersion = 1

    /// One physical Profile, kept after it is gone.
    struct Profile: Codable, Equatable, Sendable {
        var basename: String
        var identity: DataCoreDirectoryIdentity
        /// 32 random bytes minted at the first observation.
        var incarnation: Data
        /// The native list no longer holds this physical Profile.
        var gone: Bool
    }

    enum Kind: String, Codable, Sendable {
        case creation
        case rename
        case deletion
    }

    enum Outcome: String, Codable, Sendable {
        case created
        case notCreated
        case renamed
        case notRenamed
        case deleted
        case notDeleted
    }

    /// One piece of work that the core asked for, under its store and
    /// operation. The intent is written before the bridge call, the outcome
    /// after it.
    struct Work: Codable, Equatable, Sendable {
        var store: Data
        var operation: Data
        var kind: Kind
        var basename: String?
        var incarnation: Data?
        /// For a rename: the name that the bridge was asked for.
        var name: String?
        /// The process run that wrote the intent.
        var run: String
        var outcome: Outcome?
    }

    var version = currentVersion
    var profiles: [Profile] = []
    var works: [Work] = []

    /// The physical Profile that the record holds for a basename, if it is
    /// not gone.
    func current(_ basename: String) -> Profile? {
        profiles.last { $0.basename == basename && !$0.gone }
    }

    /// The last physical Profile that the record held for a basename.
    func latest(_ basename: String) -> Profile? {
        profiles.last { $0.basename == basename }
    }

    func work(store: Data, operation: Data) -> Work? {
        works.first { $0.store == store && $0.operation == operation }
    }

    /// The basenames that a deletion settled `deleted` names, in any store:
    /// the native Profiles belong to the device.
    var deletedBasenames: Set<String> {
        Set(works.compactMap { $0.kind == .deletion && $0.outcome == .deleted ? $0.basename : nil })
    }

    /// Whether the directory `identity` under `basename` is the physical
    /// Profile that this host deleted for a core: a deletion settled
    /// `deleted` names the basename and an incarnation, and the record keeps
    /// that incarnation's physical Profile with this directory identity (its
    /// file number and birth time). Chromium can list such a Profile again
    /// when its deletion mark in `Local State` was lost (open point 44 of the
    /// core's M5 plan, window (b)). A Profile made again under the basename
    /// has a directory of its own, so another identity, and never matches;
    /// nor does a Profile that a deletion outside the record deleted.
    func deletedHere(_ basename: String, identity: DataCoreDirectoryIdentity) -> Bool {
        works.contains { work in
            guard work.kind == .deletion, work.outcome == .deleted, work.basename == basename,
                  let incarnation = work.incarnation else { return false }
            return profiles.contains {
                $0.basename == basename && $0.incarnation == incarnation && $0.identity == identity
            }
        }
    }

    /// The incarnation of the physical Profile that a listed basename names
    /// now. A directory of another identity is another physical Profile: the
    /// old one is gone, and a new incarnation is minted. Returns whether the
    /// record changed.
    mutating func resolve(_ basename: String, identity: DataCoreDirectoryIdentity,
                          mint: () -> Data) -> (incarnation: Data, changed: Bool) {
        if let index = profiles.lastIndex(where: { $0.basename == basename && !$0.gone }) {
            if profiles[index].identity == identity {
                return (profiles[index].incarnation, false)
            }
            profiles[index].gone = true
        }
        let incarnation = mint()
        profiles.append(Profile(basename: basename, identity: identity, incarnation: incarnation, gone: false))
        return (incarnation, true)
    }

    /// Makes the directory `identity` under `basename` the physical Profile
    /// that is known by `incarnation`: a restored store's `Default`
    /// (`DataCoreRestoredProfiles`).
    mutating func adopt(_ basename: String, identity: DataCoreDirectoryIdentity, incarnation: Data) {
        _ = resolve(basename, identity: identity, mint: { incarnation })
        profiles.removeAll { $0.basename == basename && $0.gone && $0.incarnation == incarnation }
        if let index = profiles.lastIndex(where: { $0.basename == basename && !$0.gone }) {
            profiles[index].incarnation = incarnation
        }
    }

    /// Marks gone the physical Profile of a basename that the native list no
    /// longer holds. Returns whether the record changed.
    mutating func markGone(_ basename: String) -> Bool {
        guard let index = profiles.lastIndex(where: { $0.basename == basename && !$0.gone }) else {
            return false
        }
        profiles[index].gone = true
        return true
    }

    mutating func put(_ work: Work) {
        if let index = works.firstIndex(where: { $0.store == work.store && $0.operation == work.operation }) {
            works[index] = work
        } else {
            works.append(work)
        }
    }
}

/// Why the record cannot be used.
enum DataCoreProfileRecordError: Error, Equatable {
    /// The file exists and cannot be read or parsed, or has another format.
    /// It is never replaced silently.
    case unreadable
    /// A change could not be written. The record in memory is unchanged.
    case unwritable
}

/// The one owner of the record file: it reads the file once, keeps it in
/// memory and writes every change atomically (a temporary file, `fsync`,
/// `rename`) before it takes it. A file that cannot be read or parsed stays
/// as it is, and every use answers `unreadable`; the fault is logged once,
/// without contents.
actor DataCoreProfileRecord {
    /// The file of this device, beside Chromium's own data in the data root
    /// that clear-data, account deletion and a restore treat as one unit with
    /// the native Profiles.
    static let fileName = "Phi Native Profiles.json"

    /// The ID of this process run, a random value per launch.
    nonisolated let run: String
    private let fileURL: URL
    private let log: @Sendable (String) -> Void
    private var contents: DataCoreProfileContents?
    private var faulted = false

    init(fileURL: URL, run: String = UUID().uuidString,
         log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.run = run
        self.log = log
    }

    /// The record as it stands.
    func read() throws -> DataCoreProfileContents {
        try loaded()
    }

    /// Applies `change` to a copy of the record, writes the copy when it
    /// changed and takes it. Nothing is taken when the write fails.
    func update<T>(_ change: (inout DataCoreProfileContents) throws -> T) throws -> T {
        let current = try loaded()
        var next = current
        let result = try change(&next)
        if next != current {
            try write(next)
            contents = next
        }
        return result
    }

    private func loaded() throws -> DataCoreProfileContents {
        if let contents { return contents }
        if faulted { throw DataCoreProfileRecordError.unreadable }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let empty = DataCoreProfileContents()
            contents = empty
            return empty
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(DataCoreProfileContents.self, from: data)
            guard decoded.version == DataCoreProfileContents.currentVersion else {
                throw DataCoreProfileRecordError.unreadable
            }
            contents = decoded
            return decoded
        } catch {
            faulted = true
            log("the native Profile record cannot be read; it is left as it is")
            throw DataCoreProfileRecordError.unreadable
        }
    }

    private func write(_ next: DataCoreProfileContents) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(next) else {
            throw DataCoreProfileRecordError.unwritable
        }
        let directory = fileURL.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
                throw DataCoreProfileRecordError.unwritable
            }
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            let renamed = temporary.withUnsafeFileSystemRepresentation { from in
                fileURL.withUnsafeFileSystemRepresentation { to in
                    guard let from, let to else { return Int32(-1) }
                    return Darwin.rename(from, to)
                }
            }
            guard renamed == 0 else { throw DataCoreProfileRecordError.unwritable }
            // The rename itself is durable once the directory is.
            let descriptor = open(directory.path, O_RDONLY)
            if descriptor >= 0 {
                _ = fsync(descriptor)
                close(descriptor)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            log("the native Profile record could not be written")
            throw DataCoreProfileRecordError.unwritable
        }
    }
}
