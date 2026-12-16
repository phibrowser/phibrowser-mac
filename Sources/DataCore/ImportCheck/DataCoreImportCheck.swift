// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore

/// The background import check of the signed-in account
/// (docs/data-core-import-check.md): whether its legacy store would import
/// into the Phi data core, without importing it. One check runs the core's
/// import up to its verification in a throwaway directory
/// (`DataCoreImportCheckDriver`) and reports its outcome with counts through
/// one PostHog event. It runs at most once per account, app build and core
/// revision, and never changes the legacy store, the account directory or
/// anything the app shows.
///
/// This type holds the decisions and the event; `DataCoreImportCheckScheduler`
/// decides when it runs in the app.
final class DataCoreImportCheck {
    /// The version of the check's logic and event; raised when either changes.
    static let checkVersion = 2
    static let eventName = "data_core_import_check_finished"
    /// The one key of the app's standard defaults that the check owns. It is
    /// not a key of the exporter's closed lists, so the import never carries it.
    static let defaultsKey = "phi.dataCoreImportCheck"
    /// The PostHog feature flag that lets the check run in a release build;
    /// anything but an enabled flag (off, unknown, not yet loaded) keeps it
    /// from running there. The official Canary build does not ask it.
    static let featureFlagKey = "data-core-import-check"
    /// The core revision of `PackageCollection/PhiDataCore.pin.json`; the
    /// build phase "Check Phi Data Core Pin" fails when the two differ.
    static let pinnedCoreRevision = "a64c90f90df64c6053f85198d798d7c2d887cb91"
    /// The free space a check leaves untouched beyond four times the store.
    static let reservedFreeBytes: Int64 = 1 << 30
    /// Stores larger than this are not checked: the export holds the store's
    /// rows in memory, as the real import does.
    static let maxSourceBytes: Int64 = 512 << 20
    /// The most entries that `refusal_details` carries.
    static let maxRefusalDetails = 64
    /// The most entries that `dispositions` carries.
    static let maxDispositions = 64
    /// The remembered checks (salted digests), oldest first.
    static let rememberedLimit = 32

    typealias PostHogCapture = (_ event: String, _ properties: [String: Any]) -> Void

    struct Environment {
        var defaults: UserDefaults
        var capture: PostHogCapture
        /// Whether the build's switch lets the check run: always in the
        /// official Canary build, the remote flag in a release build.
        var isRemotelyEnabled: () -> Bool
        /// Whether the guest data migration's journal is pending.
        var guestMigrationPending: () -> Bool
        /// The free bytes of the volume that holds a URL, for a task that
        /// can wait (nil when unknown).
        var availableCapacity: (URL) -> Int64?
        var devicePersistentDomain: () -> [String: Any]?
        /// The sync backend identity that an account's core store is bound to.
        var backend: String
        /// The app's version and build.
        var appBuild: String
        /// The parent of the checks' directories: outside the app's data root.
        var workRoot: URL
        /// The app's log: tags and counts only.
        var note: (String) -> Void
        var driver = DataCoreImportCheckDriver.Configuration()
        var maxSourceBytes = DataCoreImportCheck.maxSourceBytes
        var reservedFreeBytes = DataCoreImportCheck.reservedFreeBytes
        /// Whether the check keeps its memory in `defaultsKey`: what it
        /// reported and the mark of a run in progress. Only the DEBUG local
        /// trigger runs without it, so that a test run can be repeated.
        var remembers = true
    }

    /// How one call ended. `reported` carries the event's properties.
    enum Result: Equatable {
        case reported(outcome: String)
        /// Not run and not reported: the remote switch is off, it ran
        /// already, the guest migration is pending, or it was cancelled.
        case silent(String)
    }

    let environment: Environment

    init(environment: Environment) {
        self.environment = environment
    }

    /// Removes the run directories that earlier runs left in `workRoot` (a
    /// run that the app's exit or a crash ended). Called once per launch
    /// before any run. Files stay: the DEBUG local trigger writes its event
    /// there.
    static func removeStaleWork(in workRoot: URL, fileManager: FileManager = .default) {
        for entry in (try? fileManager.contentsOfDirectory(atPath: workRoot.path)) ?? [] {
            let url = workRoot.appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// One check of `accountID`'s directory, on the caller's thread (a
    /// background queue). `isCancelled` turns true when the account changes
    /// or signs out; the run then stops, cleans up and reports nothing.
    @discardableResult
    func perform(accountID: String, accountDirectory: URL, dataRoot: URL,
                 isCancelled: @escaping () -> Bool) -> Result {
        guard environment.isRemotelyEnabled() else { return .silent("disabled") }
        // The account may leave before the run begins, while this decides
        // whether to run: nothing is reported or remembered for it then,
        // exactly as for a run that is cancelled.
        if isCancelled() { return .silent("cancelled") }
        let remembers = environment.remembers
        var memory = Memory(environment.defaults)
        let key = memory.key(accountID: accountID, appBuild: environment.appBuild,
                             coreRevision: Self.pinnedCoreRevision)
        if remembers, memory.done.contains(key) { return .silent("done") }
        if remembers, memory.running == key {
            // The last run of this check never finished: the app crashed or
            // was killed during it. It is reported once and not run again
            // for this build, so a check that crashes cannot repeat.
            memory.remember(key)
            memory.save()
            return report(["outcome": "interrupted"])
        }
        if remembers, let other = memory.running {
            // An interrupted run of another account or build: it is not run
            // again either, and not reported (its account is not bound now).
            memory.remember(other)
            memory.running = nil
            memory.save()
        }
        if environment.guestMigrationPending() { return .silent("guest_migration_pending") }

        let started = Date()
        let bytes = DataCoreImportCheckDriver.sourceBytes(in: accountDirectory) ?? 0
        var base: [String: Any] = ["store_size_bucket": Self.sizeBucket(bytes)]
        let skip = skipReason(sourceBytes: bytes)
        // Reading the size and the free space takes time, and the account
        // may have left meanwhile.
        if isCancelled() { return .silent("cancelled") }
        if let skip {
            return finish(skip: skip, base: base, key: key, memory: &memory)
        }

        if remembers {
            memory.running = key
            memory.save()
        }
        // The same rule holds during the run, for the store's size at each
        // copy: the running app may make the store grow after this point.
        var configuration = environment.driver
        configuration.admission = { [self] in skipReason(sourceBytes: $0) }
        let driver = DataCoreImportCheckDriver(
            accountDirectory: accountDirectory, dataRoot: dataRoot, workRoot: environment.workRoot,
            backend: environment.backend, storageID: accountID, configuration: configuration,
            isCancelled: isCancelled, devicePersistentDomain: environment.devicePersistentDomain)
        let found = driver.run()
        memory = Memory(environment.defaults)
        memory.running = nil
        if found.outcome == .cancelled || isCancelled() {
            if remembers { memory.save() }
            environment.note("[ImportCheck] cancelled at \(found.step.rawValue)")
            return .silent("cancelled")
        }
        base["store_size_bucket"] = Self.sizeBucket(found.sourceBytes > 0 ? found.sourceBytes : bytes)
        if case .skipped(let reason) = found.outcome {
            return finish(skip: reason, base: base, key: key, memory: &memory)
        }
        var properties = Self.properties(found).merging(base) { new, _ in new }
        properties["duration_seconds"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
        if remembers {
            memory.remember(key)
            memory.save()
        }
        environment.note("[ImportCheck] \(properties["outcome"] ?? "") after \(found.requests.count) core steps, "
                         + "\(found.copyAttempts) copies")
        return report(properties)
    }

    /// Why legacy files of `sourceBytes` are not checked, or nil: they are
    /// above the size limit, or the volume cannot spare four times their
    /// size beyond the reserve (unknown free space counts as none). Asked
    /// before a run and, by the driver, for the files' size at every copy.
    private func skipReason(sourceBytes: Int64) -> String? {
        if sourceBytes > environment.maxSourceBytes { return "store_too_large" }
        let free = environment.availableCapacity(environment.workRoot) ?? 0
        return free < 4 * sourceBytes + environment.reservedFreeBytes ? "low_disk_space" : nil
    }

    private func finish(skip reason: String, base: [String: Any], key: String, memory: inout Memory) -> Result {
        var properties = base
        properties["outcome"] = "skipped"
        properties["skip_reason"] = reason
        if environment.remembers {
            memory.remember(key)
            memory.save()
        }
        environment.note("[ImportCheck] skipped: \(reason)")
        return report(properties)
    }

    private func report(_ properties: [String: Any]) -> Result {
        var event = properties
        event["check_version"] = Self.checkVersion
        event["core_revision"] = String(Self.pinnedCoreRevision.prefix(12))
        event["core_abi"] = (try? CoreClient.info()).map { "\($0.abiMajor).\($0.abiMinor)" } ?? "unknown"
        environment.capture(Self.eventName, event)
        return .reported(outcome: event["outcome"] as? String ?? "")
    }

    // MARK: The event

    /// The event's properties for a finished run: the outcome and counts by
    /// class, never a title, address, name, identifier or path.
    static func properties(_ found: DataCoreImportCheckDriver.Report) -> [String: Any] {
        var out: [String: Any] = ["copy_attempts": found.copyAttempts]
        switch found.outcome {
        case .wouldImport:
            out["outcome"] = "would_import"
        case .needsRepair(let counts):
            out["outcome"] = "needs_repair"
            var total: UInt64 = 0
            for (raw, count) in counts {
                let name = Phi_Host_V1_MigrationRefusalClass(rawValue: raw).map(refusalName) ?? "class_\(raw)"
                out["refusal_\(name)"] = Int(count)
                total += count
            }
            out["refusal_total"] = Int(total)
        case .wouldNotMount(let refusal):
            out["outcome"] = "would_not_mount"
            out["mount_refusal"] = DataCoreImportCheckDriver.tag(refusal)
        case .sourceUnreadable(let problem, let errorType):
            out["outcome"] = "source_unreadable"
            out["source_problem"] = problem
            if let errorType { out["source_error_type"] = errorType }
        case .failed(let step, let failure):
            out["outcome"] = "failed"
            out["failed_step"] = step.rawValue
            out["failure"] = failure
        case .storeBusy:
            out["outcome"] = "store_busy"
        case .noLegacyData:
            out["outcome"] = "no_legacy_data"
        case .timedOut(let step):
            out["outcome"] = "timed_out"
            out["failed_step"] = step.rawValue
        case .cancelled:
            out["outcome"] = "cancelled"
        case .skipped(let reason):
            out["outcome"] = "skipped"
            out["skip_reason"] = reason
        }
        switch found.outcome {
        case .needsRepair, .wouldImport, .wouldNotMount:
            if let details = found.refusalDetails {
                let (entries, truncated) = refusalDetailEntries(details)
                out["refusal_details"] = entries
                out["refusal_details_truncated"] = truncated
            }
            if let dispositions = found.dispositions {
                let (entries, truncated) = dispositionEntries(dispositions)
                out["dispositions"] = entries
                out["dispositions_truncated"] = truncated
            }
            if let differences = found.shownDifferences {
                out["shown_differences"] = shownDifferenceEntries(differences)
                out["shown_difference_total"] = Int(clamping: differences.reduce(0) { $0 + $1.count })
            }
        default:
            break
        }
        if let problem = found.exportProblem { out["export_problem"] = DataCoreImportCheckDriver.tag(problem) }
        if !found.mismatches.isEmpty {
            out["mismatch_total"] = Int(found.mismatches.values.reduce(0, +))
            out["mismatch_fields"] = Array(found.mismatches.keys.sorted().prefix(20))
        }
        if let format = found.storeFormat { out["store_format"] = format }
        for (kind, count) in found.rows { out["rows_\(recordKindName(kind))"] = Int(count) }
        for (entity, count) in found.outOfScopeRows { out["rows_\(outOfScopeName(entity))"] = count }
        if let other = found.otherSyncEntries { out["other_sync_entries"] = other }
        if let has = found.hasSyncState { out["has_sync_state"] = has }
        if let proven = found.settingsProven { out["settings_proven"] = proven }
        if let source = found.deviceSealSource { out["device_seal_source"] = source.rawValue }
        return out
    }

    /// The refusal detail as the event carries it: one string
    /// `"<reason>:<record kind>:<count>"` of decimal numbers per (reason,
    /// record kind), counts of equal pairs added, sorted by reason and then
    /// record kind, at most `maxRefusalDetails` entries; `truncated` says
    /// that entries were cut. Codes are the core's raw numbers
    /// (`include/phi_host.proto` of the pinned core), so a value that a newer
    /// core adds is reported by its number. Only numbers: never a title,
    /// address, name or identifier.
    static func refusalDetailEntries(_ details: [DataCoreImportCheckDriver.RefusalDetail])
        -> (entries: [String], truncated: Bool) {
        let all = entries(details.map { ([$0.reason, $0.record], $0.count) })
        return (Array(all.prefix(maxRefusalDetails)), all.count > maxRefusalDetails)
    }

    /// The dispositions as the event carries them, in the form of
    /// `refusalDetailEntries`: `"<reason>:<record kind>:<action>:<count>"`.
    static func dispositionEntries(_ dispositions: [DataCoreImportCheckDriver.Disposition])
        -> (entries: [String], truncated: Bool) {
        let all = entries(dispositions.map { ([$0.reason, $0.record, $0.action], $0.count) })
        return (Array(all.prefix(maxDispositions)), all.count > maxDispositions)
    }

    /// The comparison as the event carries it:
    /// `"<surface>:<kind of difference>:<count>"`. The core has at most one
    /// entry per pair of its two short enumerations, so nothing is cut.
    static func shownDifferenceEntries(_ differences: [DataCoreImportCheckDriver.ShownDifference]) -> [String] {
        entries(differences.map { ([$0.surface, $0.kind], $0.count) })
    }

    /// One string of decimal numbers joined by `:` per code tuple, the count
    /// last, counts of equal tuples added, sorted by the codes in order.
    private static func entries(_ counted: [(codes: [Int], count: UInt64)]) -> [String] {
        var counts: [[Int]: UInt64] = [:]
        for (codes, count) in counted { counts[codes, default: 0] += count }
        return counts.sorted { $0.key.lexicographicallyPrecedes($1.key) }
            .map { ($0.key.map(String.init) + [String($0.value)]).joined(separator: ":") }
    }

    static func refusalName(_ value: Phi_Host_V1_MigrationRefusalClass) -> String {
        DataCoreImportCheckDriver.tag(value)
    }

    static func recordKindName(_ kind: Phi_Host_V1_LegacyExportRecordKind) -> String {
        switch kind {
        case .macProfile: return "profile"
        case .macSpace: return "space"
        case .macTab: return "tab"
        case .macURLRule: return "url_rule"
        case .macDataSettings: return "data_settings"
        case .filePart: return "file_part"
        case .default: return "default"
        default: return "kind_\(kind.rawValue)"
        }
    }

    static func outOfScopeName(_ entity: String) -> String {
        switch entity {
        case "TabArchiveModel": return "tab_archive"
        case "TabArchivePreferenceModel": return "tab_archive_preference"
        case "TabArchiveActivityModel": return "tab_archive_activity"
        default: return DataCoreImportCheckDriver.tag(entity)
        }
    }

    static func sizeBucket(_ bytes: Int64) -> String {
        switch bytes {
        case ..<(1 << 20): return "lt_1mb"
        case ..<(10 << 20): return "1mb_10mb"
        case ..<(100 << 20): return "10mb_100mb"
        case ..<(1 << 30): return "100mb_1gb"
        default: return "ge_1gb"
        }
    }

    // MARK: Memory

    /// What the check keeps in `defaultsKey`: a random salt, the salted
    /// digests of the (account, app build, core revision) triples already
    /// reported, and the digest of a run in progress. The account's
    /// identifier is never stored: a digest is an HMAC under a salt that
    /// never leaves this device.
    struct Memory {
        let defaults: UserDefaults
        var salt: Data
        var done: [String]
        var running: String?

        init(_ defaults: UserDefaults) {
            self.defaults = defaults
            let stored = defaults.dictionary(forKey: DataCoreImportCheck.defaultsKey) ?? [:]
            if let salt = stored["salt"] as? Data, salt.count == 32 {
                self.salt = salt
            } else {
                self.salt = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
            }
            done = stored["done"] as? [String] ?? []
            running = stored["running"] as? String
        }

        func key(accountID: String, appBuild: String, coreRevision: String) -> String {
            let message = Data([accountID, appBuild, coreRevision].joined(separator: "\n").utf8)
            let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: salt))
            return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
        }

        mutating func remember(_ key: String) {
            running = running == key ? nil : running
            if !done.contains(key) { done.append(key) }
            if done.count > DataCoreImportCheck.rememberedLimit {
                done.removeFirst(done.count - DataCoreImportCheck.rememberedLimit)
            }
        }

        func save() {
            var value: [String: Any] = ["salt": salt, "done": done]
            if let running { value["running"] = running }
            defaults.set(value, forKey: DataCoreImportCheck.defaultsKey)
        }
    }
}
