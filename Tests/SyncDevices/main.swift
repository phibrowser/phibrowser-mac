import Foundation

final class DeviceProtocol: URLProtocol {
    static var requests: [URLRequest] = []
    static var status = 200
    static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct DeviceTests {
    /// URLProtocol sees an uploaded body as a stream, not `httpBody`.
    static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeviceProtocol.self]
        let session = URLSession(configuration: config)
        let client = KeyEnvelopeAPIClient(session: session, tokenProvider: { "test-token" })
        DeviceProtocol.body = Data(#"[{"device_key_id":"a","name":"Mac","platform":"macos","status":"active","created_at":"2026-09-23T01:00:00.123456Z","public_key":"unused"},{"device_key_id":"b","name":"Mac","platform":"macos","status":"revoked","created_at":"2026-09-22T01:00:00Z","revoked_at":"2026-09-23T01:00:00Z"}]"#.utf8)
        let devices = try await client.listDevices()
        precondition(devices.map(\.deviceKeyID) == ["a", "b"])
        precondition(devices[0].status == "active" && devices[1].revokedAt != nil)
        let request = DeviceProtocol.requests[0]
        precondition(request.httpMethod == "GET" && request.url?.path == "/keys/v1/devices")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
        precondition(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
        DeviceProtocol.body = Data("[]".utf8)
        let empty = try await client.listDevices()
        precondition(empty.isEmpty && DeviceProtocol.requests.count == 2)
        DeviceProtocol.status = 503
        do { _ = try await client.listDevices(); preconditionFailure("503 must not become an empty list") }
        catch KeyAPIError.http(503, _) {}
        let requests = DeviceProtocol.requests.count
        let signedOut = KeyEnvelopeAPIClient(session: session, tokenProvider: { nil })
        do { _ = try await signedOut.listDevices(); preconditionFailure("nil token must fail") }
        catch KeyAPIError.transport {}
        precondition(DeviceProtocol.requests.count == requests)
        print("PASS devices: DTO, fractional dates, identities, fresh GET, empty versus failure, missing token")

        // Account reset and legacy revoke: refusals are matched on the body code.
        let operation = UUID()
        DeviceProtocol.status = 200
        DeviceProtocol.body = Data(#"{"operation_id":"x","device_key_id":"a","outcome":"reset"}"#.utf8)
        try await client.resetAccount(operationId: operation, deviceKeyId: "a")
        let reset = DeviceProtocol.requests.last!
        precondition(reset.httpMethod == "PUT"
            && reset.url?.path == "/keys/v1/reset-operations/\(operation.uuidString.lowercased())")
        precondition(reset.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        let sent = try JSONSerialization.jsonObject(with: Self.body(of: reset)) as? [String: String]
        precondition(sent == ["device_key_id": "a"])
        DeviceProtocol.body = Data(#"{"outcome":"something_else"}"#.utf8)
        do { try await client.resetAccount(operationId: operation, deviceKeyId: "a"); preconditionFailure("unknown outcome") }
        catch KeyAPIError.decode {}
        DeviceProtocol.status = 409
        DeviceProtocol.body = Data(#"{"code":"not_last_device","message":"another device is still active"}"#.utf8)
        do { try await client.resetAccount(operationId: operation, deviceKeyId: "a"); preconditionFailure("409") }
        catch KeyAPIError.notLastDevice {}
        DeviceProtocol.body = Data(#"{"code":"conflict","message":"x"}"#.utf8)
        do { try await client.resetAccount(operationId: operation, deviceKeyId: "a"); preconditionFailure("409") }
        catch KeyAPIError.http(409, _) {}
        DeviceProtocol.status = 404
        DeviceProtocol.body = Data(#"{"code":"device_not_found","message":"x"}"#.utf8)
        do { try await client.resetAccount(operationId: operation, deviceKeyId: "a"); preconditionFailure("404") }
        catch KeyAPIError.deviceNotFound {}
        DeviceProtocol.body = Data("404 page not found".utf8)
        do { try await client.resetAccount(operationId: operation, deviceKeyId: "a"); preconditionFailure("404") }
        catch KeyAPIError.http(404, _) {}
        DeviceProtocol.status = 409
        DeviceProtocol.body = Data(#"{"code":"last_device","message":"cannot revoke the last active device"}"#.utf8)
        do { try await client.revokeDevice(deviceKeyId: "a"); preconditionFailure("409") }
        catch KeyAPIError.lastActiveDevice {}
        DeviceProtocol.body = Data(#"{"code":"operation_conflict","message":"x"}"#.utf8)
        do { try await client.revokeDevice(deviceKeyId: "a"); preconditionFailure("409") }
        catch KeyAPIError.http(409, _) {}
        print("PASS reset: PUT path and body, outcome check, not_last_device, device_not_found, other 409/404; revoke last_device only")

        // Key states: ids are read from every answer that carries one (missing, null and ""
        // mean unnamed), sent only when named, and 409 key_state_changed is matched on its code.
        func sentBody() -> [String: Any] {
            try! JSONSerialization.jsonObject(with: Self.body(of: DeviceProtocol.requests.last!)) as! [String: Any]
        }
        let ks = "0b5a3c9e-8d1f-4c2a-9e7b-1f2d3c4b5a69"
        let account = #"{"recovery_salt":"AAAA","kdf_version":"v","kdf_params":{},"recovery_ark_envelope":"AQID","ark_generation":1"#
        DeviceProtocol.status = 200
        for (suffix, expected) in [(#","key_state_id":"\#(ks)"}"#, ks), ("}", nil), (#","key_state_id":null}"#, nil),
                                   (#","key_state_id":""}"#, nil)] as [(String, String?)] {
            DeviceProtocol.body = Data((account + suffix).utf8)
            let read = try await client.getAccount()
            precondition(read?.keyStateId == expected)
        }
        for (field, expected) in [(#","key_state_id":"\#(ks)""#, ks), ("", nil), (#","key_state_id":"""#, nil)] as [(String, String?)] {
            DeviceProtocol.body = Data(#"{"ark_envelope":"AQID"\#(field)}"#.utf8)
            let envelope = try await client.getDeviceEnvelope(deviceKeyId: "a")
            precondition(envelope?.arkEnvelope == Data([1, 2, 3]) && envelope?.keyStateId == expected)
            DeviceProtocol.body = Data(#"{"domain_key_envelope":"AQID"\#(field)}"#.utf8)
            let domain = try await client.getDomainKey(domain: "phi")
            precondition(domain?.keyStateId == expected)
            DeviceProtocol.body = Data(#"{"request_id":"r","requesting_public_key":"AQID","name":"Mac","platform":"macos","status":"approved","granted_ark_envelope":"AQID","created_at":"2026-12-01T00:00:00Z"\#(field.replacingOccurrences(of: "key_state_id", with: "granted_key_state_id"))}"#.utf8)
            let join = try await client.getJoinRequest(id: "r")
            precondition(join.grantedKeyStateId == expected)
        }
        // The account's current key state beside the key's own binding; the two never mix.
        for (field, expected) in [(#","account_key_state_id":"\#(ks)""#, ks), ("", nil),
                                  (#","account_key_state_id":null"#, nil), (#","account_key_state_id":"""#, nil)]
            as [(String, String?)] {
            DeviceProtocol.body = Data(#"{"domain_key_envelope":"AQID","key_state_id":""\#(field)}"#.utf8)
            let domain = try await client.getDomainKey(domain: "phi")
            precondition(domain?.accountKeyStateId == expected && domain?.keyStateId == nil)
        }
        DeviceProtocol.status = 404
        let missing = try await client.getDeviceEnvelope(deviceKeyId: "a")
        precondition(missing == nil)

        DeviceProtocol.status = 204
        DeviceProtocol.body = Data()
        try await client.postDevice(deviceKeyId: "a", publicKey: Data([1]), name: "Mac", platform: "macos",
                                    arkEnvelope: Data([2]), keyStateId: ks)
        precondition(sentBody()["key_state_id"] as? String == ks)
        try await client.postDevice(deviceKeyId: "a", publicKey: Data([1]), name: "Mac", platform: "macos",
                                    arkEnvelope: Data([2]), keyStateId: nil)
        precondition(sentBody()["key_state_id"] == nil && sentBody()["ark_envelope"] != nil)
        try await client.postDevice(deviceKeyId: "a", publicKey: Data([1]), name: "Mac", platform: "macos",
                                    arkEnvelope: nil, keyStateId: ks)
        precondition(sentBody()["key_state_id"] == nil, "a name travels only with an envelope")
        try await client.putDeviceEnvelope(deviceKeyId: "a", arkEnvelope: Data([2]), keyStateId: ks)
        let put = DeviceProtocol.requests.last!
        precondition(put.httpMethod == "PUT" && put.url?.path == "/keys/v1/devices/a/envelope")
        precondition(sentBody() as NSDictionary == ["ark_envelope": "Ag==", "key_state_id": ks] as NSDictionary)
        try await client.approveJoinRequest(id: "r", grantedArkEnvelope: Data([2]), resolvedByDeviceKeyId: "a", keyStateId: ks)
        precondition(sentBody()["key_state_id"] as? String == ks)
        try await client.approveJoinRequest(id: "r", grantedArkEnvelope: Data([2]), resolvedByDeviceKeyId: "a", keyStateId: nil)
        precondition(sentBody()["key_state_id"] == nil)

        DeviceProtocol.status = 409
        DeviceProtocol.body = Data(#"{"code":"key_state_changed","message":"x"}"#.utf8)
        do { try await client.postDevice(deviceKeyId: "a", publicKey: Data([1]), name: "Mac", platform: "macos",
                                         arkEnvelope: Data([2]), keyStateId: ks); preconditionFailure("409") }
        catch KeyAPIError.keyStateChanged {}
        do { try await client.putDeviceEnvelope(deviceKeyId: "a", arkEnvelope: Data([2]), keyStateId: ks); preconditionFailure("409") }
        catch KeyAPIError.keyStateChanged {}
        do { try await client.approveJoinRequest(id: "r", grantedArkEnvelope: Data([2]), resolvedByDeviceKeyId: "a",
                                                 keyStateId: ks); preconditionFailure("409") }
        catch KeyAPIError.keyStateChanged {}
        DeviceProtocol.body = Data(#"{"code":"device_revoked","message":"x"}"#.utf8)
        do { try await client.postDevice(deviceKeyId: "a", publicKey: Data([1]), name: "Mac", platform: "macos",
                                         arkEnvelope: Data([2]), keyStateId: ks); preconditionFailure("409") }
        catch KeyAPIError.http(409, _) {}
        do { try await client.approveJoinRequest(id: "r", grantedArkEnvelope: Data([2]), resolvedByDeviceKeyId: "a",
                                                 keyStateId: ks); preconditionFailure("409") }
        catch JoinRequestError.notPending {}
        // PUT /account reports the key state it created; an old instance answers 204.
        for (status, body, expected) in [(200, #"{"key_state_id":"\#(ks)"}"#, AccountCreation.created(keyStateId: ks)),
                                         (200, #"{"key_state_id":""}"#, .created(keyStateId: nil)),
                                         (204, "", .created(keyStateId: nil)),
                                         (409, #"{"code":"already_initialized"}"#, .alreadyInitialized)] {
            DeviceProtocol.status = status
            DeviceProtocol.body = Data(body.utf8)
            let creation = try await client.putAccount(salt: Data([1]), kdfVersion: "v", kdfParams: Data("{}".utf8),
                                                       recoveryEnvelope: Data([2]))
            precondition(creation == expected)
        }

        // Conditional domain key write.
        for (status, body, expected) in [(204, "", BoundDomainKeyWrite.written),
                                         (404, "404 page not found", .routeMissing),
                                         (409, #"{"code":"already_exists"}"#, .conflict)] {
            DeviceProtocol.status = status
            DeviceProtocol.body = Data(body.utf8)
            let write = try await client.putBoundDomainKey(keyStateId: ks, domain: "phi", envelope: Data([2]))
            precondition(write == expected)
        }
        let bound = DeviceProtocol.requests.last!
        precondition(bound.httpMethod == "PUT" && bound.url?.path == "/keys/v1/key-states/\(ks)/domains/phi")
        precondition(sentBody() as NSDictionary == ["domain_key_envelope": "Ag=="] as NSDictionary)
        DeviceProtocol.status = 409
        DeviceProtocol.body = Data(#"{"code":"key_state_changed","message":"x"}"#.utf8)
        do { _ = try await client.putBoundDomainKey(keyStateId: ks, domain: "phi", envelope: Data([2])); preconditionFailure("409") }
        catch KeyAPIError.keyStateChanged {}
        DeviceProtocol.status = 500
        DeviceProtocol.body = Data()
        do { _ = try await client.putBoundDomainKey(keyStateId: ks, domain: "phi", envelope: Data([2])); preconditionFailure("500") }
        catch KeyAPIError.http(500, _) {}
        print("PASS key states: ids read from account, envelope, domain and join answers (missing/null/empty unnamed); sent only when named; key_state_changed by code only; account create id; conditional domain write outcomes")
    }
}
