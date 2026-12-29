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
    /// Step A7b: other devices of the account, the revoked device IDs, the
    /// retained outcome of each revoke operation, and paths that get no
    /// answer once.
    nonisolated(unsafe) private static var others: [[String: Any]] = []
    nonisolated(unsafe) private static var revoked: Set<String> = []
    nonisolated(unsafe) private static var revokeOutcomes: [String: [String: Any]] = [:]
    nonisolated(unsafe) private static var dropOnce: [String] = []
    /// Requests that wait until their semaphore is signalled and then get no
    /// answer, and how many wait now.
    nonisolated(unsafe) private static var holdOnce: [(prefix: String, release: DispatchSemaphore)] = []
    nonisolated(unsafe) private static var holding = 0
    /// The account's join requests (core ABI 1.59/1.60), legacy and
    /// operation-bound in one list, as sync-service `8c5b3d8` keeps them:
    /// `request_id`, `requesting_public_key`, `name`, `platform`, `status`,
    /// `created_at`, `granted_ark_envelope`, `resolved_by_device_key_id`,
    /// `operation`, `operation_cancelled`.
    nonisolated(unsafe) private static var joins: [[String: Any]] = []
    private static let created = "2026-11-22T10:00:00Z"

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
            others = []
            revoked = []
            revokeOutcomes = [:]
            dropOnce = []
            holdOnce = []
            holding = 0
            joins = []
            Self.offline = offline
        }
    }

    static var requests: [String] { lock.withLock { log } }
    /// This device's ID as the service holds it.
    static var thisDeviceID: String? { lock.withLock { device?["device_key_id"] as? String } }
    static var revokedIDs: Set<String> { lock.withLock { revoked } }
    /// Adds another device of the account, active or revoked.
    static func addOtherDevice(id: String = "other-device-0001", active: Bool = true) {
        lock.withLock {
            others.append(["device_key_id": id, "public_key": Data(repeating: 7, count: 32).base64EncodedString(),
                           "name": "Other Mac", "platform": "macos", "status": active ? "active" : "revoked",
                           "created_at": created, "revoked_at": active ? NSNull() as Any : created as Any])
        }
    }
    /// The next request whose path starts with `prefix` gets no answer.
    static func dropNext(_ prefix: String) { lock.withLock { dropOnce.append(prefix) } }
    /// The next request whose path starts with `prefix` waits until the
    /// answered semaphore is signalled, then gets no answer.
    static func holdNext(_ prefix: String) -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        lock.withLock { holdOnce.append((prefix, release)) }
        return release
    }
    /// How many held requests wait now.
    static var heldRequests: Int { lock.withLock { holding } }
    /// Another device reset the account (core open point 63): the service
    /// holds no keys, no Profile key and no device.
    static func resetElsewhere() {
        lock.withLock {
            held = [:]
            profiles = []
            device = nil
            others = []
            revoked = []
            revokeOutcomes = [:]
        }
    }
    /// Another device removed this one, as the legacy client can.
    static func revokeThisDevice() {
        lock.withLock {
            if let id = device?["device_key_id"] as? String { revoked.insert(id) }
        }
    }
    /// A legacy client asks to join: `POST /keys/v1/join-requests`.
    static func addJoinRequest(publicKey: Data, name: String = "Old Mac") -> String {
        lock.withLock {
            let id = "join-request-\(joins.count + 1)"
            joins.append(["request_id": id, "requesting_public_key": publicKey.base64EncodedString(),
                          "name": name, "platform": "macos", "status": "pending", "created_at": nowText(),
                          "granted_ark_envelope": "", "operation_cancelled": false])
            return id
        }
    }
    static var joinRequests: [[String: Any]] { lock.withLock { joins } }
    /// A join request is made now: the core that approves compares its
    /// expiry with the clock.
    private static func nowText() -> String { ISO8601DateFormatter().string(from: Date()) }
    /// The request stops waiting, as the service reads it after 15 minutes.
    static func expireJoinRequest(_ id: String) {
        lock.withLock {
            if let index = joins.firstIndex(where: { $0["request_id"] as? String == id }) {
                joins[index]["status"] = "expired"
            }
        }
    }
    /// The approve or deny of a legacy client (`resolvedBy` nil: deny);
    /// answers the service's status.
    static func resolveJoinRequest(_ id: String, envelope: Data?, by resolvedBy: String?) -> Int {
        lock.withLock {
            guard let index = joins.firstIndex(where: { $0["request_id"] as? String == id }),
                  joins[index]["status"] as? String == "pending",
                  joins[index]["operation_cancelled"] as? Bool != true else { return 409 }
            if let envelope {
                joins[index]["status"] = "approved"
                joins[index]["granted_ark_envelope"] = envelope.base64EncodedString()
                joins[index]["resolved_by_device_key_id"] = resolvedBy
            } else {
                joins[index]["status"] = "denied"
                joins[index]["resolved_by_device_key_id"] = ""
            }
            return 204
        }
    }
    /// This device's registration body, as the service holds it.
    static var thisDevice: [String: Any]? { lock.withLock { device } }

    /// Whether the service holds the account's keys.
    static var holdsAccountKeys: Bool { lock.withLock { held["/keys/v1/account"] != nil } }
    static var profileIDs: [String] { lock.withLock { profiles } }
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
        let hold = Self.lock.withLock { () -> DispatchSemaphore? in
            guard let index = Self.holdOnce.firstIndex(where: { url.path.hasPrefix($0.prefix) }) else { return nil }
            Self.log.append("\(request.httpMethod ?? "GET") \(url.path)")
            Self.holding += 1
            return Self.holdOnce.remove(at: index).release
        }
        if let hold {
            hold.wait()
            Self.lock.withLock { Self.holding -= 1 }
            client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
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
            if let index = dropOnce.firstIndex(where: { path.hasPrefix($0) }) {
                dropOnce.remove(at: index)
                return nil
            }
            func activeIDs() -> [String] {
                var ids = others.filter { $0["status"] as? String == "active" }.compactMap { $0["device_key_id"] as? String }
                if let id = device?["device_key_id"] as? String, !revoked.contains(id) { ids.append(id) }
                return ids
            }
            func requested(_ body: Data) -> String? {
                ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["device_key_id"] as? String
            }
            let missing = (404, Data("{}".utf8))
            let profilePrefix = "/keys/v1/profiles/"
            func object(_ body: Data) -> [String: Any]? {
                (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            }
            func json(_ value: Any) -> Data { try! JSONSerialization.data(withJSONObject: value) }
            switch (method, path) {
            // The join requests (the list's query is not part of `path`).
            case ("GET", "/keys/v1/join-requests"):
                let waiting = joins.filter {
                    $0["status"] as? String == "pending" && $0["operation_cancelled"] as? Bool != true
                }
                return (200, json(waiting.map { item in
                    item.filter { ["request_id", "requesting_public_key", "name", "platform", "status",
                                   "created_at"].contains($0.key) }
                }))
            case ("PUT", let path) where path.hasPrefix("/keys/v1/join-operations/"):
                let operation = String(path.dropFirst("/keys/v1/join-operations/".count))
                guard let sent = object(body), let key = sent["requesting_public_key"] as? String,
                      let name = sent["name"] as? String, let platform = sent["platform"] as? String,
                      let cancel = sent["cancel"] as? Bool else { return (400, Data("{}".utf8)) }
                if let index = joins.firstIndex(where: { $0["operation"] as? String == operation }) {
                    guard joins[index]["requesting_public_key"] as? String == key,
                          joins[index]["name"] as? String == name else {
                        return (409, Data(#"{"code":"join_operation_conflict"}"#.utf8))
                    }
                    if cancel {
                        joins[index]["operation_cancelled"] = true
                        if joins[index]["status"] as? String == "pending" { joins[index]["status"] = "denied" }
                    }
                    return (200, json(["operation_id": operation, "request_id": joins[index]["request_id"]!,
                                       "cancelled": joins[index]["operation_cancelled"]!]))
                }
                let id = "join-request-\(joins.count + 1)"
                joins.append(["request_id": id, "requesting_public_key": key, "name": name, "platform": platform,
                              "status": cancel ? "denied" : "pending", "created_at": nowText(),
                              "granted_ark_envelope": "", "operation": operation, "operation_cancelled": cancel])
                return (200, json(["operation_id": operation, "request_id": id, "cancelled": cancel]))
            case ("GET", let path) where path.hasPrefix("/keys/v1/join-requests/"):
                let id = String(path.dropFirst("/keys/v1/join-requests/".count))
                guard let item = joins.first(where: { $0["request_id"] as? String == id }) else {
                    return (404, Data(#"{"code":"join_not_found"}"#.utf8))
                }
                var shown = item
                shown.removeValue(forKey: "operation")
                return (200, json(shown))
            case ("POST", let path) where path.hasPrefix("/keys/v1/join-requests/"):
                let rest = path.dropFirst("/keys/v1/join-requests/".count).split(separator: "/")
                guard rest.count == 2, let index = joins.firstIndex(where: { $0["request_id"] as? String == String(rest[0]) })
                else { return (409, Data(#"{"code":"join_not_pending"}"#.utf8)) }
                if rest[1] == "approve" {
                    guard let sent = object(body), let envelope = sent["granted_ark_envelope"] as? String,
                          let by = sent["resolved_by_device_key_id"] as? String,
                          activeIDs().contains(by) else { return (400, Data(#"{"code":"invalid_request"}"#.utf8)) }
                    guard joins[index]["status"] as? String == "pending",
                          joins[index]["operation_cancelled"] as? Bool != true else {
                        return (409, Data(#"{"code":"join_not_pending"}"#.utf8))
                    }
                    joins[index]["status"] = "approved"
                    joins[index]["granted_ark_envelope"] = envelope
                    joins[index]["resolved_by_device_key_id"] = by
                    return (204, Data())
                }
                guard joins[index]["status"] as? String == "pending",
                      joins[index]["operation_cancelled"] as? Bool != true else {
                    return (409, Data(#"{"code":"join_not_pending"}"#.utf8))
                }
                joins[index]["status"] = "denied"
                joins[index]["resolved_by_device_key_id"] = ""
                return (204, Data())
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
            case ("PUT", let path) where path.hasPrefix("/keys/v1/revoke-operations/"):
                let operation = String(path.dropFirst("/keys/v1/revoke-operations/".count))
                guard let id = requested(body) else { return (400, Data("{}".utf8)) }
                if let retained = revokeOutcomes[operation] {
                    guard retained["device_key_id"] as? String == id else {
                        return (409, Data(#"{"code":"revoke_operation_conflict"}"#.utf8))
                    }
                    return (200, try! JSONSerialization.data(withJSONObject: retained))
                }
                let known = device?["device_key_id"] as? String == id
                    || others.contains { $0["device_key_id"] as? String == id }
                let outcome: String
                if !known { outcome = "missing" }
                else if activeIDs() == [id] { outcome = "last_active_device" }
                else { revoked.insert(id); outcome = "revoked" }
                let answer: [String: Any] = ["operation_id": operation, "device_key_id": id, "outcome": outcome]
                revokeOutcomes[operation] = answer
                return (200, try! JSONSerialization.data(withJSONObject: answer))
            case ("PUT", let path) where path.hasPrefix("/keys/v1/reset-operations/"):
                let operation = String(path.dropFirst("/keys/v1/reset-operations/".count))
                guard let id = requested(body) else { return (400, Data("{}".utf8)) }
                let active = activeIDs()
                guard active.contains(id) else { return (404, Data(#"{"code":"device_not_found"}"#.utf8)) }
                guard active == [id] else { return (409, Data(#"{"code":"not_last_device"}"#.utf8)) }
                held = [:]
                profiles = []
                revoked.insert(id)
                return (200, try! JSONSerialization.data(withJSONObject: [
                    "operation_id": operation, "device_key_id": id, "outcome": "reset"]))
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
                    let id = device["device_key_id"] as? String ?? ""
                    list.append(["device_key_id": device["device_key_id"]!, "public_key": device["public_key"]!,
                                 "name": device["name"] ?? "Synthetic Mac", "platform": device["platform"] ?? "macos",
                                 "status": revoked.contains(id) ? "revoked" : "active", "created_at": created,
                                 "revoked_at": revoked.contains(id) ? created as Any : NSNull() as Any])
                }
                list.append(contentsOf: others)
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
/// service cannot produce (busy, a changed device key, a stale pairing).
final class ScriptedSetupWorks: DataCoreSetupWorks, @unchecked Sendable {
    var stage: Phi_Host_V1_SetupStage = .notBegun
    var busy = false
    var keys: Phi_Host_V1_AccountKeysState = .recoveryCode
    var code = "ABCDE-FGHJK-MNPQR-STVWX"
    var recovery: Phi_Host_V1_RecoveryOutcome = .confirmed
    var joinCode = "QRSTV-WXYZA-BCDEF-GHJKM"
    var joinAnswer: Phi_Host_V1_JoinOutcome = .joined
    var registration: Phi_Host_V1_DeviceRegistrationOutcome = .registered
    /// The reviews, in order; the last one repeats.
    var reviews: [Phi_Host_V1_PairingReview] = [ScriptedSetupWorks.review(.nothingToChoose)]
    /// The confirmations, in order; the last one repeats.
    var pairings: [Phi_Host_V1_PairingOutcome] = [.paired]
    var evaluation: Phi_Host_V1_PairingEvaluationState = .evaluated
    /// As the core answers: the choices are complete only when they name the
    /// Space; a suggestion in the options is not a choice.
    var completeNeedsTheSpaceChoice = false
    /// The options list the account's "Work" while "Profile 5" does not stand
    /// for it.
    var offersWork = false
    var accountProfilesCanBeMade = true
    /// The choices of each evaluation, in order.
    private(set) var evaluatedChoices: [Phi_Host_V1_PairingChoices] = []
    var pairingCancellation: Phi_Host_V1_PairingCancellationOutcome = .nothingStaged
    var joinCancellation: Phi_Host_V1_JoinCancellationOutcome = .cancelled
    var deviceRegistered = true
    private(set) var calls: [String] = []
    private(set) var typed: [String] = []
    private(set) var confirmedChoices: [Phi_Host_V1_PairingChoices?] = []
    private var reviewed = 0
    private var confirmed = 0
    /// The replace (ABI 1.44): the preview, and the answers of the works in
    /// order (the last one repeats), with the operations and Profiles sent.
    var preview = ScriptedSetupWorks.preview(.accountEmpty)
    var replacements: [Phi_Host_V1_LocalReplacementOutcome] = [.replaced]
    private(set) var replaceWorks: [(operation: UUID, profiles: [String])] = []
    /// Run inside the replace work, before it answers (what the app kept then).
    var duringReplace: () -> Void = {}

    static func preview(_ admission: Phi_Host_V1_ReplaceAdmission, holdsData: Bool = true,
                        removing: [String] = ["Profile 5"]) -> Phi_Host_V1_ReplacePreview {
        var preview = Phi_Host_V1_ReplacePreview()
        preview.state = .previewed
        preview.plan.admission = admission
        preview.plan.removedProfiles = removing
        preview.plan.device.profiles = 2
        preview.plan.device.spaces = 3
        preview.plan.device.bookmarks = 12
        preview.plan.device.holdsData = holdsData
        preview.plan.account.profiles = 3
        preview.plan.account.spaces = 2
        return preview
    }

    func previewReplace() async throws -> Phi_Host_V1_ReplacePreview {
        calls.append("preview")
        return preview
    }

    func replaceLocalData(operation: UUID, removing profiles: [String]) async throws -> Phi_Host_V1_LocalReplacement {
        calls.append("replace")
        replaceWorks.append((operation, profiles))
        duringReplace()
        var answer = Phi_Host_V1_LocalReplacement()
        answer.outcome = replacements[min(replaceWorks.count - 1, replacements.count - 1)]
        answer.profiles = profiles
        return answer
    }

    static func review(_ state: Phi_Host_V1_PairingReviewState,
                       view: Phi_Host_V1_PairingView = Phi_Host_V1_PairingView()) -> Phi_Host_V1_PairingReview {
        var review = Phi_Host_V1_PairingReview()
        review.state = state
        if state == .choicesRequired { review.view = view }
        return review
    }

    /// A view with the default Profile fixed to the account's, a second Profile
    /// proposed as new, an account Profile that can be made here, and a Space.
    static var view: Phi_Host_V1_PairingView {
        var view = Phi_Host_V1_PairingView()
        var main = Phi_Host_V1_PairingLocalProfile()
        main.id = "Default"
        main.name = "Person 1"
        main.isDefault = true
        main.accountProfile = "acct-default"
        main.fixed = true
        var second = Phi_Host_V1_PairingLocalProfile()
        second.id = "Profile 5"
        second.name = "Work"
        second.registerNew = Phi_Host_V1_Empty()
        view.profiles = [main, second]
        for (id, name) in [("acct-default", "Person 1"), ("acct-work", "Work"), ("acct-play", "Play")] {
            var account = Phi_Host_V1_PairingAccountProfile()
            account.id = id
            account.name = name
            account.isDefault = id == "acct-default"
            account.creatable = id == "acct-play"
            view.accountProfiles.append(account)
        }
        var space = Phi_Host_V1_PairingLocalSpace()
        space.id = "space-1"
        space.profile = "Default"
        space.name = "Reading"
        view.spaces = [space]
        var accountSpace = Phi_Host_V1_PairingAccountSpace()
        accountSpace.id = "acct-space"
        accountSpace.profile = "acct-default"
        accountSpace.name = "Reading"
        view.accountSpaces = [accountSpace]
        return view
    }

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

    func joinWithRecovery(_ code: String, name: String, platform: String) async throws -> Phi_Host_V1_JoinOutcome {
        calls.append("join")
        typed.append(code)
        if joinAnswer == .joined, code != joinCode { return .wrongCode }
        if joinAnswer == .joined { stage = .joined }
        return joinAnswer
    }

    func registerDevice(name: String, platform: String) async throws -> Phi_Host_V1_DeviceRegistrationOutcome {
        calls.append("register \(platform)")
        return registration
    }

    func reviewPairing() async throws -> Phi_Host_V1_PairingReview {
        calls.append("review")
        defer { reviewed += 1 }
        return reviews[min(reviewed, reviews.count - 1)]
    }

    func evaluatePairing(choices: Phi_Host_V1_PairingChoices) async throws -> Phi_Host_V1_PairingEvaluation {
        calls.append("evaluate")
        evaluatedChoices.append(choices)
        var answer = Phi_Host_V1_PairingEvaluation()
        answer.state = evaluation
        var options = Phi_Host_V1_PairingOptions()
        for profile in Self.view.profiles {
            var row = Phi_Host_V1_PairingProfileOptions()
            row.profile = profile.id
            row.fixed = profile.fixed
            if profile.fixed { row.accountProfile = "acct-default" }
            row.options = profile.fixed ? ["acct-default"] : ["acct-work"]
            options.profiles.append(row)
        }
        // As the core: a row for each account Profile that no Profile of the
        // device stands for by its own selection, with the choice it took.
        for account in ["acct-play", "acct-work"]
        where account == "acct-play" || (offersWork && !choices.profiles.contains { $0.accountProfile == account }) {
            var row = Phi_Host_V1_PairingAccountProfileOptions()
            row.accountProfile = account
            row.creatable = accountProfilesCanBeMade
            if choices.create.contains(account) { row.create = Phi_Host_V1_Empty() }
            options.accountProfiles.append(row)
        }
        var space = Phi_Host_V1_PairingSpaceOptions()
        space.space = "space-1"
        space.options = ["acct-space"]
        space.suggestion = "acct-space"
        options.spaces = [space]
        options.complete = (!completeNeedsTheSpaceChoice || choices.spaces.contains { $0.space == "space-1" })
            && options.accountProfiles.allSatisfy { $0.choice != nil }
        answer.options = options
        return answer
    }

    func confirmPairing(choices: Phi_Host_V1_PairingChoices?) async throws -> Phi_Host_V1_PairingOutcome {
        calls.append(choices == nil ? "pair" : "pair with choices")
        confirmedChoices.append(choices)
        defer { confirmed += 1 }
        let outcome = pairings[min(confirmed, pairings.count - 1)]
        if outcome == .paired { stage = .paired }
        return outcome
    }

    func cancelPairing() async throws -> Phi_Host_V1_PairingCancellationOutcome {
        calls.append("cancelPairing")
        if pairingCancellation == .cancelled, stage == .pairingStaged { stage = .joined }
        return pairingCancellation
    }

    /// The join by approval (ABI 1.59): the answers in order; the last one
    /// repeats.
    var approvals: [Phi_Host_V1_JoinApproval] = [ScriptedSetupWorks.approval(.waiting)]
    private var approvalAnswers = 0

    static func approval(_ outcome: Phi_Host_V1_JoinApprovalOutcome, code: String = "K7QP-3M2A",
                         expiresMs: Int64 = 1_796_379_972_345) -> Phi_Host_V1_JoinApproval {
        var answer = Phi_Host_V1_JoinApproval()
        answer.outcome = outcome
        if outcome == .waiting {
            answer.verificationCode = code
            answer.expiresMs = expiresMs
        }
        return answer
    }

    private func nextApproval() -> Phi_Host_V1_JoinApproval {
        defer { approvalAnswers += 1 }
        return approvals[min(approvalAnswers, approvals.count - 1)]
    }

    func joinByApproval(name: String, platform: String) async throws -> Phi_Host_V1_JoinApproval {
        calls.append("joinByApproval")
        return nextApproval()
    }

    func checkJoinApproval() async throws -> Phi_Host_V1_JoinApproval {
        calls.append("checkJoinApproval")
        let answer = nextApproval()
        if answer.outcome == .approved { stage = .joined }
        return answer
    }

    func cancelJoin() async throws -> Phi_Host_V1_JoinCancellation {
        calls.append("cancelJoin")
        var answer = Phi_Host_V1_JoinCancellation()
        // The core's order: a staged pairing first.
        if stage == .pairingStaged {
            answer.outcome = .pairingStaged
            return answer
        }
        answer.outcome = joinCancellation
        answer.deviceRegistered = deviceRegistered
        if joinCancellation == .cancelled { stage = .joinRequired }
        return answer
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

/// Steps A3 and A5: the setup's pages over scripted answers.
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
        XCTAssertFalse(notes.all.isEmpty)
        XCTAssertFalse(notes.all.contains { $0.contains(works.code) }, "\(notes.all)")
        XCTAssertFalse(kept(setup).contains(works.code))
    }

    /// Step A5: keys that another device made lead to the join choice, before any
    /// join is sent; the account's code joins, a wrong one stays on its page;
    /// the pairing with choices sends exactly the rows.
    func testAnAccountOfAnotherDeviceIsJoinedByItsCodeAndPairedWithTheChosenRows() async throws {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
        let notes = Lines()
        var pairedCount = 0
        let setup = flow(works, notes: notes, paired: { pairedCount += 1 })
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .joinMethod)
        XCTAssertFalse(works.calls.contains("join"))
        // The code page is reached through the choice only.
        await setup.join(works.joinCode)
        XCTAssertFalse(works.calls.contains("join"))
        setup.chooseRecoveryCode()
        XCTAssertEqual(setup.page, .joinCode(wrongCode: false))
        await setup.join("WRONG")
        XCTAssertEqual(setup.page, .joinCode(wrongCode: true))
        await setup.join(works.joinCode)
        XCTAssertEqual(setup.page, .pairing(.profiles, note: nil))
        // The typed codes are in no stored value of the flow and in no log line.
        XCTAssertFalse(kept(setup).contains(works.joinCode))
        XCTAssertFalse(notes.all.contains { $0.contains(works.joinCode) || $0.contains("WRONG") })
        // The proposal, the evaluation's suggestion, then the user's rows.
        let draft = try XCTUnwrap(setup.pairing)
        XCTAssertEqual(draft.profiles["Default"], .accountProfile("acct-default"))
        XCTAssertEqual(draft.spaces["space-1"], .accountSpace("acct-space"))
        await setup.choose(profile: "Profile 5", .accountProfile("acct-work"))
        await setup.choose(accountProfile: "acct-play", .create)
        await setup.choose(space: "space-1", .addAsNew)
        setup.pairingContinue()
        XCTAssertEqual(setup.page, .pairing(.spaces, note: nil))
        setup.pairingContinue()
        XCTAssertEqual(setup.page, .pairing(.review, note: nil))
        await setup.confirmPairing()
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(pairedCount, 1)
        let sent = try XCTUnwrap(works.confirmedChoices.last ?? nil)
        XCTAssertEqual(sent.profiles.map(\.profile), ["Default", "Profile 5"])
        XCTAssertEqual(sent.profiles.map(\.accountProfile), ["acct-default", "acct-work"])
        XCTAssertEqual(sent.create, ["acct-play"])
        XCTAssertEqual(sent.spaces.map(\.space), ["space-1"])
        XCTAssertEqual(sent.spaces.first?.target, .addAsNew(Phi_Host_V1_Empty()))
        XCTAssertEqual(works.calls.filter { $0 == "join" }.count, 2)
    }

    /// Finding V4 of the device run: the Space that the evaluation suggests is
    /// shown as the row's selection, so the flow evaluates it as a choice.
    /// The options then say "complete" without the user picking the value
    /// that is already shown, and the confirmation sends that row.
    func testASuggestedSpaceIsEvaluatedAsAChoiceSoThatTheRowsAreComplete() async throws {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        works.completeNeedsTheSpaceChoice = true
        works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
        let setup = flow(works)
        await setup.start()
        await setup.begin()
        setup.chooseRecoveryCode()
        await setup.join(works.joinCode)
        XCTAssertEqual(setup.page, .pairing(.profiles, note: nil))
        let draft = try XCTUnwrap(setup.pairing)
        XCTAssertEqual(draft.spaces["space-1"], .accountSpace("acct-space"))
        // The first evaluation carried no Space row; the second carried the
        // suggestion, and its answer is the one that the pages show.
        XCTAssertEqual(works.evaluatedChoices.map { $0.spaces.map(\.accountSpace) }, [[], ["acct-space"]])
        XCTAssertEqual(draft.options?.complete, true)
        // The user's own choice is still evaluated once, and is what is sent.
        await setup.choose(space: "space-1", .addAsNew)
        XCTAssertEqual(works.evaluatedChoices.count, 3)
        XCTAssertEqual(setup.pairing?.options?.complete, true)
        await setup.choose(space: "space-1", .accountSpace("acct-space"))
        setup.pairingContinue()
        setup.pairingContinue()
        await setup.confirmPairing()
        XCTAssertEqual(setup.page, .done)
        let sent = try XCTUnwrap(works.confirmedChoices.last ?? nil)
        XCTAssertEqual(sent.spaces.map(\.accountSpace), ["acct-space"])
    }

    private func pairingPage(_ works: ScriptedSetupWorks) async -> DataCoreSetupFlow {
        works.stage = .joined
        works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
        let setup = flow(works)
        await setup.start()
        XCTAssertEqual(setup.page, .pairing(.profiles, note: nil))
        return setup
    }

    /// The core takes no pairing that leaves a Profile of the account off this
    /// Mac: the row is preselected to be made here, so Finish works as the
    /// pages open, and follows the user's other choices.
    func testAnAccountProfileThatThisMacLacksIsPreselectedToBeMade() async throws {
        let works = ScriptedSetupWorks()
        works.offersWork = true
        let setup = await pairingPage(works)
        XCTAssertEqual(setup.pairing?.accountProfiles, ["acct-play": .create, "acct-work": .create])
        XCTAssertEqual(setup.pairing?.options?.complete, true)
        // "Profile 5" takes "Work": its row goes, and the choice with it, which
        // the confirmation would refuse. It comes back with the row.
        await setup.choose(profile: "Profile 5", .accountProfile("acct-work"))
        XCTAssertEqual(setup.pairing?.choices.create, ["acct-play"])
        XCTAssertEqual(setup.pairing?.options?.complete, true)
        await setup.choose(profile: "Profile 5", .registerNew)
        XCTAssertEqual(setup.pairing?.choices.create.sorted(), ["acct-play", "acct-work"])
        await setup.choose(profile: "Profile 5", .accountProfile("acct-work"))
        await setup.confirmPairing()
        XCTAssertEqual(setup.page, .done)
        let sent = try XCTUnwrap(works.confirmedChoices.last ?? nil)
        XCTAssertEqual(sent.create, ["acct-play"])
        XCTAssertEqual(works.evaluatedChoices.last, sent)
    }

    /// One that cannot be made here has no choice: the options stay incomplete,
    /// and the page says so.
    func testAnAccountProfileThatCannotBeMadeHereStaysWithoutAChoice() async {
        let works = ScriptedSetupWorks()
        works.accountProfilesCanBeMade = false
        let setup = await pairingPage(works)
        XCTAssertEqual(setup.pairing?.accountProfiles, [:])
        XCTAssertEqual(setup.pairing?.options?.complete, false)
        XCTAssertEqual(setup.pairing?.choices.create, [])
    }

    /// A stale pairing is reviewed again and never confirmed with the old rows:
    /// `choicesDiffer` cancels the staged pairing first; `nothingReviewed`
    /// reviews; `profileNotCreated` cancels and reviews.
    func testAStaleReviewIsReviewedAgainBeforeItIsConfirmed() async {
        for (outcome, cancels) in [(Phi_Host_V1_PairingOutcome.choicesDiffer, true), (.nothingReviewed, false),
                                   (.profileNotCreated, true)] {
            let works = ScriptedSetupWorks()
            works.stage = .joined
            works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
            works.pairings = [outcome, .paired]
            let setup = flow(works)
            await setup.start()
            setup.pairingContinue()
            setup.pairingContinue()
            await setup.confirmPairing()
            let expected: DataCorePairingNote = outcome == .profileNotCreated ? .profileNotCreated : .reviewedAgain
            XCTAssertEqual(setup.page, .pairing(.profiles, note: expected), "\(outcome)")
            let afterConfirm = Array(works.calls.drop { $0 != "pair with choices" }.dropFirst())
            XCTAssertEqual(afterConfirm.prefix(cancels ? 2 : 1),
                           cancels ? ["cancelPairing", "review"] : ["review"], "\(outcome) \(works.calls)")
            XCTAssertEqual(works.confirmedChoices.count, 1, "\(outcome): confirmed again without a new review")
        }
    }

    /// Cancel: a staged pairing first, then the join; what stays at the
    /// service is said.
    func testACancelledJoinCancelsThePairingFirstAndSaysWhatStays() async {
        for stays in [true, false] {
            let works = ScriptedSetupWorks()
            works.stage = .pairingStaged
            works.pairingCancellation = .cancelled
            works.deviceRegistered = stays
            // The account that was being joined has keys (core open point 63:
            // the next start asks them first).
            works.keys = .joinRequired
            works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
            let setup = flow(works)
            await setup.start()
            XCTAssertEqual(setup.page, .pairing(.profiles, note: nil))
            let closes = await setup.cancel()
            XCTAssertFalse(closes)
            XCTAssertEqual(setup.page, .cancelled(deviceStays: stays))
            XCTAssertEqual(Array(works.calls.suffix(3)), ["inspect", "cancelPairing", "cancelJoin"])
            // The next start is a new attempt: the choice again.
            await setup.start()
            XCTAssertEqual(setup.page, .joinMethod)
        }
        // Without a join, Cancel only closes.
        let works = ScriptedSetupWorks()
        let setup = flow(works)
        await setup.start()
        let closes = await setup.cancel()
        XCTAssertTrue(closes)
        XCTAssertFalse(works.calls.contains("cancelJoin"))
    }

    /// An interrupted join or pairing goes on where the core says it stands,
    /// without the join choice again (it was made before the join was sent).
    func testAnInterruptedJoinResumesWithoutTheChoice() async {
        for stage in [Phi_Host_V1_SetupStage.joined, .pairingStaged] {
            let works = ScriptedSetupWorks()
            works.stage = stage
            works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
            let setup = flow(works)
            await setup.start()
            XCTAssertEqual(setup.page, .pairing(.profiles, note: nil), "\(stage)")
            XCTAssertEqual(Array(works.calls.prefix(3)), ["inspect", "register macos", "review"])
        }
    }

    func testEachStageOfTheSetupHasItsPage() async {
        let cases: [(Phi_Host_V1_SetupStage, DataCoreSetupPage)] = [
            (.notBegun, .introduction),
            (.recoveryCode, .recoveryCode("ABCDE-FGHJK-MNPQR-STVWX")),
            (.confirmRecovery, .confirmCode(wrongCode: false, canShowAgain: false)),
            (.keysConfirmed, .done), (.pairingStaged, .done), (.paired, .done), (.joined, .done),
            // An ended enrollment asks the core's keys first (core open point
            // 63, ruling R5): an account with keys gives the choice, and a
            // revoked Mac joins again (the core's join runs the removal first).
            (.joinRequired, .joinMethod), (.revoked, .joinMethod),
            (.unspecified, .problem(.failed)),
        ]
        for (stage, page) in cases {
            let works = ScriptedSetupWorks()
            works.stage = stage
            if stage == .joinRequired || stage == .revoked { works.keys = .joinRequired }
            let setup = flow(works)
            await setup.start()
            XCTAssertEqual(setup.page, page, "\(stage)")
        }
        // An ended enrollment over an account without keys: the core hands
        // out the code of new keys, and the join choice is never shown.
        for stage in [Phi_Host_V1_SetupStage.joinRequired, .revoked] {
            let works = ScriptedSetupWorks()
            works.stage = stage
            let notes = Lines()
            let setup = flow(works, notes: notes)
            await setup.start()
            XCTAssertEqual(setup.page, .recoveryCode(works.code), "\(stage)")
            XCTAssertEqual(works.calls, ["inspect", "createKeys"], "\(stage)")
            XCTAssertFalse(notes.all.contains { $0.contains("joinMethod") }, "\(notes.all)")
        }
        let busy = ScriptedSetupWorks()
        busy.busy = true
        let setup = flow(busy)
        await setup.start()
        XCTAssertEqual(setup.page, .problem(.busy))
    }

    func testEachAnswerOfTheKeysTheCodeTheJoinTheRegistrationAndThePairingHasAPage() async {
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
            (.joinRequired, .joinMethod), (.notSignedIn, .problem(.notSignedIn)),
            (.unavailable, .problem(.unavailable)), (.deviceKeyMissing, .problem(.deviceKeyMissing)),
            (.busy, .problem(.busy)), (.unspecified, .problem(.failed)),
            (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (state, page) in keys {
            let result = await begun { $0.keys = state }
            XCTAssertEqual(result, page, "keys \(state)")
        }
        let recovery: [(Phi_Host_V1_RecoveryOutcome, DataCoreSetupPage)] = [
            (.joinRequired, .joinMethod), (.notSignedIn, .problem(.notSignedIn)),
            (.unavailable, .problem(.unavailable)), (.deviceKeyMissing, .problem(.deviceKeyMissing)),
            (.deviceKeyChanged, .problem(.deviceKeyChanged)), (.busy, .problem(.busy)),
            (.unspecified, .problem(.failed)), (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (outcome, page) in recovery {
            let result = await begun { $0.recovery = outcome }
            XCTAssertEqual(result, page, "recovery \(outcome)")
        }
        let registration: [(Phi_Host_V1_DeviceRegistrationOutcome, DataCoreSetupPage)] = [
            // A revoked registration says so instead of sending the user to
            // the choice again.
            (.joinRequired, .joinMethod), (.revoked, .problem(.notJoinable)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.unspecified, .problem(.failed)),
            (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (outcome, page) in registration {
            let result = await begun { $0.registration = outcome }
            XCTAssertEqual(result, page, "registration \(outcome)")
        }
        let review: [(Phi_Host_V1_PairingReviewState, DataCoreSetupPage)] = [
            (.paired, .done), (.profilesUnavailable, .problem(.profilesUnavailable)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.registerDevice, .problem(.failed)),
            (.profileUnresolved, .problem(.profileUnresolved)), (.profileNotCreated, .problem(.failed)),
            (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (state, page) in review {
            let result = await begun { $0.reviews = [ScriptedSetupWorks.review(state)] }
            XCTAssertEqual(result, page, "review \(state)")
        }
        let pairing: [(Phi_Host_V1_PairingOutcome, DataCoreSetupPage)] = [
            (.profilesUnavailable, .problem(.profilesUnavailable)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.nothingReviewed, .problem(.failed)), (.choicesRefused, .problem(.failed)),
            (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (outcome, page) in pairing {
            let result = await begun { $0.pairings = [outcome] }
            XCTAssertEqual(result, page, "pairing \(outcome)")
        }
        // The join's answers, after the choice.
        let joins: [(Phi_Host_V1_JoinOutcome, DataCoreSetupPage)] = [
            // Not back to the choice without a word (core M6-4 fix A).
            (.noAccountKeys, .joinMethod), (.notJoinable, .problem(.notJoinable)),
            (.notSignedIn, .problem(.notSignedIn)), (.unavailable, .problem(.unavailable)),
            (.deviceKeyMissing, .problem(.deviceKeyMissing)), (.deviceKeyChanged, .problem(.deviceKeyChanged)),
            (.busy, .problem(.busy)), (.unspecified, .problem(.failed)),
            (.deviceKeyUnavailable, .problem(.deviceKeyUnavailable)),
        ]
        for (outcome, page) in joins {
            let works = ScriptedSetupWorks()
            works.stage = .joinRequired
            works.keys = .joinRequired
            works.joinAnswer = outcome
            let setup = flow(works)
            await setup.start()
            setup.chooseRecoveryCode()
            await setup.join(works.joinCode)
            XCTAssertEqual(setup.page, page, "join \(outcome)")
        }
        // A revoked Mac: the choice and the join; a registration that still
        // answers `revoked` after the join shows the problem page, not the
        // choice again (the coordinator's ruling of 2026-12-03).
        let revoked = ScriptedSetupWorks()
        revoked.stage = .revoked
        revoked.keys = .joinRequired
        revoked.registration = .revoked
        let again = flow(revoked)
        await again.start()
        XCTAssertEqual(again.page, .joinMethod)
        again.chooseRecoveryCode()
        await again.join(revoked.joinCode)
        XCTAssertEqual(again.page, .problem(.notJoinable))
    }

    func testOnlyAnAccountStoreOfABuildWithSignInSetsUpOrUnlocks() {
        let account = DataCoreMountOwner(accountID: "auth0|someone", accountBackend: "production")
        XCTAssertTrue(DataCoreSyncStart.allowed(account, buildSupportsAuthentication: true))
        XCTAssertFalse(DataCoreSyncStart.allowed(account, buildSupportsAuthentication: false))
        XCTAssertFalse(DataCoreSyncStart.allowed(.guest, buildSupportsAuthentication: true))
        XCTAssertFalse(DataCoreSyncStart.allowed(.guest, buildSupportsAuthentication: false))
    }
}

/// One device of the synthetic account: its own store, native Profiles and
/// key, with the app's own executors in front of the synthetic service.
final class SyncDevice {
    let directory: URL
    let fake: FakeProfiles
    let session: AccountSession
    let effects: DataCoreEffects
    /// Step A7b: the device key storage, the app's cleanup record, the
    /// passphrases and the notes of the cleanup effects.
    let keys: MemoryKeyStore
    let record: DataCoreCleanupRecord
    let chromiumKeys = DataCoreChromiumKeys(notify: {})
    let notes = CleanupNotes()
    /// The account deletion (ABI 1.50): the device's directory stands for the
    /// account's, and the marker of its removal stands beside it.
    var removalMarker: DataCoreAccountRemovalMarker { DataCoreAccountRemovalMarker(accountDirectory: directory) }
    /// Step R5: the windows of the Space effects (`observeSpace`, `hideSpace`),
    /// kept across a relaunch.
    let windows: FakeWindows

    /// A new device, or with `reopening` the same device after a relaunch: its
    /// store, native Profiles, records and key, mounted anew without first
    /// rows.
    init(names: [(String, String)], key: Curve25519.KeyAgreement.PrivateKey?,
         reopening earlier: SyncDevice? = nil,
         cleanupStep: (@Sendable (DataCoreCleanupStep) async -> Void)? = nil) async throws {
        directory = earlier?.directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-sync-device-\(UUID().uuidString)", isDirectory: true)
        let store = directory.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        fake = try earlier?.fake ?? FakeProfiles(names: names)
        windows = earlier?.windows ?? FakeWindows()
        var request = Phi_Host_V1_OpenRequest()
        request.controlDirectory = try CoreClient.resolvedPath(store)
        request.backendIdentity = "staging"
        request.accountStorageID = "synthetic-account"
        request.dataFile = "data.sqlite"
        request.noLegacySource = true
        let relay = DataCoreEffectRelay()
        session = try await AccountSession.open(request, onEffect: { relay.handle($0) })
        let profiles = DataCoreProfiles(record: DataCoreProfileRecord(
                                            fileURL: directory.appendingPathComponent(DataCoreProfileRecord.fileName)),
                                        bridge: fake, store: session.mounted.store)
        keys = MemoryKeyStore(active: key)
        record = DataCoreCleanupRecord(fileURL: directory.appendingPathComponent("core/sync-cleanup.json"))
        let chromiumKeys = chromiumKeys
        let notes = notes
        effects = DataCoreEffects(answers: session, endpoint: endpoint(),
                                  transport: DataCoreURLSessionTransport(configuration: FakeKeyService.configuration()),
                                  deviceKeys: keys,
                                  streamTransport: DataCoreURLSessionStreams(configuration: FakeKeyService.configuration()),
                                  profiles: profiles,
                                  spaces: DataCoreSpaceEffects(windows: windows, deadline: .seconds(2)),
                                  cleanup: DataCoreCleanupEffects(record: record,
                                                                  artifacts: DataCoreBranchSyncArtifacts(keys: chromiumKeys),
                                                                  keys: keys, handover: session,
                                                                  quiesce: { chromiumKeys.dropAll() },
                                                                  note: { notes.add($0) }),
                                  deletion: DataCoreAccountDeletionEffects(
                                      keys: keys,
                                      marker: DataCoreAccountRemovalMarker(accountDirectory: directory),
                                      note: { notes.add($0) }),
                                  cleanupStep: cleanupStep)
        relay.attach { [effects] in effects.handle($0) }
        guard earlier == nil else { return }
        let natives = (await fake.profiles() ?? []).map { native -> Phi_Host_V1_NativeProfile in
            var profile = Phi_Host_V1_NativeProfile()
            profile.id = native.id
            profile.name = native.name
            return profile
        }
        let rows = try await session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = natives
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = ProfileMountTestCase.preferences
        }
        guard case .changed? = rows.kind else { throw CocoaError(.featureUnsupported) }
    }

    /// Ends the mount; `keepingFiles` leaves the store and the records for a
    /// relaunch (`reopening`).
    func close(keepingFiles: Bool = false) async {
        effects.closeStreams()
        _ = try? await session.close()
        if !keepingFiles { try? FileManager.default.removeItem(at: directory) }
    }
}

/// Steps A3 to A5 on real sessions against the synthetic service.
final class SyncSetupSessionTests: XCTestCase {
    @MainActor
    func testANewAccountIsSetUpPairedAndUnlockedAndAsksForARound() async throws {
        FakeKeyService.reset()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: key)
        let session = device.session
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
        for body in FakeKeyService.bodies {
            XCTAssertNil(body.range(of: Data(code.utf8)))
            XCTAssertNil(body.range(of: key.rawRepresentation))
        }
        XCTAssertFalse(notes.all.contains { $0.contains(code) })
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
        await device.close()
    }

    /// Step A5 on real sessions: a first device makes the account with two
    /// Profiles; a second device sees the join choice before anything of the join
    /// is sent, a wrong code sends nothing that changes the account, the
    /// account's code joins, the review shows both sides, the confirmation
    /// maps its default Profile and adopts the account's "Work" with its own
    /// "Work", and the second device unlocks to ready. A cancel at the pairing
    /// page and the resume are shown on the way.
    @MainActor
    func testASecondDeviceJoinsByTheCodeAndPairsWithOneProfileMappedAndOneAdopted() async throws {
        FakeKeyService.reset()
        let first = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 1", "Work")],
                                         key: Curve25519.KeyAgreement.PrivateKey())
        let made = DataCoreSetupFlow(works: first.session, deviceName: "First Mac")
        await made.start()
        await made.begin()
        guard case .recoveryCode(let code) = made.page else { return XCTFail("\(made.page)") }
        made.codeSaved()
        await made.confirm(code)
        XCTAssertEqual(made.page, .done, "\(FakeKeyService.requests)")
        await first.close()
        let accountProfiles = FakeKeyService.profileIDs
        XCTAssertEqual(accountProfiles.count, 2)

        let secondKey = Curve25519.KeyAgreement.PrivateKey()
        let second = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 5", "Work")], key: secondKey)
        let notes = Lines()
        let join = DataCoreSetupFlow(works: second.session, deviceName: "Second Mac", note: { notes.add($0) })
        await join.start()
        XCTAssertEqual(join.page, .introduction)
        let before = FakeKeyService.requests.count
        await join.begin()
        XCTAssertEqual(join.page, .joinMethod)
        // Only the read that found the account's keys.
        XCTAssertEqual(Array(FakeKeyService.requests.dropFirst(before)), ["GET /keys/v1/account"])
        join.chooseRecoveryCode()
        let beforeWrong = FakeKeyService.requests.count
        await join.join("not the code")
        XCTAssertEqual(join.page, .joinCode(wrongCode: true))
        XCTAssertFalse(FakeKeyService.requests.dropFirst(beforeWrong).contains { !$0.hasPrefix("GET ") },
                       "\(FakeKeyService.requests)")
        await join.join(code)
        XCTAssertEqual(join.page, .pairing(.profiles, note: nil), "\(FakeKeyService.requests)")
        let draft = try XCTUnwrap(join.pairing)
        XCTAssertEqual(Set(draft.view.profiles.map(\.id)), ["Default", "Profile 5"])
        XCTAssertEqual(draft.view.accountProfiles.count, 2)
        print("Second device's review: \(draft.view.profiles.map { "\($0.id)->\($0.proposal.map { "\($0)" } ?? "-")" }), "
              + "options \(String(describing: draft.options?.profiles.map { "\($0.profile)->\($0.selection.map { "\($0)" } ?? "-")" }))")

        // Cancel at the pairing page: no pairing staged, the join cancelled,
        // the registered device stays at the service.
        let closes = await join.cancel()
        XCTAssertFalse(closes)
        XCTAssertEqual(join.page, .cancelled(deviceStays: true))
        // A new attempt: the choice again, then the join.
        await join.start()
        XCTAssertEqual(join.page, .joinMethod)
        join.chooseRecoveryCode()
        await join.join(code)
        XCTAssertEqual(join.page, .pairing(.profiles, note: nil))
        // An interrupted pairing: a new flow goes on from the core's stage.
        let resumed = DataCoreSetupFlow(works: second.session, deviceName: "Second Mac", note: { notes.add($0) })
        await resumed.start()
        XCTAssertEqual(resumed.page, .pairing(.profiles, note: nil))
        // The default Profile is mapped by the review; "Profile 5" is set to
        // become a Profile of its own, then adopts the account's "Work" from
        // the account's row.
        guard case .accountProfile? = resumed.pairing?.profiles["Default"] else {
            return XCTFail("\(String(describing: resumed.pairing?.profiles))")
        }
        let work = try XCTUnwrap(resumed.pairing?.view.accountProfiles.first { $0.name == "Work" }?.id)
        await resumed.choose(profile: "Profile 5", .registerNew)
        XCTAssertEqual(resumed.pairing?.options?.accountProfiles.first { $0.accountProfile == work }?.adopters,
                       ["Profile 5"], "\(String(describing: resumed.pairing?.options))")
        await resumed.choose(accountProfile: work, .adoptedBy("Profile 5"))
        XCTAssertEqual(resumed.pairing?.choices.accountProfiles.map(\.adoptedBy), ["Profile 5"])
        XCTAssertEqual(resumed.pairing?.options?.complete, true, "\(String(describing: resumed.pairing?.options))")
        resumed.pairingContinue()
        if case .pairing(.spaces, _) = resumed.page { resumed.pairingContinue() }
        XCTAssertEqual(resumed.page, .pairing(.review, note: nil))
        await resumed.confirmPairing()
        XCTAssertEqual(resumed.page, .done, "\(FakeKeyService.requests)")
        // The account still holds its two Profiles: nothing was registered anew.
        XCTAssertEqual(FakeKeyService.profileIDs, accountProfiles)
        // The typed code is in no log line and in nothing that the service holds.
        XCTAssertFalse(notes.all.contains { $0.contains(code) || $0.contains("not the code") })
        for body in FakeKeyService.bodies {
            XCTAssertNil(body.range(of: Data(code.utf8)))
            XCTAssertNil(body.range(of: secondKey.rawRepresentation))
        }
        // The second device unlocks to ready.
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        second.session.onSyncStatus { feed.take($0, mount: 1) }
        let start = try await second.session.unlockSync()
        XCTAssertEqual(start, .started)
        await waitUntil(seconds: 15) { feed.state == .ready }
        XCTAssertEqual(feed.state, .ready)
        await second.close()
    }

    /// The account has a Profile that the joining Mac lacks: the join finishes
    /// with what the pages show, and the Profile is made here. The core takes
    /// no plan without it.
    @MainActor
    func testAJoinFinishesWithThePreselectedProfileOfTheAccount() async throws {
        FakeKeyService.reset()
        let first = try await SyncDevice(names: [("Default", "Person 1"), ("Profile 1", "Work")],
                                         key: Curve25519.KeyAgreement.PrivateKey())
        let made = DataCoreSetupFlow(works: first.session, deviceName: "First Mac")
        await made.start()
        await made.begin()
        guard case .recoveryCode(let code) = made.page else { return XCTFail("\(made.page)") }
        made.codeSaved()
        await made.confirm(code)
        await first.close()
        let accountProfiles = FakeKeyService.profileIDs

        let second = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey())
        let join = DataCoreSetupFlow(works: second.session, deviceName: "Second Mac")
        await join.start()
        await join.begin()
        join.chooseRecoveryCode()
        await join.join(code)
        XCTAssertEqual(join.page, .pairing(.profiles, note: nil), "\(FakeKeyService.requests)")
        let draft = try XCTUnwrap(join.pairing)
        let work = try XCTUnwrap(draft.view.accountProfiles.first { $0.name == "Work" }?.id)
        XCTAssertEqual(draft.accountProfiles, [work: .create])
        XCTAssertEqual(draft.options?.complete, true)
        var without = draft.choices
        without.create = []
        without.newProfileName = ""
        let left = try await second.session.evaluatePairing(choices: without)
        XCTAssertEqual(left.state, .evaluated)
        XCTAssertFalse(left.options.complete, "the core takes a pairing without the Profile: the sheet can offer it")

        join.pairingContinue()
        if case .pairing(.spaces, _) = join.page { join.pairingContinue() }
        await join.confirmPairing()
        XCTAssertEqual(join.page, .done, "\(FakeKeyService.requests)")
        XCTAssertEqual(second.fake.names.values.sorted(), ["Person 1", "Work"])
        XCTAssertEqual(FakeKeyService.profileIDs, accountProfiles)
        await second.close()
    }

    @MainActor
    func testAServiceThatCannotBeReachedIsAProblemWithARetry() async throws {
        FakeKeyService.reset(offline: true)
        let device = try await SyncDevice(names: [("Default", "Person 1")], key: Curve25519.KeyAgreement.PrivateKey())
        let setup = DataCoreSetupFlow(works: device.session, deviceName: "Synthetic Mac")
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .problem(.unavailable))
        await device.close()
    }
}

/// The asking side of the join by approval (ABI 1.59) over scripted works:
/// the method page, the waiting page with its code, the
/// 3-second reads, approval, denial, expiry, the request that the core holds
/// at a new start, and the withdrawal.
@MainActor
final class JoinByApprovalSetupTests: XCTestCase {
    private func flow(_ works: ScriptedSetupWorks, paired: @escaping () -> Void = {}) -> DataCoreSetupFlow {
        DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac", onPaired: paired,
                          approvalInterval: .milliseconds(10))
    }

    func testANewMacAsksWaitsWithItsCodeAndJoinsWhenApproved() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        works.approvals = [ScriptedSetupWorks.approval(.waiting), ScriptedSetupWorks.approval(.waiting),
                           ScriptedSetupWorks.approval(.approved)]
        var pairedCount = 0
        let setup = flow(works, paired: { pairedCount += 1 })
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .joinMethod)
        await setup.requestApproval()
        XCTAssertEqual(setup.page, .waitingForApproval(code: "K7QP-3M2A", expiresMs: 1_796_379_972_345))
        // The reads every interval; the approval goes on to the registration
        // and the pairing as after a join with the code.
        await waitUntil(seconds: 5) { setup.page == .done }
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(pairedCount, 1)
        XCTAssertEqual(works.calls.filter { $0 == "checkJoinApproval" }.count, 2)
        XCTAssertFalse(works.calls.contains("join"))
    }

    func testADeniedOrExpiredRequestOffersBothWaysAgain() async {
        for (outcome, page) in [(Phi_Host_V1_JoinApprovalOutcome.denied, DataCoreSetupPage.approvalDenied),
                                (.expired, .approvalExpired)] {
            let works = ScriptedSetupWorks()
            works.keys = .joinRequired
            works.approvals = [ScriptedSetupWorks.approval(.waiting), ScriptedSetupWorks.approval(outcome)]
            let setup = flow(works)
            await setup.start()
            await setup.begin()
            await setup.requestApproval()
            await waitUntil(seconds: 5) { setup.page == page }
            XCTAssertEqual(setup.page, page, "\(outcome)")
            setup.chooseRecoveryCode()
            XCTAssertEqual(setup.page, .joinCode(wrongCode: false))
        }
    }

    func testAFullAccountSaysSoAndNothingWaits() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        works.approvals = [ScriptedSetupWorks.approval(.tooManyPending)]
        let setup = flow(works)
        await setup.start()
        await setup.begin()
        await setup.requestApproval()
        XCTAssertEqual(setup.page, .problem(.tooManyPending))
    }

    func testARequestThatTheCoreHoldsShowsItsPageAgainAtAStart() async {
        let works = ScriptedSetupWorks()
        works.stage = .awaitingApproval
        works.approvals = [ScriptedSetupWorks.approval(.waiting, expiresMs: 0)]
        let setup = flow(works)
        await setup.start()
        XCTAssertEqual(setup.page, .waitingForApproval(code: "K7QP-3M2A", expiresMs: 0))
        XCTAssertEqual(works.calls, ["inspect", "checkJoinApproval"])
        // The sheet's Cancel, the page's only one (device run of 2026-12-07),
        // withdraws it and ends the setup as every cancelled join does.
        works.joinCancellation = .cancelled
        works.deviceRegistered = false
        let closesAtOnce = await setup.cancel()
        XCTAssertFalse(closesAtOnce)
        XCTAssertEqual(setup.page, .cancelled(deviceStays: false))
        XCTAssertTrue(works.calls.contains("cancelJoin"))
    }

    func testAWithdrawalThatWentUnansweredSaysSo() async {
        let works = ScriptedSetupWorks()
        works.stage = .awaitingApproval
        let setup = flow(works)
        await setup.start()
        works.joinCancellation = .unavailable
        await setup.useRecoveryCode()
        XCTAssertEqual(setup.page, .problem(.unavailable))
    }
}

/// The legacy client's device envelope (`PhiKeyCrypto` of the legacy Mac:
/// HPKE Curve25519/SHA-256/ChaChaPoly, info "phibrowser-sync-hpke-v1",
/// `[0x01][encapsulated key][ciphertext]`), for the legacy device of the
/// witnesses below.
enum LegacyEnvelope {
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let info = Data("phibrowser-sync-hpke-v1".utf8)

    static func seal(_ plain: Data, to recipient: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite, info: info)
        let sealed = try sender.seal(plain)
        return Data([1]) + sender.encapsulatedKey + sealed
    }

    static func open(_ envelope: Data, with key: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        let body = envelope.dropFirst()
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                           encapsulatedKey: Data(body.prefix(32)))
        return try recipient.open(Data(body.dropFirst(32)))
    }
}

/// The join by approval on real sessions against the synthetic service
/// (core ABI 1.59/1.60): a Mac on the core asks and a legacy device approves,
/// denies or lets it expire, or the asking Mac cancels; a legacy device asks
/// and a Mac on the core whose sync is ready approves it.
final class JoinByApprovalSessionTests: XCTestCase {
    /// A first Mac makes the account's keys and pairs; returns it with its
    /// device key and the account key that the service holds for it.
    @MainActor
    private func firstMac() async throws -> (SyncDevice, Curve25519.KeyAgreement.PrivateKey, Data) {
        FakeKeyService.reset()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let first = try await SyncDevice(names: [("Default", "Person 1")], key: key)
        let made = DataCoreSetupFlow(works: first.session, deviceName: "First Mac")
        await made.start()
        await made.begin()
        guard case .recoveryCode(let code) = made.page else { throw XCTSkip("\(made.page)") }
        made.codeSaved()
        await made.confirm(code)
        XCTAssertEqual(made.page, .done, "\(FakeKeyService.requests)")
        let envelope = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(FakeKeyService.thisDevice?["ark_envelope"] as? String)))
        return (first, key, try LegacyEnvelope.open(envelope, with: key))
    }

    @MainActor
    private func askingMac(_ key: Curve25519.KeyAgreement.PrivateKey) async throws -> (SyncDevice, DataCoreSetupFlow) {
        let second = try await SyncDevice(names: [("Default", "Person 1")], key: key)
        let flow = DataCoreSetupFlow(works: second.session, deviceName: "Second Mac", approvalInterval: .milliseconds(50))
        await flow.start()
        await flow.begin()
        XCTAssertEqual(flow.page, .joinMethod)
        await flow.requestApproval()
        return (second, flow)
    }

    @MainActor
    func testAMacOnTheCoreAsksAndALegacyDeviceApproves() async throws {
        let (first, firstKey, accountKey) = try await firstMac()
        await first.close()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let (second, flow) = try await askingMac(key)
        // The waiting page with the code that the legacy device shows for the
        // request's key.
        guard case .waitingForApproval(let code, let expires) = flow.page else { return XCTFail("\(flow.page)") }
        XCTAssertEqual(code, Self.legacyCode(key.publicKey.rawRepresentation))
        XCTAssertGreaterThan(expires, 0)
        let requests = FakeKeyService.joinRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotNil(requests[0]["operation"])
        // The legacy device approves with the account key sealed for the key.
        let request = try XCTUnwrap(requests[0]["request_id"] as? String)
        let firstID = try XCTUnwrap(FakeKeyService.thisDeviceID)
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        XCTAssertEqual(FakeKeyService.resolveJoinRequest(request, envelope: try LegacyEnvelope.seal(accountKey, to: recipient),
                                                         by: firstID), 204)
        // The next read registers this Mac and reviews the account, which
        // holds the first Mac's Profile: the pairing's choices, as after a
        // join with the code.
        await waitUntil(seconds: 15) { flow.page == .pairing(.profiles, note: nil) }
        XCTAssertEqual(flow.page, .pairing(.profiles, note: nil), "\(FakeKeyService.requests)")
        let registered = try XCTUnwrap(FakeKeyService.thisDevice)
        let envelope = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(registered["ark_envelope"] as? String)))
        XCTAssertEqual(try LegacyEnvelope.open(envelope, with: key), accountKey)
        _ = firstKey
        await second.close()
    }

    @MainActor
    func testACancelWhileWaitingADenyAndAnExpiryEachEndTheRequest() async throws {
        let (first, _, _) = try await firstMac()
        await first.close()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let (second, cancelled) = try await askingMac(key)
        guard case .waitingForApproval = cancelled.page else { return XCTFail("\(cancelled.page)") }
        // The sheet's Cancel: the request is withdrawn under its operation;
        // the legacy list no longer shows it, and an approve finds nothing
        // waiting.
        let closesAtOnce = await cancelled.cancel()
        guard !closesAtOnce, case .cancelled = cancelled.page else { return XCTFail("\(closesAtOnce) \(cancelled.page)") }
        XCTAssertEqual(FakeKeyService.joinRequests.last?["operation_cancelled"] as? Bool, true)
        let withdrawn = try XCTUnwrap(FakeKeyService.joinRequests.last?["request_id"] as? String)
        XCTAssertEqual(FakeKeyService.resolveJoinRequest(withdrawn, envelope: Data([1]), by: "x"), 409)
        // A new setup asks again; the legacy device denies it.
        let flow = DataCoreSetupFlow(works: second.session, deviceName: "Second Mac", approvalInterval: .milliseconds(50))
        await flow.start()
        await flow.begin()
        XCTAssertEqual(flow.page, .joinMethod)
        await flow.requestApproval()
        let denied = try XCTUnwrap(FakeKeyService.joinRequests.last?["request_id"] as? String)
        XCTAssertNotEqual(denied, withdrawn)
        XCTAssertEqual(FakeKeyService.resolveJoinRequest(denied, envelope: nil, by: nil), 204)
        await waitUntil(seconds: 15) { flow.page == .approvalDenied }
        XCTAssertEqual(flow.page, .approvalDenied)
        // Try again; nobody approves in time.
        await flow.requestApproval()
        let expired = try XCTUnwrap(FakeKeyService.joinRequests.last?["request_id"] as? String)
        XCTAssertNotEqual(expired, denied)
        FakeKeyService.expireJoinRequest(expired)
        await waitUntil(seconds: 15) { flow.page == .approvalExpired }
        XCTAssertEqual(flow.page, .approvalExpired)
        flow.chooseRecoveryCode()
        XCTAssertEqual(flow.page, .joinCode(wrongCode: false))
        await second.close()
    }

    @MainActor
    func testALegacyDeviceAsksAndAMacOnTheCoreApprovesWithTheComparedCode() async throws {
        let (first, _, accountKey) = try await firstMac()
        let feed = DataCoreSyncStatusFeed()
        feed.begin(mount: 1)
        first.session.onSyncStatus { feed.take($0, mount: 1) }
        _ = try await first.session.unlockSync()
        await waitUntil(seconds: 15) { feed.state == .ready }
        XCTAssertEqual(feed.state, .ready, "\(FakeKeyService.requests)")
        let legacyKey = Curve25519.KeyAgreement.PrivateKey()
        let request = FakeKeyService.addJoinRequest(publicKey: legacyKey.publicKey.rawRepresentation)
        let listed = try await first.session.listJoinRequests()
        XCTAssertEqual(listed.outcome, .listed)
        XCTAssertEqual(listed.requests.map(\.requestID), [request])
        let code = try XCTUnwrap(listed.requests.first?.verificationCode)
        XCTAssertEqual(code, Self.legacyCode(legacyKey.publicKey.rawRepresentation))
        XCTAssertEqual(listed.requests.first?.name, "Old Mac")
        // Another code than the one shown: nothing is sealed or sent.
        let wrong = try await first.session.approveJoinRequest(request, verificationCode: "AAAA-AAAA")
        XCTAssertEqual(wrong, .changed)
        XCTAssertEqual(FakeKeyService.joinRequests.first?["status"] as? String, "pending")
        // The compared code: approved; the legacy device opens the account key.
        let approved = try await first.session.approveJoinRequest(request, verificationCode: code)
        XCTAssertEqual(approved, .approved)
        let row = try XCTUnwrap(FakeKeyService.joinRequests.first)
        XCTAssertEqual(row["status"] as? String, "approved")
        XCTAssertEqual(row["resolved_by_device_key_id"] as? String, FakeKeyService.thisDeviceID)
        let grant = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(row["granted_ark_envelope"] as? String)))
        XCTAssertEqual(try LegacyEnvelope.open(grant, with: legacyKey), accountKey)
        // A second request is denied.
        let other = FakeKeyService.addJoinRequest(publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
        let denied = try await first.session.denyJoinRequest(other)
        XCTAssertEqual(denied, .denied)
        let after = try await first.session.listJoinRequests()
        XCTAssertEqual(after.requests.count, 0)
        await first.close()
    }

    /// The legacy client's code (`PhiKeyCrypto.verificationCode`): the first
    /// 40 bits of SHA-256 of the key in Crockford base32, XXXX-XXXX.
    static func legacyCode(_ publicKey: Data) -> String {
        let digest = Array(SHA256.hash(data: publicKey).prefix(5))
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var value: UInt64 = 0
        for byte in digest { value = (value << 8) | UInt64(byte) }
        var chars = [Character](repeating: "0", count: 8)
        for index in stride(from: 7, through: 0, by: -1) {
            chars[index] = alphabet[Int(value & 0x1F)]
            value >>= 5
        }
        let text = String(chars)
        return "\(text.prefix(4))-\(text.suffix(4))"
    }
}

/// The core's works of asking to start sync over (ABI 1.64), scripted: the
/// answers of each work in order (the last one repeats), and every work sent.
final class ScriptedStartOverWorks: DataCoreStartOverWorks, @unchecked Sendable {
    var asks: [Phi_Host_V1_StartOverState] = [ScriptedStartOverWorks.state(.pending)]
    var reads: [Phi_Host_V1_StartOverState] = [ScriptedStartOverWorks.state(.pending)]
    var cancels: [Phi_Host_V1_StartOverState] = [ScriptedStartOverWorks.state(.none)]
    var finishes: [Phi_Host_V1_StartOverState] = [ScriptedStartOverWorks.state(.executed)]
    private(set) var calls: [String] = []
    /// What `StartOver` sent.
    private(set) var sent: [(name: String, platform: String)] = []
    /// Run inside `FinishStartOver`, before it answers.
    var duringFinish: () async -> Void = {}

    static let executeAfterMs: Int64 = 1_796_172_800_000

    static func state(_ outcome: Phi_Host_V1_StartOverOutcome, code: String = "M4QX-7TZB",
                      executeAfterMs: Int64 = ScriptedStartOverWorks.executeAfterMs,
                      lastActiveMs: Int64 = 0) -> Phi_Host_V1_StartOverState {
        var state = Phi_Host_V1_StartOverState()
        state.outcome = outcome
        if outcome == .pending || outcome == .ready { state.verificationCode = code }
        if [.pending, .ready, .requestExists, .tooEarly].contains(outcome) { state.executeAfterMs = executeAfterMs }
        state.lastActiveMs = lastActiveMs
        return state
    }

    private func next(_ answers: [Phi_Host_V1_StartOverState], _ name: String) -> Phi_Host_V1_StartOverState {
        let index = calls.filter { $0 == name }.count
        calls.append(name)
        return answers[min(index, answers.count - 1)]
    }

    func startOver(name: String, platform: String) async throws -> Phi_Host_V1_StartOverState {
        sent.append((name, platform))
        return next(asks, "startOver")
    }

    func readStartOver() async throws -> Phi_Host_V1_StartOverState {
        next(reads, "readStartOver")
    }

    func cancelStartOver() async throws -> Phi_Host_V1_StartOverState {
        next(cancels, "cancelStartOver")
    }

    func finishStartOver() async throws -> Phi_Host_V1_StartOverState {
        let answer = next(finishes, "finishStartOver")
        await duringFinish()
        return answer
    }
}

/// The user's fresh sign-in, scripted: the answers in order (the last one
/// repeats), or one that waits until `cancelSignIn`.
@MainActor
final class ScriptedSignIn {
    var answers: [DataCoreFreshSignIn] = [.signedIn]
    var waits = false
    private(set) var count = 0
    private(set) var cancels = 0
    private var waiting: CheckedContinuation<DataCoreFreshSignIn, Never>?

    func signIn() async -> DataCoreFreshSignIn {
        defer { count += 1 }
        if waits {
            return await withCheckedContinuation { waiting = $0 }
        }
        return answers[min(count, answers.count - 1)]
    }

    func cancel() {
        cancels += 1
        waiting?.resume(returning: .cancelled)
        waiting = nil
    }
}

/// Asking to start sync over from a Mac that is not set up (PHI-2002, core
/// ABI 1.64): the offer, the fresh sign-in, the request and its waiting page
/// with the date and the code, the reads, the end of a request, the
/// withdrawal, and the deletion only on Continue, once for each press.
@MainActor
final class StartOverSetupTests: XCTestCase {
    private func flow(_ works: ScriptedSetupWorks, _ startOver: ScriptedStartOverWorks?,
                      signIn given: ScriptedSignIn? = nil,
                      paired: @escaping () -> Void = {}) -> DataCoreSetupFlow {
        let signIn = given ?? ScriptedSignIn()
        let context = startOver.map { works in
            DataCoreStartOverContext(works: works, signIn: { await signIn.signIn() }, cancelSignIn: { signIn.cancel() })
        }
        return DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac", startOver: context, onPaired: paired,
                                 approvalInterval: .milliseconds(10))
    }

    /// To the choice of how this Mac joins an account with keys.
    private func joinMethod(_ setup: DataCoreSetupFlow) async {
        await setup.start()
        await setup.begin()
    }

    func testWithoutTheOfferNothingChanges() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        let setup = flow(works, nil)
        await joinMethod(setup)
        XCTAssertEqual(setup.page, .joinMethod)
        XCTAssertFalse(setup.offersStartOver)
        setup.showStartOver()
        XCTAssertEqual(setup.page, .joinMethod)
        // A stage that only a flow that can ask leaves is a problem here.
        works.stage = .startOverPending
        await setup.start()
        XCTAssertEqual(setup.page, .problem(.failed))
    }

    func testAMacAsksAfterASignInWaitsAndStartsOverOnlyOnContinue() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        let startOver = ScriptedStartOverWorks()
        startOver.reads = [ScriptedStartOverWorks.state(.pending), ScriptedStartOverWorks.state(.ready)]
        let signIn = ScriptedSignIn()
        let setup = flow(works, startOver, signIn: signIn)
        await joinMethod(setup)
        XCTAssertTrue(setup.offersStartOver)
        setup.showStartOver()
        XCTAssertEqual(setup.page, .startOverExplanation(nil))
        // Nothing is sent before the explanation's Continue and the sign-in.
        XCTAssertTrue(startOver.calls.isEmpty)
        await setup.continueStartOver()
        XCTAssertEqual(signIn.count, 1)
        XCTAssertEqual(startOver.calls, ["startOver"])
        XCTAssertEqual(startOver.sent.map(\.name), ["Synthetic Mac"])
        XCTAssertEqual(startOver.sent.map(\.platform), ["macos"])
        XCTAssertEqual(setup.page, .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs,
                                                     code: "M4QX-7TZB"))
        // The reads every interval; the date comes, and the page waits for
        // the user's Continue: no read deletes anything.
        await waitUntil(seconds: 5) { setup.page == .startOverReady(code: "M4QX-7TZB") }
        XCTAssertEqual(setup.page, .startOverReady(code: "M4QX-7TZB"))
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(startOver.calls.contains("finishStartOver"))
        let readsAtReady = startOver.calls.filter { $0 == "readStartOver" }.count
        XCTAssertEqual(readsAtReady, 2)
        // Continue: the deletion once, then the account's new keys here.
        works.keys = .recoveryCode
        await setup.finishStartOver()
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 1)
        XCTAssertEqual(setup.page, .recoveryCode(works.code))
        XCTAssertEqual(works.calls.filter { $0 == "createKeys" }.count, 2)
    }

    func testContinuePressedTwiceDeletesOnceAndNoAnswerDeletesAgain() async {
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        let startOver = ScriptedStartOverWorks()
        startOver.reads = [ScriptedStartOverWorks.state(.ready)]
        startOver.finishes = [ScriptedStartOverWorks.state(.unavailable)]
        let setup = flow(works, startOver)
        // A request that the core holds: its page at a start.
        await setup.start()
        XCTAssertEqual(setup.page, .startOverReady(code: "M4QX-7TZB"))
        // A second press while the first one's work runs sends nothing.
        startOver.duringFinish = {
            let second = Task { @MainActor in await setup.finishStartOver() }
            await second.value
        }
        await setup.finishStartOver()
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 1)
        // An answer that went missing: nothing is sent again by itself; Try
        // again reads where it stands, which never deletes.
        XCTAssertEqual(setup.page, .problem(.startOverNotFinished))
        await setup.retry()
        XCTAssertEqual(setup.page, .startOverReady(code: "M4QX-7TZB"))
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 1)
        // Before the date by the service's clock: nothing deleted; the
        // waiting page with the service's date.
        startOver.finishes = [ScriptedStartOverWorks.state(.tooEarly)]
        startOver.reads = [ScriptedStartOverWorks.state(.pending)]
        await setup.finishStartOver()
        await waitUntil(seconds: 5) {
            setup.page == .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs, code: "M4QX-7TZB")
        }
        XCTAssertEqual(setup.page, .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs,
                                                     code: "M4QX-7TZB"))
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 2)
        // A device of the account was used since: refused, nothing deleted.
        startOver.reads = [ScriptedStartOverWorks.state(.ready)]
        await waitUntil(seconds: 5) { setup.page == .startOverReady(code: "M4QX-7TZB") }
        startOver.finishes = [ScriptedStartOverWorks.state(.blocked, lastActiveMs: 1_796_100_000_000)]
        await setup.finishStartOver()
        XCTAssertEqual(setup.page, .startOverEnded(.blocked(lastActiveMs: 1_796_100_000_000)))
        setup.leaveStartOver()
        XCTAssertEqual(setup.page, .joinMethod)
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 3)
    }

    func testAStaleSignInAsksForOneMoreSignInAndNeverLoops() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        let startOver = ScriptedStartOverWorks()
        startOver.asks = [ScriptedStartOverWorks.state(.staleAuthentication)]
        let signIn = ScriptedSignIn()
        let setup = flow(works, startOver, signIn: signIn)
        await joinMethod(setup)
        setup.showStartOver()
        await setup.continueStartOver()
        XCTAssertEqual(signIn.count, 2)
        XCTAssertEqual(startOver.calls, ["startOver", "startOver"])
        XCTAssertEqual(setup.page, .problem(.staleSignIn))
        // The second sign-in goes through: the request after it.
        let again = ScriptedStartOverWorks()
        again.asks = [ScriptedStartOverWorks.state(.staleAuthentication), ScriptedStartOverWorks.state(.pending)]
        let second = flow(works, again, signIn: ScriptedSignIn())
        await joinMethod(second)
        second.showStartOver()
        await second.continueStartOver()
        XCTAssertEqual(again.calls, ["startOver", "startOver"])
        XCTAssertEqual(second.page, .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs,
                                                      code: "M4QX-7TZB"))
    }

    func testASignInThatDidNotGoThroughSendsNothing() async {
        for (answer, page) in [(DataCoreFreshSignIn.cancelled, DataCoreSetupPage.startOverExplanation(nil)),
                               (.wrongAccount, .startOverExplanation(.wrongAccount)),
                               (.failed, .startOverExplanation(.signInFailed))] {
            let works = ScriptedSetupWorks()
            works.keys = .joinRequired
            let startOver = ScriptedStartOverWorks()
            let signIn = ScriptedSignIn()
            signIn.answers = [answer]
            let setup = flow(works, startOver, signIn: signIn)
            await joinMethod(setup)
            setup.showStartOver()
            await setup.continueStartOver()
            XCTAssertEqual(setup.page, page, "\(answer)")
            XCTAssertTrue(startOver.calls.isEmpty, "\(answer)")
        }
        // Cancel while the browser waits: the explanation at once, and the
        // sign-in's late answer is not taken.
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        let startOver = ScriptedStartOverWorks()
        let signIn = ScriptedSignIn()
        signIn.waits = true
        let setup = flow(works, startOver, signIn: signIn)
        await joinMethod(setup)
        setup.showStartOver()
        let asking = Task { @MainActor in await setup.continueStartOver() }
        await waitUntil(seconds: 5) { setup.page == .startOverSigningIn }
        setup.cancelStartOverSignIn()
        await asking.value
        XCTAssertEqual(setup.page, .startOverExplanation(nil))
        XCTAssertEqual(signIn.cancels, 1)
        XCTAssertTrue(startOver.calls.isEmpty)
    }

    func testAnApprovalJoinsInsteadAndNothingIsDeleted() async {
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        works.approvals = [ScriptedSetupWorks.approval(.approved)]
        let startOver = ScriptedStartOverWorks()
        startOver.reads = [ScriptedStartOverWorks.state(.pending), ScriptedStartOverWorks.state(.approved)]
        var pairedCount = 0
        let setup = flow(works, startOver, paired: { pairedCount += 1 })
        await setup.start()
        XCTAssertEqual(setup.page, .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs,
                                                     code: "M4QX-7TZB"))
        await waitUntil(seconds: 5) { setup.page == .done }
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(pairedCount, 1)
        XCTAssertTrue(works.calls.contains("checkJoinApproval"))
        XCTAssertTrue(works.calls.contains("register macos"))
        XCTAssertFalse(startOver.calls.contains("finishStartOver"))
    }

    func testEachEndHasItsPageAndItsWayBack() async {
        let cases: [(Phi_Host_V1_StartOverState, DataCoreSetupPage)] = [
            (ScriptedStartOverWorks.state(.devicesActive, lastActiveMs: 1_796_000_000_000),
             .startOverEnded(.devicesActive(lastActiveMs: 1_796_000_000_000))),
            (ScriptedStartOverWorks.state(.requestExists),
             .startOverEnded(.requestExists(executeAfterMs: ScriptedStartOverWorks.executeAfterMs))),
            (ScriptedStartOverWorks.state(.denied), .startOverEnded(.denied)),
            (ScriptedStartOverWorks.state(.expired), .startOverEnded(.expired)),
            (ScriptedStartOverWorks.state(.deviceKnown), .problem(.startOverNotSent)),
            (ScriptedStartOverWorks.state(.conflict), .problem(.startOverNotSent)),
            (ScriptedStartOverWorks.state(.notOffered), .problem(.startOverNotSent)),
            (ScriptedStartOverWorks.state(.notJoinable), .problem(.notJoinable)),
            (ScriptedStartOverWorks.state(.notSignedIn), .problem(.notSignedIn)),
            (ScriptedStartOverWorks.state(.unavailable), .problem(.unavailable)),
            (ScriptedStartOverWorks.state(.deviceKeyMissing), .problem(.deviceKeyMissing)),
            (ScriptedStartOverWorks.state(.busy), .problem(.busy)),
        ]
        for (answer, page) in cases {
            let works = ScriptedSetupWorks()
            works.keys = .joinRequired
            let startOver = ScriptedStartOverWorks()
            startOver.asks = [answer]
            let setup = flow(works, startOver)
            await joinMethod(setup)
            setup.showStartOver()
            await setup.continueStartOver()
            XCTAssertEqual(setup.page, page, "\(answer.outcome)")
            XCTAssertEqual(startOver.calls, ["startOver"], "\(answer.outcome)")
            if page == .startOverEnded(.expired) {
                setup.startOverAgain()
                XCTAssertEqual(setup.page, .startOverExplanation(nil))
            } else if case .startOverEnded = page {
                setup.leaveStartOver()
                XCTAssertEqual(setup.page, .joinMethod)
            }
        }
        // An account that has no keys any more: the first-device setup.
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        let startOver = ScriptedStartOverWorks()
        startOver.asks = [ScriptedStartOverWorks.state(.accountEmpty)]
        let setup = flow(works, startOver)
        await joinMethod(setup)
        setup.showStartOver()
        works.keys = .recoveryCode
        await setup.continueStartOver()
        XCTAssertEqual(setup.page, .recoveryCode(works.code))
    }

    func testAfterARestartTheRequestThatTheStoreHoldsShowsItsPageAndIsOnlyRead() async {
        // A new flow on a new mount (the app was quit with the request
        // waiting): the stage says so, and the page comes from one read.
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        let startOver = ScriptedStartOverWorks()
        let setup = flow(works, startOver)
        await setup.start()
        XCTAssertEqual(setup.page, .startOverWaiting(executeAfterMs: ScriptedStartOverWorks.executeAfterMs,
                                                     code: "M4QX-7TZB"))
        XCTAssertEqual(Array(works.calls.prefix(1)), ["inspect"])
        XCTAssertEqual(Array(startOver.calls.prefix(1)), ["readStartOver"])
        // Or the keys' answer says so (a stage that reads the account first).
        let joined = ScriptedSetupWorks()
        joined.stage = .joinRequired
        joined.keys = .startOverPending
        let readyWorks = ScriptedStartOverWorks()
        readyWorks.reads = [ScriptedStartOverWorks.state(.ready)]
        let again = flow(joined, readyWorks)
        await again.start()
        XCTAssertEqual(again.page, .startOverReady(code: "M4QX-7TZB"))
        XCTAssertEqual(joined.calls, ["inspect", "createKeys"])
        XCTAssertEqual(readyWorks.calls, ["readStartOver"])
        for sent in [startOver, readyWorks] {
            XCTAssertFalse(sent.calls.contains("startOver"))
            XCTAssertFalse(sent.calls.contains("finishStartOver"))
        }
    }

    func testTheCoresNoticeReadsAtOnceOnlyOnTheRequestsPages() async {
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        let startOver = ScriptedStartOverWorks()
        startOver.reads = [ScriptedStartOverWorks.state(.pending), ScriptedStartOverWorks.state(.denied)]
        // A long interval: only the notice reads.
        let context = DataCoreStartOverContext(works: startOver, signIn: { .signedIn }, cancelSignIn: {})
        let setup = DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac", startOver: context,
                                      approvalInterval: .seconds(600))
        await setup.start()
        guard case .startOverWaiting = setup.page else { return XCTFail("\(setup.page)") }
        await setup.startOverNoticed()
        XCTAssertEqual(setup.page, .startOverEnded(.denied))
        // Elsewhere it reads nothing.
        let reads = startOver.calls.count
        await setup.startOverNoticed()
        setup.leaveStartOver()
        await setup.startOverNoticed()
        XCTAssertEqual(startOver.calls.count, reads)
        XCTAssertEqual(setup.page, .joinMethod)
    }

    func testTheRequestIsWithdrawnOnlyOnCancelRequestAndClosingKeepsIt() async {
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        let startOver = ScriptedStartOverWorks()
        let setup = flow(works, startOver)
        await setup.start()
        guard case .startOverWaiting = setup.page else { return XCTFail("\(setup.page)") }
        // Close keeps the request: the sheet closes, nothing is sent.
        let closes = await setup.cancel()
        XCTAssertTrue(closes)
        XCTAssertFalse(startOver.calls.contains("cancelStartOver"))
        // A withdrawal that goes unanswered says so.
        await setup.start()
        startOver.cancels = [ScriptedStartOverWorks.state(.unavailable)]
        await setup.cancelStartOverRequest()
        XCTAssertEqual(setup.page, .problem(.startOverNotCancelled))
        // Withdrawn: the choice of how this Mac joins.
        await setup.start()
        startOver.cancels = [ScriptedStartOverWorks.state(.none)]
        await setup.cancelStartOverRequest()
        XCTAssertEqual(setup.page, .joinMethod)
        XCTAssertEqual(startOver.calls.filter { $0 == "cancelStartOver" }.count, 2)
        XCTAssertFalse(startOver.calls.contains("finishStartOver"))
        XCTAssertFalse(startOver.calls.contains("startOver"))
    }
}

/// A Keychain that cannot be read (or written) now in each step of the setup
/// (core ABI 1.67): nothing was created or sent, so the step shows the
/// problem page with Try again, never the missing key's or the permanent
/// failure's, and Try again sends the step again.
@MainActor
final class DeviceKeyUnavailableSetupTests: XCTestCase {
    private func flow(_ works: ScriptedSetupWorks, _ startOver: ScriptedStartOverWorks? = nil) -> DataCoreSetupFlow {
        let signIn = ScriptedSignIn()
        let context = startOver.map { works in
            DataCoreStartOverContext(works: works, signIn: { await signIn.signIn() }, cancelSignIn: { signIn.cancel() })
        }
        return DataCoreSetupFlow(works: works, deviceName: "Synthetic Mac", startOver: context,
                                 approvalInterval: .milliseconds(10))
    }

    func testTheKeysAndTheRegistrationAreSentAgainOnTryAgain() async {
        let works = ScriptedSetupWorks()
        works.keys = .deviceKeyUnavailable
        let setup = flow(works)
        await setup.start()
        await setup.begin()
        XCTAssertEqual(setup.page, .problem(.deviceKeyUnavailable))
        works.keys = .confirmed
        works.registration = .deviceKeyUnavailable
        await setup.retry()
        await setup.begin()
        XCTAssertEqual(setup.page, .problem(.deviceKeyUnavailable))
        works.stage = .keysConfirmed
        works.registration = .registered
        await setup.retry()
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(works.calls.filter { $0 == "createKeys" }.count, 2)
        XCTAssertEqual(works.calls.filter { $0.hasPrefix("register") }.count, 2)
    }

    func testAPairingWithChoicesIsConfirmedAgainOnTryAgain() async {
        let works = ScriptedSetupWorks()
        works.stage = .joined
        works.reviews = [ScriptedSetupWorks.review(.choicesRequired, view: ScriptedSetupWorks.view)]
        works.pairings = [.deviceKeyUnavailable, .paired]
        let setup = flow(works)
        await setup.start()
        guard case .pairing = setup.page else { return XCTFail("\(setup.page)") }
        await setup.confirmPairing()
        XCTAssertEqual(setup.page, .problem(.deviceKeyUnavailable))
        await setup.retry()
        guard case .pairing = setup.page else { return XCTFail("\(setup.page)") }
        await setup.confirmPairing()
        XCTAssertEqual(setup.page, .done)
        XCTAssertEqual(works.calls.filter { $0 == "pair with choices" }.count, 2)
    }

    func testAJoinByApprovalStopsWaitingAndAsksAgainOnTryAgain() async {
        let works = ScriptedSetupWorks()
        works.keys = .joinRequired
        works.approvals = [ScriptedSetupWorks.approval(.deviceKeyUnavailable)]
        let setup = flow(works)
        await setup.start()
        await setup.begin()
        await setup.requestApproval()
        XCTAssertEqual(setup.page, .problem(.deviceKeyUnavailable))
        // While the request waits: no further reads after the problem.
        let waiting = ScriptedSetupWorks()
        waiting.stage = .awaitingApproval
        waiting.approvals = [ScriptedSetupWorks.approval(.waiting), ScriptedSetupWorks.approval(.deviceKeyUnavailable),
                             ScriptedSetupWorks.approval(.waiting, expiresMs: 0)]
        let again = flow(waiting)
        await again.start()
        await waitUntil(seconds: 5) { again.page == .problem(.deviceKeyUnavailable) }
        XCTAssertEqual(again.page, .problem(.deviceKeyUnavailable))
        let reads = waiting.calls.filter { $0 == "checkJoinApproval" }.count
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(waiting.calls.filter { $0 == "checkJoinApproval" }.count, reads)
        await again.retry()
        XCTAssertEqual(again.page, .waitingForApproval(code: "K7QP-3M2A", expiresMs: 0))
        _ = await again.cancel()
    }

    func testStartingOverNeverDeletesOnItAndReadsAgainOnTryAgain() async {
        let works = ScriptedSetupWorks()
        works.stage = .startOverPending
        let startOver = ScriptedStartOverWorks()
        startOver.reads = [ScriptedStartOverWorks.state(.ready)]
        startOver.finishes = [ScriptedStartOverWorks.state(.deviceKeyUnavailable)]
        let setup = flow(works, startOver)
        await setup.start()
        XCTAssertEqual(setup.page, .startOverReady(code: "M4QX-7TZB"))
        await setup.finishStartOver()
        XCTAssertEqual(setup.page, .problem(.deviceKeyUnavailable))
        await setup.retry()
        XCTAssertEqual(setup.page, .startOverReady(code: "M4QX-7TZB"))
        XCTAssertEqual(startOver.calls.filter { $0 == "finishStartOver" }.count, 1)
        // The request itself, after the sign-in.
        let asking = ScriptedSetupWorks()
        asking.keys = .joinRequired
        let request = ScriptedStartOverWorks()
        request.asks = [ScriptedStartOverWorks.state(.deviceKeyUnavailable)]
        let ask = flow(asking, request)
        await ask.start()
        await ask.begin()
        ask.showStartOver()
        await ask.continueStartOver()
        XCTAssertEqual(ask.page, .problem(.deviceKeyUnavailable))
    }
}
