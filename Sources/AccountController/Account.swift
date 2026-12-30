// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import AppKit
import Foundation
import Kingfisher
import PostHog

enum PostHogIdentityResetPolicy {
    static func shouldReset(distinctId: String, anonymousId: String) -> Bool {
        distinctId != anonymousId
    }

    static func shouldResetBeforeIdentifying(
        currentDistinctId: String,
        anonymousId: String,
        nextDistinctId: String
    ) -> Bool {
        shouldReset(distinctId: currentDistinctId, anonymousId: anonymousId)
            && currentDistinctId != nextDistinctId
    }

    static func shouldSyncAfterMetricsReportingChange(
        enabled: Bool,
        isAuthenticated: Bool
    ) -> Bool {
        enabled && isAuthenticated
    }

    static func shouldStartWithAnonymousPostHogIdentity(
        isGuest: Bool,
        isMetricsReportingEnabled: Bool
    ) -> Bool {
        isGuest || !isMetricsReportingEnabled
    }

    static func shouldReconcileAnonymousLaunchIdentity(
        isGuest: Bool,
        isMetricsReportingEnabled: Bool,
        distinctId: String,
        anonymousId: String
    ) -> Bool {
        shouldStartWithAnonymousPostHogIdentity(
            isGuest: isGuest,
            isMetricsReportingEnabled: isMetricsReportingEnabled
        ) && shouldReset(distinctId: distinctId, anonymousId: anonymousId)
    }

    static func shouldDiscardAnonymousLaunchLifecycleEvent(
        eventName: String,
        isGuest: Bool,
        isMetricsReportingEnabled: Bool,
        distinctId: String,
        anonymousId: String
    ) -> Bool {
        shouldStartWithAnonymousPostHogIdentity(
            isGuest: isGuest,
            isMetricsReportingEnabled: isMetricsReportingEnabled
        )
            && ["Application Installed", "Application Updated"].contains(eventName)
            && shouldReset(distinctId: distinctId, anonymousId: anonymousId)
    }
}

class Account {
    let userID: String
    let userInfo: User?
    // FileSystemUtils isolates the whole account directory for test launches,
    // keeping the database and account defaults (including restore IDs) together.
    /// Where `localStorage` keeps its files: the legacy-format shell in the
    /// core's directory (M6-6), never the account's `localDB`.
    var localStorageDirectory: URL { DataCoreAdmission.legacyShellDirectory(in: userDataStorage) }

    lazy var localStorage: LocalStore = {
        // The legacy store's files are never opened on this branch (M6-6):
        // `LocalStore` opens an empty shell in the core's directory, and only
        // the import reads the account's `localDB` or older
        // `LocalStore.sqlite`, by byte copy. Before this, a bind of an account
        // with legacy data moved the older root file, wrote the
        // compatibility record and ran the schema migration in place.
        let store = LocalStore(account: self, storeDirectoryURL: localStorageDirectory)
        // The omnibox reads the core's bookmarks and Pins ("The Bookmarks
        // family", "The Pins family").
        store.omniboxBookmarks = self.dataCore.omniboxBookmarks
        store.omniboxPins = self.dataCore.omniboxPins
        // The shell is the host's device-local store of the tab archive: an
        // imported legacy store's archives are carried into it
        // (`DataCoreArchiveCarryOver`).
        self.dataCore.attachLegacyShell(store)
        return store
    }()
    private(set) lazy var userDefaults: AccountUserDefaults = {
        AccountUserDefaults(account: self)
    }()
    
    init(userID: String, userInfo: User? = nil) {
        self.userID = userID
        self.userInfo = userInfo
    }
    
    var userDataStorage: URL {
        let phiDataSupportURL = URL(filePath:  FileSystemUtils.phiBrowserDataDirectory())
        return phiDataSupportURL
            .appendingPathComponent("users")
            .appendingPathComponent(userID)
    }
}

extension Account {
    static let defaultUid = "default-account-id"
    static var defaultAccount: Account {
        return Account(userID: defaultUid)
    }

}

class AccountController {
    static let shared = AccountController()
    private var activatedAuthenticatedAccount: Account?
    private var browserAccessObserver: NSObjectProtocol?

    private init() {
        browserAccessObserver = NotificationCenter.default.addObserver(
            forName: .browserAccessStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.activateAuthenticatedAccountIfNeeded()
        }
    }

    deinit {
        if let browserAccessObserver {
            NotificationCenter.default.removeObserver(browserAccessObserver)
        }
    }

    /// The account whose Native local data is available to browser UI.
    ///
    /// `account` remains a real Phi identity only. Guest Mode deliberately
    /// routes local Spaces, bookmarks, and pinned tabs through the stable
    /// default account without publishing it as the signed-in account.
    var localDataAccount: Account? {
        guard ApplicationState.shared.canUseBrowser else { return nil }

        switch ApplicationState.shared.browserAccessState {
        case .loginRequired:
            return nil
        case .guest:
            if ApplicationState.shared.isGuestAccountPromotionInProgress,
               let account {
                return account
            }
            return Self.defaultAccount
        case .signedIn:
            return account
        }
    }

    private var storedAccount: Account?
    var account: Account? {
        get { storedAccount }
        set {
            if !Thread.isMainThread {
                DispatchQueue.main.sync { self.account = newValue }
                return
            }
            ApplicationState.shared.performOmniboxAuthorityChange(changed: storedAccount !== newValue) {
            storedAccount = newValue
            if account == nil {
                activatedAuthenticatedAccount = nil
                syncTelemetryIdentity(for: nil)
            }
            NotificationCenter.default.post(name: .mainAccountChanged, object: account)
            /// FIXME: Chromium builds the main menu before the account exists, but shortcut overrides
            /// are account-scoped. Reloading here works, but this probably deserves a cleaner hook.
            Shortcuts.reloadOverrides()
            activateAuthenticatedAccountIfNeeded()
            AppLogInfo("account controller created: \(String(describing: account?.userID))")
            }
        }
    }

    /// Publishes identity-bound side effects only after the Guest promotion
    /// fence has committed. The account object may exist earlier so Native
    /// browser controllers can bind to its migrated local data, but telemetry
    /// and account API prefetch must remain anonymous until then.
    func activateAuthenticatedAccountIfNeeded() {
        guard ApplicationState.shared.isAuthenticated,
              let account,
              activatedAuthenticatedAccount !== account else {
            return
        }
        activatedAuthenticatedAccount = account
        syncTelemetryIdentity(for: account)
        prefetchProfile(for: account)
    }

    private func syncTelemetryIdentity(for account: Account?) {
        #if !PHI_OSS_BUILD
        SentryService.configureUser(account)
        syncPostHogIdentity(for: account)
        #endif
    }

    private func syncPostHogIdentity(for account: Account?) {
        #if !PHI_OSS_BUILD
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.isMetricsReportingEnabled(),
              let sub = account?.userInfo?.sub else {
            resetPostHogIdentityIfNeeded()
            return
        }

        let properties = bridge.getMetricsClientId().map {
            ["chromium_metrics_client_id": $0] as [String: Any]
        }
        resetPostHogIdentityBeforeIdentifyingIfNeeded(sub)
        PostHogSDK.shared.identify(sub, userProperties: properties)
        #endif
    }

    /// Handles an effective Chromium metrics-consent transition. The setting
    /// event must remain anonymous, so clear any old authenticated PostHog
    /// identity before capturing it and only identify again after an opt-in.
    func metricsReportingEnabledChanged(_ enabled: Bool) {
        #if !PHI_OSS_BUILD
        let shouldIdentify = PostHogIdentityResetPolicy.shouldSyncAfterMetricsReportingChange(
            enabled: enabled,
            isAuthenticated: ApplicationState.shared.isAuthenticated
        )
        SentryService.configureUser(shouldIdentify ? account : nil)
        resetPostHogIdentityIfNeeded()
        PostHogSDK.shared.capture("metrics_reporting_changed", properties: [
            "enabled": enabled,
        ])
        guard shouldIdentify else {
            return
        }
        syncPostHogIdentity(for: account)
        #endif
    }

    /// Clears a residual authenticated identity before Phi captures its launch
    /// snapshot and later events from a Guest or metrics-disabled session. A
    /// normal anonymous session already has matching distinct and anonymous
    /// IDs, so it remains stable across relaunches.
    func reconcilePostHogIdentityForAnonymousLaunchIfNeeded(
        isMetricsReportingEnabled: Bool
    ) {
        #if !PHI_OSS_BUILD
        let distinctId = PostHogSDK.shared.getDistinctId()
        let anonymousId = PostHogSDK.shared.getAnonymousId()
        guard PostHogIdentityResetPolicy.shouldReconcileAnonymousLaunchIdentity(
            isGuest: ApplicationState.shared.isGuest,
            isMetricsReportingEnabled: isMetricsReportingEnabled,
            distinctId: distinctId,
            anonymousId: anonymousId
        ) else {
            return
        }
        resetPostHogIdentity()
        #endif
    }

    func resetPostHogIdentity() {
        PostHogSDK.shared.reset()
        #if !PHI_OSS_BUILD
        SentinelTelemetryConsentPublisher.shared.synchronizeCurrentState()
        #endif
    }

    private func resetPostHogIdentityIfNeeded() {
        let distinctId = PostHogSDK.shared.getDistinctId()
        let anonymousId = PostHogSDK.shared.getAnonymousId()
        guard PostHogIdentityResetPolicy.shouldReset(
            distinctId: distinctId,
            anonymousId: anonymousId
        ) else {
            return
        }
        resetPostHogIdentity()
    }

    private func resetPostHogIdentityBeforeIdentifyingIfNeeded(
        _ nextDistinctId: String
    ) {
        let currentDistinctId = PostHogSDK.shared.getDistinctId()
        let anonymousId = PostHogSDK.shared.getAnonymousId()
        guard PostHogIdentityResetPolicy.shouldResetBeforeIdentifying(
            currentDistinctId: currentDistinctId,
            anonymousId: anonymousId,
            nextDistinctId: nextDistinctId
        ) else {
            return
        }
        resetPostHogIdentity()
    }

    /// Best-effort refresh of the existing per-account profile cache. The
    /// conditional write preserves a newer profile saved while this GET was
    /// in flight, notably the SetName PUT response during onboarding.
    private func prefetchProfile(for account: Account?) {
        guard let account else { return }
        let key = AccountUserDefaults.DefaultsKey.cachedProfile.rawValue
        let cachedDataAtStart = account.userDefaults.data(forKey: key)
        var cachedProfile: Profile? = account.userDefaults.codableValue(forKey: key)
        if cachedProfile?.auth0_id != account.userID {
            cachedProfile = nil
        }

        // Warm the avatar store from Kingfisher's disk cache right away:
        // the GET below (and the forced refetch after it) can be slow or
        // fail offline, while the Chromium settings bridge may query at
        // any moment. The network refresh overwrites this with fresher
        // bytes once it lands.
        if let picture = cachedProfile?.picture, let url = URL(string: picture) {
            // Hop before reading the generation so the capture happens
            // on the main thread alongside every other generation access.
            DispatchQueue.main.async {
                self.warmAvatarFromCache(url: url, for: account, generation: self.avatarGeneration)
            }
        }

        Task {
            let fetched = await fetchAndCacheProfile(
                for: account,
                cachedDataAtStart: cachedDataAtStart
            )
            // The GET failed (or raced an account switch). If the cached
            // profile still matches this account, refresh the avatar from
            // it so a reachable avatar host still yields fresh bytes.
            if fetched == nil, self.account === account, let picture = cachedProfile?.picture {
                refreshAvatar(for: account, pictureURLString: picture)
            }
        }
    }

    /// Fetches the Core profile for `account` and stores it in the per-account
    /// cache. Returns nil when the GET fails, answers for another identity, or
    /// races an account switch. The conditional write preserves a newer
    /// profile saved while the GET was in flight.
    private func fetchAndCacheProfile(
        for account: Account,
        cachedDataAtStart: Data?
    ) async -> Profile? {
        guard let response = try? await APIClient.shared.getAccountProfile(),
              response.code == 0,
              self.account === account,
              response.data.auth0_id == account.userID else {
            return nil
        }
        account.userDefaults.set(
            response.data,
            forCodableKey: AccountUserDefaults.DefaultsKey.cachedProfile.rawValue,
            ifCurrentDataEquals: cachedDataAtStart
        )
        refreshAvatar(for: account, pictureURLString: response.data.picture)
        return response.data
    }

    /// The Core profile of the signed-in account: the cached copy when it
    /// belongs to this account, otherwise a GET that also fills the cache.
    /// Nil when nobody is signed in or Core cannot be reached.
    ///
    /// Core is the authority for the account's name and picture. The ID token
    /// is not a substitute for `picture`: Auth0 keeps the avatar URL an
    /// account had when it last uploaded, which Core may no longer serve.
    func currentProfile() async -> Profile? {
        guard ApplicationState.shared.isAuthenticated, let account else { return nil }
        let key = AccountUserDefaults.DefaultsKey.cachedProfile.rawValue
        let cachedDataAtStart = account.userDefaults.data(forKey: key)
        if let cached: Profile = account.userDefaults.codableValue(forKey: key),
           cached.auth0_id == account.userID {
            return cached
        }
        guard let fetched = await fetchAndCacheProfile(
            for: account,
            cachedDataAtStart: cachedDataAtStart
        ) else {
            return nil
        }
        // A profile saved while the GET was in flight is newer than the
        // response, and the conditional write kept it.
        if let cached: Profile = account.userDefaults.codableValue(forKey: key),
           cached.auth0_id == account.userID {
            return cached
        }
        return fetched
    }

    /// Drops the locally cached account identity: the cached profile and
    /// name, the avatar (both the bytes served to the Chromium settings
    /// bridge and the Kingfisher entry they are re-warmed from), and the
    /// current account reference. Purely local — nothing here talks to the
    /// network, and the remote session is the caller's business.
    ///
    /// The account reference goes last: the cached profile lives in that
    /// account's defaults store, and the avatar entry is keyed by the URL
    /// that profile carries.
    @MainActor
    func clearCachedAccount() {
        if let account {
            let key = AccountUserDefaults.DefaultsKey.cachedProfile.rawValue
            let cachedProfile: Profile? = account.userDefaults.codableValue(forKey: key)
            if let picture = cachedProfile?.picture, let url = URL(string: picture) {
                // Only this account's entries: Kingfisher's shared cache also
                // holds every favicon. Both variants have to go — the avatar is
                // fetched unprocessed here and rounded in the settings pane, and
                // the processor identifier is part of the cache key.
                let cache = KingfisherManager.shared.cache
                cache.removeImage(forKey: url.absoluteString)
                cache.removeImage(
                    forKey: url.absoluteString,
                    processorIdentifier: Self.avatarImageProcessor.identifier
                )
            }
            account.userDefaults.set(nil, forKey: .cachedProfile)
            account.userDefaults.set(nil, forKey: .cachedUserName)
            AgentAvatarStore.forget(userID: account.userID)
        }
        avatarPNG = nil
        avatarPNGOwnerID = nil
        account = nil
    }

    // MARK: Avatar bytes for the Chromium settings bridge

    static let avatarDidChange = Notification.Name("accountAvatarDidChange")

    /// The processor the account settings pane renders avatars with. Owned here
    /// rather than at the view: Kingfisher folds the processor identifier into
    /// the cache key, so `clearCachedAccount()` can only evict the rounded
    /// variant if both sides agree on one processor.
    static let avatarImageProcessor = RoundCornerImageProcessor(radius: .widthFraction(0.5))

    /// In-memory PNG bytes of the current account's avatar, answered
    /// synchronously to the Chromium settings bridge. An owned copy by
    /// design: the account settings pane force-refreshes the Kingfisher
    /// cache, so that cache is not a stable source for the bridge. Owner
    /// tagged so bytes fetched for a previous account are never served
    /// after an account switch. Main-thread confined (Kingfisher completes
    /// on main; the bridge queries on the UI thread).
    private var avatarPNG: Data?
    private var avatarPNGOwnerID: String?
    /// Bumped on every editor-supplied save. The avatar URL is stable
    /// while its content changes (and Kingfisher attaches same-URL
    /// retrieves to an already in-flight download), so URL refreshes that
    /// started before a local save could otherwise land afterwards and
    /// overwrite the newer image; fetch results only commit when their
    /// starting generation is still current.
    private var avatarGeneration = 0

    /// The current account's avatar PNG bytes, or nil when none have been
    /// fetched yet or the stored bytes belong to a different account.
    func avatarPNG(for account: Account) -> Data? {
        guard avatarPNGOwnerID == account.userID else { return nil }
        return avatarPNG
    }

    /// Stores a locally supplied avatar image (the avatar editor's save
    /// payload) as the bridge answer for `account`.
    func storeAvatarImage(_ image: NSImage, for account: Account) {
        guard self.account === account, let png = image.pngData() else { return }
        avatarPNG = png
        avatarPNGOwnerID = account.userID
        avatarGeneration += 1
        NotificationCenter.default.post(name: Self.avatarDidChange, object: self)
    }

    /// Stores fetched bytes unless a newer locally saved avatar landed
    /// while the fetch was in flight.
    private func storeFetchedAvatarImage(
        _ image: NSImage, for account: Account, generation: Int
    ) {
        guard avatarGeneration == generation,
              self.account === account,
              let png = image.pngData() else { return }
        avatarPNG = png
        avatarPNGOwnerID = account.userID
        NotificationCenter.default.post(name: Self.avatarDidChange, object: self)
    }

    /// Fills the avatar store from Kingfisher's disk cache (no network).
    /// Hops to the main thread; the passed generation rides along
    /// untouched — refreshAvatar's failure fallback must keep its
    /// original capture, never re-read a fresher one.
    private func warmAvatarFromCache(url: URL, for account: Account, generation: Int) {
        DispatchQueue.main.async {
            KingfisherManager.shared.retrieveImage(with: url, options: [.onlyFromCache]) { cached in
                if case .success(let value) = cached {
                    self.storeFetchedAvatarImage(value.image, for: account, generation: generation)
                }
            }
        }
    }

    /// Fetches the avatar behind `pictureURLString` into the in-memory
    /// store. The URL is stable while its content changes, so the fetch
    /// bypasses the cache (same reason the account settings pane
    /// revalidates with .forceRefresh); on network failure it falls back
    /// to Kingfisher's disk cache so an offline launch still has bytes.
    func refreshAvatar(for account: Account, pictureURLString: String) {
        guard !pictureURLString.isEmpty, let url = URL(string: pictureURLString) else { return }
        // Callers may be off the main thread (prefetchProfile's Task);
        // hop before capturing the generation so the capture and the
        // eventual store are both main-confined.
        DispatchQueue.main.async {
            let generation = self.avatarGeneration
            KingfisherManager.shared.retrieveImage(with: url, options: [.forceRefresh]) { result in
                switch result {
                case .success(let value):
                    self.storeFetchedAvatarImage(value.image, for: account, generation: generation)
                case .failure:
                    self.warmAvatarFromCache(url: url, for: account, generation: generation)
                }
            }
        }
    }

    static var defaultAccount: Account = Account.defaultAccount
}

extension Notification.Name {
    static let mainAccountChanged = Notification.Name("mainAccountDidChange")
}
