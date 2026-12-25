// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The two names of the core's account directory that the exporter's
/// device-level seal reads (`DataCoreDeviceDefaultsSeal.branchMounted`): the
/// check only *reads* whether a build of the core integration branch ever
/// claimed a directory on this device. That branch defines this type in full
/// (`DataCoreMountOwner.swift`); when the branches meet, this declaration and
/// the import check go (docs/data-core-import-check.md).
enum DataCoreAdmission {
    static let directoryName = "core"
    static let claimFileName = "claim.json"
}

/// One import check of an account directory's legacy data
/// (docs/data-core-import-check.md): the import of the core integration
/// branch up to its verification, in a directory of its own, and never an
/// activation or a mount.
///
/// It reads the account directory, the device-level seal's place in the data
/// root and the device's defaults, and writes only into `workRoot`: a unique
/// directory that it deletes however the run ends. Nothing is written into
/// the account directory or the data root, nothing reads the Keychain, and
/// the core's migration session makes no request (it has no endpoint).
final class DataCoreImportCheckDriver {
    /// The step that a run reached; the event names it when a run fails.
    enum Step: String, CaseIterable {
        case prepare, discovery, defaults, copy, read, export, session, begin, manifest, chunks, build, verify
    }

    /// How a run ended.
    enum Outcome: Equatable {
        /// The core verified the target: the real import would activate it.
        case wouldImport
        /// The core refused the export: refusal class (raw value) → count.
        case needsRepair([Int: UInt64])
        /// The target was built and would not mount (`TARGET_NOT_MOUNTABLE`).
        case wouldNotMount(Phi_Host_V1_MigrationMountRefusal)
        /// The legacy store's copy cannot be read (newer or damaged), or the
        /// directory holds no store or two. `problem` and `errorType` are
        /// closed tags: never content.
        case sourceUnreadable(problem: String, errorType: String?)
        /// A step failed; `failure` is a closed tag.
        case failed(Step, failure: String)
        /// The store kept changing while it was copied.
        case storeBusy
        /// The account directory has no legacy store and no legacy sync files.
        case noLegacyData
        /// The run was asked to stop (the account changed or signed out).
        case cancelled
        /// The run took longer than its limit.
        case timedOut(Step)
        /// The source no longer passes the check's admission
        /// (`Configuration.admission`): it grew after the run began. The
        /// reason is a closed tag.
        case skipped(String)
    }

    /// Where the device's listed defaults came from, as the real import would
    /// take them (`DataCoreDeviceDefaultsSeal`).
    enum DeviceSealSource: String {
        /// No device-level seal exists: the real import's first start writes
        /// it from the live defaults; no claim exists, so it is trusted.
        case simulatedTrusted = "simulated_trusted"
        /// As above, but a claim of the integration branch exists on this
        /// device, so the seal would be untrusted.
        case simulatedUntrusted = "simulated_untrusted"
        /// A build of the integration branch already wrote the device-level
        /// seal here; the real import reads that file, as the check does.
        case existingFile = "existing_file"
    }

    /// What a run found: counts and closed tags only.
    struct Report {
        var outcome: Outcome = .cancelled
        var step: Step = .prepare
        /// The bytes of the digested legacy files at the last discovery.
        var sourceBytes: Int64 = 0
        var storeFormat: Int?
        var rows: [Phi_Host_V1_LegacyExportRecordKind: UInt64] = [:]
        var outOfScopeRows: [String: Int] = [:]
        var otherSyncEntries: Int?
        var hasSyncState: Bool?
        var settingsProven: Bool?
        var deviceSealSource: DeviceSealSource?
        var copyAttempts = 0
        var mismatches: [String: UInt64] = [:]
        var exportProblem: Phi_Host_V1_LegacyExportProblem?
        /// Which rules refused which kinds of record, from the answer to the
        /// build step (core ABI 1.69): empty when the build passed, nil when
        /// the run never got that answer.
        var refusalDetails: [RefusalDetail]?
        /// What the core's import would change or leave out to bring the
        /// store in as the legacy client showed it, from the answer to the
        /// build step (core ABI 1.70): nil when the run never got it.
        var dispositions: [Disposition]?
        /// How what the target shows differs from what the legacy client
        /// showed, from the answer to the verify step (core ABI 1.70): empty
        /// when both show the same, nil when no comparison was made.
        var shownDifferences: [ShownDifference]?
        /// The requests that the run sent to the core, in order (for tests
        /// and the local log; never reported).
        var requests: [String] = []
    }

    /// One entry of the core's refusal detail as raw numbers, so that a
    /// value that a newer core adds is kept: the reason's code
    /// (`MigrationRefusalReason`), the record kind's code
    /// (`MigrationRecordKind`) and how many records it refused.
    struct RefusalDetail: Equatable {
        let reason: Int
        let record: Int
        let count: UInt64
    }

    /// One entry of the core's dispositions as raw numbers: the reason's
    /// code (`MigrationRefusalReason`), the record kind's code
    /// (`MigrationRecordKind`), what was done
    /// (`MigrationDispositionAction`) and with how many records.
    struct Disposition: Equatable {
        let reason: Int
        let record: Int
        let action: Int
        let count: UInt64
    }

    /// One entry of the core's comparison as raw numbers: the surface's code
    /// (`MigrationShownSurface`), the kind of difference
    /// (`MigrationShownDifferenceKind`) and how many items differ.
    struct ShownDifference: Equatable {
        let surface: Int
        let kind: Int
        let count: UInt64
    }

    struct Configuration {
        /// Copies of the source that are tried before the store counts as busy.
        var maxCopyAttempts = 6
        /// The waits between two copies (the last repeats).
        var copyRetryDelays: [TimeInterval] = [5, 15, 30, 60, 120]
        /// The hard limit of one run.
        var timeLimit: TimeInterval = 15 * 60
        /// Whether a source of that many bytes may be copied: nil, or the
        /// reason (a closed tag) that ends the run as skipped. The store
        /// belongs to the running app and may grow during a run, so the
        /// driver asks at every discovery and again just before each copy,
        /// with the bytes of the files as they are then.
        var admission: ((Int64) -> String?)?
        /// For tests only: called after each discovery, before the copy, with
        /// the attempt's number (1-based).
        var afterDiscovery: ((Int) -> Void)?
    }

    let accountDirectory: URL
    let dataRoot: URL
    let workRoot: URL
    let backend: String
    let storageID: String
    let configuration: Configuration
    let isCancelled: () -> Bool
    let devicePersistentDomain: () -> [String: Any]?
    private let fileManager = FileManager.default
    private var deadline = Date.distantFuture
    private var report = Report()

    init(accountDirectory: URL, dataRoot: URL, workRoot: URL, backend: String, storageID: String,
         configuration: Configuration = Configuration(),
         isCancelled: @escaping () -> Bool,
         devicePersistentDomain: @escaping () -> [String: Any]?) {
        self.accountDirectory = accountDirectory
        self.dataRoot = dataRoot
        self.workRoot = workRoot
        self.backend = backend
        self.storageID = storageID
        self.configuration = configuration
        self.isCancelled = isCancelled
        self.devicePersistentDomain = devicePersistentDomain
    }

    /// What the real import treats as legacy data
    /// (`DataCoreAdmission.legacySources` on the integration branch): the
    /// store directory, the store file at its older place and `sync/`.
    static func hasLegacyData(in accountDirectory: URL, fileManager: FileManager = .default) -> Bool {
        ["localDB", "LocalStore.sqlite", "sync"].contains {
            fileManager.fileExists(atPath: accountDirectory.appendingPathComponent($0).path)
        }
    }

    /// The bytes of the files that the copy takes (the store, its sidecars
    /// and the listed `sync/` files), without opening any of them; nil when
    /// discovery fails.
    static func sourceBytes(in accountDirectory: URL, fileManager: FileManager = .default) -> Int64? {
        guard let source = try? DataCoreLegacySource.discover(in: accountDirectory, fileManager: fileManager) else {
            return nil
        }
        return bytes(of: source.digestedFiles, fileManager: fileManager)
    }

    private static func bytes(of files: [URL], fileManager: FileManager) -> Int64 {
        files.reduce(Int64(0)) { sum, file in
            sum + ((try? fileManager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// The device's listed defaults as the real import would seal them for
    /// this account, written nowhere but returned. When the device-level
    /// seal exists in the data root (a build of the integration branch ran
    /// here), the real import reads it (`sourceSeal`), and so does the check.
    /// Otherwise the real import's first start takes it from the live
    /// defaults (`ensure`), trusted unless a claim exists; the check takes
    /// the same values in memory and never writes that file.
    static func deviceSeal(dataRoot: URL, persistentDomain: () -> [String: Any]?,
                           fileManager: FileManager = .default) -> (seal: [String: Any], source: DeviceSealSource) {
        if fileManager.fileExists(atPath: DataCoreDeviceDefaultsSeal.url(dataRoot: dataRoot).path) {
            return (DataCoreDeviceDefaultsSeal.sourceSeal(dataRoot: dataRoot, persistentDomain: persistentDomain),
                    .existingFile)
        }
        let trusted = !DataCoreDeviceDefaultsSeal.branchMounted(dataRoot: dataRoot, fileManager: fileManager)
        var seal = DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: persistentDomain())
        if !trusted { seal[DataCoreDeviceDefaultsSeal.cursorAccountKey] = nil }
        seal[DataCoreDeviceDefaultsSeal.sourceMark] = true
        return (seal, trusted ? .simulatedTrusted : .simulatedUntrusted)
    }

    /// One run. Everything it writes is in a new directory under `workRoot`,
    /// which is gone when it returns.
    func run() -> Report {
        deadline = Date().addingTimeInterval(configuration.timeLimit)
        report = Report()
        let work = workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: work) }
        do {
            try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        } catch {
            return finish(.failed(.prepare, failure: "io"))
        }
        return finish(check(work: work))
    }

    private func finish(_ outcome: Outcome) -> Report {
        report.outcome = outcome
        return report
    }

    /// Stops a run at a step boundary when it was cancelled or is late.
    private func interruption() -> Outcome? {
        if isCancelled() { return .cancelled }
        if Date() >= deadline { return .timedOut(report.step) }
        return nil
    }

    private func check(work: URL) -> Outcome {
        report.step = .discovery
        guard Self.hasLegacyData(in: accountDirectory, fileManager: fileManager) else { return .noLegacyData }

        // The defaults as the real import seals them before anything else:
        // the account's listed keys from its live preference file, and the
        // device's listed defaults (`deviceSeal`). The device's seal is part
        // of the source and so of its digest.
        report.step = .defaults
        let accountSeal = work.appendingPathComponent("account-defaults.plist")
        let deviceSealFile = work.appendingPathComponent("device-defaults.plist")
        do {
            try PropertyListSerialization.data(fromPropertyList: try accountDefaults(), format: .binary, options: 0)
                .write(to: accountSeal, options: .atomic)
            let device = Self.deviceSeal(dataRoot: dataRoot, persistentDomain: devicePersistentDomain,
                                         fileManager: fileManager)
            report.deviceSealSource = device.source
            report.settingsProven = (device.seal[DataCoreDeviceDefaultsSeal.cursorAccountKey] as? String) == storageID
            try PropertyListSerialization.data(fromPropertyList: device.seal, format: .binary, options: 0)
                .write(to: deviceSealFile, options: .atomic)
        } catch {
            return .failed(.defaults, failure: Self.tag(type(of: error)))
        }

        // A byte copy whose digest equals the source's digest taken just
        // before it, as the real import's seal requires; a store that the
        // running app changes meanwhile is copied again after a wait.
        report.step = .copy
        let sealed: DataCoreLegacySource
        let digest: Data
        switch copySource(work: work, deviceSeal: deviceSealFile) {
        case .copied(let copy, let copyDigest): (sealed, digest) = (copy, copyDigest)
        case .stopped(let outcome): return outcome
        case .unstable: return .storeBusy
        }
        if let stop = interruption() { return stop }

        report.step = .read
        report.storeFormat = sealed.recordedFormat
        guard let store = sealed.storeFile else { return .sourceUnreadable(problem: "no_store", errorType: nil) }
        let stored: DataCoreLegacyExport.StoreRead
        do {
            stored = try DataCoreLegacyExport.storeRecords(sealedStore: store)
        } catch DataCoreLegacyExport.Problem.unreadableStore(let typeName) {
            return .sourceUnreadable(problem: "unreadable_store", errorType: Self.tag(typeName))
        } catch {
            return .sourceUnreadable(problem: "unreadable_store", errorType: Self.tag(type(of: error)))
        }
        report.outOfScopeRows = stored.outOfScopeRows
        if let stop = interruption() { return stop }

        report.step = .export
        let migration = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        let export: DataCoreLegacyExport.Export
        do {
            let parts = try DataCoreLegacyExport.fileRecords(sealed)
            let defaults = try DataCoreLegacyExport.defaultRecords(account: try readPlist(accountSeal),
                                                                   device: try readPlist(sealed.deviceDefaults))
            export = try DataCoreLegacyExport.build(records: stored.records + parts.records + defaults.records,
                                                    files: parts.files, defaults: defaults.entries,
                                                    migration: migration, sourceDigest: digest)
        } catch DataCoreLegacyExport.Problem.unreadableStore {
            // Only an export without a record: the real import fails here.
            return .failed(.export, failure: "empty_export")
        } catch DataCoreLegacyExport.Problem.unreadableDefault {
            return .failed(.export, failure: "unreadable_default")
        } catch {
            return .failed(.export, failure: Self.tag(type(of: error)))
        }
        report.rows = export.counts
        if let stop = interruption() { return stop }

        return migrate(work: work, export: export, migration: migration, digest: digest)
    }

    // MARK: The copy

    private enum Copy {
        case copied(DataCoreLegacySource, Data)
        case stopped(Outcome)
        case unstable
    }

    /// Discovers, digests and copies the source until a copy's digest equals
    /// the digest taken before it, at most `maxCopyAttempts` times. A read
    /// that fails (a sidecar that SQLite removed meanwhile) counts as a
    /// change.
    private func copySource(work: URL, deviceSeal: URL) -> Copy {
        var changed = false
        var lastError: Error?
        for attempt in 1...max(1, configuration.maxCopyAttempts) {
            if attempt > 1 {
                let delays = configuration.copyRetryDelays
                let delay = delays.isEmpty ? 0 : delays[min(attempt - 2, delays.count - 1)]
                if let stop = wait(delay) { return .stopped(stop) }
            }
            if let stop = interruption() { return .stopped(stop) }
            report.copyAttempts = attempt
            let source: DataCoreLegacySource
            do {
                source = try DataCoreLegacySource.discover(in: accountDirectory, fileManager: fileManager)
                    .including(deviceDefaults: deviceSeal)
            } catch DataCoreLegacySource.Problem.twoStores {
                return .stopped(.sourceUnreadable(problem: "two_stores", errorType: nil))
            } catch {
                lastError = error
                continue
            }
            report.otherSyncEntries = source.otherSyncEntries
            report.hasSyncState = !source.syncFiles.isEmpty
            let sealedURL = work.appendingPathComponent("sealed", isDirectory: true)
            try? fileManager.removeItem(at: sealedURL)
            // The earlier copy is gone, so the free space that the admission
            // reads is the volume's without this run's copy.
            let measured = { [fileManager] in
                Self.bytes(of: source.digestedFiles.filter { $0 != deviceSeal }, fileManager: fileManager)
            }
            report.sourceBytes = measured()
            if let reason = configuration.admission?(report.sourceBytes) { return .stopped(.skipped(reason)) }
            do {
                let digest = try source.digest()
                configuration.afterDiscovery?(attempt)
                // The digest read every file, which takes time for a large
                // store: the files are measured again just before the copy.
                let bytes = measured()
                if bytes != report.sourceBytes {
                    report.sourceBytes = bytes
                    if let reason = configuration.admission?(bytes) { return .stopped(.skipped(reason)) }
                }
                let sealed = try source.seal(into: sealedURL, fileManager: fileManager)
                if try sealed.digest() == digest { return .copied(sealed, digest) }
                changed = true
            } catch {
                changed = true
                lastError = error
            }
            try? fileManager.removeItem(at: sealedURL)
        }
        if !changed, let lastError {
            return .stopped(.failed(.copy, failure: Self.tag(type(of: lastError))))
        }
        return .unstable
    }

    /// Waits `seconds` in short slices; a cancellation or the deadline ends
    /// the wait with its outcome.
    private func wait(_ seconds: TimeInterval) -> Outcome? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let stop = interruption() { return stop }
            Thread.sleep(forTimeInterval: min(0.25, max(0, end.timeIntervalSinceNow)))
        }
        return interruption()
    }

    // MARK: The defaults

    /// The account's listed keys from its live preference file, as the real
    /// import seals them: a missing file seals no keys; an unreadable one
    /// fails the run.
    private func accountDefaults() throws -> [String: Any] {
        let file = accountDirectory.appendingPathComponent("defaults", isDirectory: true)
            .appendingPathComponent("account_defaults.plist")
        guard fileManager.fileExists(atPath: file.path) else { return [:] }
        guard let all = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
            as? [String: Any] else { throw DataCoreLegacyExport.Problem.unreadableDefault }
        var listed: [String: Any] = [:]
        for key in DataCoreLegacyExport.accountDefaultsKeys {
            if let value = all[key] { listed[key] = value }
        }
        return listed
    }

    private func readPlist(_ url: URL?) throws -> [String: Any] {
        guard let url, let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            as? [String: Any] else { throw DataCoreLegacyExport.Problem.unreadableDefault }
        return values
    }

    // MARK: The core's migration session

    private enum Answer {
        case status(Phi_Host_V1_MigrationStatus)
        case end(Outcome)
    }

    /// Opens a migration session on a control directory inside `work`, takes
    /// the attempt from its begin to its verification, aborts it and closes
    /// the session. It never asks for an activation.
    private func migrate(work: URL, export: DataCoreLegacyExport.Export, migration: Data, digest: Data) -> Outcome {
        report.step = .session
        let client: CoreClient
        do {
            let control = work.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true)
                .appendingPathComponent("store", isDirectory: true)
            try fileManager.createDirectory(at: control, withIntermediateDirectories: true)
            var request = Phi_Host_V1_OpenRequest()
            request.backendIdentity = backend
            request.accountStorageID = storageID
            request.controlDirectory = try CoreClient.resolvedPath(control)
            request.dataFile = "data.sqlite"
            request.migration = true
            client = try CoreClient(request)
        } catch {
            return .failed(.session, failure: Self.tag(type(of: error)))
        }
        defer { close(client) }
        guard let first = waitForSession(client) else {
            return interruption() ?? .failed(.session, failure: "no_session")
        }
        guard !first.hasAttempt, [Phi_Host_V1_MigrationAuthority.none, .legacy].contains(first.authority) else {
            return .failed(.session, failure: "unexpected_state")
        }
        var begun = false
        let outcome = steps(client, export: export, migration: migration, digest: digest, begun: &begun)
        if begun, interruption() == nil {
            _ = ask(client, "abort", .abort(.with { $0.migration = migration }))
        }
        return outcome
    }

    private func steps(_ client: CoreClient, export: DataCoreLegacyExport.Export, migration: Data, digest: Data,
                       begun: inout Bool) -> Outcome {
        report.step = .begin
        guard case .status(let begin) = ask(client, "begin", .begin(.with {
            $0.migration = migration
            $0.source = .with {
                $0.digest = digest
                $0.kind = .mac
                $0.schemaVersion = DataCoreLegacyExport.sourceSchema
            }
        })) else { return lastEnd }
        begun = true
        guard begin.hasAttempt, begin.attempt.migration == migration, begin.attempt.stage == .quiescing else {
            return .failed(.begin, failure: "unexpected_stage")
        }

        report.step = .manifest
        guard case .status(let sealed) = ask(client, "manifest", .submitManifest(.with {
            $0.migration = migration
            $0.manifest = export.manifest
        })) else { return lastEnd }
        guard sealed.attempt.stage == .sealed, sealed.attempt.exportDigest == export.digest else {
            return .failed(.manifest, failure: "unexpected_stage")
        }

        report.step = .chunks
        let staged = Set(sealed.export.staged)
        for (index, chunk) in export.chunks.enumerated() where !staged.contains(UInt32(index)) {
            if let stop = interruption() { return stop }
            guard case .status = ask(client, "chunk", .importChunk(.with {
                $0.migration = migration
                $0.exportDigest = export.digest
                $0.index = UInt32(index)
                $0.chunk = chunk
            })) else { return lastEnd }
        }

        report.step = .build
        var built = false
        for _ in 0..<3 {
            if let stop = interruption() { return stop }
            guard case .status(let after) = ask(client, "build", .buildTarget(.with {
                $0.migration = migration
                $0.exportDigest = export.digest
            })) else { return lastEnd }
            let attempt = after.attempt
            report.dispositions = attempt.dispositions.map {
                Disposition(reason: $0.reason.rawValue, record: $0.record.rawValue,
                            action: $0.action.rawValue, count: $0.count)
            }
            if attempt.stage == .blocked, attempt.blocked == .refused {
                report.refusalDetails = attempt.refusalDetails.map {
                    RefusalDetail(reason: $0.reason.rawValue, record: $0.record.rawValue, count: $0.count)
                }
                var counts: [Int: UInt64] = [:]
                for refusal in attempt.refusals { counts[refusal.class.rawValue, default: 0] += refusal.count }
                return .needsRepair(counts)
            }
            if attempt.stage == .building, after.hasBuild, after.build.complete {
                report.refusalDetails = []
                built = true
                break
            }
            if attempt.stage != .building { return .failed(.build, failure: "unexpected_stage") }
        }
        guard built else { return .failed(.build, failure: "incomplete") }
        if let stop = interruption() { return stop }

        report.step = .verify
        guard case .status(let verified) = ask(client, "verify", .verifyTarget(.with {
            $0.migration = migration
            $0.exportDigest = export.digest
        })) else { return lastEnd }
        guard verified.attempt.stage == .verified else { return .failed(.verify, failure: "unexpected_stage") }
        if verified.attempt.hasShownComparison {
            report.shownDifferences = verified.attempt.shownComparison.differences.map {
                ShownDifference(surface: $0.surface.rawValue, kind: $0.kind.rawValue, count: $0.count)
            }
        }
        // The real import would activate here. The check stops.
        return .wouldImport
    }

    /// The outcome of the last `ask` that did not answer a status.
    private var lastEnd: Outcome = .failed(.session, failure: "no_answer")

    /// Submits one migration step and waits for its answer, at most until
    /// the run is cancelled or late.
    private func ask(_ client: CoreClient, _ name: String, _ step: Phi_Host_V1_MigrationRequest.OneOf_Step) -> Answer {
        report.requests.append(name)
        let ticket: UInt64
        do {
            ticket = try client.submit(.with { $0.migration = .with { $0.step = step } })
        } catch {
            return end(.failed(report.step, failure: "submit"))
        }
        while true {
            if let stop = interruption() { return end(stop) }
            let event: Phi_Host_V1_Event?
            do { event = try client.poll(waitMs: 200) } catch { return end(.failed(report.step, failure: "poll")) }
            guard let event, case .completed(let completed)? = event.kind, completed.ticket == ticket else { continue }
            guard case .migration(let answer)? = completed.result else {
                return end(.failed(report.step, failure: "not_taken"))
            }
            switch answer.outcome {
            case .done:
                return answer.hasStatus ? .status(answer.status) : end(.failed(report.step, failure: "no_status"))
            case .targetNotMountable:
                return end(.wouldNotMount(answer.mountRefusal))
            case .verificationFailed:
                for mismatch in answer.mismatches {
                    report.mismatches["\(Self.sanitized(mismatch.entity)).\(Self.sanitized(mismatch.property))",
                                      default: 0] += mismatch.count
                }
                return end(.failed(report.step, failure: "verification_failed"))
            case .invalidExport:
                report.exportProblem = answer.problem
                return end(.failed(report.step, failure: "invalid_export"))
            default:
                return end(.failed(report.step, failure: Self.tag(answer.outcome)))
            }
        }
    }

    private func end(_ outcome: Outcome) -> Answer {
        lastEnd = outcome
        return .end(outcome)
    }

    private func waitForSession(_ client: CoreClient) -> Phi_Host_V1_MigrationStatus? {
        while interruption() == nil {
            let polled: Phi_Host_V1_Event?
            do { polled = try client.poll(waitMs: 200) } catch { return nil }
            guard let event = polled else { continue }
            switch event.kind {
            case .migrationSession(let status)?: return status
            case .mountUnavailable?: return nil
            default: continue
            }
        }
        return nil
    }

    /// Closes the session, waiting a bounded time: the directory goes
    /// afterwards in any case.
    private func close(_ client: CoreClient) {
        try? client.beginClose()
        for _ in 0..<100 {
            if (try? client.joinClose(waitMs: 100)) != nil { return }
        }
    }

    // MARK: Tags

    /// A value's name as a closed snake_case tag (an enum case or a type).
    static func tag(_ value: Any) -> String {
        var out = ""
        for character in String(describing: value) {
            if character.isUppercase, !out.isEmpty, out.last != "_" { out.append("_") }
            out.append(contentsOf: character.lowercased())
        }
        return sanitized(out).lowercased()
    }

    /// Keeps letters, digits, `_` and `.` of a schema or type name, at most
    /// 64 characters.
    static func sanitized(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "."
        }.prefix(64).map(Character.init))
    }
}
