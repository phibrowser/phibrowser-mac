// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The pure decisions and the core calls of the Spaces switch
/// (docs/phi-data-core.md, "The Spaces family").
@MainActor
final class SpacesSwitchTests: XCTestCase {
    private let mount = UUID()

    private func started(_ store: TemporaryStore) async -> DataCoreReadModel {
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await eventually { model.isLoaded(.spaces) }
        return model
    }

    private func created(_ store: TemporaryStore, _ name: String) async throws -> String {
        let made = try await store.session.execute(operation: UUID(), createSpace(name))
        guard case .spaceCreated(let space)? = made.kind else {
            XCTFail("\(made)")
            return ""
        }
        return space.id
    }

    func testTheCompleteOrderKeepsTheRequestAndAddsWhatItLacks() {
        XCTAssertEqual(DataCoreSpaceRows.completeOrder(["b", "a", "c"], strip: ["a", "b", "c"]), ["b", "a", "c"])
        // A Space that left is dropped, one that arrived keeps its place after
        // the requested ones, a repeat counts once.
        XCTAssertEqual(DataCoreSpaceRows.completeOrder(["c", "gone", "a", "c"], strip: ["a", "b", "c"]),
                       ["c", "a", "b"])
        XCTAssertEqual(DataCoreSpaceRows.completeOrder([], strip: ["a", "b"]), ["a", "b"])
        XCTAssertEqual(DataCoreSpaceRows.completeOrder(["a"], strip: []), [])
    }

    func testTheUpdatesFollowTheCurrentModelAndNothingBeforeItLoads() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        var seen: [[String]] = []
        var roles: [String] = []
        let watch = DataCoreSpaceRows.updates(models: models.eraseToAnyPublisher(), store: mount)
            .sink { update in
                seen.append(update.spaces.map(\.spaceId))
                roles.append(update.defaultSpace)
                XCTAssertTrue(update.spaces.allSatisfy { $0.storeIdentifier == self.mount })
            }
        // No model: nothing.
        XCTAssertTrue(seen.isEmpty)
        // A model that is not loaded yet delivers nothing until its first snapshot.
        let model = DataCoreReadModel(session: store.session)
        models.send(model)
        XCTAssertTrue(seen.isEmpty)
        model.start()
        await eventually { seen.last == ["default-space"] }
        XCTAssertEqual(roles.last, "default-space")
        // A published change of the strip is delivered.
        let work = try await created(store, "Work")
        await eventually { seen.last == ["default-space", work] }
        // The model's close delivers nothing more.
        let count = seen.count
        models.send(nil)
        _ = try await created(store, "Later")
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(seen.count, count)
        // A model that is current and loaded delivers its strip at once.
        let again = DataCoreReadModel(session: store.session)
        again.start()
        await eventually { again.spaces?.spaces.count == 3 }
        models.send(again)
        XCTAssertEqual(seen.last?.count, 3)
        watch.cancel()
        model.end()
        again.end()
        await store.close()
    }

    func testAReservedCreationMakesThePlannedSpaceAndNoOther() async throws {
        XCTAssertTrue(DataCoreSpaceWriter.plansSpacesBeforeContent)
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let reservation = try XCTUnwrap(DataCoreSpaceWriter.reserveCreation(session: store.session))
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        var finished: [DataCoreSpaceWriter.Created] = []
        let id = writer.create(profile: "Default", name: "R1", colorHex: "#5856D6", iconName: "emoji:1F916",
                               rootTitle: "Bookmarks", after: nil, reservation: reservation,
                               optimistic: { _ in }, finished: { finished.append($0) })
        XCTAssertEqual(id, reservation.spaceId)
        await eventually { finished == [.created(reservation.spaceId)] }
        await eventually { model.spaces?.spaces.map(\.id) == ["default-space", reservation.spaceId] }
        // A reservation whose ID another operation planned is refused before sending.
        let foreign = DataCoreSpaceReservation(operation: UUID(), spaceId: reservation.spaceId)
        var sent = false
        XCTAssertNil(writer.create(profile: "Default", name: "R2", colorHex: "#5856D6", iconName: "emoji:1F916",
                                   rootTitle: "Bookmarks", after: nil, reservation: foreign,
                                   optimistic: { _ in sent = true }))
        XCTAssertFalse(sent)
        // A reservation that is never sent leaves nothing in the core.
        _ = DataCoreSpaceWriter.reserveCreation(session: store.session)
        let strip = try await store.session.refresh(.spaces)
        XCTAssertEqual(strip.spaces.spaces.count, 2)
        model.end()
        await store.close()
    }

    func testAReorderRequestIsCompletedWithTheStripAndChangesNothingWhenEqual() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let a = try await created(store, "A")
        let b = try await created(store, "B")
        await eventually { model.spaces?.spaces.count == 3 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        // The request lacks a Space and names one that left: completed.
        let moved = try await writer.reorder(requesting: [b, "gone", a])
        guard case .changed? = moved?.kind else { return XCTFail("\(String(describing: moved))") }
        await eventually { model.spaces?.spaces.map(\.id) == [b, a, "default-space"] }
        // The order that the strip has is not sent.
        let same = try await writer.reorder(requesting: [b, a])
        XCTAssertNil(same)
        model.end()
        await store.close()
    }

    func testADeletionGoesThroughTheSpaceEffects() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let windows = FakeWindows()
        let effects = DataCoreEffects(answers: store.session, endpoint: endpoint(token: nil),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      spaces: DataCoreSpaceEffects(windows: windows))
        store.session.onEffect { effects.handle($0) }
        let model = await started(store)
        let work = try await created(store, "Work")
        let play = try await created(store, "Play")
        await eventually { model.spaces?.spaces.count == 3 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let deletions = DataCoreSpaceDeletions()
        // The windows leave: deleted, and the strip follows.
        windows.shown = [work]
        let deleted = await writer.delete(space: work, deletions: deletions)
        XCTAssertEqual(deleted, .deleted)
        XCTAssertEqual(windows.hides, [work])
        await eventually { model.spaces?.spaces.map(\.id) == ["default-space", play] }
        // The holder of the default role goes; the core hands the role on.
        let role = await writer.delete(space: "default-space", deletions: deletions)
        XCTAssertEqual(role, .deleted)
        await eventually { model.spaces?.spaces.map(\.id) == [play] }
        await eventually { DataCoreSpaceRows.defaultSpace(model.spaces) == play }
        // The last Space of a user stays.
        let last = await writer.delete(space: play, deletions: deletions)
        XCTAssertEqual(last, .kept(.lastSpace))
        XCTAssertTrue(deletions.openSpaces.isEmpty)
        // The windows of a Space do not leave: the core cannot tell, the
        // deletion stays open under its operation, and the next deletion of
        // the Space sends the same operation and ends it.
        let next = try await created(store, "Next")
        await eventually { model.spaces?.spaces.count == 2 }
        windows.shown = [next]
        windows.hide = .fails
        let open = await writer.delete(space: next, deletions: deletions)
        XCTAssertEqual(open, .unresolved)
        XCTAssertEqual(deletions.openSpaces, [next])
        windows.hide = .leaves
        let resolved = await writer.delete(space: next, deletions: deletions)
        XCTAssertEqual(resolved, .deleted)
        XCTAssertTrue(deletions.openSpaces.isEmpty)
        await eventually { model.spaces?.spaces.map(\.id) == [play] }
        effects.closeStreams()
        model.end()
        await store.close()
    }
}
