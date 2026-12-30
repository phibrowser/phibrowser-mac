// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation
import ServiceManagement
import CocoaLumberjackSwift

struct SentinelBrowserUpdateTerminationRequest: Equatable {
    static let notificationName = Notification.Name("com.phibrowser.sentinel.prepareForBrowserUpdate")
    static let reason = "browser_update_install"

    let requestID: String
    let sentinelBundleID: String
    let browserBundleID: String

    var userInfo: [String: String] {
        [
            "requestID": requestID,
            "browserBundleID": browserBundleID,
            "reason": Self.reason
        ]
    }

    static func make(
        sentinelBundleID: String,
        browserBundleID: String,
        requestID: String = UUID().uuidString
    ) -> SentinelBrowserUpdateTerminationRequest {
        SentinelBrowserUpdateTerminationRequest(
            requestID: requestID,
            sentinelBundleID: sentinelBundleID,
            browserBundleID: browserBundleID
        )
    }
}

struct SentinelOpenDashboardRequest: Equatable {
    static let notificationName = Notification.Name("com.phibrowser.sentinel.openDashboard.request")

    let requestID: String
    let sentinelBundleID: String
    let browserBundleID: String
    let section: String

    var userInfo: [String: String] {
        [
            "requestID": requestID,
            "browserBundleID": browserBundleID,
            "section": section
        ]
    }

    static func make(
        sentinelBundleID: String,
        browserBundleID: String,
        section: String,
        requestID: String = UUID().uuidString
    ) -> SentinelOpenDashboardRequest {
        SentinelOpenDashboardRequest(
            requestID: requestID,
            sentinelBundleID: sentinelBundleID,
            browserBundleID: browserBundleID,
            section: section
        )
    }
}

/// The Account Deleted Event: a fact broadcast, not a command. Phi announces
/// that the signed-in account has been deleted and its finalize has begun;
/// what Sentinel does in response is entirely Sentinel's decision.
/// Fire-and-forget — no marker, no retry: without a live same-channel
/// Sentinel observer at post time the event is lost, by design.
struct SentinelAccountDeletedEvent: Equatable {
    static let notificationName = Notification.Name("com.phibrowser.sentinel.accountDeleted")

    let signatureVersion: String
    let requestID: String
    let sentinelBundleID: String
    let browserBundleID: String
    let auth0Sub: String
    let issuedAt: String
    let signature: String

    private init(
        signatureVersion: String,
        requestID: String,
        sentinelBundleID: String,
        browserBundleID: String,
        auth0Sub: String,
        issuedAt: String,
        signature: String
    ) {
        self.signatureVersion = signatureVersion
        self.requestID = requestID
        self.sentinelBundleID = sentinelBundleID
        self.browserBundleID = browserBundleID
        self.auth0Sub = auth0Sub
        self.issuedAt = issuedAt
        self.signature = signature
    }

    var signedContent: AccountDeletedSignedContent {
        AccountDeletedSignedContent(
            signatureVersion: signatureVersion,
            notificationName: Self.notificationName.rawValue,
            sentinelBundleID: sentinelBundleID,
            browserBundleID: browserBundleID,
            requestID: requestID,
            auth0Sub: auth0Sub,
            issuedAt: issuedAt
        )
    }

    var userInfo: [String: String] {
        [
            "signatureVersion": signatureVersion,
            "requestID": requestID,
            "browserBundleID": browserBundleID,
            "auth0Sub": auth0Sub,
            "issuedAt": issuedAt,
            "signature": signature
        ]
    }

    static func make(
        sentinelBundleID: String,
        browserBundleID: String,
        auth0Sub: String?,
        signingKey: Data?,
        requestID: String = UUID().uuidString,
        issuedAt: String = String(Int64(Date().timeIntervalSince1970))
    ) throws -> SentinelAccountDeletedEvent {
        guard !sentinelBundleID.isEmpty else {
            throw SentinelAccountDeletedEventError.missingField("sentinelBundleID")
        }
        guard !browserBundleID.isEmpty else {
            throw SentinelAccountDeletedEventError.missingField("browserBundleID")
        }
        guard !requestID.isEmpty else {
            throw SentinelAccountDeletedEventError.missingField("requestID")
        }
        guard let auth0Sub, !auth0Sub.isEmpty else {
            throw SentinelAccountDeletedEventError.missingField("auth0Sub")
        }
        guard Int64(issuedAt) != nil else {
            throw SentinelAccountDeletedEventError.invalidIssuedAt
        }
        guard let signingKey,
              signingKey.count == AccountDeletedEventAuthentication.keyByteCount else {
            throw SentinelAccountDeletedEventError.signingKeyUnavailable
        }

        let content = AccountDeletedSignedContent(
            signatureVersion: AccountDeletedEventAuthentication.signatureVersion,
            notificationName: Self.notificationName.rawValue,
            sentinelBundleID: sentinelBundleID,
            browserBundleID: browserBundleID,
            requestID: requestID,
            auth0Sub: auth0Sub,
            issuedAt: issuedAt
        )
        let signature: String
        do {
            signature = try AccountDeletedEventAuthentication.signature(
                for: content,
                key: signingKey
            )
        } catch let error as SentinelAccountDeletedEventError {
            throw error
        } catch {
            throw SentinelAccountDeletedEventError.signingFailed
        }

        return SentinelAccountDeletedEvent(
            signatureVersion: content.signatureVersion,
            requestID: content.requestID,
            sentinelBundleID: content.sentinelBundleID,
            browserBundleID: content.browserBundleID,
            auth0Sub: content.auth0Sub,
            issuedAt: content.issuedAt,
            signature: signature
        )
    }
}

enum AuthenticatedSentinelSessionPolicy {
    static func shouldRun(
        browserAccessState: BrowserAccessState,
        isAuthenticated: Bool,
        aiEnabled: Bool
    ) -> Bool {
        browserAccessState == .signedIn
            && isAuthenticated
            && aiEnabled
    }

    static func shouldRegisterAtLogin(
        browserAccessState: BrowserAccessState,
        isAuthenticated: Bool,
        aiEnabled: Bool,
        launchOnLogin: Bool
    ) -> Bool {
        shouldRun(
            browserAccessState: browserAccessState,
            isAuthenticated: isAuthenticated,
            aiEnabled: aiEnabled
        ) && launchOnLogin
    }

    static func shouldTerminate(
        browserAccessState: BrowserAccessState,
        isAuthenticated: Bool,
        aiEnabled: Bool
    ) -> Bool {
        guard !aiEnabled else { return false }
        return browserAccessState == .guest
            || (browserAccessState == .signedIn && isAuthenticated)
    }
}

@MainActor
enum AuthenticatedSentinelSessionLifecycle {
    static func reconcile(
        aiEnabled: Bool =
            PhiPreferences.AISettings.phiAIEnabled.loadValue(),
        launchOnLogin: Bool =
            PhiPreferences.AISettings.launchSentinelOnLogin.loadValue()
    ) {
        guard PhiBuildCapabilities.supportsAI, !PhiBuildCapabilities.usesAthenaCanary else { return }
        let browserAccessState =
            ApplicationState.shared.browserAccessState
        let isAuthenticated = ApplicationState.shared.isAuthenticated
        guard AuthenticatedSentinelSessionPolicy.shouldRun(
            browserAccessState: browserAccessState,
            isAuthenticated: isAuthenticated,
            aiEnabled: aiEnabled
        ) else {
            SentinelWatchdog.shared.stop()
            if !aiEnabled {
                Task {
                    await SentinelHelper.unregister()
                }
            }
            if AuthenticatedSentinelSessionPolicy.shouldTerminate(
                browserAccessState: browserAccessState,
                isAuthenticated: isAuthenticated,
                aiEnabled: aiEnabled
            ) {
                SentinelHelper.requestTerminationForBrowserUpdate()
            }
            return
        }

        if AuthenticatedSentinelSessionPolicy.shouldRegisterAtLogin(
            browserAccessState: browserAccessState,
            isAuthenticated: isAuthenticated,
            aiEnabled: aiEnabled,
            launchOnLogin: launchOnLogin
        ) {
            SentinelHelper.register()
            schedulePhiReactivationAfterRegistration()
        } else {
            Task {
                await SentinelHelper.unregister()
            }
        }
        SentinelHelper.launch()
        SentinelWatchdog.shared.start()
    }

    /// Stops Phi from supervising Sentinel while leaving an already running
    /// helper alone. Guest and login-required sessions clear shared
    /// authentication state separately, so Sentinel can safely remain idle.
    static func suspendForUnauthenticatedSession() {
        SentinelWatchdog.shared.stop()
    }

    /// Fails closed when Phi cannot prove that the cross-process credential
    /// boundary was cleared. This is not part of ordinary Guest lifecycle:
    /// the termination request is reserved for the exceptional case where an
    /// already running Sentinel may still possess the previous account token.
    /// It goes through the browser-update termination request, the only
    /// browser-owned stop path that bypasses Sentinel's quit guard while Phi
    /// is running; a plain quit would be refused and show a quit alert.
    static func containCredentialBoundaryFailure() {
        SentinelWatchdog.shared.stop()
        #if ATHENA_CANARY_TRIAL
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: AthenaPairIdentity.bundleIdentifier) {
            app.terminate()
        }
        // The Sentinel of the browser that this one replaced can hold the token too.
        if !SentinelHelper.requestReplacedSentinelTermination() {
            AppLogError("Replaced Sentinel did not exit after credential boundary cleanup failure; it may still hold the previous account token")
        }
        #else
        if SentinelHelper.requestTerminationForBrowserUpdate() {
            AppLogInfo("Stopped Sentinel after credential boundary cleanup failure")
        } else {
            AppLogError("Sentinel did not exit after credential boundary cleanup failure; it may still hold the previous account token")
        }
        #endif
    }

    private static func schedulePhiReactivationAfterRegistration() {
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if !NSApp.isActive {
                    NSApp.activate()
                    break
                }
            }
        }
    }
}

enum SentinelHelper {
    struct RunningInfo: Equatable {
        let bundleID: String
        let version: String?
        let build: String?
    }

    private struct RuntimeInfoPayload: Decodable {
        let bundleID: String
        let version: String?
        let build: String?
        let processID: Int32
    }

    static func register() {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        let identifier = loginItemIdentifier()
        let service = SMAppService.loginItem(identifier: identifier)
        AppLogInfo("Sentinel login item identifier: \(identifier)")
        AppLogInfo("Sentinel login item status before register: \(service.status)")

        do {
            try service.register()
            AppLogInfo("Sentinel login item status after register: \(service.status)")
        } catch {
            AppLogError(error.localizedDescription)
        }
    }

    static func unregister() async {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        let identifier = loginItemIdentifier()
        let service = SMAppService.loginItem(identifier: identifier)
        guard service.status != .notRegistered,
              service.status != .notFound else {
            AppLogInfo(
                "Sentinel login item already unavailable, status: \(service.status)"
            )
            return
        }
        do {
            try await service.unregister()
            AppLogInfo("Sentinel login item unregistered, status: \(service.status)")
        } catch {
            AppLogError("Failed to unregister Sentinel: \(error.localizedDescription)")
        }
    }

    static var isRunning: Bool {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return false }
        let identifier = loginItemIdentifier()
        return NSWorkspace.shared.runningApplications.contains {
            guard let bundleID = $0.bundleIdentifier else { return false }
            return bundleID.caseInsensitiveCompare(identifier) == .orderedSame && !$0.isTerminated
        }
    }

    static func runningInfo(identifier: String = loginItemIdentifier()) -> RunningInfo? {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return nil }
        guard let app = runningApplication(identifier: identifier) else {
            return nil
        }

        if let runtimeInfo = readRuntimeInfo(
            identifier: identifier,
            processIdentifier: app.processIdentifier
        ) {
            return runtimeInfo
        }

        return RunningInfo(bundleID: app.bundleIdentifier ?? identifier, version: nil, build: nil)
    }

    static func launch() {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        ensureRunning(identifier: loginItemIdentifier())
    }

    static func terminateAll() {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        let identifiers: Set<String> = [loginItemIdentifier()]
        for app in NSWorkspace.shared.runningApplications.filter({ identifiers.contains($0.bundleIdentifier ?? "") }) {
            guard !app.isTerminated else { continue }
            app.terminate()
            AppLogInfo("Sent terminate signal to Sentinel (pid \(app.processIdentifier), bundleID \(app.bundleIdentifier ?? ""))")
        }
    }

    @discardableResult
    static func requestTerminationForBrowserUpdate(timeout: TimeInterval = 8) -> Bool {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return true }
        return waitForBrowserUpdateTermination(timeout: timeout)
    }

    private static func waitForBrowserUpdateTermination(timeout: TimeInterval) -> Bool {
        let identifier = loginItemIdentifier()
        guard runningApplication(identifier: identifier) != nil else {
            AppLogInfo("Sentinel is not running; no browser update termination request needed")
            return true
        }

        let request = postBrowserUpdateTermination(identifier: identifier)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if runningApplication(identifier: identifier) == nil {
                AppLogInfo("Sentinel exited before browser update installation (requestID \(request.requestID))")
                return true
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        AppLogWarn("Timed out waiting for Sentinel to exit before browser update installation (requestID \(request.requestID))")
        return false
    }

    private static func postBrowserUpdateTermination(identifier: String) -> SentinelBrowserUpdateTerminationRequest {
        let request = SentinelBrowserUpdateTerminationRequest.make(
            sentinelBundleID: identifier,
            browserBundleID: Bundle.main.bundleIdentifier ?? ""
        )
        DistributedNotificationCenter.default().postNotificationName(
            SentinelBrowserUpdateTerminationRequest.notificationName,
            object: request.sentinelBundleID,
            userInfo: request.userInfo,
            deliverImmediately: true
        )
        AppLogInfo("Requested Sentinel termination for browser update (requestID \(request.requestID), bundleID \(identifier))")
        return request
    }

    #if ATHENA_CANARY_TRIAL
    /// The RC replaces a Phi 2.x by hand, so no updater stopped its Sentinel,
    /// which outlives the browser and refuses an ordinary quit while a Phi with
    /// its bundle ID runs. The nightly with Athena replaces the nightly with
    /// Sentinel through an update, which can leave Sentinel running: an update
    /// installed at quit does not ask it, and one installed with a relaunch
    /// waits 8 seconds. Left alone it keeps its own Runner and database, and
    /// Athena cannot copy an account's data from a live database.
    /// Uses the request a browser with Sentinel sends before an update
    /// replaces it. False when it still runs: Athena must not start.
    @MainActor
    static func stopReplacedSentinel() async -> Bool {
        let identifier = loginItemIdentifier()
        let storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identifier, isDirectory: true)
        let outcome = await ReplacedSentinel(
            isRunning: { runningApplication(identifier: identifier) != nil },
            askToQuit: { _ = postBrowserUpdateTermination(identifier: identifier) },
            runners: { ReplacedSentinel.runners(in: storage) }
        ).stop()
        AppLogInfo("Replaced Sentinel: \(outcome)")
        return outcome != .stillRunning
    }

    /// For a credential boundary failure: the replaced Sentinel can hold the
    /// previous account's token for as long as it runs.
    static func requestReplacedSentinelTermination() -> Bool {
        waitForBrowserUpdateTermination(timeout: 8)
    }
    #endif

    static func openDashboard(section: String) {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        let identifier = loginItemIdentifier()

        // Launch Sentinel if needed; ensureRunning no-ops when it is already running.
        launch()

        let request = SentinelOpenDashboardRequest.make(
            sentinelBundleID: identifier,
            browserBundleID: Bundle.main.bundleIdentifier ?? "",
            section: section
        )

        // Post immediately, then re-post the same requestID on a short backoff to
        // cover the cold-launch window before Sentinel registers its observer.
        // Sentinel dedups on requestID, so the retries are idempotent.
        postOpenDashboard(request)
        for delay in [0.5, 1.0, 2.0, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                postOpenDashboard(request)
            }
        }

        AppLogInfo("Requested Sentinel dashboard open (requestID \(request.requestID), section \(section), bundleID \(identifier))")
    }

    private static func postOpenDashboard(_ request: SentinelOpenDashboardRequest) {
        DistributedNotificationCenter.default().postNotificationName(
            SentinelOpenDashboardRequest.notificationName,
            object: request.sentinelBundleID,
            userInfo: request.userInfo,
            deliverImmediately: true
        )
    }

    /// Posts the Account Deleted Event to the same-channel Sentinel, exactly
    /// once, before Phi's own data wipe begins — the shared token is still
    /// readable here, so the event can carry the account identifier. No
    /// launch, no retry: a Sentinel that is not running (typically because
    /// Phi AI is disabled) never receives the event, and its data for the
    /// account lingers — accepted residue, logged so the drop is diagnosable.
    static func postAccountDeletedEvent() {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return }
        let identifier = loginItemIdentifier()
        if runningApplication(identifier: identifier) == nil {
            AppLogWarn("Posting account deleted event while Sentinel is not running; the event will be lost (bundleID \(identifier))")
        }

        let auth0Sub = SharedAuthTokenStore.shared.read()?.auth0Sub
        guard let auth0Sub, !auth0Sub.isEmpty else {
            AppLogError("Skipped account deleted event: missing auth0 subject")
            return
        }

        let signingKey = AccountDeletedSigningKeyStore.shared.readOrCreate()
        let event: SentinelAccountDeletedEvent
        do {
            event = try SentinelAccountDeletedEvent.make(
                sentinelBundleID: identifier,
                browserBundleID: Bundle.main.bundleIdentifier ?? "",
                auth0Sub: auth0Sub,
                signingKey: signingKey
            )
        } catch {
            let category = (error as? SentinelAccountDeletedEventError)?.description ?? "signing failed"
            AppLogError("Skipped account deleted event: \(category)")
            return
        }

        DistributedNotificationCenter.default().postNotificationName(
            SentinelAccountDeletedEvent.notificationName,
            object: event.sentinelBundleID,
            userInfo: event.userInfo,
            deliverImmediately: true
        )
        AppLogInfo("Posted account deleted event (requestID \(event.requestID), bundleID \(identifier))")
    }

    static func loginItemIdentifier(
        browserBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String {
        let mainBundleID = browserBundleIdentifier?.lowercased() ?? ""
        if mainBundleID.contains("canary") {
            return "com.phibrowser.canary.Sentinel"
        }
        if mainBundleID.contains("dev") {
            return "com.phibrowser.dev.Sentinel"
        }
        return "com.phibrowser.Sentinel"
    }

    private static func ensureRunning(identifier: String) {
        let isRunning = runningApplication(identifier: identifier) != nil

        if isRunning {
            AppLogInfo("Sentinel is already running")
            return
        }

        guard let sentinelURL = loginItemURL() else {
            AppLogError("Sentinel login item app not found in host bundle")
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true

        NSWorkspace.shared.openApplication(at: sentinelURL, configuration: configuration) { app, error in
            if let error {
                AppLogError("Failed to launch Sentinel login item: \(error.localizedDescription)")
                return
            }

            if let app {
                AppLogInfo("Launched Sentinel login item with pid \(app.processIdentifier)")
            } else {
                AppLogInfo("Requested Sentinel login item launch")
            }
        }
    }

    private static func runningApplication(identifier: String) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            guard let bundleID = $0.bundleIdentifier else { return false }
            return bundleID.caseInsensitiveCompare(identifier) == .orderedSame && !$0.isTerminated
        }
    }

    private static func readRuntimeInfo(identifier: String, processIdentifier: pid_t) -> RunningInfo? {
        guard let runtimeInfoURL = runtimeInfoURL(identifier: identifier),
              FileManager.default.fileExists(atPath: runtimeInfoURL.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: runtimeInfoURL)
            let payload = try JSONDecoder().decode(RuntimeInfoPayload.self, from: data)

            guard payload.bundleID.caseInsensitiveCompare(identifier) == .orderedSame,
                  payload.processID == processIdentifier else {
                AppLogInfo(
                    "[SentinelHelper] Ignoring stale Sentinel runtime info: bundleID=\(payload.bundleID), pid=\(payload.processID)"
                )
                return nil
            }

            return RunningInfo(
                bundleID: payload.bundleID,
                version: payload.version,
                build: payload.build
            )
        } catch {
            AppLogError("[SentinelHelper] failed to read Sentinel runtime info: \(error.localizedDescription)")
            return nil
        }
    }

    private static func runtimeInfoURL(identifier: String) -> URL? {
        FileSystemUtils.sharedContainerURL()?.appendingPathComponent(
            ".phi-sentinel-runtime-\(identifier)",
            isDirectory: false
        )
    }

    private static func loginItemURL() -> URL? {
        let sentinelURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LoginItems", isDirectory: true)
            .appendingPathComponent("Phi Sentinel.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: sentinelURL.path) else {
            return nil
        }
        return sentinelURL
    }

    // MARK: - Sentinel Log Reader

    /// Reads the tail of Sentinel's `boot.log` (the file Sentinel's
    /// `SentinelLogger` writes to) capped at `maxBytes`. Used to attach
    /// Sentinel's recent activity to Phi's forced-logout Sentry events,
    /// because the underlying `ferrt` is often triggered on the Sentinel
    /// side while Phi is closed and Phi otherwise has no visibility into
    /// what happened.
    ///
    /// Returns `nil` when:
    /// - Sentinel has never run on this device (file does not exist),
    /// - the log directory layout has changed without us updating the path
    ///   resolution below, or
    /// - the file system rejected the read (sandbox, permissions).
    static func recentBootLog(maxBytes: Int = 98_000) -> Data? {
        guard !PhiBuildCapabilities.usesAthenaCanary else { return nil }
        let url = bootLogURL()
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? UInt64).map(Int.init),
              fileSize > 0 else {
            return nil
        }

        let bytesToRead = min(fileSize, maxBytes)
        let offset = UInt64(fileSize - bytesToRead)

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: offset)
            return try handle.readToEnd()
        } catch {
            AppLogError("[SentinelHelper] failed to read sentinel boot.log tail: \(error.localizedDescription)")
            return nil
        }
    }

    /// Directory containing Sentinel's `boot.log` (same base path as `bootLogURL()`).
    static func sentinelLogsDirectoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(sentinelLogDirName(), isDirectory: true)
    }

    /// Account-scoped logs only; never use the account storage root as an archive source.
    static func sentinelServiceLogsDirectoryURL(
        auth0Subject: String,
        browserBundleIdentifier: String = Bundle.main.bundleIdentifier ?? "",
        applicationSupportURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    ) -> URL? {
        guard !auth0Subject.isEmpty else { return nil }
        var safeSubject = ServiceBrokerSocketPath.sanitizePathComponent(auth0Subject)
        if safeSubject == "." || safeSubject == ".." { safeSubject = "_" }
        return applicationSupportURL
            .appendingPathComponent(ServiceBrokerSocketPath.sentinelBundleIdentifier(
                browserBundleIdentifier: browserBundleIdentifier
            ), isDirectory: true)
            .appendingPathComponent(safeSubject, isDirectory: true)
            .appendingPathComponent("state/logs", isDirectory: true)
    }

    private static func bootLogURL() -> URL {
        sentinelLogsDirectoryURL().appendingPathComponent("boot.log", isDirectory: false)
    }

    /// Mirrors `SentinelLogger.logDirName` from the Sentinel project.
    /// Sentinel resolves its log directory from its OWN bundle ID; Phi's
    /// bundle ID has the same `.canary.` / `.dev.` channel markers, so we
    /// can derive the same directory name without any IPC.
    private static func sentinelLogDirName() -> String {
        let phiBundleID = Bundle.main.bundleIdentifier?.lowercased() ?? ""
        if phiBundleID.contains(".dev.") {
            return "PhiSentinel-Dev"
        }
        if phiBundleID.contains(".canary.") {
            return "PhiSentinel-Canary"
        }
        return "PhiSentinel"
    }
}
