import CryptoKit
import Foundation

enum DeviceApprovalError: Error { case notUnlocked }

/// Why **Yes** on another Mac's request to start sync over released nothing (docs/sync.md,
/// "Answering a request to start over on a Mac that is set up for sync").
enum ResetApprovalCheckError: Error, Equatable {
    /// The account has no pending request any more, or a different one.
    case noLongerPending
    /// The request or its join row no longer names what the user was shown: a different
    /// requesting device or public key, a different join row, or a join row that is not pending.
    case mismatch
}

/// A pending device-join request, ready to present for approval.
struct PendingApproval: Identifiable, Equatable {
    let id: String
    let name: String
    let platform: String
    let verificationCode: String
    let deadline: Date
    let requestingPublicKey: Data
}

/// Approver-side orchestration: lists pending join requests and, for an already-unlocked
/// device, admits a new device by sealing the in-memory ARK to its public key.
final class DeviceApprovalService {
    private let api: KeyEnvelopeAPI
    private let keyManager: AccountKeyManager
    private let deviceKeyProvider: DeviceKeyProviding

    init(api: KeyEnvelopeAPI, keyManager: AccountKeyManager, deviceKeyProvider: DeviceKeyProviding) {
        self.api = api
        self.keyManager = keyManager
        self.deviceKeyProvider = deviceKeyProvider
    }

    func listDevices() async throws -> [AccountDeviceDTO] { try await api.listDevices() }

    func listPendingApprovals() async throws -> [PendingApproval] {
        try await api.listPendingJoinRequests().map { s in
            PendingApproval(id: s.requestId, name: s.name, platform: s.platform,
                verificationCode: PhiKeyCrypto.verificationCode(forPublicKey: s.requestingPublicKey),
                deadline: s.deadline,
                requestingPublicKey: s.requestingPublicKey)
        }
    }

    /// Grants the ARK together with the key state it belongs to, when this device knows it, so
    /// the service can refuse a grant from before an account reset (`KeyAPIError.keyStateChanged`;
    /// the request stays pending) and the joiner can name it when it registers. With no known
    /// key state the grant is unnamed, as before.
    func approve(_ approval: PendingApproval) async throws {
        guard let (ark, keyStateId) = keyManager.currentARKAndKeyState else { throw DeviceApprovalError.notUnlocked }
        let arkBytes = ark.withUnsafeBytes { Data($0) }
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: approval.requestingPublicKey)
        let envelope = try PhiKeyCrypto.sealToPublicKey(arkBytes, recipient: recipient)
        try await api.approveJoinRequest(id: approval.id, grantedArkEnvelope: envelope,
            resolvedByDeviceKeyId: try deviceKeyProvider.deviceKeyId(), keyStateId: keyStateId)
    }

    func deny(_ approval: PendingApproval) async throws {
        try await api.denyJoinRequest(id: approval.id)
    }

    // MARK: - Requests to start sync over (docs/sync.md, "Answering a request to start over on a
    // Mac that is set up for sync")

    /// `GET /keys/v1/reset-requests/pending`: the account's pending request, or nil.
    func pendingResetRequest() async throws -> PendingResetRequestDTO? {
        try await api.getPendingResetRequest()
    }

    /// The verification code the user compares before **Yes** goes through: the fingerprint of
    /// `request.requestingPublicKey`, the bytes `approveResetRequest(request)` checks and seals
    /// to. The requesting Mac shows the code of its own key (`AccountKeyManager
    /// .startOverVerificationCode`); equal codes mean the key the server named is that Mac's.
    static func verificationCode(for request: PendingResetRequestDTO) -> String {
        PhiKeyCrypto.verificationCode(forPublicKey: request.requestingPublicKey)
    }

    /// **Yes, let that Mac join**: approves the request's join row exactly as an ordinary join
    /// approval does, sealing the in-memory ARK to the requester's public key. The caller has
    /// had the user compare `verificationCode(for: request)` with the code the requesting Mac
    /// shows (`SyncResetApprovalCenter`). The server marks the reset request approved in the
    /// same transaction.
    ///
    /// Before the ARK is sealed, the key the user judged must still be the key that gets the
    /// envelope: the pending request is read again and must be the same operation, device key id,
    /// public key and join row as `request` (the one the alert or banner showed), and the join row
    /// must be pending with byte-equal `requesting_public_key`. Anything else throws
    /// `ResetApprovalCheckError` and nothing is sent.
    func approveResetRequest(_ request: PendingResetRequestDTO) async throws {
        guard keyManager.currentARK != nil else { throw DeviceApprovalError.notUnlocked }
        guard let current = try await api.getPendingResetRequest(),
              current.operationId == request.operationId else {
            throw ResetApprovalCheckError.noLongerPending
        }
        guard current.deviceKeyId == request.deviceKeyId,
              current.requestingPublicKey == request.requestingPublicKey,
              current.joinRequestId == request.joinRequestId else {
            throw ResetApprovalCheckError.mismatch
        }
        let joinRow = try await api.getJoinRequest(id: request.joinRequestId)
        guard joinRow.status == "pending", joinRow.requestingPublicKey == request.requestingPublicKey else {
            throw ResetApprovalCheckError.mismatch
        }
        try await approve(PendingApproval(id: request.joinRequestId, name: request.requestingName,
            platform: request.requestingPlatform, verificationCode: Self.verificationCode(for: request),
            deadline: request.executeAfter,
            requestingPublicKey: request.requestingPublicKey))
    }

    /// **No, it wasn't me**: `POST /keys/v1/reset-requests/{operation}/deny` with this device's
    /// key id. Local sync state is untouched.
    func declineResetRequest(_ request: PendingResetRequestDTO) async throws {
        guard let operationId = UUID(uuidString: request.operationId) else { throw ResetRequestError.invalidRequest }
        try await api.denyResetRequest(operationId: operationId, deviceKeyId: try deviceKeyProvider.deviceKeyId())
    }

    /// This device's key id, or nil when the device key cannot be read.
    func currentDeviceKeyId() -> String? { try? deviceKeyProvider.deviceKeyId() }
}
