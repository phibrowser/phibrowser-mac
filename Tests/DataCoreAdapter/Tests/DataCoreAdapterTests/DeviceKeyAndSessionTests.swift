// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore
import Security
import XCTest
@testable import DataCoreAdapter

/// A secret store that cannot be read now: every ask throws `error`, as the
/// Keychain store throws for any status but success and "not found".
private struct UnreadableKeys: DataCoreDeviceKeySource {
    let error: Error

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        throw error
    }
}

/// Records whether a device key was created.
private final class RecordingKeys: DataCoreDeviceKeySource, @unchecked Sendable {
    let key = Curve25519.KeyAgreement.PrivateKey()
    private let lock = NSLock()
    private var _creates: [Bool] = []
    var creates: [Bool] { lock.withLock { _creates } }

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        lock.withLock { _creates.append(create) }
        return key
    }
}

final class DeviceKeyTests: XCTestCase {
    private func effect(create: Bool) -> Phi_Host_V1_Effect {
        var effect = Phi_Host_V1_Effect()
        effect.token = token()
        if create {
            effect.createDeviceKey = Phi_Host_V1_Empty()
        } else {
            effect.readDeviceKey = Phi_Host_V1_Empty()
        }
        return effect
    }

    func testTheSecretCallReceivesTheKeyAndTheBufferIsWipedAfterIt() {
        let keys = RecordingKeys()
        let answers = FakeAnswers()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 1)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0xAA)
        DataCoreDeviceKey.answer(effect(create: false), source: keys, answers: answers, buffer: buffer)
        XCTAssertEqual(answers.keys, [keys.key.rawRepresentation])
        XCTAssertTrue(answers.completions.isEmpty)
        XCTAssertTrue(buffer.allSatisfy { $0 == 0 })
        XCTAssertEqual(keys.creates, [false])
        DataCoreDeviceKey.answer(effect(create: true), source: keys, answers: answers, buffer: buffer)
        XCTAssertEqual(keys.creates, [false, true])
        XCTAssertTrue(buffer.allSatisfy { $0 == 0 })
    }

    func testNoKeyIsDeviceKeyMissing() {
        let answers = FakeAnswers()
        DataCoreDeviceKey.answer(effect(create: false), source: MemoryDeviceKeys(key: nil), answers: answers)
        XCTAssertTrue(answers.keys.isEmpty)
        XCTAssertEqual(answers.completions.map(\.deviceKeyMissing), [Phi_Host_V1_Empty()])
    }

    /// A store that cannot be read (or written) now answers "unavailable"
    /// (core ABI 1.67), never "missing", for both effects and whatever the
    /// failure is: the core takes "missing" as proof that the key is gone.
    func testAStoreThatCannotBeReadIsDeviceKeyUnavailableNeverMissing() {
        let failures: [Error] = [
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)),
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed)),
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecNotAvailable)),
            // An item that holds no valid key.
            CryptoKitError.incorrectKeySize,
        ]
        for failure in failures {
            for create in [false, true] {
                let answers = FakeAnswers()
                let asked = effect(create: create)
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 1)
                defer { buffer.deallocate() }
                buffer.initializeMemory(as: UInt8.self, repeating: 0xAA)
                DataCoreDeviceKey.answer(asked, source: UnreadableKeys(error: failure), answers: answers, buffer: buffer)
                XCTAssertEqual(answers.completions, [asked.deviceKeyUnavailable()], "\(failure) create \(create)")
                XCTAssertFalse(answers.completions.contains { $0.result == .deviceKeyMissing(Phi_Host_V1_Empty()) })
                XCTAssertTrue(answers.keys.isEmpty)
                XCTAssertTrue(buffer.allSatisfy { $0 == 0 })
            }
        }
    }

    /// A key that cannot be handed over (a buffer of the wrong size) is not
    /// a missing key either.
    func testAKeyThatCannotBeHandedOverIsUnavailable() {
        let answers = FakeAnswers()
        let asked = effect(create: false)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 1)
        defer { buffer.deallocate() }
        DataCoreDeviceKey.answer(asked, source: MemoryDeviceKeys(key: Curve25519.KeyAgreement.PrivateKey()),
                                 answers: answers, buffer: buffer)
        XCTAssertEqual(answers.completions, [asked.deviceKeyUnavailable()])
        XCTAssertTrue(answers.keys.isEmpty)
    }

    /// The effect handler routes both effects to the Keychain's answer.
    func testTheHandlerAnswersAnUnreadableStoreWithUnavailable() async {
        let answers = FakeAnswers()
        let effects = DataCoreEffects(answers: answers, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: UnreadableKeys(error: NSError(domain: NSOSStatusErrorDomain,
                                                                                code: Int(errSecInteractionNotAllowed))),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()))
        let read = effect(create: false)
        effects.handle(read)
        await eventually { answers.completions.count == 1 }
        XCTAssertEqual(answers.completions, [read.deviceKeyUnavailable()])
        effects.closeStreams()
    }
}

final class DispatchTests: XCTestCase {
    func testAnEffectWithoutAnExecutorIsDeclined() async {
        let answers = FakeAnswers()
        let effects = DataCoreEffects(answers: answers, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()))
        var observe = Phi_Host_V1_Effect()
        observe.token = token()
        observe.observeProfiles = Phi_Host_V1_Empty()
        effects.handle(observe)
        XCTAssertEqual(answers.completions, [observe.declined()])
        effects.closeStreams()
    }
}

/// A real session of the core on a temporary store: the creation of an
/// account's keys asks the app for a request to the key service and for the
/// device key, and the executors answer both.
final class SessionTests: XCTestCase {
    func testARealSessionAsksForTheKeyServiceAndTheDeviceKey() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-adapter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var request = Phi_Host_V1_OpenRequest()
        request.controlDirectory = try CoreClient.resolvedPath(directory)
        request.backendIdentity = "staging"
        request.accountStorageID = "synthetic-account"
        request.dataFile = "data.sqlite"
        request.noLegacySource = true
        let session = try await AccountSession.open(request)
        // The service holds no keys for the account.
        FakeHost.reset(.answer(status: 404, headers: [:], chunks: [], finish: true))
        let keys = RecordingKeys()
        let effects = DataCoreEffects(answers: session, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: keys,
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()))
        session.onEffect { effects.handle($0) }
        var shown = 0
        let state = try await session.createAccountKeys { code in
            shown = code.count
        }
        XCTAssertEqual(state, .recoveryCode)
        XCTAssertGreaterThan(shown, 0)
        let sent = FakeHost.requests.map(\.request)
        XCTAssertEqual(sent.first?.httpMethod, "GET")
        XCTAssertEqual(sent.first?.url?.path, "/keys/v1/account")
        XCTAssertEqual(sent.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
        XCTAssertEqual(keys.creates, [true])
        effects.closeStreams()
        _ = try await session.close()
    }
}
