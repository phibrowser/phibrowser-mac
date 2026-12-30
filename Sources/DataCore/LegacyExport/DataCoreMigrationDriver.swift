// Copyright 2026 Phinomenon Inc.
import Foundation
import MachO
import PhiDataCore

/// The import of an account directory's legacy data through the core's
/// migration session (M6-6, docs/phi-data-core.md, "The import of legacy
/// data"). It runs off the main thread when the admission finds legacy data
/// and no claim, and it is driven by the journal's status, so a run that ends
/// at any point (a kill, a sign-out, a newer bind) resumes or restarts at the
/// next bind: begin, seal and export, the manifest and chunks, the build, the
/// verification, the activation and its retention. The legacy files are only
/// read (digested and byte-copied); every outcome but an activation leaves
/// them and the account as they were. The account's and the device's listed
/// defaults are sealed into the host's migration directory before anything
/// else, because the app keeps writing the live file and the device's
/// defaults, and the export reads those seals; the device's seal is part of
/// the source digest (M6-4, the coordinator's ruling R8(a)).
final class DataCoreMigrationDriver {
    /// How a run ended. Only `activated` lets the account mount.
    enum Outcome: Equatable {
        case activated
        /// The core refused the export: it needs a repair (classes and counts
        /// for the log, no content).
        case needsRepair([String])
        /// The core answered that the imported store would not mount
        /// (`TARGET_NOT_MOUNTABLE`). Since core M6-4 an account that has
        /// synced is imported with its sync state, so only a target that the
        /// core still finds unmountable ends here; the name is kept because
        /// markers on devices carry it.
        case waitsForSyncImport
        /// The target did not hold the export, the export was invalid, or a
        /// step failed; nothing changed.
        case failed(String)
        /// The legacy store's copy cannot be read by this version (newer or
        /// damaged), or the directory holds no store.
        case unreadableSource(String)
        /// The run was asked to stop; the journal resumes at the next bind.
        case stopped

        /// The account's problem while it is not activated.
        var problem: DataCoreStoreProblem? {
            switch self {
            case .activated: return nil
            case .needsRepair: return .importNeedsRepair
            case .waitsForSyncImport: return .importWaitsForSync
            case .failed, .unreadableSource: return .importFailed
            case .stopped: return .importing
            }
        }

        /// An outcome that the source determines, so that a run with the same
        /// build and source repeats it: it is not tried again until one of
        /// them changes. A failure (a session that did not open, an I/O
        /// error, a failed step) is tried again at the next bind.
        var isHopeless: Bool {
            switch self {
            case .needsRepair, .waitsForSyncImport, .unreadableSource: return true
            case .activated, .failed, .stopped: return false
            }
        }

        var tag: String {
            switch self {
            case .activated: return "activated"
            case .needsRepair: return "needsRepair"
            case .waitsForSyncImport: return "waitsForSyncImport"
            case .failed: return "failed"
            case .unreadableSource: return "unreadableSource"
            case .stopped: return "stopped"
            }
        }
    }

    /// The host's record of its last run, in `core/migration/marker.json`:
    /// no user content.
    struct Marker: Codable, Equatable {
        var migration: String
        var outcome: String
        var appBuild: String
        var sourceDigest: String
        /// The legacy store's format before the copy was migrated, when its
        /// compatibility record names one.
        var foundFormat: Int?
        /// Entries of `sync/` outside the format's list, not exported.
        var otherSyncEntries: Int
        /// Rows of the store's entities that format 1 does not carry
        /// (`DataCoreLegacyExport.outOfScopeEntities`), by entity: counts
        /// only, never their content. Absent before the export read them.
        var outOfScopeRows: [String: Int]?
    }

    /// This build's identity in the marker: the linker's UUID of the Mach-O
    /// image that holds this code (the app's executable, or its debug dylib
    /// in a Debug build) and the linked core's ABI. The core links statically
    /// into the same image, and the linker derives the UUID from the image's
    /// content, so two builds of different app or core code differ; the
    /// bundle version does not (every test build carries 999999).
    static let buildIdentity: String = {
        let image = imageUUID(#dsohandle) ?? "no-image-uuid"
        let abi = (try? CoreClient.info()).map { "\($0.abiMajor).\($0.abiMinor)" } ?? "unknown"
        return "\(image) core-abi-\(abi)"
    }()

    /// The `LC_UUID` of the 64-bit Mach-O image whose header is at `header`.
    static func imageUUID(_ header: UnsafeRawPointer) -> String? {
        let mach = header.load(as: mach_header_64.self)
        guard mach.magic == MH_MAGIC_64 else { return nil }
        var command = header + MemoryLayout<mach_header_64>.size
        for _ in 0..<mach.ncmds {
            let load = command.load(as: load_command.self)
            if load.cmd == UInt32(LC_UUID) {
                return UUID(uuid: command.load(as: uuid_command.self).uuid).uuidString
            }
            command += Int(load.cmdsize)
        }
        return nil
    }

    let accountDirectory: URL
    let backend: String
    let storageID: String
    let appBuild: String
    let isStopped: () -> Bool
    /// The app's log (no user content passes through it).
    let note: (String) -> Void
    /// The device's live defaults, read only when the device-level seal is
    /// absent or unreadable (`DataCoreDeviceDefaultsSeal.sourceSeal`).
    let devicePersistentDomain: () -> [String: Any]?
    /// Takes what this run reports of the import attempt (docs/analytics.md,
    /// "Data core import"): the end of the run when this build has not
    /// reported that end of this source yet, and before it, once, that an
    /// earlier run never ended. Never for a run that was asked to stop.
    let onReport: (DataCoreImportReport) -> Void
    /// What this run found, for `onReport`.
    private var report = DataCoreImportReport()
    /// What the host remembers of the import's reports, and the attempt that
    /// this run works on; nil before the source's files are digested.
    private var memory: DataCoreImportReportMemory?
    private var attemptID = Data()
    private let fileManager = FileManager.default
    /// The digest of the source's files without the device defaults' seal:
    /// the name under which this run's seals are kept.
    private var fileDigest = Data()

    init(accountDirectory: URL, backend: String, storageID: String, appBuild: String,
         isStopped: @escaping () -> Bool = { Task.isCancelled },
         note: @escaping (String) -> Void = { _ in },
         devicePersistentDomain: @escaping () -> [String: Any]? = DataCoreDeviceDefaultsSeal.appPersistentDomain,
         onReport: @escaping (DataCoreImportReport) -> Void = { _ in }) {
        self.onReport = onReport
        self.note = note
        self.devicePersistentDomain = devicePersistentDomain
        self.accountDirectory = accountDirectory
        self.backend = backend
        self.storageID = storageID
        self.appBuild = appBuild
        self.isStopped = isStopped
    }

    private var core: URL { accountDirectory.appendingPathComponent(DataCoreAdmission.directoryName, isDirectory: true) }
    private var work: URL { core.appendingPathComponent("migration", isDirectory: true) }
    private var markerURL: URL { work.appendingPathComponent("marker.json") }
    private var reportURL: URL { work.appendingPathComponent("report.json") }
    private func attemptDirectory(_ migration: Data) -> URL { work.appendingPathComponent(hex(migration), isDirectory: true) }

    /// One run (`migrate`) and its report.
    func run() -> Outcome {
        let started = DispatchTime.now().uptimeNanoseconds
        let outcome = migrate()
        report.seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        finishReport(outcome)
        return outcome
    }

    /// Opens the migration session, acts on the journal's status until the
    /// account is activated or an outcome stops the run, and closes the
    /// session.
    private func migrate() -> Outcome {
        var source: DataCoreLegacySource
        do {
            source = try DataCoreLegacySource.discover(in: accountDirectory)
            fileDigest = try source.digest()
        } catch {
            report.sourceProblem = error as? DataCoreLegacySource.Problem == .twoStores ? "two_stores" : "unreadable_files"
            report.name(error)
            return log(.unreadableSource("discovery: \(type(of: error))"))
        }
        report.sourceBytes = source.digestedFiles.reduce(0) { sum, file in
            sum + (((try? fileManager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        report.hasSyncState = !source.syncFiles.isEmpty
        report.step = .defaults
        // Before anything else: the account's and the device's listed
        // defaults as they are now. The device's seal joins the source, so
        // the digest that the core records covers it.
        do {
            try fileManager.createDirectory(at: work, withIntermediateDirectories: true)
            beginReport()
            source = source.including(deviceDefaults: try sealDefaults())
        } catch {
            report.fail("host_error", error)
            return log(.failed("defaults: \(type(of: error))"))
        }
        let digest: Data
        do {
            digest = try source.digest()
        } catch {
            report.fail("host_error", error)
            return log(.failed("digest: \(type(of: error))"))
        }
        let client: CoreClient
        reached(.session)
        do {
            let store = core.appendingPathComponent(DataCoreAdmission.storeDirectoryName, isDirectory: true)
            try fileManager.createDirectory(at: store, withIntermediateDirectories: true)
            var request = Phi_Host_V1_OpenRequest()
            request.backendIdentity = backend
            request.accountStorageID = storageID
            request.controlDirectory = try CoreClient.resolvedPath(store)
            request.dataFile = DataCoreAdmission.dataFileName
            request.migration = true
            client = try CoreClient(request)
        } catch {
            report.fail("session_not_opened", error)
            return log(.failed("session: \(type(of: error))"))
        }
        defer { close(client) }
        var status: Phi_Host_V1_MigrationStatus
        switch waitForSession(client) {
        case .some(let first):
            status = first
            report.resumed = first.hasAttempt && !first.attempt.abandoned
        case .none:
            report.fail("session_not_opened")
            return log(isStopped() ? .stopped : .failed("the migration session did not open"))
        }
        // Each pass takes one step; a migration needs about ten.
        for _ in 0..<64 {
            if isStopped() { return .stopped }
            switch next(status: status, source: source, digest: digest, client: client) {
            case .status(let after): status = after
            case .done(let outcome): return log(outcome)
            }
        }
        report.fail("too_many_steps")
        return log(.failed("too many steps"))
    }

    private enum Step {
        case status(Phi_Host_V1_MigrationStatus)
        case done(Outcome)
    }

    private func next(status: Phi_Host_V1_MigrationStatus, source: DataCoreLegacySource, digest: Data,
                      client: CoreClient) -> Step {
        let attempt = status.hasAttempt ? status.attempt : nil
        if let attempt, !attempt.abandoned {
            attemptID = attempt.migration
            report.refusals = attempt.refusals
        }
        if status.authority == .core {
            guard let attempt, [.coreActive, .retained].contains(attempt.stage) else {
                report.fail("unknown_core_store")
                return .done(.failed("the core owns a store that no import of this directory made"))
            }
            if attempt.stage == .coreActive {
                return ask(client, .activateTarget(.with {
                    $0.migration = attempt.migration
                    $0.verificationDigest = attempt.verificationDigest
                }))
            }
            return finish(attempt.migration)
        }
        guard let attempt, !attempt.abandoned else {
            return begin(client, digest: digest)
        }
        let marker = readMarker()
        // A source that changed since the begin, or a hopeless attempt that a
        // newer build or a changed source may now take further, starts again:
        // a later build never activates a target that an older core built.
        if attempt.source.digest != digest
            || (marker.map { $0.migration == hex(attempt.migration)
                && ($0.appBuild != appBuild || $0.sourceDigest != hex(digest)) } ?? false) {
            return abort(client, attempt.migration)
        }
        if let marker, marker.migration == hex(attempt.migration), marker.appBuild == appBuild,
           marker.sourceDigest == hex(digest), let outcome = hopeless(marker.outcome) {
            return .done(outcome)
        }
        switch attempt.stage {
        case .blocked where attempt.blocked == .refused:
            let counts = attempt.refusals.map { "\($0.class):\($0.count)" }
            return .done(record(.needsRepair(counts), attempt: attempt.migration, digest: digest, source: source))
        case .quiescing:
            return seal(client, attempt: attempt, source: source, digest: digest)
        case .sealed:
            return submitChunks(client, attempt: attempt, status: status, digest: digest, source: source)
        case .building:
            if status.hasBuild, status.build.complete {
                noteDispositions(attempt)
                return verify(client, attempt: attempt, digest: digest, source: source)
            }
            return ask(client, .buildTarget(.with {
                $0.migration = attempt.migration
                $0.exportDigest = attempt.exportDigest
            }))
        case .verified:
            noteShownComparison(attempt)
            return ask(client, .activateTarget(.with {
                $0.migration = attempt.migration
                $0.verificationDigest = attempt.verificationDigest
            }))
        default:
            report.fail("unexpected_stage_\(DataCoreImportReport.tag(attempt.stage))")
            return .done(.failed("stage \(attempt.stage)"))
        }
    }

    private func hopeless(_ tag: String) -> Outcome? {
        switch tag {
        case "needsRepair": return .needsRepair([])
        case "waitsForSyncImport": return .waitsForSyncImport
        case "unreadableSource": return .unreadableSource("an earlier run")
        default: return nil
        }
    }

    private func begin(_ client: CoreClient, digest: Data) -> Step {
        // A version-4 UUID: 122 random bits from the system's generator.
        let migration = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        report.resumed = false
        return ask(client, .begin(.with {
            $0.migration = migration
            $0.source = .with {
                $0.digest = digest
                $0.kind = .mac
                $0.schemaVersion = DataCoreLegacyExport.sourceSchema
            }
        }))
    }

    /// `Quiescing`: seal the source, export it to files (unless an earlier
    /// run did), then submit the manifest.
    private func seal(_ client: CoreClient, attempt: Phi_Host_V1_MigrationAttempt,
                      source: DataCoreLegacySource, digest: Data) -> Step {
        let export: DataCoreLegacyExport.Export
        reached(.export)
        do {
            if let kept = try readExport(attempt.migration) {
                export = kept
            } else {
                let directory = attemptDirectory(attempt.migration)
                let sealedURL = directory.appendingPathComponent("sealed", isDirectory: true)
                try? fileManager.removeItem(at: sealedURL)
                let sealed = try source.seal(into: sealedURL)
                guard try sealed.digest() == attempt.source.digest else {
                    // The source changed while it was copied: begin again.
                    return abort(client, attempt.migration)
                }
                var marker = Marker(migration: hex(attempt.migration), outcome: "exporting", appBuild: appBuild,
                                    sourceDigest: hex(digest), foundFormat: sealed.recordedFormat,
                                    otherSyncEntries: source.otherSyncEntries)
                writeMarker(marker)
                note("[PhiDataCore] legacy import: store format \(sealed.recordedFormat.map(String.init) ?? "unknown") before the copy's migration; \(source.otherSyncEntries) other sync entries not exported")
                guard let store = sealed.storeFile else {
                    report.sourceProblem = "no_store"
                    return .done(record(.unreadableSource("no store"), attempt: attempt.migration, digest: digest,
                                        source: source))
                }
                let stored: DataCoreLegacyExport.StoreRead
                do {
                    stored = try DataCoreLegacyExport.storeRecords(sealedStore: store)
                } catch {
                    report.sourceProblem = "unreadable_store"
                    if case DataCoreLegacyExport.Problem.unreadableStore(let name) = error {
                        report.errorDomain = DataCoreImportReport.sanitized(name)
                    } else {
                        report.name(error)
                    }
                    return .done(record(.unreadableSource(String(describing: error)), attempt: attempt.migration,
                                        digest: digest, source: source))
                }
                marker.outOfScopeRows = stored.outOfScopeRows
                writeMarker(marker)
                let notCarried = stored.outOfScopeRows.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
                note("[PhiDataCore] legacy import: rows left to the host's carry-over after the activation: \(notCarried.joined(separator: ", "))")
                let parts = try DataCoreLegacyExport.fileRecords(sealed)
                let defaults = try DataCoreLegacyExport.defaultRecords(account: sealedAccountDefaults(),
                                                                       device: sealedDeviceDefaults(sealed))
                export = try DataCoreLegacyExport.build(records: stored.records + parts.records + defaults.records,
                                                        files: parts.files, defaults: defaults.entries,
                                                        migration: attempt.migration,
                                                        sourceDigest: attempt.source.digest)
                try writeExport(export, attempt.migration)
                marker.outcome = "exported"
                writeMarker(marker)
            }
        } catch {
            report.fail("host_error", error)
            return .done(record(.failed("export: \(type(of: error))"), attempt: attempt.migration, digest: digest,
                                source: source))
        }
        report.rows = export.counts
        return ask(client, .submitManifest(.with {
            $0.migration = attempt.migration
            $0.manifest = export.manifest
        }))
    }

    /// `Sealed`: submit the chunks that the status does not list as staged,
    /// then build.
    private func submitChunks(_ client: CoreClient, attempt: Phi_Host_V1_MigrationAttempt,
                              status: Phi_Host_V1_MigrationStatus, digest: Data, source: DataCoreLegacySource) -> Step {
        guard let export = try? readExport(attempt.migration), export.digest == attempt.exportDigest else {
            // The host's export files are gone or another export's: the
            // attempt cannot go on; begin again.
            return abort(client, attempt.migration)
        }
        report.rows = export.counts
        let staged = Set(status.export.staged)
        for (index, chunk) in export.chunks.enumerated() where !staged.contains(UInt32(index)) {
            if isStopped() { return .done(.stopped) }
            let step = ask(client, .importChunk(.with {
                $0.migration = attempt.migration
                $0.exportDigest = attempt.exportDigest
                $0.index = UInt32(index)
                $0.chunk = chunk
            }))
            guard case .status = step else { return step }
        }
        return ask(client, .buildTarget(.with {
            $0.migration = attempt.migration
            $0.exportDigest = attempt.exportDigest
        }))
    }

    private func verify(_ client: CoreClient, attempt: Phi_Host_V1_MigrationAttempt, digest: Data,
                        source: DataCoreLegacySource) -> Step {
        let step = ask(client, .verifyTarget(.with {
            $0.migration = attempt.migration
            $0.exportDigest = attempt.exportDigest
        }))
        if case .done(let outcome) = step, outcome.isHopeless {
            return .done(record(outcome, attempt: attempt.migration, digest: digest, source: source))
        }
        return step
    }

    /// `Retained`: the account's claim names the import, and the host's
    /// sealed copy and export files go (the original legacy files stay).
    /// Before the claim, the sealed copy of the legacy store moves to the
    /// carry-over of the tab archives, which reads it once the claim names
    /// the import and removes it when done (`DataCoreArchiveCarryOver`).
    private func finish(_ migration: Data) -> Step {
        reached(.claim)
        DataCoreArchiveCarryOver.keepSealedCopy(
            attemptDirectory(migration).appendingPathComponent("sealed", isDirectory: true),
            accountDirectory: accountDirectory, fileManager: fileManager)
        let claim = core.appendingPathComponent(DataCoreAdmission.claimFileName)
        do {
            try Data("{\"imported_migration\":\"\(hex(migration))\"}\n".utf8).write(to: claim, options: .atomic)
        } catch {
            report.fail("host_error", error)
            return .done(.failed("claim: \(type(of: error))"))
        }
        // Nothing of the host's but the marker stays here: this attempt's
        // export, an earlier attempt's files that an abort left, and the seal
        // of the account's defaults.
        for name in (try? fileManager.contentsOfDirectory(atPath: work.path)) ?? [] where name != "marker.json" {
            try? fileManager.removeItem(at: work.appendingPathComponent(name))
        }
        if var marker = readMarker() {
            marker.outcome = Outcome.activated.tag
            writeMarker(marker)
        }
        return .done(.activated)
    }

    /// Aborts the attempt `migration` and, once the core took the abort,
    /// removes its sealed copy and export files (the legacy files are never
    /// touched).
    private func abort(_ client: CoreClient, _ migration: Data) -> Step {
        let step = ask(client, .abort(.with { $0.migration = migration }))
        if case .status = step {
            try? fileManager.removeItem(at: attemptDirectory(migration))
        }
        return step
    }

    /// Submits one migration step and waits for its answer: the status after
    /// it, or the outcome that ends the run.
    private func ask(_ client: CoreClient, _ step: Phi_Host_V1_MigrationRequest.OneOf_Step) -> Step {
        reached(Self.reportStep(of: step))
        let ticket: UInt64
        do {
            ticket = try client.submit(.with { $0.migration = .with { $0.step = step } })
        } catch {
            report.fail("not_submitted", error)
            return .done(.failed("submit: \(type(of: error))"))
        }
        while true {
            let event: Phi_Host_V1_Event?
            do { event = try client.poll(waitMs: 200) } catch {
                report.fail("not_polled", error)
                return .done(.failed("poll: \(type(of: error))"))
            }
            guard let event else { continue }
            guard case .completed(let completed)? = event.kind, completed.ticket == ticket else { continue }
            guard case .migration(let answer)? = completed.result else {
                report.fail("not_taken")
                return .done(.failed("the step was not taken"))
            }
            switch answer.outcome {
            case .done:
                guard answer.hasStatus else {
                    report.fail("no_status")
                    return .done(.failed("no status"))
                }
                noteAnswer(to: step, answer.status.attempt)
                return .status(answer.status)
            case .targetNotMountable:
                report.mountRefusal = answer.mountRefusal
                return .done(.waitsForSyncImport)
            case .verificationFailed:
                report.fail("verification_failed")
                for mismatch in answer.mismatches {
                    report.mismatches["\(mismatch.entity).\(mismatch.property)", default: 0] += mismatch.count
                }
                let names = answer.mismatches.map { "\($0.entity).\($0.property):\($0.count)" }
                return .done(.failed("verification: \(names.joined(separator: ","))"))
            case .invalidExport:
                report.fail("invalid_export")
                report.exportProblem = answer.problem
                return .done(.failed("invalid export: \(answer.problem)"))
            default:
                report.fail("answer_\(DataCoreImportReport.tag(answer.outcome))")
                return .done(.failed("\(answer.outcome)"))
            }
        }
    }

    private func waitForSession(_ client: CoreClient) -> Phi_Host_V1_MigrationStatus? {
        while !isStopped() {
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

    /// Closes the session; the journal keeps where the run stopped.
    private func close(_ client: CoreClient) {
        try? client.beginClose()
        for _ in 0..<100 {
            if (try? client.joinClose(waitMs: 100)) != nil { return }
        }
    }

    // MARK: Host files

    private func writeExport(_ export: DataCoreLegacyExport.Export, _ migration: Data) throws {
        let directory = attemptDirectory(migration).appendingPathComponent("export", isDirectory: true)
        try? fileManager.removeItem(at: directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, chunk) in export.chunks.enumerated() {
            try chunk.write(to: directory.appendingPathComponent(String(format: "chunk-%05d.bin", index)),
                            options: .atomic)
        }
        // The manifest last: its presence marks a complete export.
        try export.manifest.write(to: directory.appendingPathComponent("manifest.bin"), options: .atomic)
    }

    private func readExport(_ migration: Data) throws -> DataCoreLegacyExport.Export? {
        let directory = attemptDirectory(migration).appendingPathComponent("export", isDirectory: true)
        guard let manifestBytes = try? Data(contentsOf: directory.appendingPathComponent("manifest.bin")) else {
            return nil
        }
        let manifest = try Phi_Host_V1_LegacyExportManifest(serializedBytes: manifestBytes)
        var chunks: [Data] = []
        for (index, entry) in manifest.chunks.enumerated() {
            let bytes = try Data(contentsOf: directory.appendingPathComponent(String(format: "chunk-%05d.bin", index)))
            guard DataCoreLegacyExport.sha256(bytes) == entry.digest else { return nil }
            chunks.append(bytes)
        }
        return DataCoreLegacyExport.Export(manifest: manifestBytes, digest: DataCoreLegacyExport.sha256(manifestBytes),
                                           chunks: chunks,
                                           counts: Dictionary(manifest.counts.map { ($0.kind, $0.count) },
                                                              uniquingKeysWith: +))
    }

    // MARK: The seals of the defaults

    private static let sealPrefixes = ["account-defaults-", "device-defaults-"]

    /// The seal of the account's listed defaults for this run's source, in
    /// the host's migration directory.
    private var accountSealURL: URL {
        work.appendingPathComponent("account-defaults-\(hex(fileDigest)).plist")
    }

    /// The seal of the device's listed defaults for this run's source.
    private var deviceSealURL: URL {
        work.appendingPathComponent("device-defaults-\(hex(fileDigest)).plist")
    }

    /// Seals the defaults keys that format 1 carries, unless a seal of this
    /// source exists: the account's as the live preference file
    /// (`AccountUserDefaults`: `defaults/account_defaults.plist`) holds them
    /// now, and the device's as their persistent domain holds them now (the
    /// coordinator's ruling R8), taken from the device-level seal
    /// (`DataCoreDeviceDefaultsSeal`, ruling of 2026-12-03). The first
    /// discovery of a source fixes them,
    /// and nothing the app writes afterwards reaches the export. The seals
    /// are named by the digest of the source's files: a changed source (a
    /// legacy client wrote the store since) is a new source and is sealed
    /// anew, and the seals of another source are removed. A seal of the
    /// account's defaults that an earlier build made without the device's
    /// is kept, and the device's is added. A missing account file seals no
    /// keys; an unreadable one seals nothing and fails the run, which the
    /// next bind tries again. Returns the device's seal.
    private func sealDefaults() throws -> URL {
        let names = (try? fileManager.contentsOfDirectory(atPath: work.path)) ?? []
        let current = [accountSealURL.lastPathComponent, deviceSealURL.lastPathComponent]
        for name in names where Self.sealPrefixes.contains(where: { name.hasPrefix($0) }) && name.hasSuffix(".plist")
            && !current.contains(name) {
            try? fileManager.removeItem(at: work.appendingPathComponent(name))
        }
        if !fileManager.fileExists(atPath: accountSealURL.path) {
            let file = accountDirectory.appendingPathComponent("defaults", isDirectory: true)
                .appendingPathComponent("account_defaults.plist")
            var listed: [String: Any] = [:]
            if fileManager.fileExists(atPath: file.path) {
                let data = try Data(contentsOf: file)
                guard let all = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { throw DataCoreLegacyExport.Problem.unreadableDefault }
                for key in DataCoreLegacyExport.accountDefaultsKeys {
                    if let value = all[key] { listed[key] = value }
                }
            }
            try PropertyListSerialization.data(fromPropertyList: listed, format: .binary, options: 0)
                .write(to: accountSealURL, options: .atomic)
        }
        // The device's: from the device-level seal; from the live domain only
        // when that seal is absent or unreadable, and then never with
        // `phi.sync.cursorAccount`. A per-source seal without the mark was
        // taken from the live domain by an earlier build of the branch and is
        // replaced.
        let marked = (try? Data(contentsOf: deviceSealURL))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            .map { $0[DataCoreDeviceDefaultsSeal.sourceMark] as? Bool == true } ?? false
        if !marked {
            let seal = DataCoreDeviceDefaultsSeal.sourceSeal(
                dataRoot: DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: accountDirectory),
                persistentDomain: devicePersistentDomain)
            try PropertyListSerialization.data(fromPropertyList: seal, format: .binary, options: 0)
                .write(to: deviceSealURL, options: .atomic)
        }
        return deviceSealURL
    }

    /// The sealed account defaults of this run's source. A seal that cannot
    /// be read is removed, so that the next bind seals the live file again,
    /// and the run fails.
    private func sealedAccountDefaults() throws -> [String: Any] {
        try readSeal(at: accountSealURL, removing: accountSealURL)
    }

    /// The device's defaults in the sealed copy of the source. One that
    /// cannot be read removes the seal in the migration directory, so that
    /// the next bind seals the device's defaults again (a new source digest,
    /// so a new attempt), and the run fails.
    private func sealedDeviceDefaults(_ sealed: DataCoreLegacySource) throws -> [String: Any] {
        guard let copy = sealed.deviceDefaults else { throw DataCoreLegacyExport.Problem.unreadableDefault }
        return try readSeal(at: copy, removing: deviceSealURL)
    }

    private func readSeal(at url: URL, removing seal: URL) throws -> [String: Any] {
        do {
            let data = try Data(contentsOf: url)
            guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { throw DataCoreLegacyExport.Problem.unreadableDefault }
            return values
        } catch {
            try? fileManager.removeItem(at: seal)
            throw error
        }
    }

    private func readMarker() -> Marker? {
        (try? Data(contentsOf: markerURL)).flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }
    }

    private func writeMarker(_ marker: Marker) {
        if let data = try? JSONEncoder().encode(marker) {
            try? data.write(to: markerURL, options: .atomic)
        }
    }

    private func record(_ outcome: Outcome, attempt: Data, digest: Data, source: DataCoreLegacySource) -> Outcome {
        var marker = readMarker().flatMap { $0.migration == hex(attempt) ? $0 : nil }
            ?? Marker(migration: hex(attempt), outcome: "", appBuild: appBuild, sourceDigest: hex(digest),
                      foundFormat: nil, otherSyncEntries: source.otherSyncEntries)
        marker.outcome = outcome.tag
        marker.appBuild = appBuild
        marker.sourceDigest = hex(digest)
        writeMarker(marker)
        return outcome
    }

    /// What the core changed or left out to import the store as the legacy
    /// client showed it (ABI 1.70): rules, kinds and counts, never content.
    private func noteDispositions(_ attempt: Phi_Host_V1_MigrationAttempt) {
        guard !attempt.dispositions.isEmpty else { return }
        let entries = attempt.dispositions.map { "\($0.reason):\($0.record):\($0.action):\($0.count)" }
        note("[PhiDataCore] legacy import of account \(storageID): dispositions \(entries.joined(separator: " "))")
    }

    /// How what the import shows differs from what the legacy client showed
    /// (ABI 1.70). It never stops the import.
    private func noteShownComparison(_ attempt: Phi_Host_V1_MigrationAttempt) {
        guard attempt.hasShownComparison, !attempt.shownComparison.differences.isEmpty else { return }
        let entries = attempt.shownComparison.differences.map { "\($0.surface):\($0.kind):\($0.count)" }
        note("[PhiDataCore] legacy import of account \(storageID): shown differences "
            + entries.joined(separator: " "))
    }

    // MARK: The report

    /// The run begins: marks it as running, and reports once that the run
    /// before never ended by itself.
    private func beginReport() {
        var memory = DataCoreImportReportMemory.read(at: reportURL, appBuild: appBuild, source: hex(fileDigest))
        if let last = memory.running {
            memory.interruptedRuns += 1
            var interrupted = DataCoreImportReport()
            interrupted.outcome = .interrupted
            interrupted.step = DataCoreImportReport.Step(rawValue: last) ?? .discovery
            interrupted.interruptedRuns = memory.interruptedRuns
            interrupted.sourceBytes = report.sourceBytes
            interrupted.hasSyncState = report.hasSyncState
            if memory.isNews(interrupted.end) { onReport(interrupted) }
        }
        report.interruptedRuns = memory.interruptedRuns
        memory.running = report.step.rawValue
        memory.write(to: reportURL)
        self.memory = memory
    }

    /// The run reached `step`: remembered, so that a run that never ends by
    /// itself can be told by the next one.
    private func reached(_ step: DataCoreImportReport.Step) {
        guard report.step != step else { return }
        report.step = step
        memory?.running = step.rawValue
        memory?.write(to: reportURL)
    }

    private static func reportStep(of step: Phi_Host_V1_MigrationRequest.OneOf_Step) -> DataCoreImportReport.Step {
        switch step {
        case .begin: return .begin
        case .submitManifest: return .manifest
        case .importChunk: return .chunks
        case .buildTarget: return .build
        case .verifyTarget: return .verify
        case .activateTarget: return .activate
        case .abort: return .abort
        default: return .session
        }
    }

    /// What the core says only in the answer to one step: which rules refused
    /// what and what the import changed (the build), and how what it shows
    /// differs (the verification).
    private func noteAnswer(to step: Phi_Host_V1_MigrationRequest.OneOf_Step, _ attempt: Phi_Host_V1_MigrationAttempt) {
        switch step {
        case .buildTarget:
            report.refusalDetails = attempt.refusalDetails
            report.dispositions = attempt.dispositions
        case .verifyTarget:
            report.shownDifferences = attempt.hasShownComparison ? attempt.shownComparison.differences : nil
        default:
            break
        }
    }

    /// The run ended: hands its report out unless this build reported the
    /// same end of this source before.
    private func finishReport(_ outcome: Outcome) {
        switch outcome {
        case .activated: report.outcome = .completed
        case .needsRepair: report.outcome = .refused
        case .waitsForSyncImport: report.outcome = .notMountable
        case .unreadableSource: report.outcome = .sourceUnreadable
        case .failed: report.outcome = .failed
        case .stopped: break
        }
        // The marker has what an earlier run of this attempt read of the store.
        if let marker = readMarker(), marker.migration == hex(attemptID) {
            report.storeFormat = marker.foundFormat
            report.otherSyncEntries = marker.otherSyncEntries
            report.outOfScopeRows = marker.outOfScopeRows ?? [:]
        }
        // The activation removed the memory with the driver's other files, and
        // the claim keeps the import from running again.
        if outcome == .activated { return onReport(report) }
        var memory = self.memory
            ?? DataCoreImportReportMemory.read(at: reportURL, appBuild: appBuild, source: hex(fileDigest))
        memory.running = nil
        let reports = outcome != .stopped && memory.isNews(report.end)
        try? fileManager.createDirectory(at: work, withIntermediateDirectories: true)
        memory.write(to: reportURL)
        if reports { onReport(report) }
    }

    private func log(_ outcome: Outcome) -> Outcome {
        note("[PhiDataCore] legacy import of account \(storageID): \(outcome)")
        return outcome
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// Which import of an account's legacy data may act on the account's state:
/// at most one runs, and one that a close stopped changes nothing any more,
/// also when it ends after a later one began. The owner's lock guards it.
struct DataCoreImportTurn {
    private(set) var runs = false
    private var number = 0

    /// The number of a new import, or nil while one runs.
    mutating func begin() -> Int? {
        guard !runs else { return nil }
        runs = true
        number += 1
        return number
    }

    /// A close stops the import that runs.
    mutating func stop() {
        runs = false
        number += 1
    }

    /// The import `ended`: whether it is still the one that runs. After it a
    /// new one may begin.
    mutating func end(_ ended: Int) -> Bool {
        guard runs, ended == number else { return false }
        runs = false
        return true
    }
}
