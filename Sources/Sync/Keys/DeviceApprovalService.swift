import CryptoKit
import Foundation

enum DeviceApprovalError: Error { case notUnlocked }

/// Why **Yes** on another Mac's request to start sync over released nothing (docs/sync.md,
/// "Answering a request to start over on a Mac that is set up for sync").
enum ResetApprovalCheckError: Error, Equatable {
    /// The account has no pending request any more, or a different one.
    case noLongerPending
    /// The request or its join row no longer names what the user was shown: a different
    /// requesting device or public key, a different join row, or a join row in a status this
    /// client does not know.
    case mismatch
    /// The request's join row has expired on the server (it lives until the request's date)
    /// while the request is still pending: this request can no longer be approved, whatever the
    /// local clock says; only the decline remains (second review, finding C).
    case joinRowExpired
    /// An ordinary approval was asked for a join row that belongs to this pending request to
    /// start sync over: it must take the request's own path (the code step and the re-checks,
    /// `SyncResetApprovalCenter.approveJoin`), never the ordinary one.
    case startOverRequest(PendingResetRequestDTO)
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
    /// `KeyEnvelopeAPIClient.resetRequestsAvailable`: where the sync server has reset requests,
    /// an ordinary approval first checks that its join row is not a start-over request's.
    private let resetRequestsAvailable: Bool

    init(api: KeyEnvelopeAPI, keyManager: AccountKeyManager, deviceKeyProvider: DeviceKeyProviding,
         resetRequestsAvailable: Bool = KeyEnvelopeAPIClient.resetRequestsAvailable) {
        self.api = api
        self.keyManager = keyManager
        self.deviceKeyProvider = deviceKeyProvider
        self.resetRequestsAvailable = resetRequestsAvailable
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

    /// The ordinary approval of a pending join row (Settings → Sync's waiting list). Where the
    /// sync server has reset requests, the row is classified first with a fresh
    /// `GET /keys/v1/reset-requests/pending`, never a cached answer: the join list carries nothing
    /// that marks a start-over request's row, and the Settings pane may show the row before its
    /// own read of the request has settled (or after it failed). A row that is the pending
    /// request's join row throws `ResetApprovalCheckError.startOverRequest` (the caller takes the
    /// request's path with the code step); a failed read throws and approves nothing (fail
    /// closed: the row stays and the user can try again). Every other row is approved as before.
    func approve(_ approval: PendingApproval) async throws {
        guard keyManager.currentARK != nil else { throw DeviceApprovalError.notUnlocked }
        if resetRequestsAvailable, let request = try await api.getPendingResetRequest(),
           request.joinRequestId == approval.id {
            throw ResetApprovalCheckError.startOverRequest(request)
        }
        try await seal(approval)
    }

    /// Grants the ARK together with the key state it belongs to, when this device knows it, so
    /// the service can refuse a grant from before an account reset (`KeyAPIError.keyStateChanged`;
    /// the request stays pending) and the joiner can name it when it registers. With no known
    /// key state the grant is unnamed, as before.
    private func seal(_ approval: PendingApproval) async throws {
        guard let (ark, keyStateId) = keyManager.currentARKAndKeyState else { throw DeviceApprovalError.notUnlocked }
        let arkBytes = ark.withUnsafeBytes { Data($0) }
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: approval.requestingPublicKey)
        let envelope = try PhiKeyCrypto.sealToPublicKey(arkBytes, recipient: recipient)
        try await api.approveJoinRequest(id: approval.id, grantedArkEnvelope: envelope,
            resolvedByDeviceKeyId: try deviceKeyProvider.deviceKeyId(), keyStateId: keyStateId)
    }

    /// The ordinary denial of a pending join row, classified like `approve`: where the sync server
    /// has reset requests, a fresh `GET /keys/v1/reset-requests/pending` first. The join deny
    /// route would also end a start-over request linked to the row, but with no resolver (not
    /// account activity) and without this Mac's compromise warning, so the request's own join
    /// row throws `ResetApprovalCheckError.startOverRequest` and the caller takes the request's
    /// decline (`SyncResetApprovalCenter.denyJoin`). A failed read throws and denies nothing.
    func deny(_ approval: PendingApproval) async throws {
        if resetRequestsAvailable, let request = try await api.getPendingResetRequest(),
           request.joinRequestId == approval.id {
            throw ResetApprovalCheckError.startOverRequest(request)
        }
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
    /// must have a byte-equal `requesting_public_key` and be pending: `expired` throws
    /// `.joinRowExpired`, `approved` or `denied` `.noLongerPending`, anything else `.mismatch`.
    /// Nothing is sent then.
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
        guard joinRow.requestingPublicKey == request.requestingPublicKey else {
            throw ResetApprovalCheckError.mismatch
        }
        switch joinRow.status {
        case "pending": break
        // The server computes `expired` on read once the row passes its date.
        case "expired": throw ResetApprovalCheckError.joinRowExpired
        // Answered meanwhile (here or on another Mac, or withdrawn: a cancelled operation's row
        // reads `denied`): no longer pending.
        case "approved", "denied": throw ResetApprovalCheckError.noLongerPending
        default: throw ResetApprovalCheckError.mismatch
        }
        try await seal(PendingApproval(id: request.joinRequestId, name: request.requestingName,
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
