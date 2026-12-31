// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

private final class PinNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

private func pinConfiguration(notes: PinNotes = PinNotes(), scopeWait: Duration = .seconds(2),
                              remapWait: Duration = .seconds(2)) -> DataCorePinStore.Configuration {
    DataCorePinStore.Configuration(owners: DataCorePinOwners(defaultSpace: "default-space"),
                                   bookmarkOwners: DataCoreBookmarkOwners(defaultSpace: "default-space"),
                                   canonicalURL: { $0.isEmpty ? nil : $0.lowercased() },
                                   note: { notes.add($0) }, scopeWait: scopeWait, remapWait: remapWait)
}

/// A real session with its first rows, a started read model and the adapter.
@MainActor
private final class PinHarness {
    let store: TemporaryStore
    let model: DataCoreReadModel
    let adapter: DataCorePinStore
    let notes = PinNotes()
    let place = PinPlace(profileId: "Default", spaceId: "default-space")

    init(start: Bool = true, scopeWait: Duration = .seconds(2), remapWait: Duration = .seconds(2)) async throws {
        store = try await TemporaryStore()
        try await store.writeFirstRows()
        model = DataCoreReadModel(session: store.session)
        adapter = DataCorePinStore(models: Just<DataCoreReadModel?>(model).eraseToAnyPublisher(),
                                   configuration: pinConfiguration(notes: notes, scopeWait: scopeWait,
                                                                   remapWait: remapWait))
        if start {
            model.start()
            await eventually { adapter.isLoaded }
        }
    }

    var list: PinList { adapter.pins(at: place) }

    func titles(at place: PinPlace? = nil) -> [String] { adapter.pins(at: place ?? self.place).rows.map(\.title) }

    @discardableResult
    func create(_ titles: [String], at place: PinPlace? = nil, layout: String? = nil,
                position: PinPosition = .index(nil)) async -> [String] {
        let unit = PinUnitContent(titles.map { PinContent(url: "https://\($0.lowercased()).example/", title: $0) },
                                  layout: layout)
        let answer = await adapter.perform(.create(unit, at: place ?? self.place, position: position))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        return answer.ids
    }

    func space(_ name: String) async throws -> PinPlace {
        let created = try await store.session.execute(operation: UUID(), createSpace(name))
        guard case .spaceCreated(let space)? = created.kind else {
            XCTFail("\(created)")
            return place
        }
        await eventually { model.spaces?.spaces.contains { $0.id == space.id } == true }
        return PinPlace(profileId: "Default", spaceId: space.id)
    }

    /// Requests a scope and waits until the core's follower applied it.
    func scope(_ scope: PinnedTabScope) async {
        let answer = await adapter.perform(.changeScope(to: scope))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        await eventually { adapter.scopeState() == PinScopeState(scope: scope, pending: nil) }
    }

    func close() async {
        model.end()
        await store.close()
    }
}

@MainActor
final class PinAdapterTests: XCTestCase {
    func testNothingIsDeliveredBeforeTheFamilyIsLoaded() async throws {
        let harness = try await PinHarness(start: false)
        var deliveries: [PinDelivery] = []
        let subscription = harness.adapter.pinUpdates(at: harness.place).sink { deliveries.append($0) }
        XCTAssertNil(harness.adapter.scopeState())
        XCTAssertEqual(harness.list, .empty(harness.place))
        // A creation needs the loaded family (its scope generation): refused.
        let early = harness.adapter.submit(.create(PinUnitContent([PinContent(url: "https://a.example/", title: "A")]),
                                                   at: harness.place, position: .index(nil)))
        XCTAssertEqual(early.settledAnswer?.outcome, .refused(.storeUnavailable))
        harness.model.start()
        await eventually { deliveries.count == 1 }
        XCTAssertEqual(deliveries.first?.list.rows, [])
        XCTAssertNotNil(harness.adapter.scopeState())
        subscription.cancel()
        await harness.close()
    }

    func testUnitsOfOneToFourAreCreatedUnderPlannedIdsAndShownAtTheAnswer() async throws {
        let harness = try await PinHarness()
        let solo = harness.adapter.submit(.create(PinUnitContent([PinContent(url: "https://solo.example/", title: "Solo")]),
                                                  at: harness.place, position: .index(nil)))
        let pair = harness.adapter.submit(.create(PinUnitContent([PinContent(url: "https://l.example/", title: "L"),
                                                                  PinContent(url: "https://r.example/", title: "R")],
                                                                 layout: "horizontal"),
                                                  at: harness.place, position: .index(nil)))
        let four = harness.adapter.submit(.create(PinUnitContent((1...4).map {
            PinContent(url: "https://q\($0).example/", title: "Q\($0)") }, layout: "grid"),
                                                  at: harness.place, position: .after(nil)))
        // The IDs are bound before any answer.
        XCTAssertEqual(solo.ids.count, 1)
        XCTAssertEqual(pair.ids.count, 2)
        XCTAssertEqual(four.ids.count, 4)
        XCTAssertNil(four.settledAnswer)
        for ticket in [solo, pair, four] {
            let answer = await ticket.answer()
            XCTAssertTrue(answer.isTaken, "\(answer)")
            // Answered once the list shows it.
            XCTAssertTrue(ticket.ids.allSatisfy { harness.list.contains($0) })
        }
        XCTAssertEqual(harness.list.rows.map(\.title), ["Q1", "Q2", "Q3", "Q4", "Solo", "L", "R"])
        let l = try XCTUnwrap(harness.list.record(pair.ids[0]))
        XCTAssertEqual(l.splitPartnerId, pair.ids[1])
        XCTAssertEqual(l.layout, "horizontal")
        XCTAssertEqual(harness.list.record(four.ids[2])?.splitPaneIds, four.ids)
        XCTAssertNotNil(harness.list.record(solo.ids[0])?.createdDate)
        XCTAssertEqual(harness.list.units().map(\.count), [4, 1, 2])
        await harness.close()
    }

    func testEditsMovesDeletionsAndPanes() async throws {
        let harness = try await PinHarness()
        let a = await harness.create(["A"])
        let b = await harness.create(["B"])
        let four = await harness.create(["W", "X", "Y", "Z"])
        let edited = await harness.adapter.perform(.edit(id: a[0], at: harness.place,
                                                         PinEdit(url: "https://a2.example/", title: "A2")))
        XCTAssertTrue(edited.isTaken, "\(edited)")
        XCTAssertEqual(harness.list.record(a[0])?.url, "https://a2.example/")
        XCTAssertEqual(harness.list.record(a[0])?.title, "A2")
        let moved = await harness.adapter.perform(.move(ids: [b[0]], at: harness.place, position: .after(nil)))
        XCTAssertTrue(moved.isTaken, "\(moved)")
        XCTAssertEqual(harness.titles().first, "B")
        // One pane of four: three stay one split in pane order.
        let pane = await harness.adapter.perform(.deletePanes(ids: [four[1]], at: harness.place))
        XCTAssertTrue(pane.isTaken)
        XCTAssertEqual(pane.affected, [four[1]])
        XCTAssertEqual(harness.list.record(four[0])?.splitPaneIds, [four[0], four[2], four[3]])
        // The whole unit of a member.
        let unit = await harness.adapter.perform(.delete(ids: [four[2]], at: harness.place))
        XCTAssertTrue(unit.isTaken)
        XCTAssertEqual(unit.affected.sorted(), [four[0], four[2], four[3]].sorted())
        XCTAssertEqual(harness.titles(), ["B", "A2"])
        let gone = await harness.adapter.perform(.delete(ids: ["missing"], at: harness.place))
        XCTAssertEqual(gone.outcome, .refused(.notFound))
        await harness.close()
    }

    func testSplitsWidenShrinkTakeALayoutAndClear() async throws {
        let harness = try await PinHarness()
        let ids = [await harness.create(["A"]), await harness.create(["B"]), await harness.create(["C"])].flatMap { $0 }
        let pair = await harness.adapter.perform(.setSplit(ids: [ids[0], ids[1]], layout: "vertical"))
        XCTAssertTrue(pair.isTaken, "\(pair)")
        XCTAssertEqual(harness.list.record(ids[1])?.splitPartnerId, ids[0])
        let wide = await harness.adapter.perform(.setSplit(ids: [ids[2], ids[0], ids[1]], layout: "grid"))
        XCTAssertTrue(wide.isTaken, "\(wide)")
        XCTAssertEqual(harness.list.record(ids[0])?.splitPaneIds, [ids[2], ids[0], ids[1]])
        let layout = await harness.adapter.perform(.setSplitLayout(ids: [ids[0]], layout: "rows"))
        XCTAssertTrue(layout.isTaken, "\(layout)")
        XCTAssertEqual(Set(harness.list.rows.map(\.layout)), ["rows"])
        let shrink = await harness.adapter.perform(.setSplit(ids: [ids[0], ids[1]], layout: "vertical"))
        XCTAssertTrue(shrink.isTaken)
        XCTAssertNil(harness.list.record(ids[2])?.splitPartnerId)
        XCTAssertEqual(harness.list.record(ids[2])?.splitPaneIds, [])
        let cleared = await harness.adapter.perform(.clearSplit(ids: [ids[0], ids[1]]))
        XCTAssertTrue(cleared.isTaken, "\(cleared)")
        XCTAssertTrue(harness.list.rows.allSatisfy { !$0.isSplitMember })
        await harness.close()
    }

    func testATransferToAnotherOwnerAnswersTheNewIdsByOwner() async throws {
        let harness = try await PinHarness()
        await harness.scope(.space)
        let work = try await harness.space("Work")
        let unit = await harness.create(["A", "B", "C"])
        let transferred = await harness.adapter.perform(.transfer(id: unit[1], from: harness.place, to: work, index: 0,
                                                                  members: nil, indexIncludesSource: false))
        XCTAssertTrue(transferred.isTaken, "\(transferred)")
        XCTAssertEqual(transferred.affected, unit.sorted())
        let owner = PinOwner.space(profileId: "Default", spaceId: work.spaceId)
        let remap = transferred.remap.ids(for: owner)
        XCTAssertEqual(Set(remap.keys), Set(unit))
        let moved = harness.adapter.pins(at: work)
        XCTAssertEqual(moved.rows.map(\.title), ["A", "B", "C"])
        XCTAssertEqual(moved.record(remap[unit[0]]!)?.splitPaneIds, unit.map { remap[$0]! })
        XCTAssertEqual(harness.list.rows, [])
        await harness.close()
    }

    func testAScopeConversionDeliversItsNewIdsThroughTheFollowerAndThroughTheCommand() async throws {
        let harness = try await PinHarness()
        let start = try XCTUnwrap(harness.adapter.scopeState()?.scope)
        XCTAssertEqual(start, .profile)
        _ = try await harness.space("Work")
        let unit = await harness.create(["A", "B"], layout: "vertical")
        var deliveries: [PinDelivery] = []
        let subscription = harness.adapter.pinUpdates(at: harness.place).sink { deliveries.append($0) }
        await eventually { deliveries.count == 1 }
        // Narrowing, applied by the core's follower: its event brings the IDs.
        await harness.scope(.space)
        await eventually { deliveries.contains { !$0.remap.isEmpty } }
        let narrowed = try XCTUnwrap(deliveries.last { !$0.remap.isEmpty })
        XCTAssertEqual(Set(narrowed.remap.keys), Set(unit))
        XCTAssertEqual(Set(narrowed.list.rows.map(\.id)), Set(narrowed.remap.values))
        // Widening through `applyScope` (the change and the application).
        let widened = await harness.adapter.perform(.applyScope(to: .profile, preferredProfileId: nil,
                                                                preferredSpaceId: nil))
        XCTAssertTrue(widened.isTaken, "\(widened)")
        await eventually { harness.adapter.scopeState()?.scope == .profile && deliveries.count >= 3 }
        let back = try XCTUnwrap(deliveries.last { !$0.remap.isEmpty && $0.list.scope == .profile })
        // Every copy of the narrowing (this place's and the other Space's)
        // maps to the one Pin of the widening.
        XCTAssertTrue(Set(narrowed.remap.values).isSubset(of: Set(back.remap.keys)))
        XCTAssertEqual(back.remap.count, 4)
        XCTAssertEqual(Set(back.remap.values), Set(back.list.rows.map(\.id)))
        XCTAssertEqual(back.list.rows.map(\.title), ["A", "B"])
        subscription.cancel()
        await harness.close()
    }

    /// Step P2: a later mount's adapter answers from the model before its first
    /// delivery, and its first list carries the IDs of the store's last
    /// conversion (ABI 1.36) for the old IDs that the list no longer holds.
    func testALaterMountReadsAtOnceAndRebindsTheLastConversion() async throws {
        let harness = try await PinHarness()
        _ = try await harness.space("Work")
        let unit = await harness.create(["A", "B"], layout: "vertical")
        let image = Data("img".utf8)
        _ = await harness.adapter.perform(.setImage(id: unit[0], image: image, expectedURL: nil, onlyIfMissing: false))
        await harness.scope(.space)
        let current = harness.list.rows.map(\.id)
        XCTAssertTrue(Set(current).isDisjoint(with: unit))
        let later = DataCorePinStore(models: Just<DataCoreReadModel?>(harness.model).eraseToAnyPublisher(),
                                     configuration: pinConfiguration())
        // Before any delivery: the model's family, without images yet.
        XCTAssertEqual(later.pins(at: harness.place).rows.map(\.id), current)
        XCTAssertEqual(later.scopeState()?.scope, .space)
        var deliveries: [PinDelivery] = []
        let subscription = later.pinUpdates(at: harness.place).sink { deliveries.append($0) }
        await eventually { !deliveries.isEmpty }
        XCTAssertEqual(Set(deliveries[0].remap.keys), Set(unit))
        XCTAssertEqual(Set(deliveries[0].remap.values), Set(current))
        // The images follow.
        await eventually { later.pins(at: harness.place).rows.contains { $0.favicon == image } }
        subscription.cancel()
        await harness.close()
    }

    func testWithoutTheNewIdsAPlaceRebindsByUrlOrDrops() {
        func pin(_ id: String, _ url: String) -> PinRecord {
            PinRecord(id: id, owner: .app, url: url, title: id, index: 0, splitPartnerId: nil, splitPaneIds: [],
                      layout: nil, lastSeen: nil, icon: nil, favicon: nil, lineageId: nil, createdDate: nil)
        }
        let previous = [pin("a", "https://a/"), pin("b", "https://b/"), pin("k", "https://k/"), pin("c", "https://a/")]
        let current = [pin("k", "https://k/"), pin("x", "https://a/"), pin("y", "https://b/"), pin("z", "https://a/")]
        XCTAssertEqual(DataCorePinRebind.byURL(previous: previous, current: current), ["a": "x", "b": "y", "c": "z"])
        XCTAssertEqual(DataCorePinRebind.byURL(previous: [pin("a", "https://gone/")], current: current), [:])
    }

    /// A write during a pending scope choice (the coordinator's decision):
    /// refused as stale, it waits for the choice and is sent once more; the
    /// second answer stands. Since ABI 1.38 no state that host commands reach
    /// in one store leaves a choice pending: a widening merges copies that
    /// differ in device data, two round trips with a rename each (the core's
    /// `OccupiedIdentity` witness) need a second replica, and `Alias` needs
    /// imported legacy rows, which a test cannot write (the mount refuses an
    /// edited store, `RECOVERY_REQUIRED`). So the rule is witnessed on its
    /// own seam, with the core's answers scripted; the core's real
    /// `STALE_SCOPE` and the model's pending choice are witnessed by nothing
    /// at this pin (`PinAdapterRuleTests` covers the mapping of the refusal).
    func testAWriteDuringAPendingChoiceWaitsAndIsSentAgainOrAnswersStaleScope() async throws {
        // Still pending after the wait: sent once more, and the second
        // refusal is the answer.
        var sent = 0
        var waited = 0
        let refused = await DataCorePinStore.sentOnceMoreAfterAScopeChoice(
            waits: true, isStale: { $0 == "stale" }, wait: { waited += 1 }, send: { () -> String in
                sent += 1
                return "stale"
            })
        XCTAssertEqual(refused, "stale")
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(waited, 1)
        // Settled during the wait (another writer cancelled the choice): sent
        // again and taken.
        sent = 0
        waited = 0
        let taken = await DataCorePinStore.sentOnceMoreAfterAScopeChoice(
            waits: true, isStale: { $0 == "stale" }, wait: { waited += 1 }, send: { () -> String in
                sent += 1
                return sent == 1 ? "stale" : "taken"
            })
        XCTAssertEqual(taken, "taken")
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(waited, 1)
        // Not stale: sent once, no wait.
        sent = 0
        waited = 0
        let first = await DataCorePinStore.sentOnceMoreAfterAScopeChoice(
            waits: true, isStale: { $0 == "stale" }, wait: { waited += 1 }, send: { () -> String in
                sent += 1
                return "taken"
            })
        XCTAssertEqual(first, "taken")
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(waited, 0)
        // A write that does not wait (the scope's own works): the first
        // refusal stands.
        sent = 0
        let unwaited = await DataCorePinStore.sentOnceMoreAfterAScopeChoice(
            waits: false, isStale: { $0 == "stale" }, wait: { waited += 1 }, send: { () -> String in
                sent += 1
                return "stale"
            })
        XCTAssertEqual(unwaited, "stale")
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(waited, 0)
    }

    /// ABI 1.38: a widening merges copies of one Pin that differ only in data
    /// of this device (place and icon here). The merged Pin keeps one copy's
    /// place and icon; both old IDs map to its ID, and each window's delivery
    /// carries the old ID it showed.
    func testAWideningMergesCopiesThatDifferInPlaceAndIconAndRemapsBothToOnePin() async throws {
        let harness = try await PinHarness()
        await harness.scope(.space)
        let work = try await harness.space("Work")
        _ = await harness.create(["Before"])
        let imported = await harness.adapter.perform(.importPins(
            [PinImportEntry(primary: PinContent(url: "https://shared.example/", title: "Shared"), secondary: nil,
                            layout: nil, lineageKey: "k", secondaryLineageKey: nil)],
            owners: [harness.place, work]))
        XCTAssertTrue(imported.isTaken, "\(imported)")
        let home = imported.ids[0], away = imported.ids[1]
        // Different places: the copy in the default Space follows "Before",
        // the one in Work is first. Different icons: only Work's has one.
        XCTAssertEqual(harness.list.record(home)?.index, 1)
        XCTAssertEqual(harness.adapter.pins(at: work).record(away)?.index, 0)
        let icon = await harness.adapter.perform(.setIcon(id: away, at: work, icon: "emoji:1F680"))
        XCTAssertTrue(icon.isTaken, "\(icon)")
        var homeDeliveries: [PinDelivery] = []
        var awayDeliveries: [PinDelivery] = []
        let homeSubscription = harness.adapter.pinUpdates(at: harness.place).sink { homeDeliveries.append($0) }
        let awaySubscription = harness.adapter.pinUpdates(at: work).sink { awayDeliveries.append($0) }
        await eventually { !homeDeliveries.isEmpty && !awayDeliveries.isEmpty }
        await harness.scope(.profile)
        await eventually { homeDeliveries.contains { !$0.remap.isEmpty } && awayDeliveries.contains { !$0.remap.isEmpty } }
        // One Pin for both copies.
        let shared = harness.list.rows.filter { $0.title == "Shared" }
        XCTAssertEqual(shared.count, 1, "\(harness.list.rows)")
        let merged = try XCTUnwrap(shared.first)
        XCTAssertEqual(harness.titles().count, 2)
        // Both old IDs to the merged Pin; each window learns its own.
        let homeRemap = try XCTUnwrap(homeDeliveries.last { !$0.remap.isEmpty }?.remap)
        let awayRemap = try XCTUnwrap(awayDeliveries.last { !$0.remap.isEmpty }?.remap)
        XCTAssertEqual(homeRemap[home], merged.id)
        XCTAssertEqual(awayRemap[away], merged.id)
        XCTAssertEqual(Set(homeRemap.values).intersection([merged.id]), [merged.id])
        // One copy's device data, place and icon together: the representative
        // is the first source in the core's order (here no owner was
        // preferred, so the owner order decides).
        let keptWork = merged.icon == "emoji:1F680"
        XCTAssertTrue(merged.icon == nil || keptWork, "\(String(describing: merged.icon))")
        print("The merged Pin kept the device data of the copy in \(keptWork ? "Work" : "the default Space"); "
            + "index \(merged.index)")
        homeSubscription.cancel()
        awaySubscription.cancel()
        await harness.close()
    }

    /// ABI 1.38: copies of a unit of three whose third member differs in
    /// content in one Space. The members whose copies agree merge and keep
    /// their unit; the differing copy of the third member is a Pin of its own,
    /// without a split. A pair whose second pane differs is different content
    /// as a whole (the partner is part of the merge key): both pairs stay.
    func testAWideningLeavesAMemberWhoseCopiesDifferWithoutItsSplit() async throws {
        let harness = try await PinHarness()
        await harness.scope(.profile)
        let work = try await harness.space("Work")
        _ = await harness.create(["A", "B", "C"], layout: "grid")
        _ = await harness.create(["Left", "Right"], layout: "vertical")
        // Narrowing copies both units into each Space; Work's copies change.
        await harness.scope(.space)
        let workRows = harness.adapter.pins(at: work).rows
        let c = try XCTUnwrap(workRows.first { $0.title == "C" }?.id)
        let right = try XCTUnwrap(workRows.first { $0.title == "Right" }?.id)
        for (id, title) in [(c, "Changed"), (right, "Other")] {
            let renamed = await harness.adapter.perform(.edit(id: id, at: work, PinEdit(title: title)))
            XCTAssertTrue(renamed.isTaken, "\(renamed)")
        }
        await harness.scope(.profile)
        let rows = harness.list.rows
        print("After the widening: \(rows.map { "\($0.title) panes=\($0.splitPaneIds.count) partner=\($0.splitPartnerId != nil)" })")
        XCTAssertEqual(rows.map(\.title).sorted(), ["A", "B", "C", "Changed", "Left", "Left", "Other", "Right"])
        // The unit of three: A and B merged, with one copy of the third member.
        let unit = try XCTUnwrap(rows.first { $0.title == "A" }?.splitPaneIds)
        XCTAssertEqual(unit.count, 3)
        let members = rows.filter { unit.contains($0.id) }
        XCTAssertEqual(Set(members.map(\.title)).intersection(["A", "B"]), ["A", "B"])
        let third = try XCTUnwrap(members.first { $0.title != "A" && $0.title != "B" })
        XCTAssertTrue(["C", "Changed"].contains(third.title))
        // The other copy of the third member: a Pin without a split.
        let alone = try XCTUnwrap(rows.first { ["C", "Changed"].contains($0.title) && $0.id != third.id })
        XCTAssertTrue(alone.splitPaneIds.isEmpty)
        XCTAssertNil(alone.splitPartnerId)
        XCTAssertNil(alone.layout)
        // The pairs: two, each with its own partner.
        let lefts = rows.filter { $0.title == "Left" }
        XCTAssertEqual(Set(lefts.compactMap { left in rows.first { $0.id == left.splitPartnerId }?.title }),
                       ["Right", "Other"])
        await harness.close()
    }

    func testAnImportForTwoOwnersSharesALineageAndAnswersOwnerMajorIds() async throws {
        let harness = try await PinHarness()
        await harness.scope(.space)
        let work = try await harness.space("Work")
        let entries = [PinImportEntry(primary: PinContent(url: "https://one.example/", title: "One"),
                                      secondary: PinContent(url: "https://two.example/", title: "Two"),
                                      layout: "vertical", lineageKey: "a", secondaryLineageKey: "b"),
                       PinImportEntry(primary: PinContent(url: "", title: "Bad"), secondary: nil, layout: nil,
                                      lineageKey: "c", secondaryLineageKey: nil),
                       PinImportEntry(primary: PinContent(url: "https://three.example/", title: "Three"),
                                      secondary: nil, layout: nil, lineageKey: "d", secondaryLineageKey: nil)]
        let answer = await harness.adapter.perform(.importPins(entries, owners: [harness.place, work]))
        XCTAssertTrue(answer.isTaken, "\(answer)")
        XCTAssertEqual(answer.skipped, [1])
        XCTAssertEqual(answer.ids.count, 8)
        // For each owner: entry by entry, the first page then the second.
        XCTAssertEqual(harness.list.rows.map(\.id), [answer.ids[0], answer.ids[1], answer.ids[3]])
        XCTAssertEqual(harness.adapter.pins(at: work).rows.map(\.id), [answer.ids[4], answer.ids[5], answer.ids[7]])
        XCTAssertEqual(harness.list.record(answer.ids[0])?.splitPartnerId, answer.ids[1])
        // A widening collapses the copies that share a lineage.
        await harness.scope(.profile)
        XCTAssertEqual(harness.titles(), ["One", "Two", "Three"])
        await harness.close()
    }

    func testTheImageCacheAcrossADeliveryAndARevisionMove() async throws {
        let harness = try await PinHarness()
        let a = await harness.create(["A"])
        let image = Data("pin-image".utf8)
        let written = await harness.adapter.perform(.setImage(id: a[0], image: image,
                                                              expectedURL: "HTTPS://A.example/", onlyIfMissing: false))
        XCTAssertTrue(written.isTaken, "\(written)")
        XCTAssertEqual(harness.list.record(a[0])?.favicon, image)
        let reads = harness.adapter.imageRowsRead
        _ = await harness.create(["B"])
        XCTAssertEqual(harness.adapter.imageRowsRead, reads)
        _ = await harness.adapter.perform(.markSeen(id: a[0], at: Date()))
        XCTAssertNotNil(harness.list.record(a[0])?.lastSeen)
        XCTAssertEqual(harness.list.record(a[0])?.favicon, image)
        XCTAssertEqual(harness.adapter.imageRowsRead, reads + 1)
        let images = await harness.adapter.images(of: [a[0], "missing"])
        XCTAssertEqual(images, [a[0]: image])
        await harness.close()
    }

    func testConversionsInBothDirectionsWithPanesThreeAndFour() async throws {
        let harness = try await PinHarness()
        let bookmarks = DataCoreBookmarkStore(models: Just<DataCoreReadModel?>(harness.model).eraseToAnyPublisher(),
                                              configuration: DataCoreBookmarkStore.Configuration(
                                                owners: DataCoreBookmarkOwners(defaultSpace: "default-space"),
                                                importedFolders: DataCoreImportedFolders(arcTitle: "Arc", diaTitle: "Dia"),
                                                canonicalURL: { $0 }))
        await eventually { bookmarks.isLoaded }
        let owner = BookmarkOwner(profileId: "Default", spaceId: "default-space")
        let made = await bookmarks.perform(.createBookmark(
            BookmarkContent(url: "https://one.example/", title: "One", secondaryUrl: "https://two.example/",
                            extraPanes: [SplitBookmarkExtraPane(url: "https://three.example/", title: nil),
                                         SplitBookmarkExtraPane(url: "https://four.example/", title: "Four")],
                            layout: "grid"),
            at: BookmarkDestination(owner: owner, parent: .root), index: nil))
        XCTAssertTrue(made.isTaken)
        let solo = await bookmarks.perform(.createBookmark(BookmarkContent(url: "https://solo.example/", title: "Solo"),
                                                           at: BookmarkDestination(owner: owner, parent: .root),
                                                           index: nil))
        let converted = await harness.adapter.perform(.convertBookmarksToPins(ids: [made.ids[0], solo.ids[0]],
                                                                              from: owner, to: harness.place, index: 0))
        XCTAssertTrue(converted.isTaken, "\(converted)")
        XCTAssertEqual(converted.ids.count, 5)
        XCTAssertEqual(harness.list.rows.map(\.title), ["One", "One", "One", "Four", "Solo"])
        XCTAssertEqual(harness.list.record(converted.ids[0])?.splitPaneIds, Array(converted.ids.prefix(4)))
        await eventually { bookmarks.tree(of: owner).rows.isEmpty }
        // The unit back to one bookmark of four panes.
        let back = await harness.adapter.perform(.convertPinToBookmark(id: converted.ids[2], from: harness.place,
                                                                       to: BookmarkDestination(owner: owner, parent: .root),
                                                                       index: 0))
        XCTAssertTrue(back.isTaken, "\(back)")
        XCTAssertEqual(back.ids.count, 1)
        XCTAssertEqual(back.affected, Array(converted.ids.prefix(4)).sorted())
        await eventually { bookmarks.tree(of: owner).record(back.ids[0])?.extraPanes.count == 2 }
        XCTAssertEqual(harness.titles(), ["Solo"])
        // The sidebar's single bookmark to Pin, and Pin to bookmark.
        let again = await bookmarks.perform(.createBookmark(BookmarkContent(url: "https://b.example/", title: "B"),
                                                            at: BookmarkDestination(owner: owner, parent: .root),
                                                            index: nil))
        await eventually { bookmarks.tree(of: owner).record(again.ids[0]) != nil }
        let pinned = await harness.adapter.perform(.pinBookmark(id: again.ids[0], owner: owner,
                                                                PinUnitContent([PinContent(url: "https://b.example/",
                                                                                           title: "B")]),
                                                                at: harness.place, position: .after(nil)))
        XCTAssertTrue(pinned.isTaken, "\(pinned)")
        XCTAssertEqual(harness.titles(), ["B", "Solo"])
        let saved = await harness.adapter.perform(.saveAsBookmark(pinIds: [pinned.ids[0]], at: harness.place,
                                                                  BookmarkContent(url: "https://b.example/", title: "B",
                                                                                  favicon: Data([7])),
                                                                  to: BookmarkDestination(owner: owner, parent: .root),
                                                                  index: nil))
        XCTAssertTrue(saved.isTaken, "\(saved)")
        XCTAssertEqual(saved.affected, [pinned.ids[0]])
        await eventually { bookmarks.tree(of: owner).record(saved.ids[0])?.favicon == Data([7]) }
        await harness.close()
    }

    func testRefusalsTheIconSeamAndTheCoreOwnedFlows() async throws {
        let harness = try await PinHarness()
        let missing = await harness.adapter.perform(.edit(id: "missing", at: harness.place, PinEdit(title: "x")))
        XCTAssertEqual(missing.outcome, .refused(.notFound))
        let invalid = await harness.adapter.perform(.create(PinUnitContent([PinContent(url: "", title: "x")]),
                                                            at: harness.place, position: .index(nil)))
        XCTAssertEqual(invalid.outcome, .refused(.invalidURL))
        let anchor = harness.adapter.submit(.create(PinUnitContent([PinContent(url: "https://a.example/", title: "A")]),
                                                    at: harness.place, position: .after("missing")))
        XCTAssertEqual(anchor.settledAnswer?.outcome, .refused(.notFound))
        let icon = await harness.adapter.perform(.setIcon(id: "x", at: harness.place, icon: "emoji:1F680"))
        XCTAssertEqual(icon.outcome, .refused(.notFound))
        for write in [PinWrite.spaceDeleted(spaceId: "s"), .spaceRebound(spaceId: "s", profileId: "p"),
                      .profileDeleted(profileId: "p", hiddenSpaceIds: []), .profileRemovedForPairingReset(profileId: "p")] {
            let answer = await harness.adapter.perform(write)
            XCTAssertTrue(answer.isTaken)
        }
        let cancel = await harness.adapter.perform(.cancelScope)
        XCTAssertEqual(cancel.outcome, .refused(.notFound))
        let expected: [Phi_Host_V1_RejectionCode: PinWriteRefusal] = [
            .notFound: .notFound, .wrongOwner: .notFound, .invalidURL: .invalidURL, .staleScope: .staleScope,
            .scopeApplicationBlocked: .scopeApplicationBlocked, .invalidState: .failed("invalidState"),
        ]
        for (code, refusal) in expected { XCTAssertEqual(DataCorePinAnswers.refusal(code), refusal, "\(code)") }
        XCTAssertFalse(DataCorePinStore.restoresListsWhenRefused(.markSeen(id: "x", at: Date())))
        XCTAssertTrue(DataCorePinStore.restoresListsWhenRefused(.setIcon(id: "x", at: harness.place, icon: "emoji:1")))
        XCTAssertTrue(DataCorePinStore.restoresListsWhenRefused(.delete(ids: [], at: harness.place)))
        await harness.close()
    }

    func testPinIconRoundTrip() async throws {
        let harness = try await PinHarness()
        let a = await harness.create(["A"])
        let set = await harness.adapter.perform(.setIcon(id: a[0], at: harness.place, icon: "emoji:1F680"))
        XCTAssertTrue(set.isTaken, "\(set)")
        // Answered once the list shows it.
        XCTAssertEqual(harness.list.record(a[0])?.icon, "emoji:1F680")
        let again = await harness.adapter.perform(.setIcon(id: a[0], at: harness.place, icon: "emoji:1F680"))
        XCTAssertTrue(again.isTaken)
        // Each member of a split has its own.
        let pair = await harness.create(["L", "R"], layout: "vertical")
        _ = await harness.adapter.perform(.setIcon(id: pair[1], at: harness.place, icon: "emoji:2B50"))
        XCTAssertNil(harness.list.record(pair[0])?.icon)
        XCTAssertEqual(harness.list.record(pair[1])?.icon, "emoji:2B50")
        // `"default"` is the page's image.
        let reset = await harness.adapter.perform(.setIcon(id: a[0], at: harness.place, icon: "default"))
        XCTAssertTrue(reset.isTaken, "\(reset)")
        XCTAssertNil(harness.list.record(a[0])?.icon)
        // A Pin of another place, or an invalid value, is refused and the list
        // delivered again.
        let other = await harness.adapter.perform(.setIcon(id: a[0], at: PinPlace(profileId: "Other", spaceId: "s"),
                                                           icon: "emoji:1"))
        XCTAssertEqual(other.outcome, .refused(.notFound))
        let invalid = await harness.adapter.perform(.setIcon(id: a[0], at: harness.place,
                                                             icon: String(repeating: "x", count: 300)))
        XCTAssertFalse(invalid.isTaken)
        await harness.close()
    }
}

/// The icons of a split and of its panes (ABI 1.74).
@MainActor
final class PinSplitIconAdapterTests: XCTestCase {
    func testASplitIsCreatedWithItsIcons() async throws {
        let harness = try await PinHarness()
        var shown: [String?] = []
        let following = harness.adapter.pinUpdates(at: harness.place).sink { delivery in
            shown += delivery.list.rows.map(\.splitIcon)
        }
        defer { following.cancel() }
        let created = await harness.adapter.perform(.create(PinUnitContent(
            [PinContent(url: "https://l.example/", title: "L", icon: "emoji:1"),
             PinContent(url: "https://r.example/", title: "R")],
            layout: "vertical", splitIcon: "emoji:2"), at: harness.place, position: .index(nil)))
        XCTAssertTrue(created.isTaken, "\(created)")
        XCTAssertEqual(created.ids.map { harness.list.record($0)?.icon }, ["emoji:1", nil])
        XCTAssertFalse(shown.isEmpty)
        XCTAssertTrue(shown.allSatisfy { $0 == "emoji:2" }, "\(shown)")
        await harness.close()
    }

    func testASplitIconIsSetByAnyMemberAndGoesWithTheSplit() async throws {
        let harness = try await PinHarness()
        let pair = await harness.create(["L", "R"], layout: "vertical")
        let set = await harness.adapter.perform(.setSplitIcon(id: pair[1], at: harness.place, icon: "emoji:1"))
        XCTAssertTrue(set.isTaken, "\(set)")
        XCTAssertEqual(pair.map { harness.list.record($0)?.splitIcon }, ["emoji:1", "emoji:1"])
        XCTAssertEqual(pair.map { harness.list.record($0)?.icon }, [nil, nil])
        // A split that is made again states its icon.
        let again = await harness.adapter.perform(.setSplit(ids: pair, layout: "horizontal", icon: "emoji:2"))
        XCTAssertTrue(again.isTaken, "\(again)")
        XCTAssertEqual(pair.map { harness.list.record($0)?.splitIcon }, ["emoji:2", "emoji:2"])
        _ = await harness.adapter.perform(.clearSplit(ids: pair))
        XCTAssertEqual(pair.map { harness.list.record($0)?.splitIcon }, [nil, nil])
        // A Pin alone has none.
        let alone = await harness.adapter.perform(.setSplitIcon(id: pair[0], at: harness.place, icon: "emoji:1"))
        XCTAssertFalse(alone.isTaken)
        await harness.close()
    }
}

/// The pure rules of the Pin adapter.
final class PinAdapterRuleTests: XCTestCase {
    private let owners = DataCorePinOwners(defaultSpace: "default-space")

    func testOwnersAndScopesMapBothWays() {
        for owner in [PinOwner.app, .profile("P"), .space(profileId: "P", spaceId: "S"),
                      .space(profileId: "P", spaceId: "default-space")] {
            XCTAssertEqual(owners.owner(owners.pinOwner(owner)), owner)
        }
        XCTAssertEqual(owners.pinOwner(.space(profileId: "P", spaceId: "default-space")).space.space.kind,
                       .defaultSpace(Phi_Host_V1_Empty()))
        for scope in PinnedTabScope.allCases {
            XCTAssertEqual(DataCorePinOwners.scope(DataCorePinOwners.scope(scope)), scope)
        }
    }

    func testTheEntriesOfAUnitAndTheImportsIdOrder() {
        let pair = DataCorePinCommands.entries(PinUnitContent([PinContent(url: "a", title: "A"),
                                                               PinContent(url: "b", title: "B")], layout: "v"))
        XCTAssertEqual(pair.map(\.partner), [1, 0])
        XCTAssertEqual(pair.map(\.layout), ["v", "v"])
        let wide = DataCorePinCommands.entries(PinUnitContent((0..<3).map { PinContent(url: "\($0)", title: "") }))
        XCTAssertEqual(wide.map(\.panes), [[0, 1, 2], [0, 1, 2], [0, 1, 2]])
        XCTAssertFalse(wide[0].hasPartner)
        let entries = [PinImportEntry(primary: PinContent(url: "a", title: ""), secondary: PinContent(url: "b", title: ""),
                                      layout: nil, lineageKey: "", secondaryLineageKey: nil),
                       PinImportEntry(primary: PinContent(url: "c", title: ""), secondary: nil, layout: nil,
                                      lineageKey: "", secondaryLineageKey: nil)]
        XCTAssertEqual(DataCorePinCommands.importIDs(planned: ["a1", "b1", "a2", "b2", "c1", "c2"], entries: entries,
                                                     owners: 2), ["a1", "b1", "c1", "a2", "b2", "c2"])
        XCTAssertNil(DataCorePinCommands.importIDs(planned: ["a1"], entries: entries, owners: 2))
        XCTAssertEqual(DataCorePinCommands.pinCount([("a", true, 2), ("b", false, 0)]), 5)
    }

    func testTheRemapOfAConversionAndOfATransfer() {
        var changes = Phi_Host_V1_PinIdChanges()
        changes.converted = true
        var owner = Phi_Host_V1_OwnerPinIdChanges()
        owner.owner = owners.pinOwner(.profile("P"))
        owner.changes = [("a", "x"), ("b", "x"), ("c", "c")].map {
            var change = Phi_Host_V1_PinIdChange()
            change.oldID = $0.0
            change.newID = $0.1
            return change
        }
        changes.owners = [owner]
        XCTAssertEqual(DataCorePinAnswers.remap(changes, owners: owners).ids(for: .profile("P")), ["a": "x", "b": "x"])
        changes.converted = false
        XCTAssertTrue(DataCorePinAnswers.remap(changes, owners: owners).isEmpty)
        XCTAssertEqual(DataCorePinAnswers.transferRemap(unit: ["a", "b"], created: ["x", "y"], target: .app).ids(for: .app),
                       ["a": "x", "b": "y"])
    }

    func testTheOmniboxCandidatesOfteachUnitOnceInSidebarOrder() {
        func pin(_ id: String, _ index: Int, panes: [String] = [], partner: String? = nil) -> PinRecord {
            PinRecord(id: id, owner: .profile("P"), url: "https://\(id)/", title: id.uppercased(), index: index,
                      splitPartnerId: partner, splitPaneIds: panes, layout: nil,
                      lastSeen: Date(timeIntervalSince1970: Double(index)), icon: nil, favicon: nil, lineageId: nil,
                      createdDate: nil)
        }
        let rows = [pin("s", 0), pin("c", 1, panes: ["b", "c", "d"]), pin("b", 2, panes: ["b", "c", "d"]),
                    pin("d", 3, panes: ["b", "c", "d"]), pin("l", 4, partner: "r"), pin("r", 5, partner: "l")]
        let source = DataCorePinSearchSource()
        XCTAssertNil(source.read(PinPlace(profileId: "P", spaceId: "S")).candidates)
        let forest = DataCorePinForest(scope: .profile, generation: 1, pending: nil, lists: [.profile("P"): rows],
                                       records: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }))
        source.replace(forest)
        let read = source.read(PinPlace(profileId: "P", spaceId: "S"))
        XCTAssertEqual(read.epoch, 1)
        XCTAssertEqual(read.scope, .profile)
        let candidates = try? XCTUnwrap(read.candidates)
        XCTAssertEqual(candidates?.map(\.id), ["s", "c", "l"])
        XCTAssertEqual(candidates?[1].panes.map(\.url), ["https://c/", "https://b/", "https://d/"])
        XCTAssertEqual(candidates?[1].title, "C | B | D")
        XCTAssertEqual(candidates?[1].lastSeen, Date(timeIntervalSince1970: 3))
        XCTAssertEqual(source.read(PinPlace(profileId: "Q", spaceId: "S")).candidates, [])
        // An imported Pin's override title is what the omnibox offers; an
        // empty one counts as none.
        var renamed = rows
        renamed[0].overrideTitle = "Mine"
        renamed[4].overrideTitle = ""
        renamed[5].overrideTitle = "Right"
        XCTAssertEqual(DataCorePinSearchSource.candidates(renamed).map(\.title), ["Mine", "C | B | D", "L | Right"])
    }
}
