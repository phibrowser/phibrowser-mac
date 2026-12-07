import Foundation

/// `lastActiveDevice` is the legacy revoke's 409 `last_device`. `notLastDevice` (409) and
/// `deviceNotFound` (404 `device_not_found`) are the account reset's two refusals; neither
/// deleted anything server-side (docs/sync.md, "Enrollment and setup"). `keyStateChanged` is
/// 409 `key_state_changed`: a write named a key state the account no longer has (it was reset
/// since), so the ARK the writer holds is not the account's; nothing was written.
enum KeyAPIError: Error { case http(Int, String), transport(Error), decode, lastActiveDevice, notLastDevice, deviceNotFound, keyStateChanged }

/// Binary fields are base64(std)-encoded strings on the wire; `kdf_params` is passed through
/// as raw JSON bytes. Note: /keys/v1 responses are NOT wrapped in the shared `Response<T>`
/// envelope (`{code,message,data}`) used elsewhere — the account state is returned at the
/// top level directly.
///
/// `keyStateId` is present only while `recoveryArkEnvelope` is one the service stored with a
/// key state check (the write that created the key state, or a named rotation): the ARK that
/// envelope holds belongs to that key state. Nil otherwise, and from an instance that predates
/// key states.
struct AccountKeyStateDTO: Codable {
    let recoverySalt: Data
    let kdfVersion: String
    let kdfParams: Data          // raw JSON bytes, passed through as-is
    let recoveryArkEnvelope: Data
    let arkGeneration: Int
    let keyStateId: String?

    enum CodingKeys: String, CodingKey {
        case recoverySalt = "recovery_salt", kdfVersion = "kdf_version"
        case kdfParams = "kdf_params", recoveryArkEnvelope = "recovery_ark_envelope"
        case arkGeneration = "ark_generation", keyStateId = "key_state_id"
    }
    // Custom init(from:) below suppresses the synthesized memberwise initializer, so it is
    // declared explicitly for callers (e.g. fakes in tests) that construct values directly.
    init(recoverySalt: Data, kdfVersion: String, kdfParams: Data, recoveryArkEnvelope: Data, arkGeneration: Int,
         keyStateId: String? = nil) {
        self.recoverySalt = recoverySalt
        self.kdfVersion = kdfVersion
        self.kdfParams = kdfParams
        self.recoveryArkEnvelope = recoveryArkEnvelope
        self.arkGeneration = arkGeneration
        self.keyStateId = KeyEnvelopeAPIClient.keyStateId(keyStateId)
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        recoverySalt = try KeyEnvelopeAPIClient.b64(c, .recoverySalt)
        kdfVersion = try c.decode(String.self, forKey: .kdfVersion)
        kdfParams = try JSONSerialization.data(withJSONObject:
            try c.decode(JSONValue.self, forKey: .kdfParams).any)
        recoveryArkEnvelope = try KeyEnvelopeAPIClient.b64(c, .recoveryArkEnvelope)
        arkGeneration = try c.decode(Int.self, forKey: .arkGeneration)
        keyStateId = KeyEnvelopeAPIClient.keyStateId(try c.decodeIfPresent(String.self, forKey: .keyStateId))
    }
    func encode(to e: Encoder) throws {}  // decode-only
}

/// Account-scoped device metadata. Creation time is not a last-seen or sync-success time.
struct AccountDeviceDTO: Decodable, Equatable, Identifiable {
    let deviceKeyID: String
    let name: String
    let platform: String
    let status: String
    let createdAt: Date
    let revokedAt: Date?
    var id: String { deviceKeyID }
    private enum CodingKeys: String, CodingKey {
        case deviceKeyID = "device_key_id", name, platform, status
        case createdAt = "created_at", revokedAt = "revoked_at"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceKeyID = try c.decode(String.self, forKey: .deviceKeyID)
        name = try c.decode(String.self, forKey: .name)
        platform = try c.decode(String.self, forKey: .platform)
        status = try c.decode(String.self, forKey: .status)
        guard !deviceKeyID.isEmpty,
              let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)) else {
            throw KeyAPIError.decode
        }
        createdAt = created
        if let raw = try c.decodeIfPresent(String.self, forKey: .revokedAt) {
            guard let date = KeyEnvelopeAPIClient.parseRFC3339(raw) else { throw KeyAPIError.decode }
            revokedAt = date
        } else { revokedAt = nil }
    }
}

/// Request payload shape for `POST /keys/v1/devices`. Not currently encoded via `Codable`
/// (the client builds the JSON body directly), kept here to document the wire contract.
/// `key_state_id` is sent only together with `ark_envelope`, and only when the writer knows
/// the key state its ARK belongs to; it is omitted otherwise.
struct DeviceRegistrationDTO: Codable {
    let deviceKeyId: String
    let publicKey: Data
    let name: String
    let platform: String
    let arkEnvelope: Data?
    let keyStateId: String?

    enum CodingKeys: String, CodingKey {
        case deviceKeyId = "device_key_id", publicKey = "public_key"
        case name, platform, arkEnvelope = "ark_envelope", keyStateId = "key_state_id"
    }
}

/// Response payload shape for `GET /keys/v1/devices/{id}/envelope`. `keyStateId` is the key
/// state the envelope's writer named, nil when it named none (a missing field, null and `""`
/// all mean that).
struct DeviceEnvelopeDTO: Codable {
    let arkEnvelope: Data
    let keyStateId: String?

    enum CodingKeys: String, CodingKey {
        case arkEnvelope = "ark_envelope", keyStateId = "key_state_id"
    }
    init(arkEnvelope: Data, keyStateId: String? = nil) {
        self.arkEnvelope = arkEnvelope
        self.keyStateId = KeyEnvelopeAPIClient.keyStateId(keyStateId)
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        arkEnvelope = try c.decode(Data.self, forKey: .arkEnvelope)
        keyStateId = KeyEnvelopeAPIClient.keyStateId(try c.decodeIfPresent(String.self, forKey: .keyStateId))
    }
}

enum JoinRequestError: Error, Equatable { case tooManyPending, notPending, notFound, invalidRequest }

/// The fixed lifetime of an ordinary join request, from its `created_at`. The server's join DTOs
/// carry the effective expiry as `expires_at` (PHI-2002: a reset request's join row lives until the
/// request's `execute_after`); this rule applies only to a server that predates that member.
enum JoinRequestLifetime {
    static let legacyTTL: TimeInterval = 15 * 60

    /// `expires_at` when the server sent it, else `created_at` plus the legacy TTL.
    static func deadline(createdAt: Date, expiresAt: Date?) -> Date {
        expiresAt ?? createdAt.addingTimeInterval(legacyTTL)
    }

    /// Decodes the optional `expires_at`: absent or null is nil, a malformed value is a decode error.
    static func decodeExpiresAt<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) throws -> Date? {
        guard let raw = try c.decodeIfPresent(String.self, forKey: key) else { return nil }
        guard let date = KeyEnvelopeAPIClient.parseRFC3339(raw) else { throw KeyAPIError.decode }
        return date
    }
}

/// Response item for `GET /keys/v1/join-requests?status=pending` (no envelope).
struct JoinRequestSummaryDTO: Decodable {
    let requestId: String
    let requestingPublicKey: Data
    let name: String
    let platform: String
    let status: String
    let createdAt: Date
    /// The effective expiry (`expires_at`); nil from a server that predates it.
    let expiresAt: Date?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id", requestingPublicKey = "requesting_public_key"
        case name, platform, status, createdAt = "created_at", expiresAt = "expires_at"
    }
    init(requestId: String, requestingPublicKey: Data, name: String, platform: String, status: String, createdAt: Date,
         expiresAt: Date? = nil) {
        self.requestId = requestId; self.requestingPublicKey = requestingPublicKey
        self.name = name; self.platform = platform; self.status = status; self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        guard let pk = Data(base64Encoded: try c.decode(String.self, forKey: .requestingPublicKey)) else { throw KeyAPIError.decode }
        requestingPublicKey = pk
        name = try c.decode(String.self, forKey: .name)
        platform = try c.decode(String.self, forKey: .platform)
        status = try c.decode(String.self, forKey: .status)
        guard let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)) else { throw KeyAPIError.decode }
        createdAt = created
        expiresAt = try JoinRequestLifetime.decodeExpiresAt(c, .expiresAt)
    }

    var deadline: Date { JoinRequestLifetime.deadline(createdAt: createdAt, expiresAt: expiresAt) }
}

/// Response for `GET /keys/v1/join-requests/{id}` (envelope field always present, "" until approved).
/// `grantedKeyStateId` is the key state the approver named with the grant, nil when it named none.
struct JoinRequestDTO: Decodable {
    let requestId: String
    let requestingPublicKey: Data
    let name: String
    let platform: String
    let status: String
    let grantedArkEnvelope: Data
    let createdAt: Date
    let resolvedByDeviceKeyId: String?
    /// The effective expiry (`expires_at`); nil from a server that predates it.
    let expiresAt: Date?
    let grantedKeyStateId: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id", requestingPublicKey = "requesting_public_key"
        case name, platform, status
        case grantedArkEnvelope = "granted_ark_envelope"
        case createdAt = "created_at", resolvedByDeviceKeyId = "resolved_by_device_key_id"
        case expiresAt = "expires_at"
        case grantedKeyStateId = "granted_key_state_id"
    }
    init(requestId: String, requestingPublicKey: Data, name: String, platform: String,
         status: String, grantedArkEnvelope: Data, createdAt: Date, resolvedByDeviceKeyId: String?,
         expiresAt: Date? = nil, grantedKeyStateId: String? = nil) {
        self.requestId = requestId; self.requestingPublicKey = requestingPublicKey
        self.name = name; self.platform = platform; self.status = status
        self.grantedArkEnvelope = grantedArkEnvelope; self.createdAt = createdAt
        self.resolvedByDeviceKeyId = resolvedByDeviceKeyId
        self.expiresAt = expiresAt
        self.grantedKeyStateId = KeyEnvelopeAPIClient.keyStateId(grantedKeyStateId)
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        requestId = try c.decode(String.self, forKey: .requestId)
        guard let pk = Data(base64Encoded: try c.decode(String.self, forKey: .requestingPublicKey)) else { throw KeyAPIError.decode }
        requestingPublicKey = pk
        name = try c.decode(String.self, forKey: .name)
        platform = try c.decode(String.self, forKey: .platform)
        status = try c.decode(String.self, forKey: .status)
        let rawEnv = (try c.decodeIfPresent(String.self, forKey: .grantedArkEnvelope)) ?? ""
        if rawEnv.isEmpty { grantedArkEnvelope = Data() }
        else {
            guard let e = Data(base64Encoded: rawEnv) else { throw KeyAPIError.decode }
            grantedArkEnvelope = e
        }
        guard let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)) else { throw KeyAPIError.decode }
        createdAt = created
        resolvedByDeviceKeyId = try c.decodeIfPresent(String.self, forKey: .resolvedByDeviceKeyId)
        expiresAt = try JoinRequestLifetime.decodeExpiresAt(c, .expiresAt)
        grantedKeyStateId = KeyEnvelopeAPIClient.keyStateId(
            try c.decodeIfPresent(String.self, forKey: .grantedKeyStateId))
    }

    var deadline: Date { JoinRequestLifetime.deadline(createdAt: createdAt, expiresAt: expiresAt) }
}

/// Result of `PUT /keys/v1/account`. `created` carries the key state that write created when
/// the service reports it (200 with a body); an instance that predates key states answers 204
/// and reports none.
enum AccountCreation: Equatable { case created(keyStateId: String?), alreadyInitialized }

/// Result of the conditional domain key write (`PUT /keys/v1/key-states/{id}/domains/{domain}`).
/// `written`: the key was created bound to the named key state, or an existing byte-identical
/// key was bound to it. `conflict`: a different key already exists (first writer wins).
/// `routeMissing`: 404, an instance that predates key states; nothing was written.
enum BoundDomainKeyWrite: Equatable { case written, conflict, routeMissing }

/// Refusals of the reset-request routes (docs/sync.md, "Starting over from a Mac that is not
/// set up for sync"). Matched on the error envelope's `code`; the dates and the device name come
/// from its `details` object. `notFound` is the route's 404 `reset_request_not_found`, which the
/// execute route also answers once the account is already empty.
enum ResetRequestError: Error, Equatable {
    case accountNotFound
    case deviceKnown
    case devicesActive(lastActiveAt: Date?, deviceName: String?)
    case requestExists(executeAfter: Date?)
    case conflict
    case staleAuthentication
    case notFound
    case tooEarly(executeAfter: Date?)
    case notPending(status: String?)
    case notRequester
    /// 403 `not_enrolled`: the deny (or the join approval) came from a device without the
    /// account key; only an enrolled Mac answers a request.
    case notEnrolled
    case invalidRequest
}

/// A reset request as `PUT` and `GET /keys/v1/reset-requests/{operation}` return it. The
/// requester's public key and display name are not kept: the client already knows them.
struct ResetRequestDTO: Decodable, Equatable {
    let operationId: String
    let status: String
    let createdAt: Date
    let executeAfter: Date
    let joinRequestId: String

    enum CodingKeys: String, CodingKey {
        case operationId = "operation_id", status, createdAt = "created_at"
        case executeAfter = "execute_after", joinRequestId = "join_request_id"
    }
    init(operationId: String, status: String, createdAt: Date, executeAfter: Date, joinRequestId: String) {
        self.operationId = operationId; self.status = status; self.createdAt = createdAt
        self.executeAfter = executeAfter; self.joinRequestId = joinRequestId
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        operationId = try c.decode(String.self, forKey: .operationId)
        status = try c.decode(String.self, forKey: .status)
        joinRequestId = try c.decode(String.self, forKey: .joinRequestId)
        guard let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)),
              let after = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .executeAfter)) else {
            throw KeyAPIError.decode
        }
        createdAt = created
        executeAfter = after
    }
}

/// `GET /keys/v1/reset-requests/pending` as an enrolled Mac reads it (docs/sync.md, "Answering a
/// request to start over on a Mac that is set up for sync"): the requester's self-asserted identity,
/// the dates, and the join row that **Yes** approves. `requestingName` is typed by a user on the
/// other Mac: it is shown, never logged.
struct PendingResetRequestDTO: Decodable, Equatable {
    let operationId: String
    let deviceKeyId: String
    let requestingPublicKey: Data
    let requestingName: String
    let requestingPlatform: String
    let createdAt: Date
    let executeAfter: Date
    let joinRequestId: String

    enum CodingKeys: String, CodingKey {
        case operationId = "operation_id", deviceKeyId = "device_key_id"
        case requestingPublicKey = "requesting_public_key", requestingName = "requesting_name"
        case requestingPlatform = "requesting_platform", createdAt = "created_at"
        case executeAfter = "execute_after", joinRequestId = "join_request_id"
    }
    init(operationId: String, deviceKeyId: String, requestingPublicKey: Data, requestingName: String,
         requestingPlatform: String, createdAt: Date, executeAfter: Date, joinRequestId: String) {
        self.operationId = operationId; self.deviceKeyId = deviceKeyId
        self.requestingPublicKey = requestingPublicKey; self.requestingName = requestingName
        self.requestingPlatform = requestingPlatform; self.createdAt = createdAt
        self.executeAfter = executeAfter; self.joinRequestId = joinRequestId
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        operationId = try c.decode(String.self, forKey: .operationId)
        deviceKeyId = try c.decode(String.self, forKey: .deviceKeyId)
        guard let pk = Data(base64Encoded: try c.decode(String.self, forKey: .requestingPublicKey)) else {
            throw KeyAPIError.decode
        }
        requestingPublicKey = pk
        requestingName = try c.decode(String.self, forKey: .requestingName)
        requestingPlatform = try c.decode(String.self, forKey: .requestingPlatform)
        joinRequestId = try c.decode(String.self, forKey: .joinRequestId)
        guard UUID(uuidString: operationId) != nil, !joinRequestId.isEmpty,
              let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)),
              let after = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .executeAfter)) else {
            throw KeyAPIError.decode
        }
        createdAt = created
        executeAfter = after
    }
}

/// Response item for `GET /keys/v1/profiles`.
struct ProfileSummaryDTO: Decodable {
    let profileUuid: String
    let hasEnvelope: Bool
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case profileUuid = "profile_uuid", hasEnvelope = "has_envelope", createdAt = "created_at"
    }
    init(profileUuid: String, hasEnvelope: Bool, createdAt: Date) {
        self.profileUuid = profileUuid; self.hasEnvelope = hasEnvelope; self.createdAt = createdAt
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        profileUuid = try c.decode(String.self, forKey: .profileUuid)
        hasEnvelope = try c.decode(Bool.self, forKey: .hasEnvelope)
        guard let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)) else { throw KeyAPIError.decode }
        createdAt = created
    }
}

/// Response for `GET /keys/v1/profiles/{uuid}`.
struct ProfileKeyDTO: Decodable {
    let profileUuid: String
    let profileKeyEnvelope: Data
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case profileUuid = "profile_uuid", profileKeyEnvelope = "profile_key_envelope", createdAt = "created_at"
    }
    init(profileUuid: String, profileKeyEnvelope: Data, createdAt: Date) {
        self.profileUuid = profileUuid; self.profileKeyEnvelope = profileKeyEnvelope; self.createdAt = createdAt
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        profileUuid = try c.decode(String.self, forKey: .profileUuid)
        guard let e = Data(base64Encoded: try c.decode(String.self, forKey: .profileKeyEnvelope)) else { throw KeyAPIError.decode }
        profileKeyEnvelope = e
        guard let created = KeyEnvelopeAPIClient.parseRFC3339(try c.decode(String.self, forKey: .createdAt)) else { throw KeyAPIError.decode }
        createdAt = created
    }
}

/// Response for `GET /keys/v1/domains/{domain}`. One key per (account, domain);
/// the Phi settings-sync domain is `"phi"`. `keyStateId` is the key's own binding: the key
/// state its writer named on the conditional route (or vouched for later). Nil for a key
/// written on the unconditional route or before key states. `accountKeyStateId` is the
/// account's current key state, read in the same snapshot as the key; nil when the instance
/// does not report it.
struct DomainKeyDTO: Decodable {
    let domainKeyEnvelope: Data
    let keyStateId: String?
    let accountKeyStateId: String?

    enum CodingKeys: String, CodingKey {
        case domainKeyEnvelope = "domain_key_envelope", keyStateId = "key_state_id"
        case accountKeyStateId = "account_key_state_id"
    }
    init(domainKeyEnvelope: Data, keyStateId: String? = nil, accountKeyStateId: String? = nil) {
        self.domainKeyEnvelope = domainKeyEnvelope
        self.keyStateId = KeyEnvelopeAPIClient.keyStateId(keyStateId)
        self.accountKeyStateId = KeyEnvelopeAPIClient.keyStateId(accountKeyStateId)
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        guard let e = Data(base64Encoded: try c.decode(String.self, forKey: .domainKeyEnvelope)) else {
            throw KeyAPIError.decode
        }
        domainKeyEnvelope = e
        keyStateId = KeyEnvelopeAPIClient.keyStateId(try c.decodeIfPresent(String.self, forKey: .keyStateId))
        accountKeyStateId = KeyEnvelopeAPIClient.keyStateId(
            try c.decodeIfPresent(String.self, forKey: .accountKeyStateId))
    }
}

final class KeyEnvelopeAPIClient {
    private let session: URLSession
    private let tokenProvider: () async -> String?

    init(session: URLSession = .shared, tokenProvider: @escaping () async -> String?) {
        self.session = session
        self.tokenProvider = tokenProvider
    }

    /// Host of the sync backend for this build. Exposed because `PhiSyncHTTPClient` posts to
    /// the same host (`/chromium-sync/...`) and the environment switch must live in one place.
    static var syncBaseURL: String {
        #if DEBUG
        return AuthManager.useStagingAuth0 ? "https://sync.stag.phibrowser.com" : "https://sync.phibrowser.com"
        #elseif NIGHTLY_BUILD
        return "https://sync.stag.phibrowser.com"
        #else
        return "https://sync.phibrowser.com"
        #endif
    }

    /// Whether the sync server this build talks to has the reset-request routes
    /// (`/keys/v1/reset-requests`, PHI-2002) and the fresh sign-in claim they check. Staging
    /// has them. Production does not yet: a request there answers 404 without a code, which
    /// leaves an error page and a journal that cannot be cancelled. While this is false the
    /// setup window does not offer **Start over without the old data**
    /// (`KeyLayerViewModel.canStartOver`).
    ///
    /// Follows `syncBaseURL` branch for branch. Make the production branch true once
    /// sync-service with the routes, the core-service reset notice and the Auth0 `auth_time`
    /// Action are live in production.
    static var resetRequestsAvailable: Bool {
        #if DEBUG
        return AuthManager.useStagingAuth0
        #elseif NIGHTLY_BUILD
        return true
        #else
        return false
        #endif
    }

    private var baseURL: String { Self.syncBaseURL }

    /// A key state id as read from the wire: a missing field, JSON null and `""` all mean
    /// "not named". Ids are otherwise opaque and sent back exactly as received.
    static func keyStateId(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// 409 `key_state_changed`: the key state a write named is no longer the account's.
    /// Every other 409 keeps its own meaning, so this is matched on the body code only.
    static func isKeyStateChanged(_ status: Int, _ data: Data) -> Bool {
        status == 409 && errorCode(in: data) == "key_state_changed"
    }

    static func b64(_ c: KeyedDecodingContainer<AccountKeyStateDTO.CodingKeys>,
                    _ key: AccountKeyStateDTO.CodingKeys) throws -> Data {
        guard let d = Data(base64Encoded: try c.decode(String.self, forKey: key)) else {
            throw KeyAPIError.decode
        }
        return d
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, Data) {
        guard let url = URL(string: baseURL + path) else { throw KeyAPIError.decode }
        var req = URLRequest(url: url)
        if method == "GET" {
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        req.timeoutInterval = 45
        req.httpMethod = method
        // No token, no request. A nil token means either "this stack's account is no longer
        // the signed-in one" (`SyncKeyStack.boundToken`) or "the token is being renewed";
        // both are transient from the caller's point of view and neither may go out as an
        // empty bearer, which the server answers with 401 and callers read as a sign-out.
        guard let token = await tokenProvider(), !token.isEmpty else {
            throw KeyAPIError.transport(URLError(.userAuthenticationRequired))
        }
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch { throw KeyAPIError.transport(error) }
    }

    func listDevices() async throws -> [AccountDeviceDTO] {
        let (status, data) = try await request("GET", "/keys/v1/devices")
        guard status == 200 else { throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "") }
        return try JSONDecoder().decode([AccountDeviceDTO].self, from: data)
    }

    /// `created` with the key state the write created (200 with `key_state_id`), or with nil
    /// (204 from an instance that predates key states); `alreadyInitialized` on 409.
    func putAccount(salt: Data, kdfVersion: String, kdfParams: Data, recoveryEnvelope: Data) async throws -> AccountCreation {
        let params = (try? JSONSerialization.jsonObject(with: kdfParams)) ?? [:]
        let (status, data) = try await request("PUT", "/keys/v1/account", body: [
            "recovery_salt": salt.base64EncodedString(),
            "kdf_version": kdfVersion,
            "kdf_params": params,
            "recovery_ark_envelope": recoveryEnvelope.base64EncodedString()])
        switch status {
        case 200, 204:
            struct Created: Decodable { let key_state_id: String? }
            let created = try? JSONDecoder().decode(Created.self, from: data)
            return .created(keyStateId: Self.keyStateId(created?.key_state_id))
        case 409: return .alreadyInitialized
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Returns `nil` if the account has not been initialized yet (404).
    func getAccount() async throws -> AccountKeyStateDTO? {
        let (status, data) = try await request("GET", "/keys/v1/account")
        switch status {
        case 200: return try JSONDecoder().decode(AccountKeyStateDTO.self, from: data)
        case 404: return nil
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// `keyStateId` names the key state `arkEnvelope`'s ARK belongs to; it is sent only with an
    /// envelope. A named, stale key state is refused (`KeyAPIError.keyStateChanged`) and
    /// nothing is written.
    func postDevice(deviceKeyId: String, publicKey: Data, name: String, platform: String, arkEnvelope: Data?,
                    keyStateId: String?) async throws {
        var body: [String: Any] = [
            "device_key_id": deviceKeyId, "public_key": publicKey.base64EncodedString(),
            "name": name, "platform": platform]
        if let arkEnvelope {
            body["ark_envelope"] = arkEnvelope.base64EncodedString()
            if let keyStateId { body["key_state_id"] = keyStateId }
        }
        let (status, data) = try await request("POST", "/keys/v1/devices", body: body)
        guard status == 200 || status == 204 else {
            if Self.isKeyStateChanged(status, data) { throw KeyAPIError.keyStateChanged }
            throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Returns `nil` if the device has no envelope yet (404).
    func getDeviceEnvelope(deviceKeyId: String) async throws -> DeviceEnvelopeDTO? {
        let (status, data) = try await request("GET", "/keys/v1/devices/\(deviceKeyId)/envelope")
        switch status {
        case 200: return try JSONDecoder().decode(DeviceEnvelopeDTO.self, from: data)
        case 404: return nil
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// `PUT /keys/v1/devices/{id}/envelope`: replaces this device's ARK envelope. Used to name
    /// the key state of an envelope written without one; the same stale-name refusal as
    /// `postDevice` applies.
    func putDeviceEnvelope(deviceKeyId: String, arkEnvelope: Data, keyStateId: String?) async throws {
        var body: [String: Any] = ["ark_envelope": arkEnvelope.base64EncodedString()]
        if let keyStateId { body["key_state_id"] = keyStateId }
        let (status, data) = try await request("PUT", "/keys/v1/devices/\(deviceKeyId)/envelope", body: body)
        guard status == 200 || status == 204 else {
            if Self.isKeyStateChanged(status, data) { throw KeyAPIError.keyStateChanged }
            throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// The `code` of a `/keys/v1` error body (`{"code": "...", "message": "..."}`), or nil
    /// when the body is not one. Refusals that change what the client does next are
    /// matched on this code, never on the status alone.
    static func errorCode(in data: Data) -> String? {
        struct ErrorBody: Decodable { let code: String }
        return (try? JSONDecoder().decode(ErrorBody.self, from: data))?.code
    }

    /// `POST /keys/v1/devices/{id}/revoke`. 409 `last_device` means the account would
    /// be left with no active device; the client reacts to that code rather than
    /// pre-probing the device count, so the server's locked decision is the only one.
    /// Any other 409 is an ordinary failure.
    func revokeDevice(deviceKeyId: String) async throws {
        let (status, data) = try await request("POST", "/keys/v1/devices/\(deviceKeyId)/revoke")
        switch status {
        case 200, 204: return
        case 409 where Self.errorCode(in: data) == "last_device": throw KeyAPIError.lastActiveDevice
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// The `details` object of a `/keys/v1` error body: structured, metadata-only fields a
    /// refusal carries (for example the time a refused request may be retried). Empty when absent.
    static func errorDetails(in data: Data) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object["details"] as? [String: Any] ?? [:]
    }

    /// `PUT /keys/v1/reset-operations/{operation}`: the account's last active device
    /// deletes every server-side sync row of the account. The server keeps no receipt;
    /// a retry with the same `operationId` is answered from the account's state, so a
    /// retry after a lost success answers `reset` again. 409 `not_last_device` (another
    /// device is active) and 404 `device_not_found` (the account was re-enrolled without
    /// this device) deleted nothing.
    func resetAccount(operationId: UUID, deviceKeyId: String) async throws {
        let (status, data) = try await request("PUT",
            "/keys/v1/reset-operations/\(operationId.uuidString.lowercased())",
            body: ["device_key_id": deviceKeyId])
        switch status {
        case 200:
            struct ResetResult: Decodable { let outcome: String }
            guard (try? JSONDecoder().decode(ResetResult.self, from: data))?.outcome == "reset" else {
                throw KeyAPIError.decode
            }
        case 409 where Self.errorCode(in: data) == "not_last_device": throw KeyAPIError.notLastDevice
        case 404 where Self.errorCode(in: data) == "device_not_found": throw KeyAPIError.deviceNotFound
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    func listProfiles() async throws -> [ProfileSummaryDTO] {
        let (status, data) = try await request("GET", "/keys/v1/profiles")
        guard status == 200 else { throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "") }
        return try JSONDecoder().decode([ProfileSummaryDTO].self, from: data)
    }

    /// Returns `nil` if no profile key is registered under this uuid (404).
    func getProfileKey(uuid: String) async throws -> ProfileKeyDTO? {
        let (status, data) = try await request("GET", "/keys/v1/profiles/\(uuid)")
        switch status {
        case 200: return try JSONDecoder().decode(ProfileKeyDTO.self, from: data)
        case 404: return nil
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Returns `true` if created, `false` if an envelope already exists (409) —
    /// the concurrent-registration arbitration point: the loser re-GETs and adopts.
    func putProfileKey(uuid: String, envelope: Data) async throws -> Bool {
        let (status, data) = try await request("PUT", "/keys/v1/profiles/\(uuid)",
            body: ["profile_key_envelope": envelope.base64EncodedString()])
        switch status {
        case 200, 204: return true
        case 409: return false
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Compare-and-swap for metadata backfill. A conflict requires a fresh GET
    /// and client-side merge; PUT retains its original create-only contract.
    func replaceProfileKeyEnvelope(uuid: String, expected: Data, envelope: Data) async throws -> Bool {
        let (status, data) = try await request("PATCH", "/keys/v1/profiles/\(uuid)", body: [
            "expected_profile_key_envelope": expected.base64EncodedString(),
            "profile_key_envelope": envelope.base64EncodedString()])
        switch status {
        case 204: return true
        case 409: return false
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Returns `nil` if the account has no key for this domain yet (404).
    func getDomainKey(domain: String) async throws -> DomainKeyDTO? {
        let (status, data) = try await request("GET", "/keys/v1/domains/\(domain)")
        switch status {
        case 200: return try JSONDecoder().decode(DomainKeyDTO.self, from: data)
        case 404: return nil
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// Returns `true` if created, `false` if the account already has a key for this
    /// domain (409) — first writer wins, the loser re-GETs and adopts the winner.
    func putDomainKey(domain: String, envelope: Data) async throws -> Bool {
        let (status, data) = try await request("PUT", "/keys/v1/domains/\(domain)",
            body: ["domain_key_envelope": envelope.base64EncodedString()])
        switch status {
        case 200, 201, 204: return true
        case 409: return false
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// `PUT /keys/v1/key-states/{keyStateId}/domains/{domain}`: creates the key bound to the
    /// named key state, or binds an existing byte-identical unbound key to it. A stale name is
    /// refused (`KeyAPIError.keyStateChanged`); 404 means the instance has no such route.
    func putBoundDomainKey(keyStateId: String, domain: String, envelope: Data) async throws -> BoundDomainKeyWrite {
        let (status, data) = try await request("PUT", "/keys/v1/key-states/\(keyStateId)/domains/\(domain)",
            body: ["domain_key_envelope": envelope.base64EncodedString()])
        switch status {
        case 200, 201, 204: return .written
        case 404: return .routeMissing
        case 409 where Self.isKeyStateChanged(status, data): throw KeyAPIError.keyStateChanged
        case 409: return .conflict
        default: throw KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    static func parseRFC3339(_ s: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        // RFC3339Nano emits 1-9 fractional digits; ISO8601DateFormatter's fractional parsing is
        // unreliable across digit counts. Strip the fractional component and retry at second precision.
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            let stripped = s.replacingCharacters(in: dot..<end, with: "")
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: stripped)
        }
        return nil
    }

    private func mapJoinError(_ status: Int, _ data: Data) -> Error {
        switch status {
        case 429: return JoinRequestError.tooManyPending
        case 409: return JoinRequestError.notPending
        case 404: return JoinRequestError.notFound
        case 400: return JoinRequestError.invalidRequest
        default:  return KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    func postJoinRequest(publicKey: Data, name: String, platform: String) async throws -> String {
        let (status, data) = try await request("POST", "/keys/v1/join-requests", body: [
            "requesting_public_key": publicKey.base64EncodedString(), "name": name, "platform": platform])
        guard status == 200 || status == 204 else { throw mapJoinError(status, data) }
        guard let obj = try? JSONDecoder().decode([String: String].self, from: data), let id = obj["request_id"] else {
            throw KeyAPIError.decode
        }
        return id
    }

    func listPendingJoinRequests() async throws -> [JoinRequestSummaryDTO] {
        let (status, data) = try await request("GET", "/keys/v1/join-requests?status=pending")
        guard status == 200 else { throw mapJoinError(status, data) }
        return try JSONDecoder().decode([JoinRequestSummaryDTO].self, from: data)
    }

    func getJoinRequest(id: String) async throws -> JoinRequestDTO {
        let (status, data) = try await request("GET", "/keys/v1/join-requests/\(id)")
        guard status == 200 else { throw mapJoinError(status, data) }
        return try JSONDecoder().decode(JoinRequestDTO.self, from: data)
    }

    /// `keyStateId` names the key state of the granted ARK; omitted when the approver knows
    /// none. A named, stale key state is refused (`KeyAPIError.keyStateChanged`), which is not
    /// `notPending`: the request stays pending.
    func approveJoinRequest(id: String, grantedArkEnvelope: Data, resolvedByDeviceKeyId: String,
                            keyStateId: String?) async throws {
        var body: [String: Any] = [
            "granted_ark_envelope": grantedArkEnvelope.base64EncodedString(),
            "resolved_by_device_key_id": resolvedByDeviceKeyId]
        if let keyStateId { body["key_state_id"] = keyStateId }
        let (status, data) = try await request("POST", "/keys/v1/join-requests/\(id)/approve", body: body)
        guard status == 200 || status == 204 else {
            if Self.isKeyStateChanged(status, data) { throw KeyAPIError.keyStateChanged }
            throw mapJoinError(status, data)
        }
    }

    func denyJoinRequest(id: String) async throws {
        let (status, data) = try await request("POST", "/keys/v1/join-requests/\(id)/deny")
        guard status == 200 || status == 204 else { throw mapJoinError(status, data) }
    }
}

// MARK: - Reset requests (docs/sync.md, "Starting over from a Mac that is not set up for sync")

extension KeyEnvelopeAPIClient {
    private static func resetPath(_ operationId: UUID) -> String {
        "/keys/v1/reset-requests/\(operationId.uuidString.lowercased())"
    }

    /// Maps a refusal of a reset-request route to `ResetRequestError` by its `code`, with the
    /// structured fields from `details`; anything else stays an HTTP error.
    static func mapResetRequestError(_ status: Int, _ data: Data) -> Error {
        let details = errorDetails(in: data)
        let date: (String) -> Date? = { key in (details[key] as? String).flatMap(parseRFC3339) }
        switch (status, errorCode(in: data)) {
        case (404, "account_not_found"): return ResetRequestError.accountNotFound
        case (404, "reset_request_not_found"): return ResetRequestError.notFound
        case (400, "device_known"): return ResetRequestError.deviceKnown
        case (400, "invalid_request"): return ResetRequestError.invalidRequest
        case (409, "devices_active"):
            return ResetRequestError.devicesActive(lastActiveAt: date("last_active_at"),
                                                   deviceName: details["device_name"] as? String)
        case (409, "reset_request_exists"): return ResetRequestError.requestExists(executeAfter: date("execute_after"))
        case (409, "reset_request_conflict"): return ResetRequestError.conflict
        case (409, "too_early"): return ResetRequestError.tooEarly(executeAfter: date("execute_after"))
        case (409, "not_pending"): return ResetRequestError.notPending(status: details["status"] as? String)
        case (403, "stale_authentication"): return ResetRequestError.staleAuthentication
        case (403, "not_requester"): return ResetRequestError.notRequester
        case (403, "not_enrolled"): return ResetRequestError.notEnrolled
        default: return KeyAPIError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
    }

    /// `PUT /keys/v1/reset-requests/{operation}`. Needs a fresh interactive sign-in (the token's
    /// `auth_time`); the same operation with the same body replays the row in any status.
    func putResetRequest(operationId: UUID, deviceKeyId: String, publicKey: Data,
                         name: String, platform: String) async throws -> ResetRequestDTO {
        let (status, data) = try await request("PUT", Self.resetPath(operationId), body: [
            "device_key_id": deviceKeyId, "requesting_public_key": publicKey.base64EncodedString(),
            "name": name, "platform": platform])
        guard status == 200 else { throw Self.mapResetRequestError(status, data) }
        return try JSONDecoder().decode(ResetRequestDTO.self, from: data)
    }

    /// `GET /keys/v1/reset-requests/{operation}`: the row with its status, `expired` computed by
    /// the server. 404 (`ResetRequestError.notFound`) when the row is gone or never existed.
    func getResetRequest(operationId: UUID) async throws -> ResetRequestDTO {
        let (status, data) = try await request("GET", Self.resetPath(operationId))
        guard status == 200 else { throw Self.mapResetRequestError(status, data) }
        return try JSONDecoder().decode(ResetRequestDTO.self, from: data)
    }

    /// `POST /keys/v1/reset-requests/{operation}/cancel`, by the requester.
    func cancelResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        let (status, data) = try await request("POST", Self.resetPath(operationId) + "/cancel",
                                               body: ["device_key_id": deviceKeyId])
        guard status == 200 else { throw Self.mapResetRequestError(status, data) }
    }

    /// `GET /keys/v1/reset-requests/pending`, by any signed-in device: the account's unexpired
    /// pending request, or nil (204) when there is none.
    func getPendingResetRequest() async throws -> PendingResetRequestDTO? {
        let (status, data) = try await request("GET", "/keys/v1/reset-requests/pending")
        switch status {
        case 200: return try JSONDecoder().decode(PendingResetRequestDTO.self, from: data)
        case 204: return nil
        default: throw Self.mapResetRequestError(status, data)
        }
    }

    /// `POST /keys/v1/reset-requests/{operation}/deny`, by an enrolled device, with its own
    /// `device_key_id`. 403 `not_enrolled`; 409 `not_pending` when it was already answered.
    func denyResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        let (status, data) = try await request("POST", Self.resetPath(operationId) + "/deny",
                                               body: ["device_key_id": deviceKeyId])
        guard status == 200 else { throw Self.mapResetRequestError(status, data) }
    }

    /// `POST /keys/v1/reset-requests/{operation}/execute`, by the requester once
    /// `execute_after` has passed. 200 means the account's sync data was deleted.
    func executeResetRequest(operationId: UUID, deviceKeyId: String) async throws {
        let (status, data) = try await request("POST", Self.resetPath(operationId) + "/execute",
                                               body: ["device_key_id": deviceKeyId])
        guard status == 200 else { throw Self.mapResetRequestError(status, data) }
    }
}

/// Minimal JSON value type used to pass `kdf_params` through untouched.
enum JSONValue: Codable {
    case object([String: JSONValue]), array([JSONValue]), string(String)
    case number(Double), bool(Bool), null
    var any: Any {
        switch self {
        case .object(let o): return o.mapValues { $0.any }
        case .array(let a): return a.map { $0.any }
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .null: return NSNull()
        }
    }
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }
}
