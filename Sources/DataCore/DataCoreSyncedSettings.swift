// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// One value of a synced setting, as the core's `SettingRow` and
/// `EditSetting` carry it.
enum DataCoreSettingValue: Equatable, Sendable {
    case boolean(Bool)
    case text(String)
    case integer(Int64)
}

/// The synced settings of one store as the core keeps them
/// (docs/phi-data-core.md, "The synced settings").
struct DataCoreSettingRegisters: Equatable, Sendable {
    /// The keys that the store has a register for: the ten after the first
    /// rows, none before.
    var keys: Set<Phi_Host_V1_SettingKey>
    /// The value of each register that this version accepts. A register
    /// whose value it does not accept has none; the app keeps what it shows.
    var values: [Phi_Host_V1_SettingKey: DataCoreSettingValue]
}

/// The settings family of the read model as the app's values, and the
/// decisions of the mirror (`DataCoreSettingsMirror`).
enum DataCoreSettingRows {
    typealias Key = Phi_Host_V1_SettingKey

    /// The eleven ordinary keys in the core's key order (`newTabsAtTop` since
    /// ABI 1.41). The Pin scope and the
    /// default-Space role are not among them: the Pins and the Spaces carry
    /// those.
    static let ordinary: [Key] = [
        .openNewTabPageOnCmdT, .alwaysShowURLPath, .alwaysShowBookmarkBar,
        .showBookmarkBarOnNewTabPage, .suppressCloseIncognitoSpaceWarning, .layoutMode,
        .autoPictureInPictureMode, .appearance, .theme, .selectionTint, .newTabsAtTop,
    ]

    static func value(_ row: Phi_Host_V1_SettingRow) -> DataCoreSettingValue? {
        switch row.value {
        case .boolean(let flag)?: return .boolean(flag)
        case .text(let text)?: return .text(text)
        case .integer(let number)?: return .integer(number)
        case nil: return nil
        }
    }

    static func value(_ edit: Phi_Host_V1_EditSetting) -> DataCoreSettingValue? {
        switch edit.value {
        case .boolean(let flag)?: return .boolean(flag)
        case .text(let text)?: return .text(text)
        case .integer(let number)?: return .integer(number)
        case nil: return nil
        }
    }

    static func edit(_ key: Key, _ value: DataCoreSettingValue) -> Phi_Host_V1_EditSetting {
        var edit = Phi_Host_V1_EditSetting()
        edit.key = key
        switch value {
        case .boolean(let flag): edit.boolean = flag
        case .text(let text): edit.text = text
        case .integer(let number): edit.integer = number
        }
        return edit
    }

    /// The registers of a snapshot, nil while the family is not loaded. A row
    /// of a key that is not one of the ten is left out.
    static func registers(_ snapshot: Phi_Host_V1_SettingsSnapshot?) -> DataCoreSettingRegisters? {
        guard let snapshot else { return nil }
        var registers = DataCoreSettingRegisters(keys: [], values: [:])
        for row in snapshot.settings where ordinary.contains(row.key) {
            registers.keys.insert(row.key)
            if let value = value(row) { registers.values[row.key] = value }
        }
        return registers
    }

    /// What a delivery writes into the cache: the core's value of each key
    /// that differs from the cache, at the first delivery of a mount for
    /// every key, later only for a key whose core value moved. A key with a
    /// write in flight is left to its answer. A key whose register is new
    /// within the mount (the first rows, captured from this cache) is left
    /// as the cache holds it; the mirror sends it when it differs.
    static func changes(_ next: DataCoreSettingRegisters, previous: DataCoreSettingRegisters?,
                        cache: [Key: DataCoreSettingValue], sending: Set<Key>) -> [Key: DataCoreSettingValue] {
        var writes: [Key: DataCoreSettingValue] = [:]
        for (key, value) in next.values where !sending.contains(key) {
            if let previous {
                guard previous.keys.contains(key), previous.values[key] != value else { continue }
            }
            if cache[key] != value { writes[key] = value }
        }
        return writes
    }

    /// What the app sends: each value of the cache that differs from what
    /// the core holds, or from the write in flight for its key. Nothing for
    /// a key without a register (before the first rows the core refuses an
    /// edit; the first rows take the cache's value).
    static func edits(cache: [Key: DataCoreSettingValue], core: DataCoreSettingRegisters,
                      sending: [Key: DataCoreSettingValue]) -> [Key: DataCoreSettingValue] {
        var edits: [Key: DataCoreSettingValue] = [:]
        for key in ordinary where core.keys.contains(key) {
            guard let current = cache[key] else { continue }
            if current != (sending[key] ?? core.values[key]) { edits[key] = current }
        }
        return edits
    }

    /// Whether the core holds the sent value after the answer: `changed`, or
    /// `unchanged` (it held exactly that value already). A rejection, a write
    /// that was not sent and a failure are not taken.
    static func taken(_ outcome: Phi_Host_V1_Outcome?) -> Bool {
        switch outcome?.kind {
        case .changed?, .unchanged?: return true
        default: return false
        }
    }

    /// Every loaded settings snapshot of the mount's current read model, with
    /// the model, from the one it holds when it becomes current; nothing
    /// without a model or before its first snapshot.
    static func updates(models: AnyPublisher<DataCoreReadModel?, Never>)
        -> AnyPublisher<(DataCoreReadModel, DataCoreSettingRegisters), Never> {
        models
            .map { model -> AnyPublisher<(DataCoreReadModel, DataCoreSettingRegisters), Never> in
                guard let model else { return Empty().eraseToAnyPublisher() }
                let published = MainActor.assumeIsolated { model.published }
                return published
                    .filter { $0 == .settings }
                    .map { _ in () }
                    .prepend(())
                    .compactMap { [weak model] _ -> (DataCoreReadModel, DataCoreSettingRegisters)? in
                        guard let model else { return nil }
                        return MainActor.assumeIsolated {
                            registers(model.settings).map { (model, $0) }
                        }
                    }
                    .eraseToAnyPublisher()
            }
            .switchToLatest()
            .eraseToAnyPublisher()
    }
}

extension DataCoreSpaceWriter {
    /// Edits one synced setting through the write path.
    func editSetting(_ key: Phi_Host_V1_SettingKey, _ value: DataCoreSettingValue) async throws
        -> Phi_Host_V1_Outcome? {
        let edit = DataCoreSettingRows.edit(key, value)
        return try await model.write(decide: { { $0.editSetting = edit } })
    }
}

/// The app's places of the ten values: on the app the `UserDefaults` keys
/// that its readers read (`DataCoreSettings.cache`). `store` writes the
/// values and tells the app as a change of the setting is told.
struct DataCoreSettingsCache {
    let read: @MainActor (Phi_Host_V1_SettingKey) -> DataCoreSettingValue?
    let store: @MainActor ([Phi_Host_V1_SettingKey: DataCoreSettingValue]) -> Void
}

/// The synced settings follow the mounted store (owner's decision of
/// 2026-11-18, docs/phi-data-core.md, "The synced settings"). The store's
/// registers are the source; the cache shows them. A delivery writes the
/// core's values into the cache; a change of the cache by the app is sent
/// as `EditSetting` and shows at once, and a write that is not taken puts
/// the core's value back. One per app, on the main actor.
@MainActor
final class DataCoreSettingsMirror {
    typealias Key = Phi_Host_V1_SettingKey

    let cache: DataCoreSettingsCache
    /// The read model of the mount that the mirror follows.
    private(set) var model: DataCoreReadModel?
    /// The core's registers as the mount last delivered them, with the
    /// values that it took since; nil before the mount's first delivery.
    private(set) var core: DataCoreSettingRegisters?
    /// The value of each write in flight.
    private(set) var sending: [Key: DataCoreSettingValue] = [:]
    /// The app's observer of the cache, kept with the mirror.
    var observation: NSObjectProtocol?

    init(cache: DataCoreSettingsCache) {
        self.cache = cache
    }

    private func cached() -> [Key: DataCoreSettingValue] {
        var values: [Key: DataCoreSettingValue] = [:]
        for key in DataCoreSettingRows.ordinary {
            values[key] = cache.read(key)
        }
        return values
    }

    /// Follows the mount of `model`, nil without one. Another mount forgets
    /// what the previous one delivered and the answers that it still owes.
    func follow(_ model: DataCoreReadModel?) {
        guard model !== self.model else { return }
        self.model = model
        core = nil
        sending = [:]
    }

    /// A delivery of the followed mount: the cache takes the core's values
    /// (`DataCoreSettingRows.changes`), and what still differs is sent.
    @discardableResult
    func deliver(_ registers: DataCoreSettingRegisters, from model: DataCoreReadModel) -> [Task<Void, Never>] {
        guard model === self.model, !model.isEnded else { return [] }
        let writes = DataCoreSettingRows.changes(registers, previous: core, cache: cached(),
                                                 sending: Set(sending.keys))
        core = registers
        if !writes.isEmpty { cache.store(writes) }
        return send()
    }

    /// The app changed its cache: each value that differs from the core's is
    /// sent. Before the mount's first delivery nothing is sent; the first
    /// delivery replaces such a value.
    @discardableResult
    func cacheChanged() -> [Task<Void, Never>] {
        send()
    }

    private func send() -> [Task<Void, Never>] {
        guard let model, !model.isEnded, let core else { return [] }
        let edits = DataCoreSettingRows.edits(cache: cached(), core: core, sending: sending)
        var tasks: [Task<Void, Never>] = []
        for key in DataCoreSettingRows.ordinary {
            guard let value = edits[key] else { continue }
            sending[key] = value
            let writer = DataCoreSpaceWriter(model: model, session: model.session)
            tasks.append(Task { @MainActor [weak self] in
                let outcome = try? await writer.editSetting(key, value)
                self?.answered(key, value, outcome, from: model)
            })
        }
        return tasks
    }

    private func answered(_ key: Key, _ value: DataCoreSettingValue, _ outcome: Phi_Host_V1_Outcome?,
                          from model: DataCoreReadModel) {
        guard model === self.model, !model.isEnded else { return }
        // An answer of an older write of the key: the latest decides.
        guard sending[key] == value else { return }
        sending[key] = nil
        if DataCoreSettingRows.taken(outcome) {
            core?.values[key] = value
        } else if let held = core?.values[key], cache.read(key) != held {
            cache.store([key: held])
        }
    }
}
