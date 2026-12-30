// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// One native Profile as Chromium lists it.
struct DataCoreNativeProfile: Equatable, Sendable {
    let id: String
    let name: String
    /// The app keeps this Profile on this device only (core ABI 1.63,
    /// `NativeProfile.device_only`): neither it nor anything it owns enters
    /// the account. The app's bridge sets it from the app's rule
    /// (`DataCoreChromiumProfiles.deviceOnly(id:name:)`, through
    /// `DataCoreNativeProfile.isDeviceOnly(id:name:agent:)`); false otherwise.
    var deviceOnly = false

    /// Whether the app keeps the native Profile `id` named `name` on this
    /// device only: a Profile that belongs to the device's agents by the
    /// app's own rule `agent` (the rule that also hides it from the user's
    /// lists), and never `Default`, whose mark the core would refuse anyway.
    static func isDeviceOnly(id: String, name: String, agent: (_ id: String, _ name: String) -> Bool) -> Bool {
        id != DataCoreProfiles.defaultProfile && agent(id, name)
    }

    /// The entry of a native Profile list that the core is given: in the
    /// answers of `observe_profiles`, `check_profile_names` and
    /// `compare_profile_names`, and in `InitializeAccount`. The mark is set
    /// on every list, because the store follows the latest list: a list
    /// without it makes the Profile ordinary again.
    var message: Phi_Host_V1_NativeProfile {
        var profile = Phi_Host_V1_NativeProfile()
        profile.id = id
        profile.name = name
        profile.deviceOnly = deviceOnly
        return profile
    }
}

/// What the Profile executors need of the app's native Profiles. The app's
/// one is `DataCoreChromiumProfiles`, over `ProfileManager` and the Chromium
/// bridge; a test brings a fake.
protocol DataCoreProfileBridge: Sendable {
    /// The complete native Profile list, or nil when it cannot be read.
    func profiles() async -> [DataCoreNativeProfile]?
    /// The identity of the Profile's directory, or nil when it cannot be read.
    func identity(of basename: String) async -> DataCoreDirectoryIdentity?
    /// Whether an import into a Space of the Profile runs; nil when the app
    /// cannot say.
    func importing(_ basename: String) async -> Bool?
    /// Whether an agent works in a Space of the Profile, running or
    /// persistent (ABI 1.45, `ProfilePresent.agent`); nil when the app cannot
    /// say.
    func agent(_ basename: String) async -> Bool?
    /// Makes a native Profile with this name; its basename, or nil when
    /// none was made.
    func create(name: String) async -> String?
    /// Renames the native Profile; whether it was renamed.
    func rename(_ basename: String, to name: String) async -> Bool
    /// Deletes the native Profile as the legacy engine deletes one that
    /// another device deleted; whether the deletion was scheduled.
    func delete(_ basename: String) async -> Bool
    /// Whether the account of the mount is still the one whose data the app
    /// uses. The native Profiles belong to the device, so an effect that a
    /// mount queued could still act on them after the app switched to another
    /// account: the executors make, rename and delete nothing then (the
    /// core's obligation that a host validates the current account before
    /// it executes queued work).
    func isCurrent() async -> Bool
}

/// The rules by which the app compares the names of its Profiles: the ones
/// of `ProfileManager.displayNameExists` (trimmed, case-insensitive) and the
/// suffix " (n)" of a name that is taken (`unique`, which the legacy
/// `SyncKeyController.uniqueDisplayName` called until the legacy key layer
/// was removed).
enum DataCoreProfileNames {
    static func trimmed(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether another Profile than `excluding` has this name.
    static func taken(_ name: String, in profiles: [DataCoreNativeProfile], excluding: String?) -> Bool {
        let target = trimmed(name)
        guard !target.isEmpty else { return false }
        return profiles.contains {
            $0.id != excluding && $0.name.caseInsensitiveCompare(target) == .orderedSame
        }
    }

    /// Whether the app takes two names for the same Profile name.
    static func same(_ one: String, _ other: String) -> Bool {
        trimmed(one).caseInsensitiveCompare(trimmed(other)) == .orderedSame
    }

    /// The name, or the first free one with a suffix, as the legacy rename
    /// of a Profile chooses it.
    static func unique(basedOn base: String, exists: (String) -> Bool) -> String {
        guard exists(base) else { return base }
        for suffix in 2...50 {
            let candidate = "\(base) (\(suffix))"
            if !exists(candidate) { return candidate }
        }
        return "\(base) (\(UUID().uuidString.prefix(4)))"
    }
}

/// The Profile effects of one mounted session (docs/phi-data-core.md, "The
/// native Profile record"): the native list, the name checks and
/// comparisons, and the creation, rename, observation and deletion of a
/// native Profile with the record that the core's contract asks the app to
/// keep. A record that cannot be read answers each effect's "cannot tell"
/// form.
///
/// Every list that the core is answered, and every presence that an executor
/// checks, leaves out a native Profile that the record proves this host
/// deleted for a core (`listed`, `DataCoreProfileContents.deletedHere`): the
/// core follows those lists, so such a Profile is absent in every store. Name
/// checks keep the complete native list, as the app's creation and rename
/// refuse a name that Chromium still lists.
final class DataCoreProfiles: Sendable {
    /// The native ID of the default Profile, which no executor makes or
    /// deletes.
    static let defaultProfile = "Default"

    private let record: DataCoreProfileRecord
    private let bridge: DataCoreProfileBridge
    /// The store of the session, which keys the record's work with the
    /// operation.
    private let store: Data
    private let mint: @Sendable () -> Data
    /// The lock of this mount over the native list that the core is given
    /// (`DataCoreProfileListGate`): `DataCoreEffects` holds it for each
    /// answer that carries the list (`carriesNativeList`), and the
    /// conversion to an agent Profile holds it from its command to the app's
    /// mark (`AccountDataCore.makeProfileDeviceOnly`).
    let listGate = DataCoreProfileListGate()

    init(record: DataCoreProfileRecord, bridge: DataCoreProfileBridge, store: Data,
         mint: @escaping @Sendable () -> Data = DataCoreProfiles.randomIncarnation) {
        self.record = record
        self.bridge = bridge
        self.store = store
        self.mint = mint
    }

    @Sendable static func randomIncarnation() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// Whether this executor answers the effect.
    static func handles(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .observeProfiles?, .checkProfileNames?, .compareProfileNames?, .createProfile?,
             .renameProfile?, .observeProfile?, .deleteProfile?:
            return true
        default:
            return false
        }
    }

    /// Whether the answer to the effect carries the native list with its
    /// device-only marks, which the store follows. The first rows of
    /// `InitializeAccount` carry it too, but the core accepts them only for a
    /// store without rows, and a conversion needs the Profile's row.
    static func carriesNativeList(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .observeProfiles?, .checkProfileNames?, .compareProfileNames?:
            return true
        default:
            return false
        }
    }

    /// The answer to one Profile effect.
    func answer(_ effect: Phi_Host_V1_Effect) async -> Phi_Host_V1_EffectCompletion {
        switch effect.kind {
        case .observeProfiles?:
            guard let profiles = await listed()?.shown else { return effect.profilesUnavailable() }
            // The binding's helper carries the ID and the name; the entries
            // are set again with the device-only mark (`message`).
            var observed = effect.profilesObserved(profiles.map { (id: $0.id, name: $0.name) })
            observed.profiles.observed.profiles = profiles.map(\.message)
            return observed
        case .checkProfileNames(let check)?:
            return await checkNames(effect, check)
        case .compareProfileNames(let compare)?:
            guard let profiles = await listed()?.shown else { return effect.profileNamesNotCompared() }
            let same = compare.names.filter { DataCoreProfileNames.same($0, compare.name) }
            var compared = effect.profileNamesCompared(profiles: profiles.map { (id: $0.id, name: $0.name) },
                                                       same: same)
            compared.profileNamesCompared.compared.profiles = profiles.map(\.message)
            return compared
        case .createProfile(let create)?:
            return await createProfile(effect, create)
        case .renameProfile(let rename)?:
            return await renameProfile(effect, rename)
        case .observeProfile(let observe)?:
            return await observeProfile(effect, observe.profile)
        case .deleteProfile(let delete)?:
            return await deleteProfile(effect, delete)
        default:
            return effect.declined()
        }
    }

    // MARK: - The native list

    /// The native list as Chromium has it (`native`, which the name checks
    /// use) and as the core is answered (`shown`): without a Profile whose
    /// directory is the physical Profile that the record proves this host
    /// deleted (`DataCoreProfileContents.deletedHere`). Only a basename that
    /// such a deletion names costs a read of its directory's identity; one
    /// whose identity cannot be read stays listed. Nil when the bridge cannot
    /// read its list. A record that cannot be read proves no deletion, so
    /// nothing is left out then.
    func listed() async -> (native: [DataCoreNativeProfile], shown: [DataCoreNativeProfile])? {
        guard let native = await bridge.profiles() else { return nil }
        guard let contents = try? await record.read() else { return (native, native) }
        let deleted = contents.deletedBasenames
        guard !deleted.isEmpty else { return (native, native) }
        var shown: [DataCoreNativeProfile] = []
        for profile in native {
            if deleted.contains(profile.id), let identity = await bridge.identity(of: profile.id),
               contents.deletedHere(profile.id, identity: identity) {
                continue
            }
            shown.append(profile)
        }
        return (native, shown)
    }

    // MARK: - Names

    /// The candidates that the app's creation of a Profile refuses: an empty
    /// name, a name that another Profile has, and a reserved name. With
    /// `excluding`, the rename of that Profile, whose own name is free.
    private func checkNames(_ effect: Phi_Host_V1_Effect,
                            _ check: Phi_Host_V1_CheckProfileNames) async -> Phi_Host_V1_EffectCompletion {
        guard let lists = await listed() else { return effect.profileNamesUnavailable() }
        let excluding = check.excluding.isEmpty ? nil : check.excluding
        let refused = check.candidates.filter { candidate in
            DataCoreProfileNames.trimmed(candidate).isEmpty
                || DataCoreProfileNames.taken(candidate, in: lists.native, excluding: excluding)
                || check.reserved.contains { DataCoreProfileNames.same($0, candidate) }
        }
        var checked = effect.profileNamesChecked(profiles: lists.shown.map { (id: $0.id, name: $0.name) },
                                                 refused: refused)
        checked.profileNames.checked.profiles = lists.shown.map(\.message)
        return checked
    }

    // MARK: - The physical Profile

    /// The incarnation of the physical Profile that a listed basename names
    /// now, minted and written at its first observation.
    private func incarnation(of basename: String) async throws -> Data? {
        guard let identity = await bridge.identity(of: basename) else { return nil }
        let mint = mint
        return try await record.update { $0.resolve(basename, identity: identity, mint: mint).incarnation }
    }

    private func observeProfile(_ effect: Phi_Host_V1_Effect, _ basename: String) async -> Phi_Host_V1_EffectCompletion {
        guard let profiles = await listed()?.shown else { return effect.profileNotObserved() }
        do {
            if profiles.contains(where: { $0.id == basename }) {
                guard let incarnation = try await incarnation(of: basename),
                      let importing = await bridge.importing(basename),
                      let agent = await bridge.agent(basename)
                else { return effect.profileNotObserved() }
                return effect.profilePresent(profile: basename, incarnation: incarnation, importing: importing,
                                             agent: agent)
            }
            // Absent only by the record's proof: it kept the incarnation, and
            // the native list holds no Profile under that basename.
            let proof = try await record.update { contents -> Data? in
                guard let latest = contents.latest(basename) else { return nil }
                _ = contents.markGone(basename)
                return latest.incarnation
            }
            guard let proof else { return effect.profileNotObserved() }
            return effect.profileAbsent(profile: basename, incarnation: proof)
        } catch {
            return effect.profileNotObserved()
        }
    }

    // MARK: - Work for the core

    private func work(_ operation: Data) async throws -> DataCoreProfileContents.Work? {
        try await record.read().work(store: store, operation: operation)
    }

    private func put(_ work: DataCoreProfileContents.Work) async throws {
        try await record.update { $0.put(work) }
    }

    /// Writes the outcome of a work before it is answered.
    private func settle(_ work: DataCoreProfileContents.Work, _ outcome: DataCoreProfileContents.Outcome,
                        name: String? = nil) async throws {
        var settled = work
        settled.outcome = outcome
        if let name { settled.name = name }
        try await put(settled)
    }

    private func newWork(_ operation: Data, _ kind: DataCoreProfileContents.Kind,
                         basename: String? = nil, incarnation: Data? = nil,
                         name: String? = nil) -> DataCoreProfileContents.Work {
        DataCoreProfileContents.Work(store: store, operation: operation, kind: kind, basename: basename,
                                     incarnation: incarnation, name: name, run: record.run, outcome: nil)
    }

    /// A work of another kind under the same operation is no answer.
    private func conflicting(_ work: DataCoreProfileContents.Work?, _ kind: DataCoreProfileContents.Kind) -> Bool {
        work.map { $0.kind != kind } ?? false
    }

    // MARK: Creation

    private func createProfile(_ effect: Phi_Host_V1_Effect,
                               _ create: Phi_Host_V1_CreateProfile) async -> Phi_Host_V1_EffectCompletion {
        do {
            let known = try await work(create.creation)
            if conflicting(known, .creation) { return effect.profileCreationUnresolved() }
            if let known { return try await creationAnswer(effect, known) }
            if create.lookup {
                // No intent: this creation never ran, and it will not.
                try await settle(newWork(create.creation, .creation), .notCreated)
                return effect.profileNotCreated()
            }
            guard let profiles = await listed()?.native else { return effect.profileCreationUnresolved() }
            let name = DataCoreProfileNames.trimmed(create.name)
            var intent = newWork(create.creation, .creation, name: name)
            if name.isEmpty || DataCoreProfileNames.taken(name, in: profiles, excluding: nil) {
                // A name that the creation refuses makes no Profile; the app
                // chooses no other name.
                try await settle(intent, .notCreated)
                return effect.profileNotCreated()
            }
            // Not for a mount that is no longer the app's account: nothing is
            // made and no intent is kept, so its lookup says that it never ran.
            guard await bridge.isCurrent() else { return effect.profileCreationUnresolved() }
            try await put(intent)
            guard let basename = await bridge.create(name: name) else {
                try await settle(intent, .notCreated)
                return effect.profileNotCreated()
            }
            intent.basename = basename
            try await put(intent)
            return try await creationAnswer(effect, intent)
        } catch {
            return effect.profileCreationUnresolved()
        }
    }

    /// What became of a creation that the record holds.
    private func creationAnswer(_ effect: Phi_Host_V1_Effect,
                                _ known: DataCoreProfileContents.Work) async throws -> Phi_Host_V1_EffectCompletion {
        switch known.outcome {
        case .notCreated?:
            return effect.profileNotCreated()
        case .created?:
            guard let basename = known.basename, let made = known.incarnation,
                  let profiles = await listed()?.shown
            else { return effect.profileCreationUnresolved() }
            if profiles.contains(where: { $0.id == basename }) {
                guard let now = try await incarnation(of: basename) else {
                    return effect.profileCreationUnresolved()
                }
                if now == made { return effect.profileCreated(profile: basename, incarnation: made) }
            } else {
                _ = try await record.update { $0.markGone(basename) }
            }
            // The record proves that the Profile of this creation is gone.
            return effect.profileGone(profile: basename, incarnation: made)
        default:
            // Chromium chooses the basename: an intent whose basename was
            // never written (its bridge call has not returned, or the run
            // ended before it did) cannot be tied to a Profile. One whose
            // basename was written is settled by the native list.
            guard let basename = known.basename,
                  let profiles = await listed()?.shown,
                  profiles.contains(where: { $0.id == basename }),
                  let made = try await incarnation(of: basename)
            else { return effect.profileCreationUnresolved() }
            var settled = known
            settled.incarnation = made
            try await settle(settled, .created)
            return effect.profileCreated(profile: basename, incarnation: made)
        }
    }

    // MARK: Rename

    private func renameProfile(_ effect: Phi_Host_V1_Effect,
                               _ rename: Phi_Host_V1_RenameProfile) async -> Phi_Host_V1_EffectCompletion {
        do {
            let known = try await work(rename.operation)
            if conflicting(known, .rename) { return effect.profileRenameUnresolved() }
            if let known { return try await renameAnswer(effect, known) }
            var intent = newWork(rename.operation, .rename, basename: rename.profile)
            // A rename that is not run is kept as such, so that a late run
            // renames nothing.
            let refuse = { () async throws -> Phi_Host_V1_EffectCompletion in
                try await self.settle(intent, .notRenamed)
                return effect.profileNotRenamed()
            }
            if rename.lookup { return try await refuse() }
            let bound = rename.incarnation
            guard bound.isEmpty || bound.count == 32 else { return try await refuse() }
            guard let lists = await listed() else { return effect.profileRenameUnresolved() }
            guard let profile = lists.shown.first(where: { $0.id == rename.profile }) else { return try await refuse() }
            guard let now = try await incarnation(of: rename.profile) else { return effect.profileRenameUnresolved() }
            // Bound to a physical Profile: only while the Profile is that one.
            if !bound.isEmpty, bound != now { return try await refuse() }
            let requested = DataCoreProfileNames.trimmed(rename.name)
            guard !requested.isEmpty else { return try await refuse() }
            let target = DataCoreProfileNames.unique(basedOn: requested) {
                DataCoreProfileNames.taken($0, in: lists.native, excluding: rename.profile)
            }
            intent.incarnation = now
            intent.name = target
            if profile.name == target {
                try await settle(intent, .renamed)
                return effect.profileRenamed(profile: rename.profile, name: target)
            }
            // As the creation: nothing is renamed for a mount that is no
            // longer the app's account, and no intent is kept.
            guard await bridge.isCurrent() else { return effect.profileRenameUnresolved() }
            try await put(intent)
            guard await bridge.rename(rename.profile, to: target) else { return try await refuse() }
            try await settle(intent, .renamed)
            return effect.profileRenamed(profile: rename.profile, name: target)
        } catch {
            return effect.profileRenameUnresolved()
        }
    }

    private func renameAnswer(_ effect: Phi_Host_V1_Effect,
                              _ known: DataCoreProfileContents.Work) async throws -> Phi_Host_V1_EffectCompletion {
        guard let basename = known.basename else { return effect.profileRenameUnresolved() }
        switch known.outcome {
        case .renamed?:
            return effect.profileRenamed(profile: basename, name: known.name ?? "")
        case .notRenamed?:
            return effect.profileNotRenamed()
        default:
            // A rename of this run whose bridge call has not returned.
            if known.run == record.run { return effect.profileRenameUnresolved() }
            // A rename of an earlier run can no longer run: what the native
            // Profile shows settles it, and the settlement is kept first.
            guard let profiles = await listed()?.shown else { return effect.profileRenameUnresolved() }
            var renamed = false
            if let profile = profiles.first(where: { $0.id == basename }), let target = known.name {
                guard let now = try await incarnation(of: basename) else {
                    return effect.profileRenameUnresolved()
                }
                renamed = now == known.incarnation && profile.name == target
            }
            if renamed {
                try await settle(known, .renamed)
                return effect.profileRenamed(profile: basename, name: known.name ?? "")
            }
            try await settle(known, .notRenamed)
            return effect.profileNotRenamed()
        }
    }

    // MARK: Deletion

    private func deleteProfile(_ effect: Phi_Host_V1_Effect,
                               _ delete: Phi_Host_V1_DeleteProfile) async -> Phi_Host_V1_EffectCompletion {
        do {
            let known = try await work(delete.operation)
            if conflicting(known, .deletion) { return effect.profileDeleted(.unknown) }
            if let known { return try await deletionAnswer(effect, known) }
            var intent = newWork(delete.operation, .deletion, basename: delete.profile,
                                 incarnation: delete.incarnation)
            let refuse = { () async throws -> Phi_Host_V1_EffectCompletion in
                try await self.settle(intent, .notDeleted)
                return effect.profileDeleted(.notDeleted)
            }
            // The default Profile is never deleted, whatever is asked.
            if delete.lookup || delete.profile == Self.defaultProfile || delete.incarnation.count != 32 {
                return try await refuse()
            }
            guard let profiles = await listed()?.shown else { return effect.profileDeleted(.unknown) }
            guard profiles.contains(where: { $0.id == delete.profile }) else { return try await refuse() }
            guard let now = try await incarnation(of: delete.profile) else { return effect.profileDeleted(.unknown) }
            // Only while the Profile is the physical Profile of the
            // incarnation.
            guard now == delete.incarnation else { return try await refuse() }
            intent.incarnation = now
            // As the creation: nothing is deleted for a mount that is no
            // longer the app's account, and no intent is kept.
            guard await bridge.isCurrent() else { return effect.profileDeleted(.unknown) }
            try await put(intent)
            guard await bridge.delete(delete.profile) else { return try await refuse() }
            try await settle(intent, .deleted)
            _ = try await record.update { $0.markGone(delete.profile) }
            return effect.profileDeleted(.deleted)
        } catch {
            return effect.profileDeleted(.unknown)
        }
    }

    private func deletionAnswer(_ effect: Phi_Host_V1_Effect,
                                _ known: DataCoreProfileContents.Work) async throws -> Phi_Host_V1_EffectCompletion {
        switch known.outcome {
        case .deleted?:
            return effect.profileDeleted(.deleted)
        case .notDeleted?:
            return effect.profileDeleted(.notDeleted)
        default:
            if known.run == record.run { return effect.profileDeleted(.unknown) }
            // A deletion of an earlier run can no longer run: whether the
            // native list still holds the Profile of the incarnation settles
            // it, and the settlement is kept first.
            guard let basename = known.basename, let profiles = await listed()?.shown else {
                return effect.profileDeleted(.unknown)
            }
            var present = false
            if profiles.contains(where: { $0.id == basename }) {
                guard let now = try await incarnation(of: basename) else { return effect.profileDeleted(.unknown) }
                present = now == known.incarnation
            }
            if present {
                try await settle(known, .notDeleted)
                return effect.profileDeleted(.notDeleted)
            }
            try await settle(known, .deleted)
            return effect.profileDeleted(.deleted)
        }
    }
}
