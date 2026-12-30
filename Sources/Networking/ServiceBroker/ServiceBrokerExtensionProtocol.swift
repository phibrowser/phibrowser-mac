// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation

struct ServiceBrokerExtensionReply: Sendable {
    struct Failure: Equatable, Sendable {
        let code: String
        let message: String
    }

    let json: String
    let error: Failure?
}

actor ServiceBrokerExtensionProtocol {
    static let allowedCanarySidecarExtensionID = "fenmfiepnpdlhplemgijlimpbebebljo"
    static let allowedCanaryLexingtonExtensionID = "pjgdkljlcbjgedgeppodjijjphfcplno"
    static let allowedCanaryKensingtonExtensionID = "pjlnhbfabokjejbhmgghmjiaknfhnima"
    private static let allowedCanaryBrokerExtensionIDs = Set([
        allowedCanarySidecarExtensionID,
        allowedCanaryLexingtonExtensionID,
        allowedCanaryKensingtonExtensionID,
    ])
    static let messageTypes = [
        "broker.capabilities",
        "broker.http.request",
        "broker.stream.open",
        "broker.stream.pull",
        "broker.stream.cancel",
        "broker.ws.open",
        "broker.ws.send",
        "broker.ws.pull",
        "broker.ws.close",
    ]
    static let shared = ServiceBrokerExtensionProtocol()

    typealias RequestExecutor = @Sendable (BrokerHTTPRequest) async throws -> BrokerHTTPResponse
    /// Reads Sentinel's current client transport mode. Called once per
    /// capability handshake — never cached with the negotiated runtime, so a
    /// `uds -> legacy` kill switch converges on the next handshake.
    typealias TransportModeProvider = @Sendable () async throws -> SentinelTransportMode

    private struct Runtime: Sendable {
        let accountID: String?
        let socketPath: String?
        let limits: ServiceBrokerLimits
        let channelStore: ServiceBrokerChannelStore
        let requestExecutor: RequestExecutor
    }

    private enum FailureCode: String {
        case unauthorizedSender = "unauthorized_sender"
        case unsupportedMessage = "unsupported_message"
        case invalidPayload = "invalid_payload"
        case invalidPath = "invalid_path"
        case unsupportedMethod = "unsupported_method"
        case invalidBase64 = "invalid_base64"
        case requestTooLarge = "request_too_large"
        case responseTooLarge = "response_too_large"
        case channelNotFound = "channel_not_found"
        case ownerMismatch = "owner_mismatch"
        case pullAlreadyPending = "pull_already_pending"
        case flowControlTimeout = "flow_control_timeout"
        case upstreamError = "upstream_error"
        case protocolError = "protocol_error"
    }

    private struct ProtocolFailure: Error {
        let code: FailureCode
        let message: String
    }

    private struct HTTPPayload: Decodable {
        let path: String
        let method: String?
        let headers: [String: String]?
        let bodyBase64: String?
    }

    private struct CapabilitiesPayload: Decodable {}

    private struct ChannelPayload: Decodable {
        let channelId: String
    }

    private struct WebSocketOpenPayload: Decodable {
        let path: String
        let headers: [String: String]?
    }

    private struct WebSocketSendPayload: Decodable {
        let channelId: String
        let kind: BrokerWebSocketFrame.Kind
        let data: String
    }

    private struct WebSocketClosePayload: Decodable {
        let channelId: String
        let code: UInt16?
        let reason: String?
    }

    private struct RoutedServicePath {
        let service: BrokerService
        let path: String
    }

    private static let defaultLimits = ServiceBrokerLimits(
        bridgeChunkBytes: 512 * 1024,
        jsonRequestBytes: 16 * 1024 * 1024,
        nonStreamingResponseBytes: 64 * 1024 * 1024,
        webSocketMessageBytes: 16 * 1024 * 1024,
        unacknowledgedWindowBytes: 2 * 1024 * 1024,
        stagedFileBytes: 100 * 1024 * 1024,
        stagedAccountBytes: 500 * 1024 * 1024
    )
    private static let javascriptMaximumSafeInteger = UInt64(9_007_199_254_740_991)
    private static let supportedMethods = Set(["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"])
    private static let brokerExtensionHeader = "X-Phi-Extension-ID"
    private static let maximumEnvelopeMetadataBytes = 64 * 1024
    /// Browser-local budget for the capability handshake's transport-mode read.
    /// Deliberately far below `SentinelIPCClient`'s 5-second socket timeout and
    /// below the extension's 1_500 ms per-attempt capability probe: a
    /// hung-but-connectable Sentinel must not push the handshake past the probe
    /// budget, because an exhausted probe ladder is cached as "unsupported" —
    /// the exact opposite of the documented "lookup failed ⇒ protocolVersion: 1"
    /// rule. On expiry the answer is the same as for any other failed lookup.
    static let transportModeLookupBudgetMilliseconds = 500
    /// How long the handshake stops asking Sentinel at all after a lookup
    /// expires. `SentinelIPCClient.sendRequest` hands the socket work to a
    /// `DispatchQueue.global(qos: .userInitiated)` thread and blocks it in
    /// `Darwin.connect`, which no timeout covers — only `SO_RCVTIMEO` and
    /// `SO_SNDTIMEO` are set, and neither applies to connect. Abandoning the
    /// lookup at the budget frees the handshake but leaves that thread parked,
    /// so a wedged-but-listening Sentinel would otherwise cost one thread per
    /// handshake. Suppressing the lookup is observably identical to running it:
    /// an expired lookup already answers `protocolVersion: 1`.
    static let transportModeLookupCoolDownMilliseconds = 5_000

    private let injectedRuntime: Runtime?
    private let socketPathProvider: @Sendable (String) throws -> String
    private let authSnapshotProvider: @Sendable () -> SharedAuthTokenSnapshot?
    private let transportModeReader: TransportModeReader
    private let siteMemoryExportsProvider: @Sendable () async throws -> SentinelComponentExports
    private let siteMemoryExportsBudgetNanoseconds: UInt64
    private let siteMemoryLoopbackExecutor: @Sendable (BrokerHTTPRequest, String) async throws -> BrokerHTTPResponse
    private var productionRuntime: Runtime?

    private init() {
        injectedRuntime = nil
        socketPathProvider = Self.currentSocketPath
        authSnapshotProvider = { SharedAuthTokenStore.shared.authenticatedSnapshot() }
        siteMemoryExportsProvider = { try await SentinelIPCClient.shared.getComponentExports() }
        siteMemoryExportsBudgetNanoseconds = Self.nanoseconds(
            fromMilliseconds: Self.transportModeLookupBudgetMilliseconds)
        siteMemoryLoopbackExecutor = { try await APIClient.sendSiteMemoryLoopbackRequest($0, exportsJSON: $1) }
        transportModeReader = TransportModeReader(
            provider: { try await SentinelIPCClient.shared.getComponentExports().transportMode },
            budgetNanoseconds: Self.nanoseconds(
                fromMilliseconds: Self.transportModeLookupBudgetMilliseconds
            ),
            coolDownNanoseconds: Self.nanoseconds(
                fromMilliseconds: Self.transportModeLookupCoolDownMilliseconds
            )
        )
    }

    init(
        limits: ServiceBrokerLimits,
        channelStore: ServiceBrokerChannelStore,
        runtimeAccountID: String? = nil,
        requestExecutor: @escaping RequestExecutor,
        authSnapshotProvider: @escaping @Sendable () -> SharedAuthTokenSnapshot? = {
            SharedAuthTokenStore.shared.authenticatedSnapshot()
        },
        transportModeProvider: @escaping TransportModeProvider = { .uds },
        transportModeBudgetMilliseconds: Int =
            ServiceBrokerExtensionProtocol.transportModeLookupBudgetMilliseconds,
        transportModeCoolDownMilliseconds: Int =
            ServiceBrokerExtensionProtocol.transportModeLookupCoolDownMilliseconds,
        siteMemoryExportsProvider: @escaping @Sendable () async throws -> SentinelComponentExports = {
            SentinelComponentExports(exportsJSON: "{}", transportMode: .fallback)
        },
        siteMemoryLoopbackExecutor: @escaping @Sendable (BrokerHTTPRequest, String) async throws -> BrokerHTTPResponse = {
            try await APIClient.sendSiteMemoryLoopbackRequest($0, exportsJSON: $1)
        }
    ) {
        injectedRuntime = Runtime(
            accountID: runtimeAccountID,
            socketPath: nil,
            limits: limits,
            channelStore: channelStore,
            requestExecutor: requestExecutor
        )
        socketPathProvider = { _ in throw ProtocolFailure(
            code: .upstreamError,
            message: "The service broker socket is unavailable."
        ) }
        self.authSnapshotProvider = authSnapshotProvider
        self.siteMemoryExportsProvider = siteMemoryExportsProvider
        siteMemoryExportsBudgetNanoseconds = Self.nanoseconds(fromMilliseconds: transportModeBudgetMilliseconds)
        self.siteMemoryLoopbackExecutor = siteMemoryLoopbackExecutor
        transportModeReader = TransportModeReader(
            provider: transportModeProvider,
            budgetNanoseconds: Self.nanoseconds(fromMilliseconds: transportModeBudgetMilliseconds),
            coolDownNanoseconds: Self.nanoseconds(fromMilliseconds: transportModeCoolDownMilliseconds)
        )
    }

    static func isAllowedSidecarSender(_ senderID: String) -> Bool {
        senderID == allowedCanarySidecarExtensionID
    }

    static func isAllowedBrokerSender(_ senderID: String) -> Bool {
        allowedCanaryBrokerExtensionIDs.contains(senderID)
    }

    func handle(_ context: ExtensionMessageContext) async -> String {
        await handle(type: context.type, payload: context.payload, senderID: context.senderId).json
    }

    func handle(type: String, payload: String, senderID: String) async -> ServiceBrokerExtensionReply {
        guard Self.isAllowedBrokerSender(senderID) else {
            return failure(.unauthorizedSender, "The extension sender is not authorized.")
        }
        guard Self.messageTypes.contains(type) else {
            return failure(.unsupportedMessage, "The broker message type is not supported.")
        }
        if type == "broker.capabilities" {
            do {
                guard payload.lengthOfBytes(using: .utf8) <= Self.maximumEnvelopeMetadataBytes else {
                    throw ProtocolFailure(code: .requestTooLarge, message: "The broker request is too large.")
                }
                _ = try decode(CapabilitiesPayload.self, payload: payload, allowedKeys: [])
                if await currentTransportMode() == .legacy {
                    // Telling the extension the broker path is unavailable is
                    // exactly ServiceBrokerFallbackReason.protocolUnsupported
                    // (allowsLoopback == true): the one documented case in which
                    // the capability handshake may select legacy discovery. Not
                    // logged here — it would repeat the same two compile-time
                    // constants on every handshake; TransportModeReader logs the
                    // mode once per change instead.
                    return failure(
                        .unsupportedMessage,
                        "The service broker is disabled for the current Sentinel transport mode."
                    )
                }
                return try success(["protocolVersion": 1])
            } catch let error as ProtocolFailure {
                return failure(error.code, error.message)
            } catch {
                return failure(.protocolError, "The broker capability response could not be encoded.")
            }
        }

        do {
            let authSnapshot = try requireAuthenticatedSnapshot()
            let runtime = try await resolveRuntime(expectedAccountID: authSnapshot.scope.accountID)
            try requireUnchangedAuth(authSnapshot)
            guard payload.lengthOfBytes(using: .utf8) <= Self.envelopeLimit(
                for: type,
                limits: runtime.limits
            ) else {
                throw ProtocolFailure(code: .requestTooLarge, message: "The broker request is too large.")
            }
            let owner = BrokerSenderContext(
                extensionID: senderID,
                profileID: nil,
                accountID: authSnapshot.scope.accountID,
                authRevisionID: authSnapshot.scope.revisionID
            )
            switch type {
            case "broker.http.request":
                let request = try decodeHTTPRequest(
                    payload,
                    limits: runtime.limits,
                    httpAccountID: authSnapshot.scope.accountID,
                    senderID: senderID
                )
                #if ATHENA_CANARY_TRIAL
                if request.service == .athenaSidebar {
                    try await requireActiveSidebarAccount(authSnapshot, runtime: runtime)
                    try requireUnchangedAuth(authSnapshot)
                } else if request.service == .phiAgent {
                    try await checkSidebarAgent(request.headers, senderID: senderID, auth: authSnapshot, runtime: runtime)
                }
                #endif
                let response = try await runtime.requestExecutor(request)
                #if ATHENA_CANARY_TRIAL
                if request.service == .athenaSidebar {
                    try await requireActiveSidebarAccount(authSnapshot, runtime: runtime)
                }
                #endif
                try requireUnchangedAuth(authSnapshot)
                guard response.body.count <= runtime.limits.nonStreamingResponseBytes else {
                    throw ProtocolFailure(code: .responseTooLarge, message: "The broker response is too large.")
                }
                return try success([
                    "status": response.statusCode,
                    "headers": headerPairs(response.headers),
                    "bodyBase64": response.body.base64EncodedString(),
                ])

            case "broker.stream.open":
                let request = try decodeHTTPRequest(
                    payload,
                    limits: runtime.limits,
                    senderID: senderID
                )
                let opened = try await runtime.channelStore.openHTTPStream(owner: owner, request: request)
                do {
                    try requireUnchangedAuth(authSnapshot)
                } catch {
                    try? await runtime.channelStore.cancelHTTP(owner: owner, channelID: opened.channelID)
                    throw error
                }
                return try success([
                    "channelId": opened.channelID,
                    "status": opened.statusCode,
                    "headers": headerPairs(opened.headers),
                ])

            case "broker.stream.pull":
                let request = try decode(
                    ChannelPayload.self,
                    payload: payload,
                    allowedKeys: ["channelId"]
                )
                try validateChannelID(request.channelId)
                let pulled = try await runtime.channelStore.pullHTTP(owner: owner, channelID: request.channelId)
                do {
                    try requireUnchangedAuth(authSnapshot)
                } catch {
                    try? await runtime.channelStore.cancelHTTP(owner: owner, channelID: request.channelId)
                    throw error
                }
                return try encode(pulled.event)

            case "broker.stream.cancel":
                let request = try decode(
                    ChannelPayload.self,
                    payload: payload,
                    allowedKeys: ["channelId"]
                )
                try validateChannelID(request.channelId)
                try await runtime.channelStore.cancelHTTP(owner: owner, channelID: request.channelId)
                try requireUnchangedAuth(authSnapshot)
                return try success(["cancelled": true])

            case "broker.ws.open":
                let request = try decode(
                    WebSocketOpenPayload.self,
                    payload: payload,
                    allowedKeys: ["path", "headers"]
                )
                let routed = try routedServicePath(from: request.path, senderID: senderID)
                let headers = try authorizedHeaders(request.headers ?? [:], senderID: senderID)
                #if ATHENA_CANARY_TRIAL
                if routed.service == .phiAgent {
                    try await checkSidebarAgent(headers, senderID: senderID, auth: authSnapshot, runtime: runtime)
                }
                #endif
                let opened = try await runtime.channelStore.openWebSocket(
                    owner: owner,
                    service: routed.service,
                    path: routed.path,
                    headers: headers
                )
                do {
                    try requireUnchangedAuth(authSnapshot)
                } catch {
                    try? await runtime.channelStore.closeWebSocket(
                        owner: owner,
                        channelID: opened.channelID,
                        code: 1008,
                        reason: nil
                    )
                    throw error
                }
                return try success(["channelId": opened.channelID])

            case "broker.ws.send":
                let request = try decode(
                    WebSocketSendPayload.self,
                    payload: payload,
                    allowedKeys: ["channelId", "kind", "data"]
                )
                try validateEnvelopeMetadata(payload, base64Value: request.data)
                try validateChannelID(request.channelId)
                let data = try decodeBase64(request.data)
                guard data.count <= runtime.limits.webSocketMessageBytes else {
                    throw ProtocolFailure(code: .requestTooLarge, message: "The WebSocket message is too large.")
                }
                try await runtime.channelStore.sendWebSocket(
                    owner: owner,
                    channelID: request.channelId,
                    frame: BrokerWebSocketFrame(kind: request.kind, data: data)
                )
                do {
                    try requireUnchangedAuth(authSnapshot)
                } catch {
                    try? await runtime.channelStore.closeWebSocket(
                        owner: owner,
                        channelID: request.channelId,
                        code: 1008,
                        reason: nil
                    )
                    throw error
                }
                return try success(["sent": true])

            case "broker.ws.pull":
                let request = try decode(
                    ChannelPayload.self,
                    payload: payload,
                    allowedKeys: ["channelId"]
                )
                try validateChannelID(request.channelId)
                let pulled = try await runtime.channelStore.pullWebSocket(owner: owner, channelID: request.channelId)
                do {
                    try requireUnchangedAuth(authSnapshot)
                } catch {
                    try? await runtime.channelStore.closeWebSocket(
                        owner: owner,
                        channelID: request.channelId,
                        code: 1008,
                        reason: nil
                    )
                    throw error
                }
                return try encode(pulled.events)

            case "broker.ws.close":
                let request = try decode(
                    WebSocketClosePayload.self,
                    payload: payload,
                    allowedKeys: ["channelId", "code", "reason"]
                )
                try validateChannelID(request.channelId)
                guard request.reason == nil || request.code != nil else {
                    throw ProtocolFailure(code: .invalidPayload, message: "A WebSocket close reason requires a code.")
                }
                guard (request.reason?.lengthOfBytes(using: .utf8) ?? 0) <= 123 else {
                    throw ProtocolFailure(code: .invalidPayload, message: "The WebSocket close reason is too large.")
                }
                guard request.code.map(Self.isValidWebSocketCloseCode) ?? true else {
                    throw ProtocolFailure(code: .invalidPayload, message: "The WebSocket close code is invalid.")
                }
                try await runtime.channelStore.closeWebSocket(
                    owner: owner,
                    channelID: request.channelId,
                    code: request.code,
                    reason: request.reason
                )
                try requireUnchangedAuth(authSnapshot)
                return try success(["closed": true])

            default:
                throw ProtocolFailure(code: .unsupportedMessage, message: "The broker message type is not supported.")
            }
        } catch {
            return map(error)
        }
    }

    /// Native-only entry point; never attributes an app action to an extension.
    func removeSiteMemories(
        host: String, profileID: String, accountID: String, includeSubdomains: Bool = false
    ) async throws -> SiteMemoryRemovalResult {
        let host = try SiteMemorySettingsStore.normalizedHost(host)
        let scope = SiteMemoryRemovalScope(host: host, includeSubdomains: includeSubdomains)
        return try await removeMemories(scope: scope, profileID: profileID, accountID: accountID)
    }

    /// Native-only cleanup after a browser profile has been deleted.
    func removeProfileMemories(
        profileID: String, accountID: String
    ) async throws -> SiteMemoryRemovalResult {
        try await removeMemories(
            scope: SiteMemoryRemovalScope(profileID: profileID), profileID: profileID, accountID: accountID)
    }

    private func removeMemories(
        scope: SiteMemoryRemovalScope, profileID: String, accountID: String
    ) async throws -> SiteMemoryRemovalResult {
        try SiteMemorySettingsStore.validateProfileID(profileID)
        let auth = try requireAuthenticatedSnapshot()
        guard auth.scope.accountID == accountID else { throw SiteMemoryError.accountUnavailable }
        // Only an explicit legacy rollout selects HTTP. Missing, failed or timed-out
        // exports retain UDS, matching SentinelTransportMode.fallback.
        let exports = await TransportModeReader.race(
            provider: siteMemoryExportsProvider,
            budgetNanoseconds: siteMemoryExportsBudgetNanoseconds)
        try requireUnchangedAuth(auth)
        try Task.checkCancellation()
        let request = BrokerHTTPRequest(
            service: .phiMemory,
            path: "/v1/cleanup",
            method: "POST",
            headers: [
                "Authorization": "Bearer \(auth.accessToken)",
                "Content-Type": "application/json",
                "x-profile-id": profileID
            ],
            body: try JSONEncoder().encode(SiteMemoryRemovalRequest(scope: scope))
        )
        let response: BrokerHTTPResponse
        let responseLimit: Int
        if case .value(let exports) = exports, exports.transportMode == .legacy {
            responseLimit = 16 * 1024 * 1024
            response = try await siteMemoryLoopbackExecutor(request, exports.exportsJSON)
        } else {
            let runtime = try await resolveRuntime(expectedAccountID: accountID)
            try requireUnchangedAuth(auth)
            try Task.checkCancellation()
            responseLimit = runtime.limits.nonStreamingResponseBytes
            response = try await runtime.requestExecutor(request)
        }
        try requireUnchangedAuth(auth)
        guard (200..<300).contains(response.statusCode) else {
            throw SiteMemoryError.serviceRejected(response.statusCode)
        }
        guard response.body.count <= responseLimit else {
            throw SiteMemoryError.invalidResponse
        }
        let result = try JSONDecoder().decode(SiteMemoryRemovalResult.self, from: response.body)
        guard result.ok, !result.dryRun, result.scope == scope else { throw SiteMemoryError.invalidResponse }
        return result
    }

    func loadImagePreviewFile(
        path: String,
        senderID: String,
        expectedAuth: SharedAuthScope
    ) async throws -> BrokerHTTPResponse {
        guard Self.isAllowedSidecarSender(senderID) else {
            throw ProtocolFailure(code: .unauthorizedSender, message: "The extension sender is not authorized.")
        }
        try validateHTTPPath(path)
        let pathname = String(path.split(
            separator: "?",
            maxSplits: 1,
            omittingEmptySubsequences: false
        ).first ?? "")
        guard pathname.hasPrefix("/api/v1/files/") || pathname.hasPrefix("/v1/files/") else {
            throw ProtocolFailure(code: .invalidPath, message: "The image preview path is invalid.")
        }
        let authSnapshot = try requireAuthSnapshot(matching: expectedAuth)

        let runtime = try await resolveRuntime(expectedAccountID: expectedAuth.accountID)
        guard try requireAuthSnapshot(matching: expectedAuth) == authSnapshot else {
            throw ProtocolFailure(code: .upstreamError, message: "The Phi Agent authentication changed.")
        }
        let request = BrokerHTTPRequest(
            service: .phiAgent,
            path: path,
            method: "GET",
            headers: try authorizedHeaders(
                ["Authorization": "Bearer \(authSnapshot.accessToken)"],
                senderID: senderID
            )
        )
        let response = try await runtime.requestExecutor(request)
        guard try requireAuthSnapshot(matching: expectedAuth) == authSnapshot else {
            throw ProtocolFailure(code: .upstreamError, message: "The Phi Agent authentication changed.")
        }
        guard response.body.count <= runtime.limits.nonStreamingResponseBytes else {
            throw ProtocolFailure(code: .responseTooLarge, message: "The image preview response is too large.")
        }
        return response
    }

    private func resolveRuntime(expectedAccountID: String? = nil) async throws -> Runtime {
        if let injectedRuntime {
            guard expectedAccountID == nil || injectedRuntime.accountID == expectedAccountID else {
                throw ProtocolFailure(
                    code: .upstreamError,
                    message: "The service broker runtime belongs to another account."
                )
            }
            return injectedRuntime
        }
        let accountID: String
        if let expectedAccountID {
            accountID = expectedAccountID
        } else if let currentAccountID = authSnapshotProvider()?.scope.accountID {
            accountID = currentAccountID
        } else {
            throw ProtocolFailure(
                code: .upstreamError,
                message: "The service broker account context is unavailable."
            )
        }
        let socketPath = try socketPathProvider(accountID)
        if let productionRuntime,
           productionRuntime.accountID == accountID,
           productionRuntime.socketPath == socketPath {
            return productionRuntime
        }

        let bootstrapClient = ServiceBrokerClient(
            socketPath: socketPath,
            nonStreamingResponseBytes: Self.defaultLimits.jsonRequestBytes
        )
        let versionResponse = try await bootstrapClient.request(BrokerHTTPRequest(
            service: .broker,
            path: "/version"
        ))
        guard versionResponse.statusCode == 200,
              let version = try? JSONDecoder().decode(ServiceBrokerVersionResponse.self, from: versionResponse.body),
              ServiceBrokerNegotiation.evaluate(protocolVersion: version.protocolVersion) == .broker,
              Self.valid(version.limits) else {
            throw ProtocolFailure(
                code: .protocolError,
                message: "The service broker protocol negotiation failed."
            )
        }

        let client = ServiceBrokerClient(socketPath: socketPath, limits: version.limits)
        let channelLimits = Self.channelSafeLimits(version.limits)
        let runtime = Runtime(
            accountID: accountID,
            socketPath: socketPath,
            limits: version.limits,
            channelStore: ServiceBrokerChannelStore(socketPath: socketPath, limits: channelLimits),
            requestExecutor: { request in try await client.request(request) }
        )
        productionRuntime = runtime
        return runtime
    }

    private func requireAuthSnapshot(matching expectedAuth: SharedAuthScope) throws -> SharedAuthTokenSnapshot {
        guard let snapshot = authSnapshotProvider(),
              snapshot.scope == expectedAuth,
              !snapshot.accessToken.isEmpty else {
            throw ProtocolFailure(code: .upstreamError, message: "The Phi Agent authentication changed.")
        }
        return snapshot
    }

    private func requireAuthenticatedSnapshot() throws -> SharedAuthTokenSnapshot {
        guard let snapshot = authSnapshotProvider(), !snapshot.accessToken.isEmpty else {
            throw ProtocolFailure(
                code: .upstreamError,
                message: "The Phi Agent authentication is unavailable."
            )
        }
        return snapshot
    }

    private func requireUnchangedAuth(_ expected: SharedAuthTokenSnapshot) throws {
        guard authSnapshotProvider() == expected else {
            throw ProtocolFailure(
                code: .upstreamError,
                message: "The Phi Agent authentication changed."
            )
        }
    }

    /// Sentinel's current transport mode, re-read on every capability
    /// handshake. Never cached for the account lifetime: `TransportModeReader`
    /// coalesces genuinely concurrent handshakes onto one round trip and pauses
    /// after an expiry, but the next handshake outside that window always pays
    /// for a fresh lookup, so a `uds -> legacy` kill switch still converges.
    private nonisolated func currentTransportMode() async -> SentinelTransportMode {
        await transportModeReader.currentMode()
    }

    private static func nanoseconds(fromMilliseconds milliseconds: Int) -> UInt64 {
        UInt64(max(1, milliseconds)) * 1_000_000
    }

    private func decodeHTTPRequest(
        _ payload: String,
        limits: ServiceBrokerLimits,
        httpAccountID: String? = nil,
        senderID: String
    ) throws -> BrokerHTTPRequest {
        let request = try decode(
            HTTPPayload.self,
            payload: payload,
            allowedKeys: ["path", "method", "headers", "bodyBase64"]
        )
        try validateEnvelopeMetadata(payload, base64Value: request.bodyBase64)
        #if ATHENA_CANARY_TRIAL
        if let httpAccountID, request.path.hasPrefix("/athena-sidebar/") {
            return try sidebarRequest(request, senderID: senderID, accountID: httpAccountID, limits: limits)
        }
        #endif
        let isBrokerHealth = httpAccountID != nil && request.path == "/broker/healthz"
        let routed: RoutedServicePath
        if isBrokerHealth {
            routed = RoutedServicePath(service: .broker, path: "/healthz")
        } else {
            routed = try routedServicePath(from: request.path, senderID: senderID)
        }
        let method = (request.method ?? "GET").uppercased()
        guard Self.supportedMethods.contains(method) else {
            throw ProtocolFailure(code: .unsupportedMethod, message: "The HTTP method is not supported.")
        }
        let body = try request.bodyBase64.map(decodeBase64)
        guard (body?.count ?? 0) <= limits.jsonRequestBytes else {
            throw ProtocolFailure(code: .requestTooLarge, message: "The broker request body is too large.")
        }
        if isBrokerHealth, (method != "GET" || body != nil) {
            throw ProtocolFailure(code: .invalidPayload, message: "The broker health request is invalid.")
        }
        return BrokerHTTPRequest(
            service: routed.service,
            path: routed.path,
            method: method,
            headers: try authorizedHeaders(
                request.headers ?? [:],
                senderID: senderID
            ),
            body: body
        )
    }

    #if ATHENA_CANARY_TRIAL
    // An extension call may have been queued before a switch, then delivered
    // after runtime resolution moved to the next account. Never substitute
    // the new credential or forward the old one to that runtime.
    private func checkSidebarAgent(_ headers: [String: String], senderID: String,
                                   auth: SharedAuthTokenSnapshot, runtime: Runtime) async throws {
        guard Self.isAllowedSidecarSender(senderID),
              headers.contains(where: { $0.key.lowercased() == "x-phi-surface" && $0.value == "athena" }) else { return }
        let credentials = headers.filter { $0.key.lowercased() == "authorization" }
        guard credentials.count == 1,
              credentials.first?.value.utf8.elementsEqual("Bearer \(auth.accessToken)".utf8) == true else {
            throw ProtocolFailure(code: .ownerMismatch, message: "The sidebar credential has changed.")
        }
        try await requireActiveSidebarAccount(auth, runtime: runtime)
        try requireUnchangedAuth(auth)
    }

    private func requireActiveSidebarAccount(_ auth: SharedAuthTokenSnapshot, runtime: Runtime) async throws {
        let current = await MainActor.run {
            PhiPreferences.AthenaSettings.athenaActive ? AccountController.shared.account?.userID : nil
        }
        let subject = auth.scope.accountID.utf8
        guard !subject.isEmpty, current?.utf8.elementsEqual(subject) == true,
              runtime.accountID?.utf8.elementsEqual(subject) == true else {
            throw ProtocolFailure(code: .ownerMismatch, message: "The sidebar account is not active.")
        }
    }

    /// A file of the sidebar's page, by the SHA-256 its manifest names it by.
    private static func isSidebarFile(_ path: String) -> Bool {
        let folder = "/athena-sidebar/v1/files/"
        guard path.hasPrefix(folder) else { return false }
        let name = path.utf8.dropFirst(folder.utf8.count)
        return name.count == 64 && name.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }
    }

    private func sidebarRequest(
        _ request: HTTPPayload, senderID: String, accountID: String, limits: ServiceBrokerLimits
    ) throws -> BrokerHTTPRequest {
        guard Self.isAllowedSidecarSender(senderID) else {
            throw ProtocolFailure(code: .unauthorizedSender, message: "The extension sender is not authorized.")
        }
        let invalid = ProtocolFailure(code: .invalidPayload, message: "The sidebar request is invalid.")
        var fields = [String: String]()
        for (key, value) in request.headers ?? [:] {
            guard Self.isHTTPToken(key), !Self.hasControlCharacters(value),
                  fields.updateValue(value, forKey: key.lowercased()) == nil else { throw invalid }
        }
        guard fields["upgrade"] == nil, fields["connection"] == nil else { throw invalid }
        let account = Data(accountID.utf8).base64EncodedString()
        guard fields["x-phi-sidebar-account"]?.utf8.elementsEqual(account.utf8) == true else {
            throw ProtocolFailure(code: .ownerMismatch, message: "The sidebar account does not match.")
        }
        // Rebuild rather than forwarding extension credentials or routing headers.
        var headers = [Self.brokerExtensionHeader: senderID, "X-Phi-Sidebar-Account": account]
        switch request.path {
        case "/athena-sidebar/v1/page", "/athena-sidebar/v1/manifest",
             _ where Self.isSidebarFile(request.path):
            guard request.method == "GET", request.bodyBase64 == nil else { throw invalid }
            return BrokerHTTPRequest(service: .athenaSidebar, path: String(request.path.dropFirst("/athena-sidebar".count)),
                                     headers: headers)
        case "/athena-sidebar/v1/open":
            guard request.method == "POST", fields["content-type"]?.lowercased() == "application/json",
                  let encoded = request.bodyBase64 else { throw invalid }
            let maximum = min(16 * 1024, limits.jsonRequestBytes)
            let tooLarge = ProtocolFailure(code: .requestTooLarge, message: "The sidebar request is too large.")
            guard encoded.utf8.count <= ((maximum + 2) / 3) * 4 else { throw tooLarge }
            let body = try decodeBase64(encoded)
            guard body.count <= maximum else { throw tooLarge }
            guard (try? JSONSerialization.jsonObject(with: body)) is [String: Any] else { throw invalid }
            headers["Content-Type"] = "application/json"
            return BrokerHTTPRequest(service: .athenaSidebar, path: "/v1/open", method: "POST",
                                     headers: headers, body: body)
        default:
            throw ProtocolFailure(code: .invalidPath, message: "The sidebar path is invalid.")
        }
    }
    #endif

    private func routedServicePath(from path: String, senderID: String) throws -> RoutedServicePath {
        try validateCanonicalPath(path)
        let pathname = String(path.split(
            separator: "?",
            maxSplits: 1,
            omittingEmptySubsequences: false
        ).first ?? "")
        let first = pathname.dropFirst().split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        ).first.map(String.init) ?? ""

        if let service = BrokerService(rawValue: first), service.allowsGenericRouting {
            let prefix = "/\(service.rawValue)"
            let suffix = String(path.dropFirst(prefix.count))
            guard suffix.hasPrefix("/") else {
                throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
            }
            try validateCanonicalPath(suffix)
            return RoutedServicePath(service: service, path: suffix)
        }
        guard first != BrokerService.broker.rawValue else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }

        // Preserve the original Sidecar bridge shape while all maintained
        // extensions migrate to explicit service-prefixed paths.
        guard Self.isAllowedSidecarSender(senderID) else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }
        try validateHTTPPath(path)
        return RoutedServicePath(service: .phiAgent, path: path)
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        payload: String,
        allowedKeys: Set<String>
    ) throws -> T {
        let data = Data(payload.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              Set(dictionary.keys).isSubset(of: allowedKeys),
              let decoded = try? JSONDecoder().decode(type, from: data) else {
            throw ProtocolFailure(code: .invalidPayload, message: "The broker payload is invalid.")
        }
        return decoded
    }

    private func authorizedHeaders(_ headers: [String: String], senderID: String) throws -> [String: String] {
        var result = [String: String]()
        for (name, value) in headers {
            guard Self.isHTTPToken(name), !Self.hasControlCharacters(value) else {
                throw ProtocolFailure(code: .invalidPayload, message: "The broker headers are invalid.")
            }
            if name.caseInsensitiveCompare(Self.brokerExtensionHeader) != .orderedSame {
                result[name] = value
            }
        }
        result[Self.brokerExtensionHeader] = senderID
        return result
    }

    private func decodeBase64(_ value: String) throws -> Data {
        guard let data = Data(base64Encoded: value), data.base64EncodedString() == value else {
            throw ProtocolFailure(code: .invalidBase64, message: "The broker payload contains invalid base64.")
        }
        return data
    }

    private func validateEnvelopeMetadata(_ payload: String, base64Value: String?) throws {
        let payloadBytes = payload.lengthOfBytes(using: .utf8)
        let base64Bytes = base64Value?.utf8.count ?? 0
        guard payloadBytes >= base64Bytes,
              payloadBytes - base64Bytes <= Self.maximumEnvelopeMetadataBytes else {
            throw ProtocolFailure(code: .requestTooLarge, message: "The broker request metadata is too large.")
        }
    }

    private func validateHTTPPath(_ path: String) throws {
        try validateCanonicalPath(path)
        let pathname = String(path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let components = pathname.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first,
              first == "api" || first == "v1" || first == "ws" else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }
    }

    private func validateCanonicalPath(_ path: String) throws {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("#"),
              !path.contains("\\"), !Self.hasControlCharacters(path),
              !path.lowercased().contains("://") else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }
        let pathname = String(path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let lowerPathname = pathname.lowercased()
        guard let decoded = pathname.removingPercentEncoding,
              !lowerPathname.contains("%2f"), !lowerPathname.contains("%5c"),
              !lowerPathname.contains("%00"),
              !Self.hasControlCharacters(decoded), !decoded.contains("\\"),
              !Self.containsEncodedOctet(decoded) else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }
        let components = decoded.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains("."), !components.contains(".."),
              components.first != nil else {
            throw ProtocolFailure(code: .invalidPath, message: "The broker request path is invalid.")
        }
    }

    private func validateChannelID(_ channelID: String) throws {
        guard !channelID.isEmpty, channelID.lengthOfBytes(using: .utf8) <= 128,
              !Self.hasControlCharacters(channelID) else {
            throw ProtocolFailure(code: .invalidPayload, message: "The broker channel ID is invalid.")
        }
    }

    private func encode(_ event: BrokerPullEvent) throws -> ServiceBrokerExtensionReply {
        try success(["events": [try encoded(event)]])
    }

    /// One reply carries every event the pull drained, in order. The extension
    /// already iterates `events` and checks each sequence, so a batch needs no
    /// extension change.
    private func encode(_ events: [BrokerWebSocketEvent]) throws -> ServiceBrokerExtensionReply {
        try success(["events": try events.map(encoded)])
    }

    private func encoded(_ event: BrokerPullEvent) throws -> [String: Any] {
        let encoded: [String: Any]
        switch event {
        case .data(let sequence, let data):
            guard sequence <= Self.javascriptMaximumSafeInteger else {
                throw ProtocolFailure(code: .protocolError, message: "The broker sequence exceeds JavaScript precision.")
            }
            encoded = ["type": "data", "sequence": sequence, "data": data.base64EncodedString()]
        case .end:
            encoded = ["type": "end"]
        case .timeout:
            encoded = ["type": "timeout"]
        case .failure(let code, let message):
            encoded = ["type": "error", "code": code.rawValue, "message": message]
        }
        return encoded
    }

    private func encoded(_ event: BrokerWebSocketEvent) throws -> [String: Any] {
        let encoded: [String: Any]
        switch event {
        case .frame(let sequence, let frame):
            guard sequence <= Self.javascriptMaximumSafeInteger else {
                throw ProtocolFailure(code: .protocolError, message: "The broker sequence exceeds JavaScript precision.")
            }
            encoded = [
                "type": frame.kind.rawValue,
                "sequence": sequence,
                "data": frame.data.base64EncodedString(),
            ]
        case .close(let code, let reason):
            var close: [String: Any] = ["type": "close"]
            if let code { close["code"] = Int(code) }
            if let reason { close["reason"] = reason }
            encoded = close
        case .timeout:
            encoded = ["type": "timeout"]
        case .failure(let code, let message):
            encoded = ["type": "error", "code": code.rawValue, "message": message]
        }
        return encoded
    }

    private func success(_ result: [String: Any]) throws -> ServiceBrokerExtensionReply {
        try Self.makeSuccess(result)
    }

    private static func makeSuccess(_ result: [String: Any]) throws -> ServiceBrokerExtensionReply {
        let data = try JSONSerialization.data(withJSONObject: ["ok": true, "result": result], options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw ProtocolFailure(code: .protocolError, message: "The broker response could not be encoded.")
        }
        return ServiceBrokerExtensionReply(json: json, error: nil)
    }

    private func failure(_ code: FailureCode, _ message: String) -> ServiceBrokerExtensionReply {
        Self.makeFailure(code, message)
    }

    private static func makeFailure(_ code: FailureCode, _ message: String) -> ServiceBrokerExtensionReply {
        let error = ServiceBrokerExtensionReply.Failure(code: code.rawValue, message: message)
        let object: [String: Any] = [
            "ok": false,
            "error": ["code": error.code, "message": error.message],
        ]
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return ServiceBrokerExtensionReply(
            json: data.flatMap { String(data: $0, encoding: .utf8) }
                ?? #"{"error":{"code":"protocol_error","message":"The broker response could not be encoded."},"ok":false}"#,
            error: error
        )
    }

    private func map(_ error: Error) -> ServiceBrokerExtensionReply {
        if let error = error as? ProtocolFailure {
            return failure(error.code, error.message)
        }
        if let error = error as? BrokerChannelError {
            switch error {
            case .channelNotFound: return failure(.channelNotFound, "The broker channel was not found.")
            case .ownerMismatch: return failure(.ownerMismatch, "The broker channel belongs to another sender.")
            case .pullAlreadyPending: return failure(.pullAlreadyPending, "A broker pull is already pending.")
            case .invalidChannelKind: return failure(.invalidPayload, "The broker channel type is invalid.")
            case .invalidConfiguration: return failure(.protocolError, "The broker channel configuration is invalid.")
            }
        }
        if let error = error as? ServiceBrokerHTTPError {
            switch error {
            case .responseTooLarge: return failure(.responseTooLarge, "The broker response is too large.")
            case .invalidRequest: return failure(.invalidPayload, "The upstream HTTP request is invalid.")
            case .invalidResponse: return failure(.protocolError, "The upstream HTTP response is invalid.")
            case .peerAuthentication:
                return failure(.upstreamError, "The service-broker peer could not be authenticated.")
            case .timedOut:
                return failure(.upstreamError, "The upstream HTTP request timed out.")
            case .connectionClosed, .cancelled:
                return failure(.upstreamError, "The upstream HTTP connection failed.")
            }
        }
        if let error = error as? ServiceBrokerWebSocketError {
            switch error {
            case .protocolError, .invalidResponse:
                return failure(.protocolError, "The upstream WebSocket protocol failed.")
            case .invalidRequest:
                return failure(.invalidPayload, "The WebSocket request is invalid.")
            case .peerAuthentication:
                return failure(.upstreamError, "The service-broker peer could not be authenticated.")
            case .timedOut:
                return failure(.upstreamError, "The upstream WebSocket operation timed out.")
            case .connectionClosed, .cancelled:
                return failure(.upstreamError, "The upstream WebSocket connection failed.")
            }
        }
        return failure(.upstreamError, "The upstream service request failed.")
    }

    private func headerPairs(_ headers: [BrokerHTTPHeader]) -> [[String]] {
        headers.map { [$0.name, $0.value] }
    }

    private static func envelopeLimit(for type: String, limits: ServiceBrokerLimits) -> Int {
        let rawBytes: Int
        switch type {
        case "broker.http.request", "broker.stream.open":
            rawBytes = limits.jsonRequestBytes
        case "broker.ws.send":
            rawBytes = limits.webSocketMessageBytes
        default:
            rawBytes = 0
        }
        let encodedBytes: Int
        if rawBytes > ((Int.max - 2) / 4) * 3 {
            encodedBytes = Int.max
        } else {
            encodedBytes = ((rawBytes + 2) / 3) * 4
        }
        guard encodedBytes <= Int.max - maximumEnvelopeMetadataBytes else { return Int.max }
        return encodedBytes + maximumEnvelopeMetadataBytes
    }

    private static func isValidWebSocketCloseCode(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1014, 3000...4999: true
        default: false
        }
    }

    private static func currentSocketPath(auth0Subject: String) throws -> String {
        guard let socketPath = ServiceBrokerSocketPath.currentDataSocketPath(
            auth0Subject: auth0Subject
        ) else {
            throw ProtocolFailure(
                code: .upstreamError,
                message: "The service broker account context is unavailable."
            )
        }
        return socketPath
    }

    private static func channelSafeLimits(_ limits: ServiceBrokerLimits) -> ServiceBrokerLimits {
        let envelopeReserve = 512
        let base64Budget = max(0, limits.bridgeChunkBytes - envelopeReserve)
        let rawChunkBytes = max(1, (base64Budget / 4) * 3)
        return ServiceBrokerLimits(
            bridgeChunkBytes: min(limits.bridgeChunkBytes, rawChunkBytes),
            jsonRequestBytes: limits.jsonRequestBytes,
            nonStreamingResponseBytes: limits.nonStreamingResponseBytes,
            webSocketMessageBytes: limits.webSocketMessageBytes,
            unacknowledgedWindowBytes: limits.unacknowledgedWindowBytes,
            stagedFileBytes: limits.stagedFileBytes,
            stagedAccountBytes: limits.stagedAccountBytes
        )
    }

    private static func valid(_ limits: ServiceBrokerLimits) -> Bool {
        limits.bridgeChunkBytes > 512 && limits.jsonRequestBytes > 0 &&
            limits.nonStreamingResponseBytes > 0 && limits.webSocketMessageBytes > 0 &&
            limits.unacknowledgedWindowBytes > 0 && limits.stagedFileBytes > 0 &&
            limits.stagedAccountBytes > 0
    }

    private static func isHTTPToken(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            $0.value > 0x20 && $0.value < 0x7F &&
                !"()<>@,;:\\\"/[]?={} \t".unicodeScalars.contains($0)
        }
    }

    private static func hasControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func containsEncodedOctet(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count >= 3 else { return false }
        for index in 0..<(bytes.count - 2) where bytes[index] == Character("%").asciiValue {
            if isHex(bytes[index + 1]) && isHex(bytes[index + 2]) { return true }
        }
        return false
    }

    private static func isHex(_ value: UInt8) -> Bool {
        (Character("0").asciiValue!...Character("9").asciiValue!).contains(value) ||
            (Character("a").asciiValue!...Character("f").asciiValue!).contains(value) ||
            (Character("A").asciiValue!...Character("F").asciiValue!).contains(value)
    }
}

/// The three ways a bounded Sentinel lookup can end.
private enum SentinelLookupOutcome<Value: Sendable>: Sendable {
    case value(Value)
    case failed(String)
    case timedOut
}

/// Serializes, bounds and rate-limits the capability handshake's reads of
/// Sentinel's transport mode.
///
/// Three protections, in order of application:
///
/// 1. **Cool-down.** After a lookup expires, handshakes answer from `.fallback`
///    for `coolDownNanoseconds` without starting any IPC. Observably identical
///    to running the lookup — an expired lookup already answers
///    `protocolVersion: 1` — but it starts no new work.
/// 2. **Single flight.** Genuinely concurrent handshakes share one in-flight
///    lookup. This coalesces simultaneous reads; it is not the forbidden
///    account-lifetime cache, because the shared task is cleared as it
///    completes, before any waiter is resumed, so the next handshake outside
///    the window always starts a fresh lookup.
/// 3. **Budget.** Each lookup races a deadline and is abandoned on expiry.
///
/// 1 and 2 exist because the budget bounds the *answer* but not the *work*:
/// `SentinelIPCClient.sendRequest` hands the socket work to a
/// `DispatchQueue.global(qos: .userInitiated)` thread and blocks it in
/// `Darwin.connect`, which neither `SO_RCVTIMEO` nor `SO_SNDTIMEO` covers.
/// Against a wedged-but-listening Sentinel an unbounded handshake rate would
/// otherwise park an unbounded number of threads.
private actor TransportModeReader {
    private let provider: ServiceBrokerExtensionProtocol.TransportModeProvider
    private let budgetNanoseconds: UInt64
    private let coolDownNanoseconds: UInt64
    private var inFlight: Task<SentinelLookupOutcome<SentinelTransportMode>, Never>?
    private var coolDownExpiry: UInt64?
    private var lastReportedMode: SentinelTransportMode?

    init(
        provider: @escaping ServiceBrokerExtensionProtocol.TransportModeProvider,
        budgetNanoseconds: UInt64,
        coolDownNanoseconds: UInt64
    ) {
        self.provider = provider
        self.budgetNanoseconds = budgetNanoseconds
        self.coolDownNanoseconds = coolDownNanoseconds
    }

    func currentMode() async -> SentinelTransportMode {
        guard !isCoolingDown() else { return .fallback }

        let lookup = inFlight ?? startLookup()
        guard case .value(let mode) = await lookup.value else { return .fallback }
        return mode
    }

    private func isCoolingDown() -> Bool {
        guard let coolDownExpiry else { return false }
        guard DispatchTime.now().uptimeNanoseconds < coolDownExpiry else {
            self.coolDownExpiry = nil
            return false
        }
        return true
    }

    private func startLookup() -> Task<SentinelLookupOutcome<SentinelTransportMode>, Never> {
        let provider = self.provider
        let budgetNanoseconds = self.budgetNanoseconds
        let task = Task { [self] () -> SentinelLookupOutcome<SentinelTransportMode> in
            let outcome = await Self.race(provider: provider, budgetNanoseconds: budgetNanoseconds)
            // Runs before `value` resolves for any waiter, so a completed
            // lookup is never handed to a later handshake.
            await settle(outcome)
            return outcome
        }
        inFlight = task
        return task
    }

    /// Clears the in-flight slot and does this lookup's logging — once per
    /// lookup rather than once per handshake, so the log volume is bounded by
    /// the single-flight window and the cool-down.
    private func settle(_ outcome: SentinelLookupOutcome<SentinelTransportMode>) {
        inFlight = nil
        switch outcome {
        case .value(let mode):
            guard mode != lastReportedMode else { return }
            lastReportedMode = mode
            AppLogDebug("[ServiceBroker] Sentinel transport mode is now \(mode.rawValue)")
        case .failed(let description):
            AppLogDebug(
                "[ServiceBroker] transport mode lookup failed (\(description)); "
                    + "keeping the broker capability answer"
            )
        case .timedOut:
            coolDownExpiry = DispatchTime.now().uptimeNanoseconds &+ coolDownNanoseconds
            AppLogDebug(
                "[ServiceBroker] transport mode lookup timed out after "
                    + "\(budgetNanoseconds / 1_000_000) ms; keeping the broker capability answer "
                    + "and pausing lookups for \(coolDownNanoseconds / 1_000_000) ms"
            )
        }
    }

    /// Races the provider against the budget. `static`, so the racing tasks
    /// inherit no actor isolation and the deadline can never be queued behind
    /// other work on this actor.
    ///
    /// Unstructured for the same reason `AccountDeletionLocalDataRemoval`'s
    /// `awaitWithDeadline` is: the lookup blocks in `Darwin.read`, which does
    /// not observe task cancellation, and a task group would await that stuck
    /// child before returning — defeating the deadline. The loser is cancelled
    /// and its late answer dropped by the one-shot guard.
    static func race<Value: Sendable>(
        provider: @escaping @Sendable () async throws -> Value,
        budgetNanoseconds: UInt64
    ) async -> SentinelLookupOutcome<Value> {
        await withCheckedContinuation { (
            continuation: CheckedContinuation<SentinelLookupOutcome<Value>, Never>
        ) in
            let race = SentinelLookupRace(continuation)
            let lookup = Task {
                do {
                    race.resume(with: .value(try await provider()))
                } catch {
                    race.resume(with: .failed(error.localizedDescription))
                }
            }
            let deadline = Task {
                do {
                    try await Task.sleep(nanoseconds: budgetNanoseconds)
                    race.resume(with: .timedOut)
                } catch {
                    // Cancelled because the lookup already answered.
                }
            }
            race.register([lookup, deadline])
        }
    }
}

/// One-shot resumption guard for Sentinel lookups: whichever racer
/// finishes first resumes the continuation and cancels the other; the loser's
/// late call is dropped. Mirrors `OneShotResume` in
/// `AccountDeletionLocalDataRemoval.swift`, which guards the same idiom there.
private final class SentinelLookupRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SentinelLookupOutcome<Value>, Never>?
    private var racers: [Task<Void, Never>] = []
    private var isSettled = false

    init(_ continuation: CheckedContinuation<SentinelLookupOutcome<Value>, Never>) {
        self.continuation = continuation
    }

    /// Registers both racers so the winner can cancel the loser. If the race is
    /// already decided — a provider that answers synchronously — they are
    /// cancelled immediately instead.
    func register(_ tasks: [Task<Void, Never>]) {
        lock.lock()
        if isSettled {
            lock.unlock()
            for task in tasks { task.cancel() }
            return
        }
        racers = tasks
        lock.unlock()
    }

    func resume(with outcome: SentinelLookupOutcome<Value>) {
        lock.lock()
        guard !isSettled else {
            lock.unlock()
            return
        }
        isSettled = true
        let continuation = self.continuation
        self.continuation = nil
        let tasks = racers
        racers = []
        lock.unlock()
        continuation?.resume(returning: outcome)
        for task in tasks { task.cancel() }
    }
}
