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
    /// another device's request to start over: the builds that talk to the
    /// staging service, which has the routes (`/keys/v1/reset-requests`);
    /// production does not yet. It follows `baseURL` branch for branch, as the
    /// development line's `KeyEnvelopeAPIClient.resetRequestsAvailable` at
    /// `3d5863f2` does, and the owner's decision of 2026-12-08 keeps asking to
    /// start over to test builds. The mount passes it to the core as
    /// `OpenRequest.start_over_requests` (`DataCoreAdmission.request`).
    static var offersStartOver: Bool {
        usesStagingSyncBackend
    }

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
