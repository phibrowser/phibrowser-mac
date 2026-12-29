// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The lines that the Sync pane shows for the core's reduced sync report
/// (ABI 1.40; docs/phi-data-core.md, "The sync report (step A7a)"). The
/// core keeps the time of the last success per mount only, so before the
/// first success of this launch the pane says that none has finished since
/// Phi started instead of claiming a time. The wording is the legacy pane's
/// where a line means the same.
struct DataCoreSyncReportLines: Equatable, Sendable {
    /// "Up to date" or "Syncing…"; nil while a problem stands.
    var status: String?
    /// When the last round of this launch finished, or that none has.
    var lastSuccess: String
    /// The current problem, in the user's words.
    var problem: String?
    /// The device must be set up again: the pane offers the setup.
    var setupRequired: Bool

    static func make(_ report: Phi_Host_V1_SyncReport, time: (Date) -> String) -> DataCoreSyncReportLines {
        let lastSuccess = report.hasLastSuccessMs
            ? String(format: NSLocalizedString("sync.status.lastSuccessAt", value: "Last successful sync on this Mac: %@",
                                               comment: "Sync status - last successful sync time"),
                     time(Date(timeIntervalSince1970: TimeInterval(report.lastSuccessMs) / 1000)))
            : NSLocalizedString("sync.core.report.noSuccessYet",
                                value: "No sync has finished since Phi started. The time of the last sync isn’t kept between launches.",
                                comment: "Sync settings - before the first finished sync of this launch")
        let problem = message(report.problem, failedRounds: report.failedRounds)
        var status: String?
        if problem == nil, report.problem != .unnamedFailure {
            status = report.roundRunning
                ? NSLocalizedString("sync.status.syncing", value: "Syncing…", comment: "Sync status - a round runs")
                : report.hasLastSuccessMs
                    ? NSLocalizedString("sync.status.upToDate", value: "Up to date", comment: "Sync status - everything synced")
                    : nil
        }
        return DataCoreSyncReportLines(status: status, lastSuccess: lastSuccess, problem: problem,
                                       setupRequired: report.setupRequired)
    }

    /// The message of a problem category; nil when there is none.
    static func message(_ problem: Phi_Host_V1_SyncProblem, failedRounds: UInt32) -> String? {
        switch problem {
        case .none, .unspecified, .UNRECOGNIZED(_):
            return nil
        case .offline:
            return NSLocalizedString("sync.status.offline", value: "Offline — changes will sync when connected",
                                     comment: "Sync status - offline")
        case .serviceError:
            return NSLocalizedString("sync.status.pause.failure.serverError", value: "The sync service returned an error.",
                                     comment: "Sync status - the sync service answered with an error")
        case .notSignedIn:
            return NSLocalizedString("sync.status.pause.failure.signInExpired", value: "Your sign-in needs to be renewed.",
                                     comment: "Sync status - the sync service refused the sign-in")
        case .deviceRemoved:
            return NSLocalizedString("sync.core.report.deviceRemoved",
                                     value: "This Mac was removed from your account’s sync. Set it up again to sync.",
                                     comment: "Sync settings - the service no longer knows this Mac")
        case .deviceKeyMissing:
            return NSLocalizedString("sync.core.status.deviceKeyMissing", value: "This Mac’s sync key is missing",
                                     comment: "Sync settings - status when this Mac's private sync key is not available")
        case .deviceKeyUnavailable:
            // ABI 1.67: the Keychain could not be read now; not a missing key.
            return NSLocalizedString("sync.core.status.deviceKeyUnavailable", value: "Phi can’t read this Mac’s sync key right now",
                                     comment: "Sync settings - status when this Mac's private sync key could not be read for now, for example because the keychain is locked")
        case .resetRequired:
            return NSLocalizedString("sync.status.problem.resetRequired", value: "Sync needs to be reset",
                                     comment: "Sync status - the account was reset elsewhere")
        case .localStateMissing:
            // ABI 1.57: an item that no round can send for want of its local
            // state (the core's `SYNC_PROBLEM_LOCAL_STATE_MISSING`).
            return NSLocalizedString("sync.core.report.localStateMissing",
                                     value: "Some items on this Mac can’t be sent yet",
                                     comment: "Sync settings - items of this Mac that sync cannot send because their local data is incomplete")
        case .unnamedFailure:
            // The count is of rounds. It is zero when the unlock failed
            // before the first one: the status line says that sync tries again.
            guard failedRounds > 0 else { return nil }
            guard failedRounds > 1 else { return DataCoreSyncState.waiting.detail }
            return String(format: NSLocalizedString("sync.core.report.unnamedFailure",
                                                    value: "Sync didn’t finish %lld times in a row. Phi keeps trying.",
                                                    comment: "Sync settings - rounds that failed for a reason this Mac cannot name"),
                          Int64(failedRounds))
        }
    }
}

/// The latest sync report of one account's mounts, for the Sync pane, with
/// the same mount rule as `DataCoreSyncStatusFeed`: a mount that closes
/// takes its report with it. Any thread.
final class DataCoreSyncReportFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var mount: Int?
    private var current: Phi_Host_V1_SyncReport?
    private var observers: [UUID: @Sendable (Phi_Host_V1_SyncReport?) -> Void] = [:]

    init() {}

    var report: Phi_Host_V1_SyncReport? { lock.withLock { current } }

    func begin(mount number: Int) { set(nil, mount: number, begins: true) }

    func take(_ report: Phi_Host_V1_SyncReport, mount number: Int) { set(report, mount: number, begins: false) }

    func end() {
        let notify = lock.withLock { () -> [@Sendable (Phi_Host_V1_SyncReport?) -> Void] in
            mount = nil
            guard current != nil else { return [] }
            current = nil
            return Array(observers.values)
        }
        notify.forEach { $0(nil) }
    }

    func observe(_ observer: @escaping @Sendable (Phi_Host_V1_SyncReport?) -> Void) -> DataCoreSyncStatusObservation {
        let id = UUID()
        let now = lock.withLock { () -> Phi_Host_V1_SyncReport? in
            observers[id] = observer
            return current
        }
        observer(now)
        return DataCoreSyncStatusObservation { [weak self] in
            guard let self else { return }
            self.lock.withLock { _ = self.observers.removeValue(forKey: id) }
        }
    }

    private func set(_ report: Phi_Host_V1_SyncReport?, mount number: Int, begins: Bool) {
        let notify = lock.withLock { () -> [@Sendable (Phi_Host_V1_SyncReport?) -> Void] in
            if begins { mount = number } else if mount != number { return [] }
            guard current != report else { return [] }
            current = report
            return Array(observers.values)
        }
        notify.forEach { $0(report) }
    }
}

/// One line of the log when a round starts and when it ends, from the sync
/// report's `roundRunning`: the lines' times give how long a round took, and
/// the end names the problem category and the count of failed rounds. Any
/// thread.
final class DataCoreRoundLog: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var started = DispatchTime.now()
    private let note: @Sendable (String) -> Void

    init(note: @escaping @Sendable (String) -> Void) {
        self.note = note
    }

    func take(_ report: Phi_Host_V1_SyncReport) {
        let line = lock.withLock { () -> String? in
            guard report.roundRunning != running else { return nil }
            running = report.roundRunning
            if running {
                started = DispatchTime.now()
                return "sync round started"
            }
            return "sync round ended after \(DataCoreTiming.milliseconds(started, DispatchTime.now())) ms "
                + "(problem \(report.problem), failed rounds \(report.failedRounds))"
        }
        if let line { note(line) }
    }
}

/// Why an account's store is not in use now (the end state of the core's
/// mount policy, R-44: after its own retries the store is unavailable until
/// someone asks again). The Sync pane shows it with a retry.
enum DataCoreStoreProblem: Equatable, Sendable {
    /// The core may not take the account's directory: it holds data of an
    /// earlier version of Phi, or the directory cannot be used.
    case refused
    /// The mount failed: the store did not verify, is locked by another
    /// process or must be recovered.
    case mountFailed
    /// The mounted store's runtime ended without a close.
    case runtimeEnded
    /// The account's data of an earlier version of Phi is being imported
    /// (M6-6).
    case importing
    /// The import of the account's earlier data needs a repair that this
    /// version cannot make; the data is unchanged.
    case importNeedsRepair
    /// The core answered that the store imported from the account's earlier
    /// data would not mount (`TARGET_NOT_MOUNTABLE`); since core M6-4 an
    /// account that synced is imported with its sync state and does not end
    /// here. The data is unchanged.
    case importWaitsForSync
    /// The account's earlier data could not be imported; it is unchanged.
    case importFailed

    /// The line of the Sync pane.
    var message: String {
        switch self {
        case .refused:
            return NSLocalizedString(
                "sync.core.store.refused",
                value: "This account’s data on this Mac can’t be used by this version of Phi.",
                comment: "Sync settings - the account's local data directory was refused")
        case .mountFailed:
            return NSLocalizedString(
                "sync.core.store.mountFailed",
                value: "This account’s data on this Mac couldn’t be opened.",
                comment: "Sync settings - the account's local store failed to open")
        case .runtimeEnded:
            return NSLocalizedString(
                "sync.core.store.runtimeEnded",
                value: "This account’s data on this Mac stopped responding.",
                comment: "Sync settings - the account's local store ended unexpectedly")
        case .importing:
            return NSLocalizedString(
                "sync.core.store.importing",
                value: "Importing this account’s data from an earlier version of Phi…",
                comment: "Sync settings - the account's data of an earlier version is being imported")
        case .importNeedsRepair:
            return NSLocalizedString(
                "sync.core.store.importNeedsRepair",
                value: "This account’s data from an earlier version of Phi needs a repair that this version can’t make yet. Your data is unchanged.",
                comment: "Sync settings - the import of the account's earlier data was refused and needs a repair")
        case .importWaitsForSync:
            return NSLocalizedString(
                "sync.core.store.importWaitsForSync",
                value: "This account’s data from an earlier version of Phi can be imported by a later version. Your data is unchanged.",
                comment: "Sync settings - the account's earlier data holds items that this version does not import yet")
        case .importFailed:
            return NSLocalizedString(
                "sync.core.store.importFailed",
                value: "This account’s data from an earlier version of Phi couldn’t be imported. Your data is unchanged.",
                comment: "Sync settings - the import of the account's earlier data failed")
        }
    }
}

/// What the browser window's alert about the store (`AccountDataCore`'s
/// store alert) does when the store problem changes while it is shown.
enum DataCoreStoreAlertChange: Equatable, Sendable {
    /// The alert still tells the current problem.
    case keep
    /// The alert's text no longer holds: it closes by itself. `tellNext`
    /// says whether a later problem of this run is told again: after the
    /// note of an import that runs, the import's end is news (a failure must
    /// be seen); after a failure the alert stays once a run.
    case close(tellNext: Bool)

    /// The change for an alert that tells `shown` when the problem became
    /// `current` (nil: the store is in use).
    static func of(shown: DataCoreStoreProblem, current: DataCoreStoreProblem?) -> DataCoreStoreAlertChange {
        guard shown != current else { return .keep }
        return .close(tellNext: shown == .importing)
    }
}

/// The store problem of one account, for the Sync pane: set when an admission
/// refuses the store, a mount fails or a mounted runtime ends, and cleared by
/// the next mount that delivers its first data. A mount other than the latest
/// changes nothing. Any thread.
final class DataCoreStoreProblemFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var attempt = 0
    private var current: DataCoreStoreProblem?
    private var observers: [UUID: @Sendable (DataCoreStoreProblem?) -> Void] = [:]

    init() {}

    var problem: DataCoreStoreProblem? { lock.withLock { current } }

    /// A new attempt to open the store begins; its number goes to `set`.
    func begin() -> Int {
        lock.withLock {
            attempt += 1
            return attempt
        }
    }

    /// What the attempt ended with: a problem, or nil for a mounted store.
    func set(_ problem: DataCoreStoreProblem?, attempt number: Int) {
        let notify = lock.withLock { () -> [@Sendable (DataCoreStoreProblem?) -> Void] in
            guard number == attempt, current != problem else { return [] }
            current = problem
            return Array(observers.values)
        }
        notify.forEach { $0(problem) }
    }

    func observe(_ observer: @escaping @Sendable (DataCoreStoreProblem?) -> Void) -> DataCoreSyncStatusObservation {
        let id = UUID()
        let now = lock.withLock { () -> DataCoreStoreProblem? in
            observers[id] = observer
            return current
        }
        observer(now)
        return DataCoreSyncStatusObservation { [weak self] in
            guard let self else { return }
            self.lock.withLock { _ = self.observers.removeValue(forKey: id) }
        }
    }
}

