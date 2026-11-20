// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import XCTest
@testable import DataCoreAdapter

/// The pure rules of the Pin facade (docs/phi-data-core.md, "The Pin facade"):
/// the owner of a place at a scope, the units of a list, the index of a
/// position, the replaced IDs by owner and the answer of a write. The legacy
/// implementation and every routed call site are app-only and witnessed by
/// nothing here.
final class PinFacadeTests: XCTestCase {
    private let place = PinPlace(profileId: "profile", spaceId: "space")

    private func pin(_ id: String, index: Int, partner: String? = nil, panes: [String] = []) -> PinRecord {
        PinRecord(id: id, owner: .profile("profile"), url: "https://\(id).example/", title: id, index: index,
                  splitPartnerId: partner, splitPaneIds: panes, layout: nil, lastSeen: nil, icon: nil, favicon: nil,
                  lineageId: nil, createdDate: nil)
    }

    // MARK: Owners

    func testAPlaceShowsTheOwnerOfItsScope() {
        XCTAssertEqual(PinOwner.of(place, scope: .space), .space(profileId: "profile", spaceId: "space"))
        XCTAssertEqual(PinOwner.of(place, scope: .profile), .profile("profile"))
        XCTAssertEqual(PinOwner.of(place, scope: .app), .app)
        XCTAssertEqual(PinOwner.of(place, scope: .app).profileId, nil)
        XCTAssertEqual(PinOwner.of(place, scope: .space).profileId, "profile")
    }

    func testTheLegacyOwnerColumnsNameAnOwnerOrNone() {
        XCTAssertEqual(PinOwner.legacy(profileId: nil, spaceId: nil), .app)
        XCTAssertEqual(PinOwner.legacy(profileId: "p", spaceId: nil), .profile("p"))
        XCTAssertEqual(PinOwner.legacy(profileId: "p", spaceId: "s"), .space(profileId: "p", spaceId: "s"))
        XCTAssertNil(PinOwner.legacy(profileId: nil, spaceId: "s"))
    }

    // MARK: Units (point iv: what a unit is)

    func testAPairIsOneUnitNamedByEitherSideAndADanglingPartnerStandsAlone() {
        let rows = [pin("dangling", index: 2, partner: "missing"),
                    pin("partner", index: 1, partner: "primary"),
                    pin("primary", index: 0, partner: "partner")]
        let units = PinList.units(of: rows)
        XCTAssertEqual(units.map { $0.map(\.id) }, [["primary", "partner"], ["dangling"]])

        // A half-written pair: only one side names the other.
        let half = PinList.units(of: [pin("a", index: 0), pin("b", index: 1, partner: "a")])
        XCTAssertEqual(half.map { $0.map(\.id) }, [["a", "b"]])
    }

    func testAWiderSplitIsOneUnitNamedByAnyMemberInListOrder() {
        let members = ["c", "a", "b"]
        let rows = [pin("solo", index: 0), pin("b", index: 2), pin("a", index: 1),
                    pin("c", index: 3, panes: members)]
        let list = PinList(place: place, scope: .profile, rows: rows)
        XCTAssertEqual(list.units().map { $0.map(\.id) }, [["solo"], ["a", "b", "c"]])
        XCTAssertTrue(list.contains("c"))
        XCTAssertEqual(list.record("b")?.index, 2)
        XCTAssertTrue(list.record("c")?.isSplitMember == true)
        XCTAssertFalse(list.record("solo")?.isSplitMember == true)
    }

    // MARK: Positions

    func testAPositionBecomesTheCoreIndexWithoutTheMovingRows() {
        let list = PinList(place: place, scope: .profile,
                           rows: [pin("a", index: 0), pin("b", index: 1), pin("c", index: 2)])
        XCTAssertEqual(list.index(for: .after(nil)), .some(0))
        XCTAssertEqual(list.index(for: .after("b")), .some(2))
        XCTAssertEqual(list.index(for: .after("c"), moving: ["a"]), .some(2))
        XCTAssertEqual(list.index(for: .after("gone")), nil)
        XCTAssertEqual(list.index(for: .index(nil)), .some(nil))
        XCTAssertEqual(list.index(for: .index(9)), .some(3))
        XCTAssertEqual(list.index(for: .index(9), moving: ["a", "b"]), .some(1))
        XCTAssertEqual(list.index(for: .index(-4)), .some(0))
    }

    // MARK: Replaced IDs (point i)

    func testReplacedIdsAreKeptByTheOwnerOfTheNewRows() {
        let first = PinOwner.space(profileId: "profile", spaceId: "one")
        let second = PinOwner.space(profileId: "profile", spaceId: "two")
        // A narrowing scope application copies one row to every owner.
        let remap = PinIdRemap(byOwner: [first: ["old": "new-1"], second: ["old": "new-2"]])
        XCTAssertFalse(remap.isEmpty)
        XCTAssertEqual(remap.ids(for: first), ["old": "new-1"])
        XCTAssertEqual(remap.ids(for: second), ["old": "new-2"])
        XCTAssertEqual(remap.ids(for: .app), [:])
        XCTAssertTrue(PinIdRemap().isEmpty)
        XCTAssertTrue(PinIdRemap(byOwner: [first: [:]]).isEmpty)
        // A transfer has one target owner.
        XCTAssertEqual(PinIdRemap(byOwner: [second: ["a": "b"]]).single, ["a": "b"])
    }

    // MARK: Tickets

    func testATicketAnswersItsIdsAtOnceAndItsOutcomeOnce() async {
        let ticket = PinWriteTicket(ids: ["planned"])
        XCTAssertEqual(ticket.ids, ["planned"])
        XCTAssertNil(ticket.settledAnswer)
        let waiter = Task { await ticket.answer() }
        let remap = PinIdRemap(byOwner: [.app: ["old": "new"]])
        ticket.settle(.taken, remap: remap, affected: ["old"])
        ticket.settle(.refused(.notFound))
        let answer = await waiter.value
        XCTAssertEqual(answer, PinWriteAnswer(outcome: .taken, ids: ["planned"], remap: remap, affected: ["old"]))
        XCTAssertTrue(answer.isTaken)
        let late = await ticket.answer()
        XCTAssertEqual(late.outcome, .taken)
        XCTAssertEqual(PinWriteTicket.settled(ids: ["x"], .refused(.staleScope)).settledAnswer?.outcome,
                       .refused(.staleScope))
        XCTAssertEqual(PinWriteTicket.settled(ids: ["x"], .refused(.invalidURL)).ids, ["x"])
    }

    // MARK: The protocol's defaults

    @MainActor
    func testTheDisplayedScopeIsProfileWhileTheStoreCannotBeReadAndTheOwnerFollowsTheScope() {
        let store = ScopeOnlyStore()
        XCTAssertEqual(store.displayedScope, .profile)
        XCTAssertNil(store.owner(of: place))
        store.state = PinScopeState(scope: .space, pending: .app)
        XCTAssertEqual(store.displayedScope, .space)
        XCTAssertEqual(store.owner(of: place), .space(profileId: "profile", spaceId: "space"))
    }
}

/// A store that answers only its scope.
private final class ScopeOnlyStore: PinStore {
    var state: PinScopeState?

    func scopeState() -> PinScopeState? { state }
    func pins(at place: PinPlace) -> PinList { .empty(place) }
    func pinUpdates(at place: PinPlace) -> AnyPublisher<PinDelivery, Never> {
        Just(PinDelivery(list: .empty(place))).eraseToAnyPublisher()
    }
    func record(id: String) -> PinRecord? { nil }
    func submit(_ write: PinWrite) -> PinWriteTicket { .settled(.refused(.storeUnavailable)) }
    func images(of ids: [String]) async -> [String: Data] { [:] }
}
