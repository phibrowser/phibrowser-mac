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
/// with. `Default` (`takenDefault`) and agents' Profiles are the exceptions.
enum DataCoreRestoreProfiles {
    typealias Profile = DataCoreBackupManifest.Profile

    /// Why a core archive cannot go back to the Profiles of this device.
    enum Mismatch: Equatable, Sendable {
        /// The archive's `Default` is another physical Profile, and the
        /// archive does not say as what the core knows it. Nothing else is
        /// worth saying then.
        case otherInstallation
        /// A user's Profile that is not here.
        case missing(name: String)
        /// Its ID belongs to another physical Profile here.
        case replaced(name: String, native: String)
        /// A user's Profile of this device that the archive does not have.
        case added(name: String)
        /// It was the user's at the backup and is the agents' now, or the
        /// other way round.
        case converted(name: String)
    }

    /// What keeps a core archive with the Profiles `backup` from this device
    /// with the Profiles `native`; empty when nothing does.
    ///
    /// Not a hindrance: another name; an agents' Profile that only this
    /// device has, which the store takes in as one of this device only; an
    /// agents' Profile that is not here, which the store marks absent.
    static func mismatches(backup: [Profile], native: [Profile]) -> [Mismatch] {
        let here = byID(native), before = byID(backup)
        guard let one = before[LocalStore.defaultProfileId], let other = here[LocalStore.defaultProfileId],
              isSame(one, other) || known(one) != nil else { return [.otherInstallation] }

        var found: [Mismatch] = []
        for profile in backup where profile.id != LocalStore.defaultProfileId {
            guard let now = here[profile.id] else {
                if !profile.agentOnly { found.append(.missing(name: shown(profile))) }
                continue
            }
            // Neither of two agents' Profiles is in the account: this one
            // takes the place (`DataCoreRestoredProfiles`).
            if profile.agentOnly, now.agentOnly { continue }
            if !isSame(profile, now) {
                found.append(.replaced(name: shown(profile), native: shown(now)))
            } else if profile.agentOnly != now.agentOnly {
                found.append(.converted(name: shown(now)))
            }
        }
        for profile in native where !profile.agentOnly && before[profile.id] == nil {
            found.append(.added(name: shown(profile)))
        }
        return found
    }

    /// `Default` where the archive's is another physical Profile than this
    /// device's. The restored stores then use this device's, which becomes
    /// the Profile that the core knows (`DataCoreRestoredProfiles`), after
    /// the user agreed. `Default` stands for the account's default Profile on
    /// every device, so this binds no browsing data to the key of another
    /// account Profile, as it could under any other ID.
    static func takenDefault(backup: [Profile], native: [Profile]) -> Taken? {
        guard let one = byID(backup)[LocalStore.defaultProfileId], known(one) != nil,
              let other = byID(native)[LocalStore.defaultProfileId], !isSame(one, other) else { return nil }
        return Taken(expected: one, native: other)
    }

    /// Whether the archive was made by this very installation: its `Default`
    /// was made at the same moment. Not by the incarnation, which an import
    /// of another Mac's archive takes over.
    static func sameInstallation(backup: [Profile], native: [Profile]) -> Bool {
        guard let one = byID(backup)[LocalStore.defaultProfileId]?.birthNanoseconds else { return false }
        return one == byID(native)[LocalStore.defaultProfileId]?.birthNanoseconds
    }

    /// The number that Chromium must have given here before the restored
    /// stores mount, or nil. A store can keep the row of a Profile that is
    /// gone. Where the archive comes from its number is never given again, but
    /// another installation counts from the start, and the core cannot take a
    /// new Profile in under the ID of such a row.
    static func numberToPass(backup: [Profile], highest: Int?, native: [Profile]) -> Int? {
        guard takenDefault(backup: backup, native: native) != nil,
              let wanted = (backup.compactMap { number($0.id) } + [highest].compactMap { $0 }).max(),
              native.compactMap({ number($0.id) }).max() ?? 0 < wanted else { return nil }
        return wanted
    }

    /// The number of an ID that Chromium gave ("Profile 3").
    static func number(_ id: String) -> Int? {
        let prefix = "Profile "
        guard id.hasPrefix(prefix), let number = Int(id.dropFirst(prefix.count)), number > 0 else { return nil }
        return number
    }

    /// One physical Profile: made at the same moment, or known to the core as
    /// the same one, which is so after an earlier import of the archive.
    private static func isSame(_ one: Profile, _ other: Profile) -> Bool {
        (one.birthNanoseconds != nil && one.birthNanoseconds == other.birthNanoseconds)
            || (known(one) != nil && known(one) == known(other))
    }

    /// The incarnation as an archive can carry it: anything else than 32
    /// bytes is none.
    static func known(_ profile: Profile) -> Data? {
        profile.incarnation.flatMap { $0.count == 32 ? $0 : nil }
    }

    private static func byID(_ profiles: [Profile]) -> [String: Profile] {
        Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
        let here = byID(native)
        return expected.compactMap { profile in
            guard let found = here[profile.id] else { return nil }
            let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let same = name.isEmpty || name.caseInsensitiveCompare(
                found.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            return same ? nil : Taken(expected: profile, native: found)
        }
    }
}

/// How the devices that the stores of a core archive are enrolled as stand to
/// this Mac's own sync keys (docs/phi-data-core.md, "The sync device"). The
/// core binds a store to its device's key for good: under another key, or
/// none, it never syncs, and no new setup is admitted over it.
enum DataCoreRestoreDevices {
    enum Refusal: Error, Equatable {
        /// This Mac syncs the account as a device of its own.
        case otherMac
        /// This Mac does not have the key that the store is bound to.
        case otherKey
        /// This Mac's key cannot be read now, so nothing can be said.
        case keyUnreadable
    }

    /// An account of the archive as this Mac has it.
    struct Here: Equatable {
        var own: DataCoreOwnDevice
        /// The mounted store of the account syncs.
        var syncs: Bool
    }

    /// Throws unless every account of the unpacked `folder` that the manifest
    /// names is bound to this Mac's own key of it. Every account is judged,
    /// signed in or not: its store mounts at a later sign-in. A device that
    /// the backup could not tell is taken for this Mac's only in a backup of
    /// this installation. A backup from before the field is not judged.
    static func require(_ devices: [DataCoreBackupManifest.SyncDevice]?, in folder: URL, sameInstallation: Bool,
                        here: (String) async -> Here) async throws {
        guard let devices else { return }
        // The names come from the folder: those of the manifest can be any.
        for directory in try FileManager.default.contentsOfDirectory(
            atPath: folder.appendingPathComponent("users", isDirectory: true).path) {
            guard let named = devices.first(where: { $0.directory == directory }) else { continue }
            if named.device == nil, sameInstallation { continue }
            let account = await here(directory)
            switch account.own {
            case .unreadable: throw Refusal.keyUnreadable
            case .known(let own) where own == named.device: continue
            case .known where account.syncs && !sameInstallation: throw Refusal.otherMac
            case .known, .missing: throw Refusal.otherKey
            }
        }
    }
}

/// What a restored core folder still asks of the native Profiles: `Default`
/// and the agents' Profiles are the physical Profiles that the archive's
/// stores know, and every Profile has the name that it had at the backup, because the core refuses to rename
/// a Profile whose native name is not its stored one.
///
/// It is a file in the restored folder, so it comes into force with the
/// exchange of the folders and not before; the folder and the native Profiles
/// cannot change in one step. `finish` does the work and removes the file:
/// right after the exchange and, when the app ended before that, at the next
/// launch before any store mounts.
struct DataCoreRestoredProfiles: Codable, Equatable, Sendable {
    static let fileName = "phi-restored-profiles.json"

    struct Profile: Codable, Equatable, Sendable {
        var id: String
        var name: String
        /// As what the archive's stores know the Profile, where this device's
        /// becomes it (`DataCoreProfileContents`).
        var incarnation: Data?
    }

    var profiles: [Profile]

    /// `native` are this device's Profiles before the exchange. One of them
    /// becomes the archive's only as `Default` or as an agents' Profile on
    /// both sides.
    init(_ backup: [DataCoreBackupManifest.Profile], native: [DataCoreBackupManifest.Profile]) {
        profiles = backup.map { profile in
            let becomes = profile.id == LocalStore.defaultProfileId
                || (profile.agentOnly && native.contains { $0.id == profile.id && $0.agentOnly })
            return Profile(id: profile.id, name: profile.name,
                           incarnation: becomes ? DataCoreRestoreProfiles.known(profile) : nil)
        }
    }

    /// Writes it into the unpacked folder. The archive's own was left out
    /// (`DataCoreResumableWork.restoredProfiles`).
    func write(into folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// The incarnation of a Profile of this device, minted when the record
    /// has none yet. It throws when the record cannot be used.
    static func incarnation(of id: String, record: DataCoreProfileRecord,
                            bridge: DataCoreProfileBridge) async throws -> Data {
        guard let identity = await bridge.identity(of: id) else { throw CocoaError(.fileReadUnknown) }
        return try await record.update {
            $0.resolve(id, identity: identity, mint: DataCoreProfiles.randomIncarnation).incarnation
        }
    }

    /// Keeps the ID of a Profile that was made only to be deleted, as one
    /// that is gone: a later backup's `highestProfileNumber` comes from the
    /// record.
    static func remember(_ id: String, record: DataCoreProfileRecord, bridge: DataCoreProfileBridge) async throws {
        guard let identity = await bridge.identity(of: id) else { return }
        try await record.update {
            _ = $0.resolve(id, identity: identity, mint: DataCoreProfiles.randomIncarnation)
            _ = $0.markGone(id)
        }
    }

    /// Does what the file in `folder` asks and removes it; nothing without a
    /// file. When it throws, no store of the folder may mount: the core would
    /// be given another physical Profile than it knows. The file stays, and
    /// a later call begins again. A name that cannot be given is left: that
    /// Profile cannot be renamed until it has its stored name.
    static func finish(in folder: URL, record: DataCoreProfileRecord, bridge: DataCoreProfileBridge,
                       listWait: Duration = .seconds(10), note: @Sendable (String) -> Void) async throws {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let asked = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        for profile in asked.profiles {
            guard let incarnation = profile.incarnation else { continue }
            guard let identity = await bridge.identity(of: profile.id) else {
                // An agents' Profile that is gone meanwhile is absent.
                if profile.id != LocalStore.defaultProfileId { continue }
                throw CocoaError(.fileReadUnknown)
            }
            do {
                try await record.update { $0.adopt(profile.id, identity: identity, incarnation: incarnation) }
            } catch DataCoreProfileRecordError.unreadable {
                // Then the core is given no identity at all, as at any launch
                // with such a record: no reason to keep the stores closed.
                note("the record of native Profiles cannot be read; no Profile has an identity")
                break
            }
        }
        let left = await giveNames(asked.profiles, bridge: bridge, listWait: listWait)
        // Before a mount: afterwards a later rename may have changed a name.
        try FileManager.default.removeItem(at: file)
        note("the native Profiles follow the imported backup; names not given: \(left)")
    }

    /// Gives the names in an order in which none is taken; a Profile that
    /// holds another's name in a circle first gets a free one. Answers how
    /// many could not be given.
    private static func giveNames(_ names: [Profile], bridge: DataCoreProfileBridge, listWait: Duration) async -> Int {
        let deadline = ContinuousClock.now.advanced(by: listWait)
        var list = await bridge.profiles()
        while list == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            list = await bridge.profiles()
        }
        var given: Set<String> = [], movedAside: Set<String> = []
        while let native = list {
            let open = names.filter { wanted in
                !given.contains(wanted.id) && native.contains { $0.id == wanted.id && $0.name != wanted.name }
            }
            if open.isEmpty { return 0 }
            let before = given.count
            for wanted in open {
                if await bridge.rename(wanted.id, to: wanted.name) { given.insert(wanted.id) }
            }
            if given.count == before {
                guard let holder = open.first(where: { profile in
                    !movedAside.contains(profile.id) && open.contains { other in
                        other.id != profile.id && native.contains {
                            $0.id == profile.id && DataCoreProfileNames.same($0.name, other.name)
                        }
                    }
                }), let current = native.first(where: { $0.id == holder.id }) else { return open.count }
                movedAside.insert(holder.id)
                let free = DataCoreProfileNames.unique(basedOn: current.name) {
                    DataCoreProfileNames.taken($0, in: native, excluding: nil)
                }
                guard await bridge.rename(holder.id, to: free) else { return open.count }
            }
            list = await bridge.profiles()
        }
        return names.count
    }
}

/// Runs one piece of work at a time: a caller that comes while it runs waits
/// for its end.
actor DataCoreSharedWork {
    private let work: @Sendable () async throws -> Void
    private var running: Task<Void, Error>?

    init(_ work: @escaping @Sendable () async throws -> Void) { self.work = work }

    func run() async throws {
        if let running { return try await running.value }
        let task = Task { [work] in try await work() }
        running = task
        defer { running = nil }
        try await task.value
    }
}
