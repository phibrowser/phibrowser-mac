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
        for outcome in [BitwardenRestore.Outcome.temporarySync, .unknown] {
            var calls = 0
            let result = try BitwardenRestore.run(params: params, request: { _ in
                calls += 1
                return outcome
            }, persist: { _ in XCTFail() }, pause: { XCTFail() })
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(calls, 1)
        }
    }

    func testOnlyRecognizedProtocolValuesDriveRecovery() {
        XCTAssertEqual(BitwardenRestore.classify(["ok": true, "result": ["status": "unlocked"]]), .unlocked)
        XCTAssertEqual(BitwardenRestore.classify(["ok": true]), .unknown)
        XCTAssertEqual(BitwardenRestore.classify(["ok": false, "error": ["message": "twoFactorRequired"]]), .unknown)
        for code in ["twoFactorRequired", "newDeviceVerificationRequired", "invalidNewDeviceOtp"] {
            XCTAssertEqual(BitwardenRestore.classify(["ok": false, "error": ["code": code]]), .verification)
        }
    }

    func testTransportFailureDoesNotPersist() {
        struct Disconnected: Error {}
        XCTAssertThrowsError(try BitwardenRestore.run(params: params, request: { _ in
            throw Disconnected()
        }, persist: { _ in XCTFail() }, pause: { XCTFail() }))
    }
}

final class BitwardenFrameTests: XCTestCase {
    typealias Frame = BitwardenHelperClient.FrameIO
    typealias Failure = BitwardenHelperClient.ClientError

    func testFragmentedFramesResumeAtTheSameOffsetAfterInterrupts() throws {
        var wire = Data()
        var interrupts = Set([0, 2, 4, 7])
        try Frame.write(["status": "locked"]) { bytes, count in
            if interrupts.remove(wire.count) != nil {
                errno = EINTR
                return -1
            }
            wire.append(bytes.assumingMemoryBound(to: UInt8.self), count: 1)
            return 1
        }
        XCTAssertEqual(Array(wire.prefix(4)), [0, 0, 0, UInt8(wire.count - 4)])
        var offset = 0
        interrupts = [1, 3, 5]
        let reply = try Frame.read { bytes, count in
            if interrupts.remove(offset) != nil {
                errno = EINTR
                return -1
            }
            guard offset < wire.count else { return 0 }
            bytes.storeBytes(of: wire[offset], as: UInt8.self)
            offset += 1
            return 1
        }
        XCTAssertEqual(offset, wire.count)
        XCTAssertEqual(reply["status"] as? String, "locked")
    }

    func testTruncatedFramesAndTimeoutsFailWithoutRetry() throws {
        for prefix: [UInt8] in [[0, 0], [0, 0, 0, 2, 123]] {
            var remaining = prefix.makeIterator()
            XCTAssertThrowsError(try Frame.read { bytes, _ in
                guard let byte = remaining.next() else { return 0 }
                bytes.storeBytes(of: byte, as: UInt8.self)
                return 1
            }) { XCTAssertEqual($0 as? Failure, .ioFailed) }
        }
        XCTAssertThrowsError(try Frame.read { _, _ in
            errno = EAGAIN
            return -1
        }) { XCTAssertEqual($0 as? Failure, .ioFailed) }
        XCTAssertThrowsError(try Frame.write([:]) { _, _ in
            errno = EPIPE
            return -1
        }) { XCTAssertEqual($0 as? Failure, .ioFailed) }
    }
}
