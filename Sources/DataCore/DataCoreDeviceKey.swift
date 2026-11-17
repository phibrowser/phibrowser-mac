// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import CryptoKit
import Foundation
import PhiDataCore

/// The device private key of the account that the session is mounted for.
protocol DataCoreDeviceKeySource: Sendable {
    /// The key, or nil when there is none. With `create` a missing key is
    /// created and kept first, as `readDeviceKey` and `createDeviceKey` of
    /// the core ask.
    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey?
}

/// The `readDeviceKey` and `createDeviceKey` effects. The key goes to the
/// core only through the session's secret call, from a buffer that is wiped
/// right after it; it is never logged, written or turned into text.
enum DataCoreDeviceKey {
    /// The size of the key that the secret call takes.
    static let keySize = 32

    /// Answers the effect. A source that has no key, or that fails, answers
    /// `deviceKeyMissing`.
    static func answer(_ effect: Phi_Host_V1_Effect, source: DataCoreDeviceKeySource,
                       answers: DataCoreEffectAnswers) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: keySize, alignment: 1)
        defer { buffer.deallocate() }
        answer(effect, source: source, answers: answers, buffer: buffer)
    }

    /// As `answer(_:source:answers:)`, with the buffer that the key passes
    /// through. The buffer holds zeros again when this returns.
    static func answer(_ effect: Phi_Host_V1_Effect, source: DataCoreDeviceKeySource,
                       answers: DataCoreEffectAnswers, buffer: UnsafeMutableRawBufferPointer) {
        defer { buffer.initializeMemory(as: UInt8.self, repeating: 0) }
        let create: Bool
        switch effect.kind {
        case .readDeviceKey?:
            create = false
        case .createDeviceKey?:
            create = true
        default:
            return
        }
        guard buffer.count == keySize,
              let key = try? source.deviceKey(create: create)
        else {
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
            try? answers.completeEffect(effect.deviceKeyMissing())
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
#endif
