// Copyright 2026 Phinomenon Inc.
import Foundation
import PhiDataCore

/// What one import attempt of an account's legacy data reports through the
/// app's product analytics (docs/analytics.md, "Data core import"): how it
/// ended, with counts by class. `DataCoreMigrationDriver` fills it and hands
/// it out; `AccountDataCore` sends it.
///
/// Numbers and closed names only: never a title, address, name, identifier or
/// path of the user's data, and nothing that says which Space or Profile. A
/// closed name is an enumeration value of the core's schema or of this file, a
/// model or property name of the legacy schema, or the domain of an error.
struct DataCoreImportReport: Equatable {
    static let eventName = "data_core_import_finished"
    /// Raised when the event's properties change their meaning.
    static let version = 1
    /// The most entries that `refusal_details` and `dispositions` carry.
    static let maxEntries = 64
    static let maxMismatchFields = 20

    enum Outcome: String {
        /// The account's data is the core's now.
        case completed
        /// The core refused the export: it needs a repair.
        case refused
        /// The core answered that the imported store would not mount.
        case notMountable = "not_mountable"
        /// The legacy store cannot be read, or the directory holds two.
        case sourceUnreadable = "source_unreadable"
        /// A step failed.
        case failed
        /// An earlier run never ended by itself: the app quit, crashed or was
        /// killed during it. The run that sends this goes on with the import
        /// and reports its own end.
        case interrupted
    }

    /// The step that a run reached.
    enum Step: String {
        case discovery, defaults, session, begin, export, manifest, chunks, build, verify, activate, claim, abort
    }

    var outcome: Outcome = .failed
    /// The last step reached; reported unless the import completed.
    var step: Step = .discovery
    /// A closed tag of what went wrong (`failed`).
    var failure: String?
    /// The error behind a failure or an unreadable source: its domain (for a
    /// Swift error the type's name) and its code.
    var errorDomain: String?
    var errorCode: Int?
    var sourceProblem: String?
    var exportProblem: Phi_Host_V1_LegacyExportProblem?
    var mountRefusal: Phi_Host_V1_MigrationMountRefusal?
    /// The fields that the target does not hold as the export has them:
    /// `Entity.property` of the legacy schema.
    var mismatches: [String: UInt64] = [:]
    var refusals: [Phi_Host_V1_MigrationRefusalCount] = []
    /// From the answer to the build step; nil when this run did not get it.
    var refusalDetails: [Phi_Host_V1_MigrationRefusalDetail]?
    var dispositions: [Phi_Host_V1_MigrationDisposition]?
    /// From the answer to the verify step; nil when no comparison was made.
    var shownDifferences: [Phi_Host_V1_MigrationShownDifference]?
    var storeFormat: Int?
    var sourceBytes: Int64?
    var otherSyncEntries: Int?
    var hasSyncState: Bool?
    var rows: [Phi_Host_V1_LegacyExportRecordKind: UInt64] = [:]
    var outOfScopeRows: [String: Int] = [:]
    /// Whether this run went on with an attempt that an earlier run began.
    var resumed = false
    /// How many runs of this import never ended by themselves.
    var interruptedRuns = 0
    var seconds: Double?

    /// The identity of an end: a build reports the same end of the same
    /// source once, however often the import is tried again.
    var end: String {
        [outcome.rawValue, outcome == .failed ? step.rawValue : "", failure ?? ""].joined(separator: ":")
    }

    mutating func fail(_ tag: String, _ error: Error? = nil) {
        failure = tag
        name(error)
    }

    mutating func name(_ error: Error?) {
        guard let error = error.map({ $0 as NSError }) else { return }
        errorDomain = Self.sanitized(error.domain)
        errorCode = error.code
    }

    /// The event's properties.
    func properties(isGuest: Bool, core: Phi_Host_V1_CoreInfo?) -> [String: Any] {
        var out: [String: Any] = [
            "outcome": outcome.rawValue,
            "report_version": Self.version,
            "core_version": core.map { Self.sanitized($0.coreVersion) } ?? "unknown",
            "core_abi": core.map { "\($0.abiMajor).\($0.abiMinor)" } ?? "unknown",
            "is_guest": isGuest,
            "resumed": resumed,
            "interrupted_runs": interruptedRuns,
        ]
        if let seconds { out["duration_seconds"] = (seconds * 10).rounded() / 10 }
        if outcome != .completed { out["last_step"] = step.rawValue }
        if let failure { out["failure"] = failure }
        if let errorDomain { out["error_domain"] = errorDomain }
        if let errorCode { out["error_code"] = errorCode }
        if let sourceProblem { out["source_problem"] = sourceProblem }
        if let exportProblem { out["export_problem"] = Self.tag(exportProblem) }
        if let mountRefusal { out["mount_refusal"] = Self.tag(mountRefusal) }
        if !mismatches.isEmpty {
            out["mismatch_total"] = Self.total(mismatches.values)
            out["mismatch_fields"] = Array(mismatches.keys.map(Self.sanitized).sorted().prefix(Self.maxMismatchFields))
        }
        if outcome == .refused {
            for refusal in refusals { out["refusal_\(Self.tag(refusal.class))"] = Int(clamping: refusal.count) }
            out["refusal_total"] = Self.total(refusals.map(\.count))
        }
        if let refusalDetails {
            let all = Self.entries(refusalDetails.map { ([$0.reason.rawValue, $0.record.rawValue], $0.count) })
            out["refusal_details"] = Array(all.prefix(Self.maxEntries))
            out["refusal_details_truncated"] = all.count > Self.maxEntries
        }
        if let dispositions {
            let all = Self.entries(dispositions.map {
                ([$0.reason.rawValue, $0.record.rawValue, $0.action.rawValue], $0.count)
            })
            out["dispositions"] = Array(all.prefix(Self.maxEntries))
            out["dispositions_truncated"] = all.count > Self.maxEntries
        }
        if let shownDifferences {
            // At most one entry for each pair of two short enumerations.
            out["shown_differences"] = Self.entries(shownDifferences.map {
                ([$0.surface.rawValue, $0.kind.rawValue], $0.count)
            })
            out["shown_difference_total"] = Self.total(shownDifferences.map(\.count))
        }
        if let storeFormat { out["store_format"] = storeFormat }
        if let sourceBytes { out["store_size_bucket"] = Self.sizeBucket(sourceBytes) }
        if let otherSyncEntries { out["other_sync_entries"] = otherSyncEntries }
        if let hasSyncState { out["has_sync_state"] = hasSyncState }
        for (kind, count) in rows { out["rows_\(Self.recordKindName(kind))"] = Int(clamping: count) }
        for (entity, count) in outOfScopeRows { out["rows_\(Self.outOfScopeName(entity))"] = count }
        return out
    }

    /// One string of decimal numbers joined by `:` for each code tuple, the
    /// count last, counts of equal tuples added, sorted by the codes in
    /// order. The codes are the core's raw numbers (`include/phi_host.proto`
    /// of the linked core), so a value that a newer core adds keeps its own.
    static func entries(_ counted: [(codes: [Int], count: UInt64)]) -> [String] {
        var counts: [[Int]: UInt64] = [:]
        for (codes, count) in counted { counts[codes, default: 0] += count }
        return counts.sorted { $0.key.lexicographicallyPrecedes($1.key) }
            .map { ($0.key.map(String.init) + [String($0.value)]).joined(separator: ":") }
    }

    /// An enumeration value of the core's schema as a snake_case tag; one that
    /// this build does not know by its number.
    static func tag<Value: RawRepresentable>(_ value: Value) -> String where Value.RawValue == Int {
        let name = String(describing: value)
        guard !name.hasPrefix("UNRECOGNIZED") else { return "code_\(value.rawValue)" }
        return snakeCase(name)
    }

    private static func snakeCase(_ name: String) -> String {
        var out = ""
        for character in name {
            if character.isUppercase, !out.isEmpty, out.last != "_" { out.append("_") }
            out.append(contentsOf: character.lowercased())
        }
        return sanitized(out)
    }

    /// Keeps ASCII letters, digits, `_` and `.` of a schema, type or domain
    /// name, at most 64 characters.
    static func sanitized(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) || $0 == "_" || $0 == "."
        }.prefix(64)))
    }

    private static func recordKindName(_ kind: Phi_Host_V1_LegacyExportRecordKind) -> String {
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

    private static func outOfScopeName(_ entity: String) -> String {
        switch entity {
        case "TabArchiveModel": return "tab_archive"
        case "TabArchivePreferenceModel": return "tab_archive_preference"
        case "TabArchiveActivityModel": return "tab_archive_activity"
        default: return snakeCase(entity)
        }
    }

    private static func sizeBucket(_ bytes: Int64) -> String {
        switch bytes {
        case ..<(1 << 20): return "lt_1mb"
        case ..<(10 << 20): return "1mb_10mb"
        case ..<(100 << 20): return "10mb_100mb"
        case ..<(1 << 30): return "100mb_1gb"
        default: return "ge_1gb"
        }
    }

    private static func total(_ counts: some Sequence<UInt64>) -> Int {
        Int(clamping: counts.reduce(0, &+))
    }
}

/// What the host remembers between the runs of one import, in
/// `core/migration/report.json`: the ends that this build already reported
/// for the source and the mark of a run in progress. No user content. An
/// activation removes it with the driver's other files.
struct DataCoreImportReportMemory: Codable, Equatable {
    var appBuild: String
    /// The digest of the source's files; empty when they could not be read.
    var source: String
    var sent: [String] = []
    /// The step that a run reached, while it runs: a run that finds it set
    /// knows that the run before never ended by itself.
    var running: String?
    var interruptedRuns = 0

    init(appBuild: String, source: String) {
        self.appBuild = appBuild
        self.source = source
    }

    /// The memory at `url`, or a new one when there is none or it belongs to
    /// another build or source.
    static func read(at url: URL, appBuild: String, source: String) -> DataCoreImportReportMemory {
        guard let data = try? Data(contentsOf: url),
              let kept = try? JSONDecoder().decode(DataCoreImportReportMemory.self, from: data),
              kept.appBuild == appBuild, kept.source == source else {
            return DataCoreImportReportMemory(appBuild: appBuild, source: source)
        }
        return kept
    }

    func write(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Whether `end` is news for this build and source; remembers it.
    mutating func isNews(_ end: String) -> Bool {
        guard !sent.contains(end) else { return false }
        sent.append(end)
        return true
    }
}
