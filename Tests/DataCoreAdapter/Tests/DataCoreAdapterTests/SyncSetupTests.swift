// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// A synthetic key and sync service for one account, as a URLProtocol behind
/// the app's own HTTP and stream executors: it keeps what the core's creates
/// and its registration gave it and answers reads from that (the shape of the
/// binding's own witness, `AccountSessionTests.KeyService`). Nothing leaves the
/// process; no real service, account, token or credential.
final class FakeKeyService: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var held: [String: Data] = [:]
    nonisolated(unsafe) private static var device: [String: Any]?
    nonisolated(unsafe) private static var profiles: [String] = []
    nonisolated(unsafe) private static var log: [String] = []
    nonisolated(unsafe) private static var offline = false

    /// The first pull of an account that holds nothing: no entity, no more
    /// pages, an empty marker of the Phi data type, the store's birthday.
    private static let emptyPull = Data(
        [0x12, 0x09, 0x20, 0x00, 0x2a, 0x05, 0x08, 0xd0, 0x0f, 0x12, 0x00, 0x32, 0x08] + Array("birthday".utf8))

    /// A fresh service. `accountKeys` holds keys that another device made.
    static func reset(accountKeys: Data? = nil, offline: Bool = false) {
        lock.withLock {
            held = [:]
            if let accountKeys { held["/keys/v1/account"] = accountKeys }
            device = nil
            profiles = []
            log = []
            Self.offline = offline
        }
    }

    static var requests: [String] { lock.withLock { log } }
    static var bodies: [Data] { lock.withLock { Array(held.values) } }

    static func configuration() -> URLSessionConfiguration {
        let configuration = DataCoreURLSessionTransport.configuration()
        configuration.protocolClasses = [FakeKeyService.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        guard let (status, data) = Self.answer(method: request.httpMethod ?? "GET", path: url.path, body: body) else {
            client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func answer(method: String, path: String, body: Data) -> (Int, Data)? {
        lock.withLock {
            log.append("\(method) \(path)")
            if offline { return nil }
            let missing = (404, Data("{}".utf8))
            let profilePrefix = "/keys/v1/profiles/"
            switch (method, path) {
            case ("POST", let path) where path.hasPrefix("/chromium-sync/"):
                return (200, emptyPull)
            case ("GET", "/keys/v1/profiles"):
                return (200, try! JSONSerialization.data(withJSONObject: profiles.map { ["profile_uuid": $0] }))
            case ("GET", let path) where path.hasPrefix(profilePrefix):
                guard let stored = held[path],
                      let sent = (try? JSONSerialization.jsonObject(with: stored)) as? [String: Any],
                      let envelope = sent["profile_key_envelope"] else { return missing }
                return (200, try! JSONSerialization.data(withJSONObject: [
                    "profile_uuid": String(path.dropFirst(profilePrefix.count)), "profile_key_envelope": envelope,
                ]))
            case ("PUT", let path) where path.hasPrefix(profilePrefix):
                guard held[path] == nil else { return (409, Data("{}".utf8)) }
                held[path] = body
                profiles.append(String(path.dropFirst(profilePrefix.count)))
                return (204, Data())
            case ("PUT", let path):
                guard held[path] == nil else { return (409, Data("{}".utf8)) }
                held[path] = body
                return (204, Data())
            case ("POST", "/keys/v1/devices"):
                device = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                return (204, Data())
            case ("GET", "/keys/v1/devices"):
                var list: [[String: Any]] = []
                if let device {
                    list.append(["device_key_id": device["device_key_id"]!, "public_key": device["public_key"]!,
                                 "status": "active"])
                }
                return (200, try! JSONSerialization.data(withJSONObject: list))
            case ("GET", let path) where path.hasSuffix("/envelope"):
                guard let envelope = device?["ark_envelope"] else { return missing }
                return (200, try! JSONSerialization.data(withJSONObject: ["ark_envelope": envelope]))
            case ("GET", let path):
                guard let stored = held[path] else { return missing }
                return (200, stored)
            default:
                return (404, Data("{}".utf8))
            }
        }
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

/// Scripted answers of the setup works, for the states that a synthetic
/// service cannot produce (busy, a changed device key, a pairing with choices).
final class ScriptedSetupWorks: DataCoreSetupWorks, @unchecked Sendable {
    var stage: Phi_Host_V1_SetupStage = .notBegun
    var busy = false
    var keys: Phi_Host_V1_AccountKeysState = .recoveryCode
    var code = "ABCDE-FGHJK-MNPQR-STVWX"
    var recovery: Phi_Host_V1_RecoveryOutcome = .confirmed
    var registration: Phi_Host_V1_DeviceRegistrationOutcome = .registered
    var review: Phi_Host_V1_PairingReviewState = .nothingToChoose
    var pairing: Phi_Host_V1_PairingOutcome = .paired
    private(set) var calls: [String] = []
    private(set) var typed: [String] = []

    func inspectSetup() async throws -> Phi_Host_V1_SetupState {
        calls.append("inspect")
        var state = Phi_Host_V1_SetupState()
        state.stage = stage
        state.busy = busy
        return state
    }

    func createAccountKeys(show: (UnsafeRawBufferPointer) throws -> Void) async throws -> Phi_Host_V1_AccountKeysState {
        calls.append("createKeys")
        if keys == .recoveryCode {
            var bytes = Array(code.utf8)
            try bytes.withUnsafeBytes { try show($0) }
            for index in bytes.indices { bytes[index] = 0 }
        }
        return keys
    }

    func confirmRecovery(_ code: String) async throws -> Phi_Host_V1_RecoveryOutcome {
        calls.append("confirm")
        typed.append(code)
        if recovery == .confirmed, code != self.code { return .wrongCode }
        return recovery
    }

    func registerDevice(name: String, platform: String) async throws -> Phi_Host_V1_DeviceRegistrationOutcome {
        calls.append("register \(platform)")
        return registration
    }

    func reviewPairing() async throws -> Phi_Host_V1_PairingReview {
        calls.append("review")
        var answer = Phi_Host_V1_PairingReview()
        answer.state = review
        return answer
    }

    func confirmPairing(choices: Phi_Host_V1_PairingChoices?) async throws -> Phi_Host_V1_PairingOutcome {
        calls.append(choices == nil ? "pair" : "pair with choices")
        return pairing
    }
}

private func waitUntil(seconds: Double, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition(), Date() < end {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ line: String) { lock.withLock { values.append(line) } }
    var all: [String] { lock.withLock { values } }
}

/// Step A3: the first-time setup's pages over scripted answers.
@MainActor
final class SyncSetupFlowTests: XCTestCase {
    private func flow(_ works: ScriptedSetupWorks, notes: Lines = Lines(),
                      paired: @escaping () -> Void = {}) -> DataCoreSetupFlow {
        DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac", note: { notes.add($0) }, onPaired: paired)
    }

    /// Every stored value of the flow, as text: what the flow keeps.
    private func kept(_ flow: DataCoreSetupFlow) -> String {
        Mirror(reflecting: flow).children.map { "\($0.label ?? ""): \($0.value)" }.joined(separator: "\n")
    }

    func testANewAccountGoesFromTheIntroductionThroughTheCodeToPaired() async {
        let works = ScriptedSetupWorks()
        let notes = Lines()
        var pairedCount = 0
        let setup = flow(works, notes: notes, paired: { pairedCount += 1 })
        await setup.start()
        XCTAssertEqual(setup.page, .introduction)
        await setup.begin()
        XCTAssertEqual(setup.page, .recoveryCode(works.code))
        setup.codeSaved()
        // The code is gone with its page: nothing of the flow holds it.
        XCTAssertEqual(setup.page, .confirmCode(wrongCode: false, canShowAgain: true))
        XCTAssertFalse(kept(setup).contains(works.code), kept(setup))
        // Back asks the core again for the same code.
        await setup.showCodeAgain()
        XCTAssertEqual(setup.page, .recoveryCode(works.code))
        setup.codeSaved()
        await setup.confirm("WRONG")
        XCTAssertEqual(setup.page, .confirmCode(wrongCode: true, canShowAgain: true))
        await setup.confirm(works.code)
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(pairedCount, 1)
        XCTAssertEqual(works.calls, ["inspect", "createKeys", "createKeys", "confirm", "confirm", "register macos",
                                     "review", "pair"])
        // No line of the log carries the code.
        XCTAssertFalse(notes.all.isEmpty)
        XCTAssertFalse(notes.all.contains { $0.contains(works.code) }, "\(notes.all)")
        XCTAssertFalse(kept(setup).contains(works.code))
    }

    func testEachStageOfTheSetupHasItsPage() async {
        let cases: [(Phi_Host_V1_SetupStage, DataCoreSetupPage)] = [
            (.notBegun, .introduction),
            (.recoveryCode, .recoveryCode("ABCDE-FGHJK-MNPQR-STVWX")),
            (.confirmRecovery, .confirmCode(wrongCode: false, canShowAgain: false)),
            (.keysConfirmed, .done), (.pairingStaged, .done), (.paired, .done),
            (.joined, .stop(.joined)), (.joinRequired, .stop(.joinRequired)), (.revoked, .stop(.revoked)),
            (.unspecified, .problem(.failed)),
        ]
        for (stage, page) in cases {
            let works = ScriptedSetupWorks()
            works.stage = stage
            let setup = flow(works)
            await setup.start()
            XCTAssertEqual(setup.page, page, "\(stage)")
        }
        let busy = ScriptedSetupWorks()
        busy.busy = true
        let setup = flow(busy)
        await setup.start()
        XCTAssertEqual(setup.page, .problem(.busy))
    }

    func testEachAnswerOfTheKeysTheCodeTheRegistrationAndThePairingHasAPage() async {
        func begun(_ configure: (ScriptedSetupWorks) -> Void) async -> DataCoreSetupPage {
            let works = ScriptedSetupWorks()
            configure(works)
            let setup = flow(works)
            await setup.start()
            await setup.begin()
            if case .recoveryCode = setup.page {
                setup.codeSaved()
                await setup.confirm(works.code)
            }
            return setup.page
        }
        let keys: [(Phi_Host_V1_AccountKeysState, DataCoreSetupPage)] = [
            (.confirmRecovery, .confirmCode(wrongCode: false, canShowAgain: false)), (.confirmed, .done),
            (.joinRequired, .stop(.joinRequired)), (.notSignedIn, .problem(.notSignedIn)),
            (.unavailable, .problem(.unavailable)), (.deviceKeyMissing, .problem(.deviceKeyMissing)),
            (.busy, .problem(.busy)), (.unspecified, .problem(.failed)),
        ]
        for (state, page) in keys {
            let result = await begun { $0.keys = state }
            XCTAssertEqual(result, page, "keys \(state)")
        }
        let recovery: [(Phi_Host_V1_RecoveryOutcome, DataCoreSetupPage)] = [
            (.joinRequired, .stop(.joinRequired)), (.notSignedIn, .problem(.notSignedIn)),
            (.unavailable, .problem(.unavailable)), (.deviceKeyMissing, .problem(.deviceKeyMissing)),
            (.deviceKeyChanged, .problem(.deviceKeyChanged)), (.busy, .problem(.busy)),
            (.unspecified, .problem(.failed)),
        ]
        for (outcome, page) in recovery {
            let result = await begun { $0.recovery = outcome }
            XCTAssertEqual(result, page, "recovery \(outcome)")
        }
        let registration: [(Phi_Host_V1_DeviceRegistrationOutcome, DataCoreSetupPage)] = [
            (.joinRequired, .stop(.joinRequired)), (.revoked, .stop(.revoked)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.unspecified, .problem(.failed)),
        ]
        for (outcome, page) in registration {
            let result = await begun { $0.registration = outcome }
            XCTAssertEqual(result, page, "registration \(outcome)")
        }
        let review: [(Phi_Host_V1_PairingReviewState, DataCoreSetupPage)] = [
            (.paired, .done), (.choicesRequired, .stop(.accountHoldsData)),
            (.profilesUnavailable, .problem(.profilesUnavailable)), (.notSignedIn, .problem(.notSignedIn)),
            (.unavailable, .problem(.unavailable)), (.deviceKeyMissing, .problem(.deviceKeyMissing)),
            (.deviceKeyChanged, .problem(.deviceKeyChanged)), (.busy, .problem(.busy)),
            (.registerDevice, .problem(.failed)), (.profileUnresolved, .problem(.failed)),
            (.profileNotCreated, .problem(.failed)),
        ]
        for (state, page) in review {
            let result = await begun { $0.review = state }
            XCTAssertEqual(result, page, "review \(state)")
        }
        let pairing: [(Phi_Host_V1_PairingOutcome, DataCoreSetupPage)] = [
            (.choicesRequired, .stop(.accountHoldsData)), (.profilesUnavailable, .problem(.profilesUnavailable)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.nothingReviewed, .problem(.failed)), (.choicesRefused, .problem(.failed)),
        ]
        for (outcome, page) in pairing {
            let result = await begun { $0.pairing = outcome }
            XCTAssertEqual(result, page, "pairing \(outcome)")
        }
    }

    /// A pairing with choices is A5's: this version confirms only a review
    /// that has nothing to choose, and never sends choices.
    func testAnAccountThatHoldsDataOfAnotherDeviceIsNotPaired() async {
        let works = ScriptedSetupWorks()
        works.stage = .keysConfirmed
        works.review = .choicesRequired
        let setup = flow(works)
        await setup.start()
        XCTAssertEqual(setup.page, .stop(.accountHoldsData))
        XCTAssertEqual(works.calls, ["inspect", "register macos", "review"])
    }

    func testOnlyAnAccountStoreOfABuildWithSignInSetsUpOrUnlocks() {
        let account = DataCoreMountOwner(accountID: "auth0|someone", accountBackend: "production")
        XCTAssertTrue(DataCoreSyncStart.allowed(account, buildSupportsAuthentication: true))
        XCTAssertFalse(DataCoreSyncStart.allowed(account, buildSupportsAuthentication: false))
        XCTAssertFalse(DataCoreSyncStart.allowed(.guest, buildSupportsAuthentication: true))
        XCTAssertFalse(DataCoreSyncStart.allowed(.guest, buildSupportsAuthentication: false))
    }
}

/// Steps A3 and A4 on a real session, with the app's own executors in front of
/// the synthetic service.
final class SyncSetupSessionTests: ProfileMountTestCase {
    private func mount(keys: MemoryDeviceKeys) async throws -> (AccountSession, DataCoreEffects) {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let first = try await mountWithFirstRows(fake)
        await first.close()
        let relay = DataCoreEffectRelay()
        let session = try await AccountSession.open(try request(), onEffect: { relay.handle($0) })
        let profiles = DataCoreProfiles(record: DataCoreProfileRecord(fileURL: record), bridge: fake,
                                        store: session.mounted.store)
        let effects = DataCoreEffects(answers: session, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeKeyService.configuration()),
                                      deviceKeys: keys,
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeKeyService.configuration()),
                                      profiles: profiles)
        relay.attach { effects.handle($0) }
        return (session, effects)
    }

    @MainActor
    func testANewAccountIsSetUpPairedAndUnlockedAndAsksForARound() async throws {
        FakeKeyService.reset()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let (session, effects) = try await mount(keys: MemoryDeviceKeys(key: key))
        // Before any setup an unlock has nothing to unlock and asks nothing.
        let early = try await session.unlockSync()
        XCTAssertEqual(early, .notEnrolled)
        XCTAssertTrue(FakeKeyService.requests.isEmpty)
        let notes = Lines()
        var paired = 0
        let setup = DataCoreSetupFlow(works: session, deviceName: "Synthetic Mac", note: { notes.add($0) },
                                      onPaired: { paired += 1 })
        await setup.start()
        XCTAssertEqual(setup.page, .introduction)
        await setup.begin()
        guard case .recoveryCode(let code) = setup.page else { return XCTFail("\(setup.page)") }
        XCTAssertEqual(FakeKeyService.requests, ["GET /keys/v1/account"])
        setup.codeSaved()
        await setup.confirm("not the code")
        XCTAssertEqual(setup.page, .confirmCode(wrongCode: true, canShowAgain: true))
        XCTAssertEqual(FakeKeyService.requests, ["GET /keys/v1/account"])
        await setup.confirm(code)
        XCTAssertEqual(setup.page, .done, "\(FakeKeyService.requests)")
        XCTAssertEqual(paired, 1)
        // What the service holds carries neither the code nor the device key.
        for body in FakeKeyService.bodies {
            XCTAssertNil(body.range(of: Data(code.utf8)))
            XCTAssertNil(body.range(of: key.rawRepresentation))
        }
        XCTAssertFalse(notes.all.contains { $0.contains(code) })
        // A4: the unlock reaches ready and the rounds run.
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        session.onSyncStatus { feed.take($0, mount: 1) }
        let start = try await session.unlockSync()
        XCTAssertEqual(start, .started)
        await waitUntil(seconds: 15) { feed.state == .ready }
        XCTAssertEqual(feed.state, .ready, "\(FakeKeyService.requests)")
        let asked = try await session.requestSync(.user)
        XCTAssertEqual(asked, .requested)
        await waitUntil(seconds: 10) { FakeKeyService.requests.contains { $0.hasPrefix("POST /chromium-sync/") } }
        XCTAssertTrue(FakeKeyService.requests.contains { $0.hasPrefix("POST /chromium-sync/") },
                      "\(FakeKeyService.requests)")
        let foreground = try await session.requestSync(.foreground)
        XCTAssertEqual(foreground, .requested)
        effects.closeStreams()
        _ = try await session.close()
    }

    @MainActor
    func testAnAccountWhoseKeysAnotherDeviceMadeStopsAndWritesNothing() async throws {
        FakeKeyService.reset(accountKeys: Data(#"{"recovery_salt":"AAAAAAAAAAAAAAAAAAAAAA==","kdf_version":"hkdf-sha256-v1","kdf_params":{},"recovery_ark_envelope":"AAAAAAAAAAAAAAAAAAAAAA=="}"#.utf8))
        let (session, effects) = try await mount(keys: MemoryDeviceKeys(key: Curve25519.KeyAgreement.PrivateKey()))
        let setup = DataCoreSetupFlow(works: session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .stop(.joinRequired), "\(FakeKeyService.requests)")
        XCTAssertFalse(FakeKeyService.requests.contains { !$0.hasPrefix("GET ") }, "\(FakeKeyService.requests)")
        effects.closeStreams()
        _ = try await session.close()
    }

    @MainActor
    func testAServiceThatCannotBeReachedIsAProblemWithARetry() async throws {
        FakeKeyService.reset(offline: true)
        let (session, effects) = try await mount(keys: MemoryDeviceKeys(key: Curve25519.KeyAgreement.PrivateKey()))
        let setup = DataCoreSetupFlow(works: session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .problem(.unavailable))
        effects.closeStreams()
        _ = try await session.close()
    }
}
