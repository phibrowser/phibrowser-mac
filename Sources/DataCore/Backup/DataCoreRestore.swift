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

/// How the native Profiles that an archive names stand on this device
/// (docs/phi-data-core.md, "Native Profiles"). The stores bind a Profile by
/// its native ID, and the core's records name the physical Profile behind it,
/// so a folder of the core goes back only to the Profiles that it was made
/// with.
enum DataCoreRestoreProfiles {
    typealias Profile = DataCoreBackupManifest.Profile

    /// Why a core archive cannot go back to the Profiles of this device.
    enum Mismatch: Equatable, Sendable {
        /// The archive's `Default` is another physical Profile: another Mac,
        /// or an earlier installation. Nothing else is worth saying then.
        case otherInstallation
        /// Deleted here since the backup.
        case deleted(name: String)
        /// A user's Profile that was made here since the backup.
        case created(name: String)
        /// It was the user's at the backup and is the agents' now, or the
        /// other way round.
        case converted(name: String)
    }

    /// What keeps a core archive with the Profiles `backup` from this device
    /// with the Profiles `native`; empty when nothing does.
    ///
    /// Not a hindrance: another name; an agents' Profile made here since,
    /// which the store takes in as one of this device only; an agents'
    /// Profile that is gone here, which the store marks absent.
    static func mismatches(backup: [Profile], native: [Profile]) -> [Mismatch] {
        let here = Dictionary(native.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let before = Dictionary(backup.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func samePlace(_ one: Profile, _ other: Profile) -> Bool {
            one.birthNanoseconds != nil && one.birthNanoseconds == other.birthNanoseconds
        }
        guard let one = before[LocalStore.defaultProfileId], let other = here[LocalStore.defaultProfileId],
              samePlace(one, other) else { return [.otherInstallation] }

        var found: [Mismatch] = []
        for profile in backup {
            guard let now = here[profile.id] else {
                if !profile.agentOnly { found.append(.deleted(name: shown(profile))) }
                continue
            }
            if !samePlace(profile, now) {
                found.append(.deleted(name: shown(profile)))
            } else if profile.agentOnly != now.agentOnly {
                found.append(.converted(name: shown(now)))
            }
        }
        for profile in native where !profile.agentOnly {
            if let then = before[profile.id], samePlace(then, profile) { continue }
            found.append(.created(name: shown(profile)))
        }
        return found
    }

    private static func shown(_ profile: Profile) -> String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? profile.id : name
    }

    struct Taken: Equatable {
        var expected: Profile
        var native: Profile
    }

    /// The Profiles of an archive from before the core whose IDs belong to
    /// Profiles with other names here. Such an archive knows no directories,
    /// and a name that it does not know proves nothing.
    static func taken(expected: [Profile], native: [Profile]) -> [Taken] {
        let here = Dictionary(native.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return expected.compactMap { profile in
            guard let found = here[profile.id] else { return nil }
            let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let same = name.isEmpty || name.caseInsensitiveCompare(
                found.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            return same ? nil : Taken(expected: profile, native: found)
        }
    }
}
