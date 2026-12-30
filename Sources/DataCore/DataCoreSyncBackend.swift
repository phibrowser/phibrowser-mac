// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

/// The sync backend of this build and the token rule of the core's requests
/// (docs/phi-data-core.md, "The removal of the legacy layers"): moved here from
/// the legacy key layer (`KeyEnvelopeAPIClient.syncBaseURL`,
/// `.syncBackendIdentity`, `SyncKeyStack.boundToken`) with no change of
/// behaviour; the legacy names went with the legacy key layer.
enum DataCoreSyncBackend {
    /// Host of the sync backend for this build. The key service and the sync
    /// command share it, so the environment switch lives in one place.
    static var baseURL: String {
        usesStagingSyncBackend ? "https://sync.stag.phibrowser.com" : "https://sync.phibrowser.com"
    }

    /// A stable name of the sync backend of this build. A data core store is
    /// bound to it (docs/phi-data-core.md). It names the environment and not
    /// the host, so a store survives a change of the host name.
    static var identity: String {
        usesStagingSyncBackend ? "staging" : "production"
    }

    /// Whether this build offers starting sync over (PHI-2002) and answers
    /// another device's request to start over. Every build does, as on the
    /// development line since `7065e3b4` (`KeyEnvelopeAPIClient
    /// .resetRequestsAvailable` is true): both services have the routes
    /// (`/keys/v1/reset-requests`), staging since 2026-12-01 and production
    /// since 2026-12-09. The owner's decision of 2026-12-08 kept asking to
    /// test builds because production had no routes then. A build for a
    /// service without the routes must make this false: such a service
    /// answers 404 without a code. The mount passes it to the core as
    /// `OpenRequest.start_over_requests` (`DataCoreAdmission.request`).
    static var offersStartOver: Bool { true }

    private static var usesStagingSyncBackend: Bool {
        #if DEBUG
        return AuthManager.useStagingAuth0
        #elseif NIGHTLY_BUILD
        return true
        #else
        return false
        #endif
    }

    /// The token a request for `stackAccountId` may carry: only while that
    /// account is the signed-in one; a request bound to no account passes the
    /// token through. Pure, so the rule is testable without the singletons.
    static func boundToken(stackAccountId: String?, currentAccountId: String?, token: String?) -> String? {
        guard let stackAccountId else { return token }
        return stackAccountId == currentAccountId ? token : nil
    }
}
