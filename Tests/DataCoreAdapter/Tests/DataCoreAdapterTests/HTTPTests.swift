// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

final class HTTPTests: XCTestCase {
    private func effect(_ method: Phi_Host_V1_HttpMethod, _ path: String, body: Data? = nil,
                        contentType: Phi_Host_V1_HttpContentType = .unspecified) -> Phi_Host_V1_Effect {
        var effect = Phi_Host_V1_Effect()
        effect.token = token()
        effect.http.method = method
        effect.http.path = path
        if let body {
            effect.http.body = body
            effect.http.contentType = contentType
        }
        return effect
    }

    private func answer(_ effect: Phi_Host_V1_Effect,
                        endpoint: DataCoreEndpoint = endpoint()) async -> Phi_Host_V1_EffectCompletion {
        await DataCoreHTTP.answer(effect, endpoint: endpoint,
                                  transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()))
    }

    func testAKeyServiceRequestCarriesTheTokenAndNoCacheAndItsAnswerComesBack() async {
        FakeHost.reset(.answer(status: 200,
                               headers: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT", "Retry-After": "120",
                                         "Content-Type": "application/json"],
                               chunks: [Data("{\"a\":1}".utf8)], finish: true))
        let completion = await answer(effect(.get, "/keys/v1/account"))
        let sent = FakeHost.requests
        XCTAssertEqual(sent.count, 1)
        let request = sent[0].request
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://sync.example.test/keys/v1/account")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 45)
        XCTAssertTrue(sent[0].body?.isEmpty ?? true)
        // The answer as it came.
        XCTAssertEqual(completion.token, token())
        XCTAssertEqual(completion.http.response.status, 200)
        XCTAssertEqual(completion.http.response.body, Data("{\"a\":1}".utf8))
        XCTAssertEqual(completion.http.response.date, ["Sun, 06 Nov 1994 08:49:37 GMT"])
        XCTAssertEqual(completion.http.response.retryAfter, ["120"])
    }

    func testAKeyServicePutCarriesItsJSONBody() async {
        FakeHost.reset(.answer(status: 201, headers: [:], chunks: [], finish: true))
        let body = Data("{\"envelope\":\"AAAA\"}".utf8)
        let completion = await answer(effect(.put, "/keys/v1/profiles/p1", body: body, contentType: .json))
        let request = FakeHost.requests[0].request
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cache-Control"))
        XCTAssertEqual(FakeHost.requests[0].body, body)
        XCTAssertEqual(completion.http.response.status, 201)
        XCTAssertEqual(completion.http.response.date, [])
    }

    func testASyncCommandIsAPostOfRawBytesWithItsQuery() async {
        FakeHost.reset(.answer(status: 200, headers: ["Date": "Mon, 07 Nov 1994 08:49:37 GMT"],
                               chunks: [Data([1, 2, 3])], finish: true))
        let body = Data([0x0A, 0x00, 0xFF, 0x10])
        let completion = await answer(effect(.post, "/chromium-sync/phi/command/?client_id=device-key-1",
                                             body: body, contentType: .octetStream))
        let request = FakeHost.requests[0].request
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://sync.example.test/chromium-sync/phi/command/?client_id=device-key-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(FakeHost.requests[0].body, body)
        XCTAssertEqual(completion.http.response.body, Data([1, 2, 3]))
        XCTAssertEqual(completion.http.response.date, ["Mon, 07 Nov 1994 08:49:37 GMT"])
    }

    func testAPatchIsSentAsAPatch() async {
        FakeHost.reset(.answer(status: 409, headers: [:], chunks: [], finish: true))
        let completion = await answer(effect(.patch, "/keys/v1/profiles/p1", body: Data("{}".utf8),
                                             contentType: .json))
        XCTAssertEqual(FakeHost.requests[0].request.httpMethod, "PATCH")
        XCTAssertEqual(completion.http.response.status, 409)
    }

    func testATransportFailureIsNoResponse() async {
        FakeHost.reset(.fail(.timedOut))
        let completion = await answer(effect(.get, "/keys/v1/devices"))
        XCTAssertEqual(FakeHost.requests.count, 1)
        XCTAssertEqual(completion.http.kind, .noResponse(Phi_Host_V1_Empty()))
    }

    func testNothingIsSentWithoutAToken() async {
        for missing in [nil, ""] as [String?] {
            FakeHost.reset(.answer(status: 200, headers: [:], chunks: [], finish: true))
            let completion = await answer(effect(.get, "/keys/v1/account"), endpoint: endpoint(token: missing))
            XCTAssertTrue(FakeHost.requests.isEmpty)
            XCTAssertEqual(completion.http.kind, .noResponse(Phi_Host_V1_Empty()))
        }
    }

    func testARedirectIsNotFollowed() async {
        FakeHost.reset(.redirect(to: "https://elsewhere.example.test/keys/v1/account"))
        let completion = await answer(effect(.get, "/keys/v1/account"))
        XCTAssertEqual(FakeHost.requests.map { $0.request.url?.host }, ["sync.example.test"])
        XCTAssertEqual(completion.http.response.status, 302)
    }

    func testAPathThatIsNotAbsoluteOrAMethodThatIsNotKnownSendsNothing() async {
        FakeHost.reset(.answer(status: 200, headers: [:], chunks: [], finish: true))
        let relative = await answer(effect(.get, "keys/v1/account"))
        let unknown = await answer(effect(.unspecified, "/keys/v1/account"))
        XCTAssertTrue(FakeHost.requests.isEmpty)
        XCTAssertEqual(relative.http.kind, .noResponse(Phi_Host_V1_Empty()))
        XCTAssertEqual(unknown.http.kind, .noResponse(Phi_Host_V1_Empty()))
    }

    func testABaseWithAPathKeepsItsPath() {
        let request = DataCoreHTTP.request(effect(.get, "/keys/v1/account").http,
                                           endpoint: endpoint(base: "https://sync.example.test/base/"),
                                           token: syntheticToken)
        XCTAssertEqual(request?.url?.absoluteString, "https://sync.example.test/base/keys/v1/account")
    }

    /// The timing line of a request (2026-12-01) names its method, its path
    /// without the query and what came back; nothing of the token, the
    /// query or the bodies.
    func testTheTimingLineOfARequestCarriesNoTokenQueryOrBody() async {
        let lines = TimingLines()
        FakeHost.reset(.answer(status: 200, headers: [:], chunks: [Data("answer-body".utf8)], finish: true))
        _ = await DataCoreHTTP.answer(
            effect(.post, "/chromium-sync/phi/command/?client_id=device-key-1",
                   body: Data("request-body".utf8), contentType: .octetStream),
            endpoint: endpoint(),
            transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
            note: { lines.add($0) })
        _ = await DataCoreHTTP.answer(
            effect(.get, "/keys/v1/account"), endpoint: endpoint(token: nil),
            transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
            note: { lines.add($0) })
        let all = lines.all
        XCTAssertEqual(all.count, 2)
        XCTAssertTrue(all[0].hasPrefix("http POST /chromium-sync/phi/command/: status 200, 11 bytes, token "), all[0])
        XCTAssertTrue(all[0].hasSuffix(" ms"), all[0])
        XCTAssertTrue(all[1].hasPrefix("http GET /keys/v1/account: not sent, token "), all[1])
        for line in all {
            for secret in [syntheticToken, "client_id", "device-key-1", "request-body", "answer-body", "Bearer"] {
                XCTAssertFalse(line.contains(secret), line)
            }
        }
    }
}

/// The lines that a `note` took, from any thread.
final class TimingLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) { lock.withLock { lines.append(line) } }

    var all: [String] { lock.withLock { lines } }
}
