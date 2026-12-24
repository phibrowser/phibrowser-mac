import Foundation

@main enum SidebarTests {
    static let sidecar = "fenmfiepnpdlhplemgijlimpbebebljo"
    static let sub = "auth0|\u{00e9}"
    static let account = Data(sub.utf8).base64EncodedString()
    static let snapshot = SharedAuthTokenSnapshot(
        scope: SharedAuthScope(accountID: sub, revisionID: UUID()), accessToken: "secret")
    static let page = "/athena-sidebar/v1/page"
    static let manifest = "/athena-sidebar/v1/manifest"
    static let file = "/athena-sidebar/v1/files/" + String(repeating: "0a", count: 32)
    static let open = "/athena-sidebar/v1/open"
    static let json = ["Content-Type": "application/json"]
    static let accountHeader = "x-phi-sidebar-account"
    static let body = Data(#"{"chatId":"new"}"#.utf8)

    @MainActor static func main() async throws {
        AccountController.shared.account = Account(userID: sub)
        PhiPreferences.AthenaSettings.athenaActive = true
        AccountController.shared.account = Account(userID: "B")
        try await checkAgentCredentials()
        AccountController.shared.account = Account(userID: sub)
        let attempted = ["Authorization": "Bearer never", "X-Phi-Extension-ID": "spoof"]
        #if ATHENA_CANARY_TRIAL
        checkIdentity()
        checkEngineSocket()
        let headers = ["X-Phi-Sidebar-Account": account, "X-Phi-Extension-ID": sidecar]
        for path in [page, manifest, file] {
            try await check(path, extra: attempted, accept: { request in
                precondition(request.method == "GET" && "/athena-sidebar" + request.path == path && request.body == nil)
                precondition(request.headers == headers)
            })
            try await check(path, method: "POST")
            try await check(path, bytes: Data())
        }
        try await check(open, method: "POST", extra: json, bytes: body, accept: { request in
            precondition(request.method == "POST" && request.path == "/v1/open" && request.body == body)
            precondition(request.headers == headers.merging(json) { _, _ in fatalError() })
        })
        for path in [page + "?", page + "?x=1", page + "/", open + "#", "/athena-sidebar/v1/%70age",
                     "/athena-sidebar/v1/other", "/athena-sidebar-other/v1/page", manifest + "?", manifest + "/",
                     file + "0", String(file.dropLast()), file + "?", file + "/", file.replacingOccurrences(of: "a", with: "A"),
                     "/athena-sidebar/v1/files/", "/athena-sidebar/v1/files/sidebar.js", "/athena-sidebar/v1/files/../page"] {
            try await check(path)
        }
        for sender in ["pjgdkljlcbjgedgeppodjijjphfcplno", "pjlnhbfabokjejbhmgghmjiaknfhnima",
                       sidecar.uppercased(), ""] {
            try await check(sender: sender)
        }
        try await check(type: "broker.stream.open")
        try await check(type: "broker.ws.open", method: nil)
        try await check(extra: ["Upgrade": "websocket"])
        try await check(extra: ["Connection": "Upgrade"])
        try await check(method: "get")
        try await check(method: "POST")
        try await check(method: nil)
        try await check(bytes: Data())
        try await check(open, method: "GET", extra: json, bytes: body)
        try await check(open, method: "POST", bytes: body)
        try await check(open, method: "POST", extra: json)
        try await check(open, method: "POST", extra: json, bytes: Data("bad".utf8))
        try await check(open, method: "POST", extra: json, bytes: body, limit: body.count - 1)
        try await check(open, method: "POST", extra: json, bytes: body + Data(repeating: 32, count: 16384))
        try await check(accountValue: nil)
        try await check(accountValue: sub)
        try await check(accountValue: Data("auth0|e\u{301}".utf8).base64EncodedString())
        try await check(extra: ["X-Phi-Sidebar-Account": account])
        try await check(auth: nil)
        try await check(runtime: "other")
        try await check(rejectAfterSend: true, accept: { _ in PhiPreferences.AthenaSettings.athenaActive = false })
        try await check()
        PhiPreferences.AthenaSettings.athenaActive = true
        try await check(rejectAfterSend: true, accept: { _ in AccountController.shared.account = Account(userID: "other") })
        try await check()
        print("Athena trial sidebar passed")
        #else
        try await check(extra: attempted)
        try await check(open, method: "POST", extra: json, bytes: body)
        print("Regular build rejected sidebar")
        #endif
    }

    #if ATHENA_CANARY_TRIAL
    @MainActor private static func checkIdentity() {
        let state = ApplicationState(defaults: MemoryDefaults(), notificationCenter: NotificationCenter())
        precondition(state.reconcileTrialIdentity(subject: sub) == .unchanged)
        state.markSignedIn()
        precondition(!state.ownsTrialSidebarSession(state.trialSidebarSession))
        precondition(state.reconcileTrialIdentity(subject: sub) == .signedIn)
        let first = state.trialSidebarSession
        precondition(state.reconcileTrialIdentity(subject: sub) == .unchanged)
        precondition(state.trialSidebarSession == first)
        precondition(state.ownsTrialSidebarSession(first))
        precondition(state.reconcileTrialIdentity(subject: "auth0|e\u{301}") == .switched)
        precondition(state.trialSidebarSession != first)
        precondition(!state.ownsTrialSidebarSession(first))
        precondition(state.reconcileTrialIdentity(subject: sub) == .switched)
        let second = state.trialSidebarSession
        precondition(second != first)
        state.requireLogin()
        precondition(!state.ownsTrialSidebarSession(second))
        precondition(state.reconcileTrialIdentity(subject: sub) == .signedOut)
        precondition(state.trialSidebarSession != second)
        precondition(state.reconcileTrialIdentity(subject: nil) == .unchanged)
    }
    #endif

    #if ATHENA_CANARY_TRIAL
    /// The path Athena's Runner hashes is its account folder, under the bundle
    /// identifier of the Athena this browser pairs with.
    @MainActor private static func checkEngineSocket() {
        #if NIGHTLY_BUILD
        let athena = "com.phibrowser.canary.athena"
        #else
        let athena = "com.phibrowser.athena"
        #endif
        let storage = NSHomeDirectory() + "/Library/Application Support/\(athena)/engine/auth0_abc"
        let expected = ServiceBrokerSocketPath.dataSocketPath(storagePath: storage, directoryPrefix: "phi-athena")
        precondition(ServiceBrokerSocketPath.currentDataSocketPath(auth0Subject: "auth0|abc") == expected)
    }
    #endif

    // Reject stale trial requests before reaching either transport. Other
    // builds still forward the caller's credential without replacing it.
    static func checkAgentCredentials() async throws {
        let limits = ServiceBrokerLimits(
            bridgeChunkBytes: 512 * 1024, jsonRequestBytes: 32768, nonStreamingResponseBytes: 65536,
            webSocketMessageBytes: 1024, unacknowledgedWindowBytes: 1024,
            stagedFileBytes: 1024, stagedAccountBytes: 1024)
        #if ATHENA_CANARY_TRIAL
        let expected = "Bearer from-B"
        #else
        let expected = "Bearer from-A"
        #endif
        let frameData = Data(#"{"token":"from-A"}"#.utf8)
        let store = ServiceBrokerChannelStore(
            configuration: ServiceBrokerChannelConfiguration(limits: limits),
            httpStreamOpener: { _ in fatalError() },
            webSocketOpener: { target, headers in
                precondition(target == "/phi-agent/ws/phi-agent/execute")
                precondition(headers["Authorization"] == expected)
                return BrokerWebSocketSource(
                    send: { frame in precondition(frame.data == frameData) },
                    receive: { try await Task.sleep(for: .seconds(30)); throw CancellationError() },
                    close: { _, _ in })
            })
        let current = SharedAuthTokenSnapshot(
            scope: SharedAuthScope(accountID: "B", revisionID: UUID()), accessToken: "from-B")
        let handler = ServiceBrokerExtensionProtocol(
            limits: limits, channelStore: store, runtimeAccountID: "B",
            requestExecutor: { request in
                precondition(request.service == .phiAgent && request.headers["Authorization"] == expected)
                return BrokerHTTPResponse(statusCode: 401, headers: [], body: Data())
            }, authSnapshotProvider: { current })
        #if ATHENA_CANARY_TRIAL
        for (type, path) in [("broker.http.request", "/phi-agent/api/v1/chats"),
                             ("broker.ws.open", "/phi-agent/ws/phi-agent/execute")] {
            let rejected = await handler.handle(
                type: type,
                payload: #"{"path":"\#(path)","headers":{"x-phi-surface":"athena","authorization":"Bearer from-A"}}"#,
                senderID: sidecar)
            precondition(rejected.error != nil)
        }
        #endif
        let http = await handler.handle(
            type: "broker.http.request",
            payload: #"{"path":"/phi-agent/api/v1/chats","headers":{"X-Phi-Surface":"athena","Authorization":"\#(expected)"}}"#,
            senderID: sidecar)
        precondition(http.error == nil && http.json.contains(#""status":401"#))
        let socket = await handler.handle(
            type: "broker.ws.open",
            payload: #"{"path":"/ws/phi-agent/execute","headers":{"x-phi-surface":"athena","Authorization":"\#(expected)"}}"#,
            senderID: sidecar)
        let envelope = try JSONSerialization.jsonObject(with: Data(socket.json.utf8)) as? [String: Any]
        guard let id = (envelope?["result"] as? [String: String])?["channelId"] else { fatalError(socket.json) }
        let sent = await handler.handle(
            type: "broker.ws.send",
            payload: #"{"channelId":"\#(id)","kind":"text","data":"\#(frameData.base64EncodedString())"}"#,
            senderID: sidecar)
        precondition(sent.error == nil)
        let close = await handler.handle(
            type: "broker.ws.close", payload: #"{"channelId":"\#(id)"}"#, senderID: sidecar)
        precondition(close.error == nil)
    }

    // Rejections must not touch any transport unless the session changes during the request.
    static func check(
        _ path: String = page, sender: String = sidecar, type: String = "broker.http.request",
        method: String? = "GET", extra: [String: String] = [:], bytes: Data? = nil,
        accountValue: String? = account, auth: SharedAuthTokenSnapshot? = snapshot, runtime: String = sub,
        limit: Int = 32768, rejectAfterSend: Bool = false,
        accept: (@MainActor @Sendable (BrokerHTTPRequest) -> Void)? = nil, line: UInt = #line
    ) async throws {
        var fields = extra
        fields[accountHeader] = accountValue
        var payload: [String: Any] = ["path": path, "headers": fields]
        payload["method"] = method
        payload["bodyBase64"] = bytes?.base64EncodedString()
        let limits = ServiceBrokerLimits(
            bridgeChunkBytes: 512 * 1024, jsonRequestBytes: limit,
            nonStreamingResponseBytes: 64 * 1024, webSocketMessageBytes: 1024,
            unacknowledgedWindowBytes: 1024, stagedFileBytes: 1024, stagedAccountBytes: 1024)
        let store = ServiceBrokerChannelStore(
            configuration: ServiceBrokerChannelConfiguration(limits: limits),
            httpStreamOpener: { _ in fatalError("Unexpected stream") },
            webSocketOpener: { _, _ in fatalError("Unexpected WebSocket") })
        let handler = ServiceBrokerExtensionProtocol(
            limits: limits, channelStore: store, runtimeAccountID: runtime,
            requestExecutor: { request in
                guard let accept else { fatalError("Unexpected HTTP request at line \(line)") }
                precondition(request.service.rawValue == "athena-sidebar")
                await accept(request)
                return BrokerHTTPResponse(statusCode: 200, headers: [], body: Data())
            },
            authSnapshotProvider: { auth })
        let data = try JSONSerialization.data(withJSONObject: payload)
        let reply = await handler.handle(type: type, payload: String(decoding: data, as: UTF8.self), senderID: sender)
        precondition((reply.error == nil) == (accept != nil && !rejectAfterSend), "Line \(line): \(reply.json)")
    }
}
