// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// A synthetic sync host: a URLProtocol that answers every request itself
/// and records what it was asked. Nothing leaves the process.
final class FakeHost: URLProtocol, @unchecked Sendable {
    /// How the host answers one request.
    enum Script: Sendable {
        case answer(status: Int, headers: [String: String], chunks: [Data], finish: Bool)
        case redirect(to: String)
        case fail(URLError.Code)
    }

    struct Recorded: Sendable {
        let request: URLRequest
        let body: Data?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var script: Script = .fail(.notConnectedToInternet)
    nonisolated(unsafe) private static var recorded: [Recorded] = []
    nonisolated(unsafe) private static var stops = 0

    static func reset(_ next: Script) {
        lock.withLock {
            script = next
            recorded = []
            stops = 0
        }
    }

    static var requests: [Recorded] { lock.withLock { recorded } }
    static var stopCount: Int { lock.withLock { stops } }

    static func configuration() -> URLSessionConfiguration {
        let configuration = DataCoreURLSessionTransport.configuration()
        configuration.protocolClasses = [FakeHost.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        let script = Self.lock.withLock { () -> Script in
            Self.recorded.append(Recorded(request: request, body: body))
            return Self.script
        }
        guard let url = request.url, let client else { return }
        switch script {
        case .answer(let status, let headers, let chunks, let finish):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client.urlProtocol(self, didLoad: chunk)
            }
            if finish {
                client.urlProtocolDidFinishLoading(self)
            }
        case .redirect(let location):
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": location])!
            var next = URLRequest(url: URL(string: location)!)
            next.httpMethod = request.httpMethod
            client.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            // A client that refuses the redirect takes this answer as the
            // answer.
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
        case .fail(let code):
            client.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {
        Self.lock.withLock { Self.stops += 1 }
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// The session's side as a test sees it: what the executors answered.
final class FakeAnswers: DataCoreEffectAnswers, @unchecked Sendable {
    private let lock = NSLock()
    private var _completions: [Phi_Host_V1_EffectCompletion] = []
    private var _keys: [Data] = []
    private var _bytes: [Data] = []
    private var _ended = 0
    /// What a delivery of bytes answers.
    var delivery: Phi_Host_V1_StreamDeliveryOutcome = .taken

    var completions: [Phi_Host_V1_EffectCompletion] { lock.withLock { _completions } }
    var keys: [Data] { lock.withLock { _keys } }
    var bytes: [Data] { lock.withLock { _bytes } }
    var ended: Int { lock.withLock { _ended } }

    func completeEffect(_ completion: Phi_Host_V1_EffectCompletion) throws {
        lock.withLock { _completions.append(completion) }
    }

    func completeEffect(_ effect: Phi_Host_V1_Effect, deviceKey: UnsafeRawBufferPointer) throws {
        lock.withLock { _keys.append(Data(deviceKey)) }
    }

    func streamBytes(stream: Phi_Host_V1_EffectToken, data: Data) async throws -> Phi_Host_V1_StreamDeliveryOutcome {
        lock.withLock {
            _bytes.append(data)
            return delivery
        }
    }

    func streamEnded(stream: Phi_Host_V1_EffectToken) async throws -> Phi_Host_V1_StreamDeliveryOutcome {
        lock.withLock { _ended += 1 }
        return .taken
    }
}

/// A device key that lives in memory only.
struct MemoryDeviceKeys: DataCoreDeviceKeySource {
    let key: Curve25519.KeyAgreement.PrivateKey?

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        key
    }
}

let syntheticToken = "synthetic-token"

func endpoint(base: String = "https://sync.example.test", token: String? = syntheticToken) -> DataCoreEndpoint {
    DataCoreEndpoint(baseURL: base, token: { token })
}

func token(serial: UInt64 = 21) -> Phi_Host_V1_EffectToken {
    var token = Phi_Host_V1_EffectToken()
    token.mount = 5
    token.serial = serial
    return token
}

/// Waits until `condition` holds, at most two seconds.
func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<200 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("the condition did not hold in time", file: file, line: line)
}
