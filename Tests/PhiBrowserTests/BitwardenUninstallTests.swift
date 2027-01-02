// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Darwin
import Security
import XCTest
@testable import Phi

final class BitwardenUninstallTests: XCTestCase {
    func testPersistenceFenceWaitsForInFlightWriteAndRejectsLateWrite() {
        let gate = BitwardenSessionPersistenceGate()
        let saveStarted = DispatchSemaphore(value: 0)
        let releaseSave = DispatchSemaphore(value: 0)
        let fenceCompleted = DispatchSemaphore(value: 0)
        var events: [String] = []

        DispatchQueue.global().async {
            gate.performIfEnabled {
                saveStarted.signal()
                releaseSave.wait()
                events.append("save")
            }
        }
        XCTAssertEqual(saveStarted.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            gate.fence()
            gate.performExclusive {
                events.append("clear")
            }
            fenceCompleted.signal()
        }
        XCTAssertEqual(fenceCompleted.wait(timeout: .now() + 0.05), .timedOut)

        releaseSave.signal()
        XCTAssertEqual(fenceCompleted.wait(timeout: .now() + 1), .success)
        gate.performIfEnabled {
            events.append("lateSave")
        }

        XCTAssertEqual(events, ["save", "clear"])
    }

    func testStrictClearAcceptsMissingItem() {
        XCTAssertNoThrow(try BitwardenSessionStore.clearAndVerifyForUninstall(
            deleteItem: { errSecItemNotFound },
            itemStatus: { errSecItemNotFound },
            retryDelay: {}
        ))
    }

    func testStrictClearRetriesTransientDeleteFailure() {
        var deleteStatuses: [OSStatus] = [errSecInternalComponent, errSecSuccess]
        var retryCount = 0

        XCTAssertNoThrow(try BitwardenSessionStore.clearAndVerifyForUninstall(
            deleteItem: { deleteStatuses.removeFirst() },
            itemStatus: { errSecItemNotFound },
            retryDelay: { retryCount += 1 }
        ))
        XCTAssertEqual(retryCount, 1)
        XCTAssertTrue(deleteStatuses.isEmpty)
    }

    func testStrictClearReportsDeleteFailure() {
        XCTAssertThrowsError(try BitwardenSessionStore.clearAndVerifyForUninstall(
            deleteItem: { errSecAuthFailed },
            itemStatus: { errSecSuccess },
            retryDelay: {}
        )) { error in
            XCTAssertEqual(
                error as? BitwardenSessionStoreUninstallError,
                .deletionFailed(errSecAuthFailed)
            )
        }
    }

    func testStrictClearRetriesItemThatIsStillPresent() {
        var itemStatuses: [OSStatus] = [errSecSuccess, errSecItemNotFound]
        var deleteCount = 0

        XCTAssertNoThrow(try BitwardenSessionStore.clearAndVerifyForUninstall(
            deleteItem: {
                deleteCount += 1
                return errSecSuccess
            },
            itemStatus: { itemStatuses.removeFirst() },
            retryDelay: {}
        ))
        XCTAssertEqual(deleteCount, 2)
        XCTAssertTrue(itemStatuses.isEmpty)
    }

    func testStrictClearReportsVerificationFailure() {
        XCTAssertThrowsError(try BitwardenSessionStore.clearAndVerifyForUninstall(
            deleteItem: { errSecSuccess },
            itemStatus: { errSecInteractionNotAllowed },
            retryDelay: {}
        )) { error in
            XCTAssertEqual(
                error as? BitwardenSessionStoreUninstallError,
                .verificationFailed(errSecInteractionNotAllowed)
            )
        }
    }

    func testClientShutdownIsIdempotentAndRejectsNewRequests() async {
        let client = BitwardenHelperClient()

        await client.shutdownForUninstall()
        await client.shutdownForUninstall()

        do {
            _ = try await client.send(method: "status", params: [:])
            XCTFail("Expected a shutting-down error")
        } catch {
            XCTAssertEqual(error as? BitwardenHelperClient.ClientError, .shuttingDown)
        }
    }

    func testUninstallShutdownForceKillsHelperThatIgnoresTermination() throws {
        let process = Process()
        let readinessPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "trap '' TERM; printf ready; while :; do :; done",
        ]
        process.standardOutput = readinessPipe
        try process.run()
        readinessPipe.fileHandleForWriting.closeFile()
        defer {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        XCTAssertEqual(
            readinessPipe.fileHandleForReading.readData(ofLength: 5),
            Data("ready".utf8)
        )
        BitwardenHelperClient.terminateProcessForUninstall(process, timeout: 0.05)

        XCTAssertFalse(process.isRunning)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }
}

final class BitwardenRestoreTests: XCTestCase {
    private let params: [String: Any] = [
        "masterPassword": "fixture", "twoFactorToken": "fixture",
        "email": "account@example.invalid", "server": ["apiUrl": "https://example.invalid"],
    ]

    func testTemporaryNetworkRetriesOnce() throws {
        for last in [BitwardenRestore.Outcome.unlocked, .temporaryNetwork] {
            var replies: [BitwardenRestore.Outcome] = [.temporaryNetwork, last]
            var pauses = 0
            let result = try BitwardenRestore.run(params: params, request: { input in
                XCTAssertNotNil(input["masterPassword"])
                return replies.removeFirst()
            }, persist: { _ in XCTFail() }, pause: { pauses += 1 })
            XCTAssertEqual(result, last)
            XCTAssertEqual(pauses, 1)
            XCTAssertTrue(replies.isEmpty)
        }
    }

    func testVerificationOnlyPersistsConfirmedLock() throws {
        for last in [BitwardenRestore.Outcome.locked, .unknown, .unlocked] {
            var writes = 0
            let result = try BitwardenRestore.run(params: params, request: { input in
                if input["masterPassword"] != nil { return .verification }
                XCTAssertNil(input["twoFactorToken"])
                return last
            }, persist: { input in
                XCTAssertNil(input["masterPassword"])
                XCTAssertNil(input["twoFactorToken"])
                XCTAssertNotNil(input["server"])
                XCTAssertNotNil(input["email"])
                writes += 1
            }, pause: { XCTFail() })
            XCTAssertEqual(writes, last == .locked ? 1 : 0)
            XCTAssertEqual(result, last == .locked ? .locked : .unknown)
        }
    }

    func testUnknownOrSyncFailureDoesNotReplayLogin() throws {
        for outcome in [BitwardenRestore.Outcome.temporarySync, .untaggedFailure, .unknown] {
            var calls = 0
            let result = try BitwardenRestore.run(params: params, request: { _ in
                calls += 1
                return outcome
            }, persist: { _ in XCTFail() }, pause: { XCTFail() })
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(calls, 1)
        }
    }

    func testRestoreStageCannotChangeRecoveryOrLogArbitraryValues() {
        let known: [String: Any] = ["ok": false, "error": ["message": "x", "stage": "identityResponse"]]
        XCTAssertEqual(BitwardenRestore.failureStage(known), .identityResponse)
        XCTAssertEqual(BitwardenRestore.classify(known), .untaggedFailure)
        let unknown: [String: Any] = ["ok": false, "error": ["message": "x", "stage": "credentialsRejected"]]
        XCTAssertNil(BitwardenRestore.failureStage(unknown))
        XCTAssertEqual(BitwardenRestore.classify(unknown), .untaggedFailure)
        XCTAssertNil(BitwardenRestore.failureStage(["ok": true, "error": ["stage": "sync"]]))
    }

    func testOnlyRecognizedProtocolValuesDriveRecovery() {
        XCTAssertEqual(BitwardenRestore.classify(["ok": true, "result": ["status": "unlocked"]]), .unlocked)
        XCTAssertEqual(BitwardenRestore.classify(["ok": true]), .unknown)
        XCTAssertEqual(BitwardenRestore.classify(["ok": false, "error": ["message": "twoFactorRequired"]]), .untaggedFailure)
        for code in ["twoFactorRequired", "newDeviceVerificationRequired", "invalidNewDeviceOtp"] {
            XCTAssertEqual(BitwardenRestore.classify(["ok": false, "error": ["code": code]]), .verification)
        }
    }

    func testManualRetryCanRecoverUntaggedFailureWithoutReplacingSession() throws {
        for last in [BitwardenRestore.Outcome.locked, .unknown, .unlocked, .untaggedFailure] {
            var calls = 0
            let result = try BitwardenRestore.run(params: params, manualRetry: true, request: { input in
                calls += 1
                if calls == 1 {
                    XCTAssertNotNil(input["masterPassword"])
                    return BitwardenRestore.classify(["ok": false, "error": ["message": "invalid_grant"]])
                }
                XCTAssertNil(input["masterPassword"])
                XCTAssertNil(input["twoFactorToken"])
                XCTAssertEqual(input["email"] as? String, "account@example.invalid")
                XCTAssertEqual((input["server"] as? [String: String])?["apiUrl"], "https://example.invalid")
                return last
            }, persist: { _ in XCTFail() }, pause: { XCTFail() })
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(result, last == .locked ? .locked : .unknown)
        }
    }

    func testRetryDoesNotTreatMalformedOrFutureRepliesAsLoginErrors() throws {
        for frame: [String: Any] in [
            ["ok": false, "error": ["code": "future", "message": "retry"]],
            ["ok": false, "error": [:] as [String: String]],
            ["ok": true, "result": ["status": "unexpected"]],
        ] {
            var calls = 0
            let result = try BitwardenRestore.run(params: params, manualRetry: true, request: { _ in
                calls += 1
                return BitwardenRestore.classify(frame)
            }, persist: { _ in XCTFail() }, pause: { XCTFail() })
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(result, .unknown)
        }
    }

    func testTransportFailureDoesNotPersist() {
        struct Disconnected: Error {}
        XCTAssertThrowsError(try BitwardenRestore.run(params: params, request: { _ in
            throw Disconnected()
        }, persist: { _ in XCTFail() }, pause: { XCTFail() }))
    }
}
