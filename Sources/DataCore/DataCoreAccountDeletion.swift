// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The app's durable record that it removes an account's data root
/// (docs/phi-data-core.md, "The account deletion through the core"). The core
/// asks for the removal once (`removeAccountData`, ABI 1.50) after it sealed
/// the store and the account's device-key items are proved absent; the app
/// writes this marker before it answers, and removes the directory when the
/// mount is closed. The marker stands beside the account's directory, not in
/// it, so that a removal that was interrupted is finished before the account
/// is mounted again. It holds the effect's reference and no key. Any thread.
struct DataCoreAccountRemovalMarker: Sendable {
    static let suffix = ".core-removal.json"

    let accountDirectory: URL

    /// `users/<ID>.core-removal.json` beside `users/<ID>`.
    var fileURL: URL {
        accountDirectory.deletingLastPathComponent()
            .appendingPathComponent(accountDirectory.lastPathComponent + Self.suffix, isDirectory: false)
    }

    var isRecorded: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    func record(reference: String) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(["reference": reference]).write(to: fileURL, options: .atomic)
    }

    /// Removes the account's directory when the marker is recorded, and then
    /// the marker: the directory first, so that an interruption between the
    /// two leaves the marker and the next call finishes. Answers whether a
    /// removal was recorded. It removes nothing but that one directory.
    @discardableResult
    func finishRemoval() throws -> Bool {
        guard isRecorded else { return false }
        let files = FileManager.default
        if files.fileExists(atPath: accountDirectory.path) {
            try files.removeItem(at: accountDirectory)
        }
        try files.removeItem(at: fileURL)
        return true
    }
}

/// The two effects of the account deletion (ABI 1.50): `deviceKeyRemoval`
/// (a lookup or a removal of the account's device-key items, answered with
/// what is absent afterwards) and `removeAccountData` (the app records
/// durably that it removes the account's data root, and removes it after the
/// work answered `deleted` and the mount is closed). No key is read into
/// memory, and no key or reference reaches a note.
final class DataCoreAccountDeletionEffects: @unchecked Sendable {
    private let keys: DataCoreDeviceKeyStore
    private let marker: DataCoreAccountRemovalMarker
    private let note: @Sendable (String) -> Void

    init(keys: DataCoreDeviceKeyStore, marker: DataCoreAccountRemovalMarker,
         note: @escaping @Sendable (String) -> Void = { _ in }) {
        self.keys = keys
        self.marker = marker
        self.note = note
    }

    static func handles(_ effect: Phi_Host_V1_Effect) -> Bool {
        switch effect.kind {
        case .deviceKeyRemoval?, .removeAccountData?: true
        default: false
        }
    }

    func answer(_ effect: Phi_Host_V1_Effect) -> Phi_Host_V1_EffectCompletion {
        switch effect.kind {
        case .deviceKeyRemoval(let ask)?: return keyRemoval(effect, ask)
        case .removeAccountData(let ask)?: return dataRemoval(effect, ask)
        default: return effect.declined()
        }
    }

    private func keyRemoval(_ effect: Phi_Host_V1_Effect,
                            _ ask: Phi_Host_V1_DeviceKeyRemoval) -> Phi_Host_V1_EffectCompletion {
        do {
            switch ask.step {
            case .lookup:
                break
            case .remove:
                try keys.removeAccountItems(references: ask.rotationReferences)
            case .unspecified, .UNRECOGNIZED(_):
                return effect.deviceKeyRemovalUnavailable()
            }
            let state = try keys.accountItems(references: ask.rotationReferences)
            note("[DataCoreAccountDeletion] device key \(ask.step == .remove ? "removed" : "looked up"): "
                 + "account item absent \(state.accountItemAbsent), "
                 + "\(state.absentReferences.count) of \(ask.rotationReferences.count) candidates absent")
            return effect.deviceKeyRemovalState(accountItemAbsent: state.accountItemAbsent,
                                                absentReferences: state.absentReferences)
        } catch {
            note("[DataCoreAccountDeletion] device key storage unavailable: \(type(of: error))")
            return effect.deviceKeyRemovalUnavailable()
        }
    }

    private func dataRemoval(_ effect: Phi_Host_V1_Effect,
                             _ ask: Phi_Host_V1_RemoveAccountData) -> Phi_Host_V1_EffectCompletion {
        // Only the version-1 allowlist, and only the data root: the app maps
        // it to the account's directory and knows no other item.
        guard let items = try? effect.requestedAccountData(), !items.isEmpty,
              items.allSatisfy({ $0 == .dataRoot }) else {
            note("[DataCoreAccountDeletion] data removal not taken: an item outside the allowlist")
            return effect.accountDataRemovalUnavailable()
        }
        do {
            try marker.record(reference: ask.reference)
        } catch {
            note("[DataCoreAccountDeletion] data removal not recorded: \(type(of: error))")
            return effect.accountDataRemovalUnavailable()
        }
        note("[DataCoreAccountDeletion] data removal recorded")
        return effect.accountDataRemovalAccepted()
    }
}
