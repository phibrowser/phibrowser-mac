// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// Where the core's sync of the mounted store stands, as the app shows it
/// (docs/phi-data-core.md, "The sync status"): the nine states of the core's
/// unlock (`AccountSession.onSyncStatus`, ABI 1.38; `deviceKeyUnavailable`
/// since ABI 1.67) and `notStarted` before
/// the first one. The core reports nothing else yet: no time of the last
/// success, no round in progress, no problem and no counts, so nothing here
/// claims them ("On" is not "Up to date").
enum DataCoreSyncState: Equatable, Sendable, CaseIterable {
    /// No unlock runs for this mount (a store that is not paired, the guest,
    /// the open-source build), or no mount.
    case notStarted
    case unlocking
    case resolving
    case ready
    case waiting
    case needsJoin
    case notSignedIn
    case deviceKeyMissing
    case stopped
    /// The Keychain could not be read now, so whether this Mac has its key is
    /// not known; the unlock ended and nothing of the key changed. Only a new
    /// unlock (`AccountDataCore.startSync`) reads it again.
    case deviceKeyUnavailable

    init(_ status: Phi_Host_V1_SyncStatus?) {
        switch status {
        case .unlocking?: self = .unlocking
        case .resolving?: self = .resolving
        case .ready?: self = .ready
        case .waiting?: self = .waiting
        case .needsJoin?: self = .needsJoin
        case .notSignedIn?: self = .notSignedIn
        case .deviceKeyMissing?: self = .deviceKeyMissing
        case .stopped?: self = .stopped
        case .deviceKeyUnavailable?: self = .deviceKeyUnavailable
        case nil, .unspecified?, .UNRECOGNIZED(_)?: self = .notStarted
        }
    }

    /// The status line of the Sync pane.
    var title: String {
        switch self {
        case .notStarted:
            NSLocalizedString("sync.core.status.notStarted", value: "Sync is off on this Mac",
                              comment: "Sync settings - status when sync was not started on this Mac")
        case .unlocking:
            NSLocalizedString("sync.core.status.unlocking", value: "Connecting to your account…",
                              comment: "Sync settings - status while this Mac and its keys are checked with the account")
        case .resolving:
            NSLocalizedString("sync.core.status.resolving", value: "Preparing your profiles…",
                              comment: "Sync settings - status while this Mac's profiles are matched with the account's")
        case .ready:
            NSLocalizedString("sync.core.status.ready", value: "Sync is on",
                              comment: "Sync settings - status when sync runs on this Mac")
        case .waiting:
            NSLocalizedString("sync.core.status.waiting", value: "Sync will try again",
                              comment: "Sync settings - status after a failed attempt, retried automatically")
        case .needsJoin:
            NSLocalizedString("sync.core.status.needsJoin", value: "This Mac isn’t set up for sync",
                              comment: "Sync settings - status when this Mac is not or no longer part of the account's sync")
        case .notSignedIn:
            NSLocalizedString("sync.core.status.notSignedIn", value: "Your sign-in wasn’t accepted",
                              comment: "Sync settings - status when the sync service refused the account's sign-in")
        case .deviceKeyMissing:
            NSLocalizedString("sync.core.status.deviceKeyMissing", value: "This Mac’s sync key is missing",
                              comment: "Sync settings - status when this Mac's private sync key is not available")
        case .stopped:
            NSLocalizedString("sync.core.status.stopped", value: "Sync stopped",
                              comment: "Sync settings - status when sync stopped because this Mac's setup changed")
        case .deviceKeyUnavailable:
            NSLocalizedString("sync.core.status.deviceKeyUnavailable", value: "Phi can’t read this Mac’s sync key right now",
                              comment: "Sync settings - status when this Mac's private sync key could not be read for now, for example because the keychain is locked")
        }
    }

    /// The line under the status.
    var detail: String {
        switch self {
        case .notStarted:
            NSLocalizedString("sync.core.detail.notStarted", value: "Nothing is synced from or to this Mac.",
                              comment: "Sync settings - detail when sync was not started on this Mac")
        case .unlocking, .resolving:
            NSLocalizedString("sync.core.detail.starting", value: "Sync starts when this is done.",
                              comment: "Sync settings - detail while sync starts")
        case .ready:
            NSLocalizedString("sync.core.detail.ready", value: "Changes are sent and received automatically.",
                              comment: "Sync settings - detail when sync runs")
        case .waiting:
            NSLocalizedString("sync.core.detail.waiting", value: "The last attempt didn’t finish. Phi tries again by itself.",
                              comment: "Sync settings - detail after a failed attempt")
        case .needsJoin:
            NSLocalizedString("sync.core.detail.needsJoin", value: "Nothing is synced until this Mac is set up again.",
                              comment: "Sync settings - detail when this Mac must be set up for sync")
        case .notSignedIn:
            NSLocalizedString("sync.core.detail.notSignedIn", value: "Sign in again to sync.",
                              comment: "Sync settings - detail when the sync service refused the sign-in")
        case .deviceKeyMissing:
            NSLocalizedString("sync.core.detail.deviceKeyMissing",
                              value: "Nothing is synced. Remove this Mac or reset sync, then set it up again.",
                              comment: "Sync settings - detail when this Mac's private sync key is missing: the way out")
        case .stopped:
            NSLocalizedString("sync.core.detail.stopped", value: "Nothing is synced until this Mac is set up again.",
                              comment: "Sync settings - detail when sync ended and needs a new setup")
        case .deviceKeyUnavailable:
            NSLocalizedString("sync.core.detail.deviceKeyUnavailable", value: "Unlock your keychain and try again.",
                              comment: "Sync settings - detail when this Mac's private sync key could not be read for now: the way out, next to a Try Again button")
        }
    }

    /// Whether the status row offers Try Again, which asks for a new unlock
    /// (`AccountDataCore.startSync`): only when the Keychain could not be
    /// read, the one state that the core ends without a retry of its own and
    /// that a new unlock can clear without a setup, a removal or a reset.
    var offersUnlockRetry: Bool { self == .deviceKeyUnavailable }
}

/// Which of the cleanup actions on this Mac the Sync pane offers (step A7b;
/// widened for the import of a synced legacy account, M6-4, the coordinator's
/// rulings of 2026-12-03). The core decides whether a work is admitted and its
/// answers keep their messages; this only decides what the pane shows.
enum DataCoreCleanupOffer {
    /// "Remove This Mac…" and "Reset…": while sync is on; at a missing key,
    /// where the core's removal (beside another active device) or reset
    /// completes and mints the new key over the absence, after which the
    /// setup row joins or sets up (core M6-4 fix B, the coordinator's ruling
    /// B1); and while sync is off on a Mac that the account's device list
    /// (the one the pane already reads, `listDevices`) shows as this Mac and
    /// active, such as an imported first device whose recovery code was not
    /// confirmed, for which the reset is the way out without the code.
    /// Without a listed answer that case offers nothing. Not at "needs join":
    /// there the setup row's join by recovery code is the way, which the
    /// core admits directly over an enrollment that ended (core M6-4 fix A).
    static func removeAndReset(state: DataCoreSyncState, devices: [Phi_Host_V1_AccountDevice]?) -> Bool {
        switch state {
        case .ready, .deviceKeyMissing:
            return true
        case .notStarted:
            return devices?.contains { $0.thisDevice && $0.status == .active } ?? false
        // Not while the Keychain cannot be read: whether this Mac's key is
        // gone is not known, and the way out is reading it again.
        case .unlocking, .resolving, .waiting, .needsJoin, .notSignedIn, .stopped, .deviceKeyUnavailable:
            return false
        }
    }

    /// "Set Up Again…": only while sync is on, as before.
    static func setUpAgain(state: DataCoreSyncState) -> Bool { state == .ready }
}

/// The latest sync state of one account's mounts, for the Sync pane. A mount
/// that closes takes its state with it: a later mount starts at `notStarted`,
/// and a status of an earlier mount that comes late is not taken. Any thread.
final class DataCoreSyncStatusFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var mount: Int?
    private var current = DataCoreSyncState.notStarted
    private var observers: [UUID: @Sendable (DataCoreSyncState) -> Void] = [:]

    init() {}

    var state: DataCoreSyncState { lock.withLock { current } }

    /// A mount begins: its state is `notStarted` until its first status.
    func begin(mount number: Int) { set(.notStarted, mount: number, begins: true) }

    /// A status of mount `number`.
    func take(_ status: Phi_Host_V1_SyncStatus, mount number: Int) {
        set(DataCoreSyncState(status), mount: number, begins: false)
    }

    /// The mount closed.
    func end() {
        let notify = lock.withLock { () -> [@Sendable (DataCoreSyncState) -> Void] in
            mount = nil
            guard current != .notStarted else { return [] }
            current = .notStarted
            return Array(observers.values)
        }
        notify.forEach { $0(.notStarted) }
    }

    /// Calls `observer` with the state now and at each change, on the thread
    /// of the change; the returned token removes it.
    func observe(_ observer: @escaping @Sendable (DataCoreSyncState) -> Void) -> DataCoreSyncStatusObservation {
        let id = UUID()
        let now = lock.withLock { () -> DataCoreSyncState in
            observers[id] = observer
            return current
        }
        observer(now)
        return DataCoreSyncStatusObservation { [weak self] in
            guard let self else { return }
            self.lock.withLock { _ = self.observers.removeValue(forKey: id) }
        }
    }

    private func set(_ state: DataCoreSyncState, mount number: Int, begins: Bool) {
        let notify = lock.withLock { () -> [@Sendable (DataCoreSyncState) -> Void] in
            if begins { mount = number } else if mount != number { return [] }
            guard current != state else { return [] }
            current = state
            return Array(observers.values)
        }
        notify.forEach { $0(state) }
    }
}

/// Removes an observer of `DataCoreSyncStatusFeed` when cancelled or released.
final class DataCoreSyncStatusObservation: @unchecked Sendable {
    private var cancelAction: (() -> Void)?

    init(_ cancel: @escaping () -> Void) { cancelAction = cancel }

    func cancel() {
        cancelAction?()
        cancelAction = nil
    }

    deinit { cancel() }
}

/// Whether a deletion in the mounted store reaches the account's other devices
/// (the synced-deletion notice of the delete confirmations): the store syncs
/// (an account's store in a build with sign-in) and its sync status says that
/// it is enrolled, the rule of the launch snapshot (`DataCoreLaunchAnalytics.paired`).
/// A paired store's Profiles and user Spaces belong to the account, or are
/// registered with it by the next rounds.
enum DataCoreDeletionNotice {
    static func reachesOtherDevices(state: DataCoreSyncState, syncs: Bool) -> Bool {
        syncs && DataCoreLaunchAnalytics.paired(state) == true
    }

    /// For a Profile, the store must also map it to a Profile of the account
    /// (`inAccount`), as the dev line asked for its account identity: a
    /// Profile kept for the agents (device-only), one that is leaving the
    /// account, one not registered yet and one the store does not hold stay
    /// on this Mac, and their deletion reaches no other device.
    static func reachesOtherDevices(profile: DataCoreProfileValue?, state: DataCoreSyncState, syncs: Bool) -> Bool {
        guard let profile, profile.inAccount, !profile.deviceOnly, !profile.leavingAccount else { return false }
        return reachesOtherDevices(state: state, syncs: syncs)
    }
}
