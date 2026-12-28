// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Darwin
import Foundation

/// Puts an unpacked data folder in the place of the running one
/// (docs/phi-data-core.md, "Backup and restore of the data folder").
enum DataCoreFolderSwap {
    /// The name of the safety copy, with the date behind it.
    static let safetyPrefix = "Phi Data Before Import "
    /// The working directories beside the data folder, removed when their
    /// work ends and, after an interruption, at the next launch.
    static let backupPrefix = ".PhiBackupStaging-"
    static let importPrefix = ".PhiImportStaging-"

    static func safetyName(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return safetyPrefix + formatter.string(from: date)
    }

    /// Puts `prepared` in the place of `current` and keeps the old folder as
    /// `safety`, on the same volume. The prepared folder first takes the
    /// safety copy's name, and then the two exchange their names in one step,
    /// so a whole data folder stands at every moment and the old one never
    /// has a name that anything cleans up. When a step fails the running
    /// folder is untouched and `prepared` is where it was. Only the caller
    /// may have closed the mounts. Earlier safety copies are removed only
    /// after the new one stands. A volume that cannot exchange two folders
    /// (not APFS) fails before any change.
    static func replace(_ current: URL, with prepared: URL, safety: URL,
                        fileManager: FileManager = .default) throws {
        if !fileManager.fileExists(atPath: current.path) {
            try fileManager.createDirectory(at: current, withIntermediateDirectories: true)
        }
        guard renamex_np(prepared.path, safety.path, UInt32(RENAME_EXCL)) == 0 else { throw posix() }
        guard renamex_np(safety.path, current.path, UInt32(RENAME_SWAP)) == 0 else {
            let error = posix()
            _ = Darwin.rename(safety.path, prepared.path)
            throw error
        }
        let parent = safety.deletingLastPathComponent()
        for name in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(safetyPrefix) && name != safety.lastPathComponent {
            try? fileManager.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    private static func posix() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    /// The working directories that an interrupted backup or import left in
    /// `parent`. Listed at once; the caller removes them when it likes.
    static func leftovers(in parent: URL, fileManager: FileManager = .default) -> [URL] {
        ((try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? [])
            .filter { $0.hasPrefix(backupPrefix) || $0.hasPrefix(importPrefix) }
            .map { parent.appendingPathComponent($0) }
    }
}

/// How the native Profiles that a restored folder names stand on this device.
/// The stores bind a Profile by its native ID alone, and Chromium numbers a
/// new Profile itself and never gives a number twice, so an ID can be made
/// again only while its number still lies ahead.
struct DataCoreRestoreProfiles: Equatable {
    struct Native: Equatable {
        var id: String
        var name: String
        var birthNanoseconds: Int64?
    }

    struct Taken: Equatable {
        var expected: DataCoreBackupManifest.Profile
        var native: Native
    }

    /// Missing here, in the order in which Chromium numbers them.
    var missing: [DataCoreBackupManifest.Profile] = []
    /// The ID belongs to another Profile of this device.
    var taken: [Taken] = []
    /// Missing here, and the ID cannot be given again.
    var unavailable: [DataCoreBackupManifest.Profile] = []

    /// At most this many Profiles are made and deleted again to reach the
    /// numbers of the missing ones.
    static let maximumSkipped = 20

    /// `usedIDs` are the IDs that this device gave before, of Profiles that
    /// may be gone (`DataCoreProfileContents.profiles`).
    init(expected: [DataCoreBackupManifest.Profile], native: [Native], usedIDs: Set<String>) {
        let here = Dictionary(native.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var absent: [(number: Int, profile: DataCoreBackupManifest.Profile)] = []
        for profile in expected {
            if let found = here[profile.id] {
                if !Self.same(profile, found) { taken.append(.init(expected: profile, native: found)) }
            } else if let number = Self.number(profile.id) {
                absent.append((number, profile))
            } else {
                unavailable.append(profile)
            }
        }
        var last = usedIDs.union(here.keys).compactMap(Self.number).max() ?? 0
        var skipped = 0
        for (number, profile) in absent.sorted(by: { $0.number < $1.number }) {
            guard number > last, skipped + number - last - 1 <= Self.maximumSkipped else {
                unavailable.append(profile)
                continue
            }
            skipped += number - last - 1
            last = number
            missing.append(profile)
        }
    }

    /// Whether the two are one Profile: by when their directories were made
    /// or, where that is not known (an archive of an earlier version), by
    /// their names; a name that is not known proves nothing against it.
    static func same(_ expected: DataCoreBackupManifest.Profile, _ native: Native) -> Bool {
        if let one = expected.birthNanoseconds, let other = native.birthNanoseconds { return one == other }
        let name = expected.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.caseInsensitiveCompare(
            native.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    /// The number of an ID that Chromium gave ("Profile 3").
    static func number(_ id: String) -> Int? {
        let prefix = "Profile "
        guard id.hasPrefix(prefix), let number = Int(id.dropFirst(prefix.count)), number > 0 else { return nil }
        return number
    }

    /// What a Profile that Chromium just made under `created` is while the
    /// Profile `wanted` is asked for.
    enum Made: Equatable {
        case wanted
        /// A number before it: delete it and make the next one.
        case tooEarly
        /// Its number was given already: it cannot be made.
        case passed
    }

    static func made(_ created: String, wanted: String) -> Made {
        if created == wanted { return .wanted }
        guard let one = number(created), let other = number(wanted), one < other else { return .passed }
        return .tooEarly
    }
}
