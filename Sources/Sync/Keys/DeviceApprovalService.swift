import CryptoKit
import Foundation

enum DeviceApprovalError: Error { case notUnlocked }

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
                deadline: s.createdAt.addingTimeInterval(15 * 60),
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
}
