// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The app's cache of the ten values as a test holds it: a dictionary, and
/// every store that the mirror made.
@MainActor
private final class TestCache {
    var values: [Phi_Host_V1_SettingKey: DataCoreSettingValue] = [:]
    var stores: [[Phi_Host_V1_SettingKey: DataCoreSettingValue]] = []

    var cache: DataCoreSettingsCache {
        DataCoreSettingsCache(read: { [unowned self] in self.values[$0] },
                              store: { [unowned self] written in
                                  self.stores.append(written)
                                  self.values.merge(written) { _, new in new }
                              })
    }
}

/// A capture as `DataCoreSettings.capture` gives it, with values that differ
/// from the UI defaults in each kind.
private let capture: [Phi_Host_V1_EditSetting] = [
    DataCoreSettingRows.edit(.openNewTabPageOnCmdT, .boolean(false)),
    DataCoreSettingRows.edit(.alwaysShowURLPath, .boolean(true)),
    DataCoreSettingRows.edit(.alwaysShowBookmarkBar, .boolean(true)),
    DataCoreSettingRows.edit(.showBookmarkBarOnNewTabPage, .boolean(false)),
    DataCoreSettingRows.edit(.suppressCloseIncognitoSpaceWarning, .boolean(true)),
    DataCoreSettingRows.edit(.layoutMode, .text("comfortable")),
    DataCoreSettingRows.edit(.autoPictureInPictureMode, .text("parked")),
    DataCoreSettingRows.edit(.appearance, .integer(2)),
    DataCoreSettingRows.edit(.theme, .text("ocean")),
    DataCoreSettingRows.edit(.selectionTint, .boolean(false)),
    DataCoreSettingRows.edit(.newTabsAtTop, .boolean(true)),
]

private func settingValues(_ edits: [Phi_Host_V1_EditSetting]) -> [Phi_Host_V1_SettingKey: DataCoreSettingValue] {
    Dictionary(uniqueKeysWithValues: edits.map { ($0.key, DataCoreSettingRows.value($0)!) })
}

extension TemporaryStore {
    /// The first rows with the capture `preferences`.
    func writeFirstRows(preferences: [Phi_Host_V1_EditSetting]) async throws {
        let outcome = try await session.execute(operation: UUID()) {
            var native = Phi_Host_V1_NativeProfile()
            native.id = "Default"
            native.name = "Person 1"
            $0.initializeAccount.profiles = [native]
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = preferences
        }
        guard case .changed? = outcome.kind else {
            XCTFail("first rows: \(outcome)")
            return
        }
    }
}

/// The synced settings follow the mounted store (docs/phi-data-core.md, "The
/// synced settings").
@MainActor
final class SyncedSettingsTests: XCTestCase {
    private func started(_ store: TemporaryStore) async -> DataCoreReadModel {
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await eventually { model.isLoaded(.settings) }
        return model
    }

    private func registers(_ model: DataCoreReadModel) -> DataCoreSettingRegisters? {
        DataCoreSettingRows.registers(model.settings)
    }

    func testTheFirstRowsGiveTheCapturedValuesBackUnchangedForEachKey() async throws {
        XCTAssertNil(DataCoreSettingRows.registers(nil))
        let store = try await TemporaryStore()
        let early = await started(store)
        // Before the first rows: loaded, and no register.
        XCTAssertEqual(registers(early), DataCoreSettingRegisters(keys: [], values: [:]))
        early.end()
        try await store.writeFirstRows(preferences: capture)
        let model = await started(store)
        let read = try XCTUnwrap(registers(model))
        XCTAssertEqual(read.keys, Set(DataCoreSettingRows.ordinary))
        XCTAssertEqual(read.values, settingValues(capture))
        // The rows come in the core's key order, which is the list's.
        XCTAssertEqual(model.settings?.settings.map(\.key), DataCoreSettingRows.ordinary)
        model.end()
        await store.close()
    }

    func testEachValueKindMapsBothWays() {
        let cases: [(Phi_Host_V1_SettingKey, DataCoreSettingValue)] = [
            (.alwaysShowBookmarkBar, .boolean(true)), (.alwaysShowBookmarkBar, .boolean(false)),
            (.layoutMode, .text("performance")), (.appearance, .integer(1)),
        ]
        for (key, value) in cases {
            let edit = DataCoreSettingRows.edit(key, value)
            XCTAssertEqual(edit.key, key)
            XCTAssertEqual(DataCoreSettingRows.value(edit), value)
            var row = Phi_Host_V1_SettingRow()
            row.key = key
            switch edit.value {
            case .boolean(let flag)?: row.boolean = flag
            case .text(let text)?: row.text = text
            case .integer(let number)?: row.integer = number
            case nil: XCTFail("no value")
            }
            XCTAssertEqual(DataCoreSettingRows.value(row), value)
        }
        // A row without a value (one that this version does not accept) has a
        // register and no value; a row of an owner key is left out.
        var snapshot = Phi_Host_V1_SettingsSnapshot()
        var unreadable = Phi_Host_V1_SettingRow()
        unreadable.key = .layoutMode
        var owner = Phi_Host_V1_SettingRow()
        owner.key = .pinScope
        owner.text = "space"
        snapshot.settings = [unreadable, owner]
        XCTAssertEqual(DataCoreSettingRows.registers(snapshot),
                       DataCoreSettingRegisters(keys: [.layoutMode], values: [:]))
    }

    func testADeliveryWritesWhatTheCoreChangedAndASendWhatTheCacheChanged() {
        let all = Set(DataCoreSettingRows.ordinary)
        let a = DataCoreSettingRegisters(keys: all, values: [.layoutMode: .text("balanced"), .appearance: .integer(0)])
        let cache: [Phi_Host_V1_SettingKey: DataCoreSettingValue] = [.layoutMode: .text("comfortable"),
                                                                   .appearance: .integer(0)]
        // The first delivery of a mount: every key that differs from the cache.
        XCTAssertEqual(DataCoreSettingRows.changes(a, previous: nil, cache: cache, sending: []),
                       [.layoutMode: .text("balanced")])
        // Later: only a key whose core value moved; the cache's own change of
        // the layout is left (it is sent).
        var b = a
        b.values[.appearance] = .integer(2)
        XCTAssertEqual(DataCoreSettingRows.changes(b, previous: a, cache: cache, sending: []),
                       [.appearance: .integer(2)])
        XCTAssertEqual(DataCoreSettingRows.changes(a, previous: a, cache: cache, sending: []), [:])
        // A key with a write in flight is left to its answer.
        XCTAssertEqual(DataCoreSettingRows.changes(b, previous: a, cache: cache, sending: [.appearance]), [:])
        // Registers that are new within the mount (the first rows) keep the
        // cache.
        let none = DataCoreSettingRegisters(keys: [], values: [:])
        XCTAssertEqual(DataCoreSettingRows.changes(a, previous: none, cache: cache, sending: []), [:])

        // Sending: what differs from the core, or from the write in flight.
        XCTAssertEqual(DataCoreSettingRows.edits(cache: cache, core: a, sending: [:]),
                       [.layoutMode: .text("comfortable")])
        XCTAssertEqual(DataCoreSettingRows.edits(cache: cache, core: a,
                                                 sending: [.layoutMode: .text("comfortable")]), [:])
        XCTAssertEqual(DataCoreSettingRows.edits(cache: cache, core: a,
                                                 sending: [.layoutMode: .text("performance")]),
                       [.layoutMode: .text("comfortable")])
        // Nothing without a register.
        XCTAssertEqual(DataCoreSettingRows.edits(cache: cache, core: none, sending: [:]), [:])
        // A register without a value takes the cache's value.
        let unreadable = DataCoreSettingRegisters(keys: [.appearance], values: [:])
        XCTAssertEqual(DataCoreSettingRows.edits(cache: cache, core: unreadable, sending: [:]),
                       [.appearance: .integer(0)])

        var unchanged = Phi_Host_V1_Outcome()
        unchanged.unchanged = Phi_Host_V1_Empty()
        var changed = Phi_Host_V1_Outcome()
        changed.changed = Phi_Host_V1_Empty()
        XCTAssertTrue(DataCoreSettingRows.taken(changed))
        XCTAssertTrue(DataCoreSettingRows.taken(unchanged))
        XCTAssertFalse(DataCoreSettingRows.taken(nil))
    }

    func testAnEditOfEachKindRoundTripsAndAValueOutsideTheKeysSetIsNotTaken() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows(preferences: capture)
        let model = await started(store)
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let edits: [(Phi_Host_V1_SettingKey, DataCoreSettingValue)] = [
            (.alwaysShowBookmarkBar, .boolean(false)), (.layoutMode, .text("performance")),
            (.autoPictureInPictureMode, .text("off")), (.appearance, .integer(1)),
            (.theme, .text("forest")), (.selectionTint, .boolean(true)), (.newTabsAtTop, .boolean(false)),
        ]
        for (key, value) in edits {
            let outcome = try await writer.editSetting(key, value)
            guard case .changed? = outcome?.kind else { return XCTFail("\(key): \(String(describing: outcome))") }
            await eventually { self.registers(model)?.values[key] == value }
        }
        // The same value again: unchanged, which the mirror takes.
        let again = try await writer.editSetting(.layoutMode, .text("performance"))
        guard case .unchanged? = again?.kind else { return XCTFail("\(String(describing: again))") }
        // Values outside the key's set, and a value of another kind.
        for (key, value) in [(Phi_Host_V1_SettingKey.layoutMode, DataCoreSettingValue.text("sideways")),
                             (.autoPictureInPictureMode, .text("")), (.appearance, .integer(3)),
                             (.theme, .text("")), (.layoutMode, .boolean(true))] {
            let outcome = try await writer.editSetting(key, value)
            XCTAssertFalse(DataCoreSettingRows.taken(outcome), "\(key) \(value)")
            guard case .rejected(let rejection)? = outcome?.kind else { return XCTFail("\(String(describing: outcome))") }
            XCTAssertEqual(rejection.code, .invalidSetting)
        }
        XCTAssertEqual(registers(model)?.values[.layoutMode], .text("performance"))
        XCTAssertEqual(registers(model)?.values[.appearance], .integer(1))
        model.end()
        await store.close()
    }

    func testTheMirrorShowsTheMountedStoreAndSendsTheAppsChanges() async throws {
        let cache = TestCache()
        // The screen shows another store's values.
        cache.values = settingValues(capture)
        cache.values[.layoutMode] = .text("balanced")
        cache.values[.theme] = .text("default")
        let mirror = DataCoreSettingsMirror(cache: cache.cache)
        let store = try await TemporaryStore()
        try await store.writeFirstRows(preferences: capture)
        let model = await started(store)
        // Before the first delivery a change of the cache is not sent.
        mirror.follow(model)
        XCTAssertTrue(mirror.cacheChanged().isEmpty)
        // The first delivery: the cache takes the store's values, at once and
        // in one store.
        var sent = mirror.deliver(try XCTUnwrap(registers(model)), from: model)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(cache.values, settingValues(capture))
        XCTAssertEqual(cache.stores, [[.layoutMode: .text("comfortable"), .theme: .text("ocean")]])

        // The app changes two values: both are sent and taken.
        cache.values[.alwaysShowURLPath] = .boolean(false)
        cache.values[.appearance] = .integer(0)
        sent = mirror.cacheChanged()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(mirror.sending, [.alwaysShowURLPath: .boolean(false), .appearance: .integer(0)])
        // While they are in flight nothing is sent again.
        XCTAssertTrue(mirror.cacheChanged().isEmpty)
        for task in sent { await task.value }
        XCTAssertEqual(mirror.sending, [:])
        XCTAssertEqual(mirror.core?.values[.appearance], .integer(0))
        await eventually {
            self.registers(model)?.values[.appearance] == .integer(0)
                && self.registers(model)?.values[.alwaysShowURLPath] == .boolean(false)
        }
        // The delivery of the new values changes nothing in the cache.
        let storesBefore = cache.stores.count
        mirror.deliver(try XCTUnwrap(registers(model)), from: model)
        XCTAssertEqual(cache.stores.count, storesBefore)

        // A value that the core refuses is not taken: the core's value comes
        // back into the cache.
        cache.values[.layoutMode] = .text("sideways")
        for task in mirror.cacheChanged() { await task.value }
        XCTAssertEqual(cache.values[.layoutMode], .text("comfortable"))
        XCTAssertEqual(cache.stores.last, [.layoutMode: .text("comfortable")])
        XCTAssertEqual(registers(model)?.values[.layoutMode], .text("comfortable"))

        // Another store is mounted (a sign-in or a sign-out): the cache takes
        // its values at its first delivery.
        let other = try await TemporaryStore(account: "other-account")
        var otherCapture = capture
        otherCapture[5] = DataCoreSettingRows.edit(.layoutMode, .text("performance"))
        otherCapture[8] = DataCoreSettingRows.edit(.theme, .text("default"))
        try await other.writeFirstRows(preferences: otherCapture)
        let otherModel = await started(other)
        mirror.follow(otherModel)
        XCTAssertNil(mirror.core)
        // A late delivery of the old mount is ignored.
        mirror.deliver(try XCTUnwrap(registers(model)), from: model)
        XCTAssertNil(mirror.core)
        mirror.deliver(try XCTUnwrap(registers(otherModel)), from: otherModel)
        XCTAssertEqual(cache.values[.layoutMode], .text("performance"))
        XCTAssertEqual(cache.values[.theme], .text("default"))
        // The other store's first rows came from its own capture, so the
        // first store's later edits are not in it.
        XCTAssertEqual(cache.values[.appearance], .integer(2))
        XCTAssertEqual(cache.values, settingValues(otherCapture))

        // No mount: nothing is sent.
        mirror.follow(nil)
        cache.values[.selectionTint] = .boolean(true)
        XCTAssertTrue(mirror.cacheChanged().isEmpty)
        model.end()
        otherModel.end()
        await store.close()
        await other.close()
    }

    /// Only the mount that the mirror follows changes the app's values (the
    /// core plan's obligation on settings writes): the answer of a write of
    /// an earlier mount that comes after another mount is followed changes
    /// nothing, and a mount that ended delivers nothing.
    func testOnlyTheFollowedMountAppliesItsSettings() async throws {
        let cache = TestCache()
        cache.values = settingValues(capture)
        let mirror = DataCoreSettingsMirror(cache: cache.cache)
        let first = try await TemporaryStore()
        try await first.writeFirstRows(preferences: capture)
        let firstModel = await started(first)
        // The second mount stands ready, so that nothing below has to wait
        // between the first mount's writes and the change of the mount.
        let second = try await TemporaryStore(account: "other-account")
        var secondCapture = capture
        secondCapture[5] = DataCoreSettingRows.edit(.layoutMode, .text("performance"))
        try await second.writeFirstRows(preferences: secondCapture)
        let secondModel = await started(second)
        let delivered = try XCTUnwrap(registers(secondModel))

        mirror.follow(firstModel)
        mirror.deliver(try XCTUnwrap(registers(firstModel)), from: firstModel)
        // Two writes go out on the first mount: a value that the core
        // refuses, whose answer would put the first store's value back into
        // the cache, and a value that it takes, whose answer would be noted as
        // the value that the core holds.
        cache.values[.layoutMode] = .text("sideways")
        cache.values[.appearance] = .integer(0)
        let sent = mirror.cacheChanged()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(mirror.sending, [.layoutMode: .text("sideways"), .appearance: .integer(0)])
        // Before either is answered (nothing has waited since they were
        // sent), the other mount is followed and delivers.
        mirror.follow(secondModel)
        XCTAssertEqual(mirror.sending, [:])
        mirror.deliver(delivered, from: secondModel)
        XCTAssertEqual(cache.values[.layoutMode], .text("performance"))
        XCTAssertEqual(cache.values[.appearance], .integer(2))
        let stores = cache.stores.count

        // The first mount's answers arrive late and change nothing here:
        // neither the cache nor what the mirror knows of the followed store.
        for task in sent { await task.value }
        XCTAssertEqual(cache.values[.layoutMode], .text("performance"))
        XCTAssertEqual(cache.values[.appearance], .integer(2))
        XCTAssertEqual(cache.stores.count, stores)
        XCTAssertEqual(mirror.sending, [:])
        XCTAssertEqual(mirror.core, delivered)
        // The first store took its own write: the answer was real, only late.
        await eventually { self.registers(firstModel)?.values[.appearance] == .integer(0) }
        XCTAssertEqual(registers(firstModel)?.values[.appearance], .integer(0))

        // A mount that ended delivers nothing, even while it is the followed one.
        secondModel.end()
        var late = delivered
        late.values[.theme] = .text("default")
        XCTAssertTrue(mirror.deliver(late, from: secondModel).isEmpty)
        XCTAssertEqual(cache.values[.theme], .text("ocean"))
        XCTAssertEqual(cache.stores.count, stores)
        XCTAssertEqual(mirror.core, delivered)
        firstModel.end()
        await first.close()
        await second.close()
    }

    func testTheFirstRowsWithinAMountKeepTheCacheAndSendWhatChangedSince() async throws {
        let cache = TestCache()
        cache.values = settingValues(capture)
        let mirror = DataCoreSettingsMirror(cache: cache.cache)
        let store = try await TemporaryStore()
        let model = await started(store)
        mirror.follow(model)
        // The store has no rows yet: nothing is written and nothing is sent.
        XCTAssertTrue(mirror.deliver(try XCTUnwrap(registers(model)), from: model).isEmpty)
        XCTAssertTrue(cache.stores.isEmpty)
        // The capture is taken; the app changes a value before the rows come.
        try await store.writeFirstRows(preferences: capture)
        cache.values[.alwaysShowBookmarkBar] = .boolean(false)
        await eventually { self.registers(model)?.keys.count == 11 }
        let sent = mirror.deliver(try XCTUnwrap(registers(model)), from: model)
        // The cache keeps the app's value and sends it.
        XCTAssertTrue(cache.stores.isEmpty)
        XCTAssertEqual(sent.count, 1)
        for task in sent { await task.value }
        await eventually { self.registers(model)?.values[.alwaysShowBookmarkBar] == .boolean(false) }
        model.end()
        await store.close()
    }

    func testTheUpdatesFollowTheCurrentModelsSettings() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows(preferences: capture)
        let model = await started(store)
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        var received: [DataCoreSettingRegisters] = []
        let subscription = DataCoreSettingRows.updates(models: models.eraseToAnyPublisher())
            .sink { delivered, registers in
                XCTAssertTrue(delivered === model)
                received.append(registers)
            }
        XCTAssertTrue(received.isEmpty)
        models.send(model)
        XCTAssertEqual(received.map(\.values), [settingValues(capture)])
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        _ = try await writer.editSetting(.theme, .text("forest"))
        await eventually { received.count == 2 }
        XCTAssertEqual(received.last?.values[.theme], .text("forest"))
        models.send(nil)
        subscription.cancel()
        model.end()
        await store.close()
    }
}
