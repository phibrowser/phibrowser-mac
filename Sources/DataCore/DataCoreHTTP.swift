// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// Where the core's requests go and with which bearer token.
struct DataCoreEndpoint: Sendable {
    /// The sync host of this build (`DataCoreSyncBackend.baseURL`). The
    /// key service and the sync command share it.
    let baseURL: String
    /// The bearer token of the account that the session is mounted for, or
    /// nil when that account is not the signed-in one or has no token.
    let token: @Sendable () async -> String?

    /// The URL of a path on the sync host. The core's path starts with a
    /// slash and can end with a query, which is sent as it stands.
    func url(path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        var base = baseURL
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return URL(string: base + path)
    }
}

/// What came back for one request.
enum DataCoreHTTPResult: Sendable {
    case response(status: Int, headers: [String: String], body: Data)
    /// No connection, a timeout, or another transport failure.
    case noResponse
}

/// Sends one request of the core. The production transport keeps no cookies,
/// answers nothing from a cache and follows no redirect.
protocol DataCoreHTTPTransport: Sendable {
    func send(_ request: URLRequest) async -> DataCoreHTTPResult
}

/// The answer of a 3xx is the answer: a session delegate that refuses every
/// redirect.
final class DataCoreNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The transport of the core's requests on the sync host.
final class DataCoreURLSessionTransport: DataCoreHTTPTransport, @unchecked Sendable {
    private let session: URLSession

    /// A configuration without cookies or cache. `protocolClasses` of a test
    /// configuration answer every request themselves.
    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    init(configuration: URLSessionConfiguration = DataCoreURLSessionTransport.configuration()) {
        session = URLSession(configuration: configuration, delegate: DataCoreNoRedirects(), delegateQueue: nil)
    }

    func send(_ request: URLRequest) async -> DataCoreHTTPResult {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .noResponse }
            var headers: [String: String] = [:]
            for name in ["Date", "Retry-After", "Content-Type"] {
                if let value = http.value(forHTTPHeaderField: name) {
                    headers[name] = value
                }
            }
            return .response(status: http.statusCode, headers: headers, body: data)
        } catch {
            return .noResponse
        }
    }

    deinit {
        session.invalidateAndCancel()
    }
}

/// The `http` effect: one request to the sync service.
enum DataCoreHTTP {
    /// How long a request waits for its answer, as the legacy key client
    /// waited (`KeyEnvelopeAPIClient.request`, removed with that layer).
    static let timeout: TimeInterval = 45

    /// The request that the core names, with what the app adds: the sync
    /// host, the bearer token, no cache and the body's content type. Nil when
    /// the request is not one that can be sent.
    static func request(_ http: Phi_Host_V1_HttpRequest, endpoint: DataCoreEndpoint, token: String) -> URLRequest? {
        guard let url = endpoint.url(path: http.path) else { return nil }
        var request = URLRequest(url: url)
        switch http.method {
        case .get:
            request.httpMethod = "GET"
        case .put:
            request.httpMethod = "PUT"
        case .post:
            request.httpMethod = "POST"
        case .patch:
            request.httpMethod = "PATCH"
        default:
            return nil
        }
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        if http.method == .get {
            // As the legacy key client asks for a GET.
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if http.hasBody {
            switch http.contentType {
            case .json:
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            case .octetStream:
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            default:
                return nil
            }
            request.httpBody = http.body
        }
        return request
    }

    /// Sends the effect's request and builds its answer. Without a token
    /// nothing is sent and the answer is "no response", as the core's
    /// contract names it. `note` takes one line per request with its times
    /// (`timing`); it carries no token, query, header or body.
    static func answer(_ effect: Phi_Host_V1_Effect, endpoint: DataCoreEndpoint,
                       transport: DataCoreHTTPTransport,
                       note: (@Sendable (String) -> Void)? = nil) async -> Phi_Host_V1_EffectCompletion {
        let asked = DispatchTime.now()
        let held = await endpoint.token()
        let tokenAt = DispatchTime.now()
        guard let token = held, !token.isEmpty,
              let request = request(effect.http, endpoint: endpoint, token: token)
        else {
            note?(timing(effect.http, outcome: "not sent", asked: asked, tokenAt: tokenAt, answered: tokenAt))
            return effect.httpNoResponse()
        }
        let result = await transport.send(request)
        let answered = DispatchTime.now()
        switch result {
        case .response(let status, let headers, let body) where (100...599).contains(status):
            note?(timing(effect.http, outcome: "status \(status), \(body.count) bytes",
                         asked: asked, tokenAt: tokenAt, answered: answered))
            return effect.httpResponse(status: status, body: body,
                                       date: headers["Date"], retryAfter: headers["Retry-After"])
        case .response, .noResponse:
            note?(timing(effect.http, outcome: "no response", asked: asked, tokenAt: tokenAt, answered: answered))
            return effect.httpNoResponse()
        }
    }

    /// The log line of one request: its method, its path without the query,
    /// what came back, and the whole milliseconds that the token and the
    /// request took. Nothing of the token, the query, a header or a body.
    static func timing(_ http: Phi_Host_V1_HttpRequest, outcome: String,
                       asked: DispatchTime, tokenAt: DispatchTime, answered: DispatchTime) -> String {
        let method: String
        switch http.method {
        case .get: method = "GET"
        case .put: method = "PUT"
        case .post: method = "POST"
        case .patch: method = "PATCH"
        default: method = "?"
        }
        let path = http.path.prefix { $0 != "?" }
        return "http \(method) \(path): \(outcome), token \(DataCoreTiming.milliseconds(asked, tokenAt)) ms, "
            + "request \(DataCoreTiming.milliseconds(tokenAt, answered)) ms"
    }
}

/// Whole milliseconds between two points of the monotonic clock, for the
/// timing lines of the app's log.
enum DataCoreTiming {
    /// From `start` to `end`, zero when `end` is earlier.
    static func milliseconds(_ start: DispatchTime, _ end: DispatchTime) -> UInt64 {
        end.uptimeNanoseconds > start.uptimeNanoseconds
            ? (end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000 : 0
    }
}
