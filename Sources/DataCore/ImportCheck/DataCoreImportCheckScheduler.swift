// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation
import PostHog

/// When the import check runs in the app (docs/data-core-import-check.md):
/// a few minutes after a signed-in account is bound, off the main thread at
/// utility priority, one run at a time. A sign-out, another account or the
/// app's termination cancels a run, which then cleans up and reports nothing.
/// Started from `AppController` in builds with `PHI_DATA_CORE_IMPORT_CHECK`;
/// it runs only when PostHog is configured, or, in a DEBUG build, when the
/// local trigger was asked for (`DataCoreImportCheckLocalTrigger`).
final class DataCoreImportCheckScheduler {
    static let shared = DataCoreImportCheckScheduler()

    /// The wait after a bind before a check starts.
    static let delay: TimeInterval = 5 * 60

    private let queue = DispatchQueue(label: "com.phibrowser.dataCoreImportCheck", qos: .utility)
    private let lock = NSLock()
    /// Raised by every change of the bound account; a run whose generation
    /// is no longer current is cancelled.
    private var generation = 0
    private var scheduledAccountID: String?
    private var pending: DispatchWorkItem?
    private var started = false
    private var observers: [NSObjectProtocol] = []
    #if DEBUG
    private var localRequest: DataCoreImportCheckLocalTrigger.Request?
    #endif

    private static var workRoot: URL {
        URL(fileURLWithPath: FileSystemUtils.cacheDirctory(), isDirectory: true)
            .appendingPathComponent("data-core-import-check", isDirectory: true)
    }

    /// Starts following the bound account when the check can report: PostHog
    /// is configured, or a DEBUG build was launched with the local trigger.
    /// Main thread, once per launch.
    func start(postHogConfigured: Bool) {
        precondition(Thread.isMainThread)
        guard !started else { return }
        #if DEBUG
        localRequest = DataCoreImportCheckLocalTrigger.launchRequest(workRoot: Self.workRoot)
        guard postHogConfigured || localRequest != nil else { return }
        if localRequest != nil { AppLogInfo("[ImportCheck] local trigger: a run follows the account's bind") }
        #else
        guard postHogConfigured else { return }
        #endif
        started = true
        let root = Self.workRoot
        queue.async { DataCoreImportCheck.removeStaleWork(in: root) }
        let center = NotificationCenter.default
        for name in [Notification.Name.mainAccountChanged, .browserAccessStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.accountMayHaveChanged()
            })
        }
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            self?.applicationWillTerminate()
        })
        accountMayHaveChanged()
    }

    /// The signed-in account whose data the browser shows, once the guest
    /// promotion and the guest recovery are settled; nil for the guest.
    private func boundAccount() -> Account? {
        guard ApplicationState.shared.isAuthenticated,
              let account = AccountController.shared.account,
              account.userID != Account.defaultUid else { return nil }
        return account
    }

    private func accountMayHaveChanged() {
        let account = boundAccount()
        lock.lock()
        defer { lock.unlock() }
        guard account?.userID != scheduledAccountID else { return }
        generation += 1
        pending?.cancel()
        pending = nil
        scheduledAccountID = account?.userID
        guard let account else { return }
        let mine = generation
        let accountID = account.userID
        let directory = account.userDataStorage
        let item = DispatchWorkItem { [weak self] in
            self?.run(accountID: accountID, directory: directory, generation: mine)
        }
        pending = item
        var delay = Self.delay
        #if DEBUG
        if localRequest != nil { delay = DataCoreImportCheckLocalTrigger.delay }
        #endif
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == self.generation
    }

    private func run(accountID: String, directory: URL, generation: Int) {
        guard isCurrent(generation) else { return }
        var environment = Self.liveEnvironment()
        #if DEBUG
        if let localRequest {
            environment = DataCoreImportCheckLocalTrigger.environment(environment, request: localRequest)
        }
        #endif
        let check = DataCoreImportCheck(environment: environment)
        let result = check.perform(accountID: accountID, accountDirectory: directory,
                                   dataRoot: URL(fileURLWithPath: FileSystemUtils.phiBrowserDataDirectory(),
                                                 isDirectory: true),
                                   isCancelled: { [weak self] in !(self?.isCurrent(generation) ?? false) })
        if case .silent(let reason) = result {
            AppLogInfo("[ImportCheck] not run: \(reason)")
        }
    }

    /// The app ends: a run in progress is cancelled, and its in-progress mark
    /// is cleared so that the next launch checks again instead of reporting
    /// an interrupted run (which is kept for a crash).
    private func applicationWillTerminate() {
        lock.lock()
        generation += 1
        pending?.cancel()
        pending = nil
        lock.unlock()
        var memory = DataCoreImportCheck.Memory(.standard)
        if memory.running != nil {
            memory.running = nil
            memory.save()
        }
    }

    private static func liveEnvironment() -> DataCoreImportCheck.Environment {
        DataCoreImportCheck.Environment(
            defaults: .standard,
            capture: { event, properties in PostHogSDK.shared.capture(event, properties: properties) },
            // An operational switch, not an experiment: read without an
            // exposure event, and off unless the flag is known and enabled.
            isRemotelyEnabled: {
                PostHogSDK.shared.isFeatureEnabled(DataCoreImportCheck.featureFlagKey, sendFeatureFlagEvent: false)
            },
            guestMigrationPending: {
                // A journal that cannot be read counts as pending.
                (try? GuestDataMigrationJournalStore.live.load()).map { $0 != nil } ?? true
            },
            availableCapacity: { url in
                var probe = url
                while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
                    probe.deleteLastPathComponent()
                }
                let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForOpportunisticUsageKey])
                return values?.volumeAvailableCapacityForOpportunisticUsage
            },
            devicePersistentDomain: DataCoreDeviceDefaultsSeal.appPersistentDomain,
            backend: KeyEnvelopeAPIClient.syncBaseURL.contains(".stag.") ? "staging" : "production",
            appBuild: SystemUtils.appVersionWithBuild,
            workRoot: workRoot,
            note: { AppLogInfo($0) })
    }
}
