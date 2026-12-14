import Foundation

@main enum SidebarTests {
    static let sidecar = "fenmfiepnpdlhplemgijlimpbebebljo"
    static let sub = "auth0|\u{00e9}"
    static let account = Data(sub.utf8).base64EncodedString()
    static let snapshot = SharedAuthTokenSnapshot(
        scope: SharedAuthScope(accountID: sub, revisionID: UUID()), accessToken: "secret")
    static let page = "/athena-sidebar/v1/page"
    static let open = "/athena-sidebar/v1/open"
    static let json = ["Content-Type": "application/json"]
    static let accountHeader = "x-phi-sidebar-account"
    static let body = Data(#"{"chatId":"new"}"#.utf8)

    @MainActor static func main() async throws {
        AccountController.shared.account = Account(userID: sub)
        PhiPreferences.AthenaSettings.athenaActive = true
        let headers = ["X-Phi-Sidebar-Account": account, "X-Phi-Extension-ID": sidecar]
        let attempted = ["Authorization": "Bearer never", "X-Phi-Extension-ID": "spoof"]
        #if ATHENA_CANARY_TRIAL
        try await check(extra: attempted, accept: { request in
            precondition(request.method == "GET" && request.path == "/v1/page" && request.body == nil)
            precondition(request.headers == headers)
        })
        try await check(open, method: "POST", extra: json, bytes: body, accept: { request in
            precondition(request.method == "POST" && request.path == "/v1/open" && request.body == body)
            precondition(request.headers == headers.merging(json) { _, _ in fatalError() })
        })
        for path in [page + "?", page + "?x=1", page + "/", open + "#", "/athena-sidebar/v1/%70age",
                     "/athena-sidebar/v1/other", "/athena-sidebar-other/v1/page"] {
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
