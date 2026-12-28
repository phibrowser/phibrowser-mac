// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The request that `compatibility/sync-stream-request.json` of the core
/// (format of its reference revision `094e85c`) records for the reviewed
/// legacy client, copied here by hand: the values are the fixture's, not
/// produced by this code.
private enum Reference {
    static let method = "GET"
    static let host = "sync.example.test"
    static let path = "/sync/invalidations"
    static let basePath = "/base/sync/invalidations"
    static let query = "client_id=device-key-1"
    static let accept = "text/event-stream"
    static let authorization = "Bearer synthetic-token"
    static let timeout: TimeInterval = 45
}

final class StreamTests: XCTestCase {
    private func openEffect(serial: UInt64 = 21) -> Phi_Host_V1_Effect {
        var effect = Phi_Host_V1_Effect()
        effect.token = token(serial: serial)
        effect.openInvalidationStream.path = "/sync/invalidations?client_id=device-key-1"
        return effect
    }

    private func effects(_ answers: FakeAnswers, base: String = "https://sync.example.test",
                         token: String? = syntheticToken) -> DataCoreEffects {
        DataCoreEffects(answers: answers,
                        endpoint: endpoint(base: base, token: token),
                        transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                        deviceKeys: MemoryDeviceKeys(key: nil),
                        streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()))
    }

    func testTheRequestIsTheReferenceRequest() async {
        for (base, path) in [("https://sync.example.test", Reference.path),
                             ("https://sync.example.test/base/", Reference.basePath)] {
            FakeHost.reset(.answer(status: 200, headers: ["Content-Type": "text/event-stream"],
                                   chunks: [], finish: true))
            let answers = FakeAnswers()
            let effects = effects(answers, base: base)
            effects.handle(openEffect())
            await eventually { answers.ended == 1 }
            let sent = FakeHost.requests
            XCTAssertEqual(sent.count, 1)
            let request = sent[0].request
            let url = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            XCTAssertEqual(request.httpMethod, Reference.method)
            XCTAssertEqual(url?.host, Reference.host)
            XCTAssertEqual(url?.path, path)
            XCTAssertEqual(url?.query, Reference.query)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), Reference.accept)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), Reference.authorization)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(request.timeoutInterval, Reference.timeout)
            XCTAssertTrue(sent[0].body?.isEmpty ?? true)
            effects.closeStreams()
        }
    }

    func testTheHeadThenTheBodyInPartsThenTheEnd() async {
        let large = Data((0..<150_000).map { UInt8($0 % 251) })
        FakeHost.reset(.answer(status: 200,
                               headers: ["Content-Type": "text/event-stream", "Date": "Sun, 06 Nov 1994 08:49:37 GMT"],
                               chunks: [Data("event: ready\n".utf8), large], finish: true))
        let answers = FakeAnswers()
        let effects = effects(answers)
        effects.handle(openEffect())
        await eventually { answers.ended == 1 }
        let head = answers.completions.first
        XCTAssertEqual(head?.token, token())
        XCTAssertEqual(head?.streamOpened.head.status, 200)
        XCTAssertEqual(head?.streamOpened.head.contentType, ["text/event-stream"])
        XCTAssertEqual(head?.streamOpened.head.date, ["Sun, 06 Nov 1994 08:49:37 GMT"])
        XCTAssertTrue(answers.bytes.allSatisfy { $0.count <= 65536 && !$0.isEmpty })
        XCTAssertEqual(answers.bytes.reduce(Data(), +), Data("event: ready\n".utf8) + large)
        effects.closeStreams()
    }

    func testAStatusOtherThan200HandsNoBodyAndCloses() async {
        // With a content type: without one, the URL loading system sniffs the
        // body and hands the head over only with enough bytes or the end.
        FakeHost.reset(.answer(status: 503, headers: ["Retry-After": "120", "Content-Type": "application/json"],
                               chunks: [Data("{}".utf8)], finish: false))
        let answers = FakeAnswers()
        let effects = effects(answers)
        effects.handle(openEffect())
        await eventually { FakeHost.stopCount > 0 }
        XCTAssertEqual(answers.completions.first?.streamOpened.head.status, 503)
        XCTAssertEqual(answers.completions.first?.streamOpened.head.retryAfter, ["120"])
        XCTAssertTrue(answers.bytes.isEmpty)
        XCTAssertFalse(effects.streamIsOpen)
        effects.closeStreams()
    }

    func testNoAnswerIsNoResponse() async {
        FakeHost.reset(.fail(.notConnectedToInternet))
        let answers = FakeAnswers()
        let effects = effects(answers)
        effects.handle(openEffect())
        await eventually { !answers.completions.isEmpty }
        XCTAssertEqual(answers.completions.first?.streamOpened.kind, .noResponse(Phi_Host_V1_Empty()))
        effects.closeStreams()
    }

    func testNothingIsOpenedWithoutAToken() async {
        FakeHost.reset(.answer(status: 200, headers: [:], chunks: [], finish: true))
        let answers = FakeAnswers()
        let effects = effects(answers, token: nil)
        effects.handle(openEffect())
        await eventually { !answers.completions.isEmpty }
        XCTAssertTrue(FakeHost.requests.isEmpty)
        XCTAssertEqual(answers.completions.first?.streamOpened.kind, .noResponse(Phi_Host_V1_Empty()))
        effects.closeStreams()
    }

    func testTheCoresCloseClosesTheConnection() async {
        FakeHost.reset(.answer(status: 200, headers: ["Content-Type": "text/event-stream"],
                               chunks: [Data(": heartbeat\n\n".utf8)], finish: false))
        let answers = FakeAnswers()
        let effects = effects(answers)
        XCTAssertFalse(effects.streamIsOpen)
        effects.handle(openEffect())
        // Asked for, and not answered yet.
        XCTAssertFalse(effects.streamIsOpen)
        await eventually { answers.bytes.count == 1 }
        XCTAssertTrue(effects.streamIsOpen)
        XCTAssertEqual(FakeHost.stopCount, 0)
        // Another stream's close changes nothing.
        effects.streamClosed(token(serial: 99))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(FakeHost.stopCount, 0)
        effects.streamClosed(token())
        XCTAssertFalse(effects.streamIsOpen)
        await eventually { FakeHost.stopCount == 1 }
        effects.closeStreams()
    }

    func testBytesThatAreNotTakenCloseTheConnection() async {
        FakeHost.reset(.answer(status: 200, headers: ["Content-Type": "text/event-stream"],
                               chunks: [Data("event: ready\n\n".utf8)], finish: false))
        let answers = FakeAnswers()
        answers.delivery = .notCurrent
        let effects = effects(answers)
        effects.handle(openEffect())
        await eventually { FakeHost.stopCount == 1 }
        XCTAssertEqual(answers.bytes.count, 1)
        effects.closeStreams()
    }

    func testTheSessionsCloseClosesTheConnection() async {
        FakeHost.reset(.answer(status: 200, headers: ["Content-Type": "text/event-stream"],
                               chunks: [Data(": heartbeat\n\n".utf8)], finish: false))
        let answers = FakeAnswers()
        let effects = effects(answers)
        effects.handle(openEffect())
        await eventually { answers.bytes.count == 1 }
        effects.closeStreams()
        await eventually { FakeHost.stopCount == 1 }
    }

    func testANewOpenEndsTheConnectionBefore() async {
        FakeHost.reset(.answer(status: 200, headers: ["Content-Type": "text/event-stream"],
                               chunks: [Data(": heartbeat\n\n".utf8)], finish: false))
        let answers = FakeAnswers()
        let effects = effects(answers)
        effects.handle(openEffect(serial: 21))
        await eventually { answers.bytes.count == 1 }
        effects.handle(openEffect(serial: 22))
        await eventually { answers.bytes.count == 2 }
        XCTAssertEqual(FakeHost.stopCount, 1)
        XCTAssertEqual(FakeHost.requests.count, 2)
        effects.closeStreams()
    }
}
