// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import PhiDataCore

/// The device private key of the account that the session is mounted for.
protocol DataCoreDeviceKeySource: Sendable {
    /// The key, or nil when the store was read and holds none. With `create`
    /// a missing key is created and kept first, as `readDeviceKey` and
    /// `createDeviceKey` of the core ask. It throws when the store cannot be
    /// read (or written) now, or holds something that is not a key: then
    /// whether a key exists is not known.
    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey?
}

/// The device that this Mac's key of an account stands for at the key service.
enum DataCoreOwnDevice: Equatable, Sendable {
    /// This Mac has no key of the account.
    case missing
    /// Whether it has one cannot be told now (a locked Keychain): never
    /// treated as no key.
    case unreadable
    /// The device's ID (`DataCoreDeviceKey.id(of:)`), which is no secret.
    case known(String)

    init(_ source: DataCoreDeviceKeySource) {
        do {
            self = try source.deviceKey(create: false).map { .known(DataCoreDeviceKey.id(of: $0.publicKey)) } ?? .missing
        } catch {
            self = .unreadable
        }
    }
}

/// The `readDeviceKey` and `createDeviceKey` effects. The key goes to the
/// core only through the session's secret call, from a buffer that is wiped
/// right after it; it is never logged, written or turned into text.
enum DataCoreDeviceKey {
    /// The size of the key that the secret call takes.
    static let keySize = 32

    /// The device's ID at the key service, from its public key: the first 16
    /// bytes of the SHA-256 in base64url without padding, as the core derives
    /// it.
    static func id(of publicKey: Curve25519.KeyAgreement.PublicKey) -> String {
        Data(SHA256.hash(data: publicKey.rawRepresentation).prefix(16)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Answers the effect. `deviceKeyMissing` only when the source read its
    /// store and found no key (nil); `deviceKeyUnavailable` (core ABI 1.67)
    /// whenever it could not tell, because it threw (a locked Keychain, an
    /// interaction that is not allowed, a denied access, any other Keychain
    /// status, an item that is not a key) or the key could not be handed
    /// over. The core takes "missing" as proof that the key is gone: the key
    /// check of a removal of this Mac or a reset then makes a new key active.
    /// `answeredUnavailable` runs right before an unavailable answer is
    /// completed, so that whoever waits for the work that asked sees it first.
    static func answer(_ effect: Phi_Host_V1_Effect, source: DataCoreDeviceKeySource,
                       answers: DataCoreEffectAnswers, answeredUnavailable: () -> Void = {}) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: keySize, alignment: 1)
        defer { buffer.deallocate() }
        answer(effect, source: source, answers: answers, buffer: buffer, answeredUnavailable: answeredUnavailable)
    }

    /// As `answer(_:source:answers:)`, with the buffer that the key passes
    /// through. The buffer holds zeros again when this returns.
    static func answer(_ effect: Phi_Host_V1_Effect, source: DataCoreDeviceKeySource,
                       answers: DataCoreEffectAnswers, buffer: UnsafeMutableRawBufferPointer,
                       answeredUnavailable: () -> Void = {}) {
        defer { buffer.initializeMemory(as: UInt8.self, repeating: 0) }
        func unavailable() {
            answeredUnavailable()
            try? answers.completeEffect(effect.deviceKeyUnavailable())
        }
        let create: Bool
        switch effect.kind {
        case .readDeviceKey?:
            create = false
        case .createDeviceKey?:
            create = true
        default:
            return
        }
        guard buffer.count == keySize else {
            unavailable()
            return
        }
        let read: Curve25519.KeyAgreement.PrivateKey?
        do {
            read = try source.deviceKey(create: create)
        } catch {
            unavailable()
            return
        }
        guard let key = read else {
            try? answers.completeEffect(effect.deviceKeyMissing())
            return
        }
        // `rawRepresentation` can share the key's own storage, which is
        // CryptoKit's: it is read here and never changed.
        let copied = key.rawRepresentation.withUnsafeBytes { raw -> Bool in
            guard raw.count == keySize else { return false }
            buffer.copyMemory(from: raw)
            return true
        }
        guard copied else {
            unavailable()
            return
        }
        do {
            try answers.completeEffect(effect, deviceKey: UnsafeRawBufferPointer(buffer))
        } catch {
            // The effect was answered before or the mount closed: nothing
            // waits for the key.
        }
    }
}
