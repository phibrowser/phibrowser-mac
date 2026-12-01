// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The URL rules in the core (docs/phi-data-core.md, "The URL rules").
@MainActor
final class RuleTests: XCTestCase {
    private let targets = DataCoreRuleTargets(defaultSpace: "default-space", kiosk: "__phi_kiosk__",
                                              incognito: "space.incognito")

    private func started(_ store: TemporaryStore) async -> DataCoreReadModel {
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await eventually { model.isLoaded(.rules) && model.isLoaded(.spaces) }
        return model
    }

    private func rules(_ model: DataCoreReadModel) -> [SpaceRoutingRule]? {
        DataCoreRuleRows.rules(model.rules, targets: targets)
    }

    private func upsert(_ id: String, _ host: String?, target: String?, order: Int? = nil,
                        path: String? = nil, ask: Bool = false) -> DataCoreRuleUpsert {
        DataCoreRuleUpsert(id: id, content: host.map { .init(host: $0, pathPrefix: path, ask: ask) },
                           target: target, sortOrder: order)
    }

    private func space(_ store: TemporaryStore, _ name: String) async throws -> String {
        let made = try await store.session.execute(operation: UUID(), createSpace(name))
        guard case .spaceCreated(let space)? = made.kind else { XCTFail("\(made)"); return "" }
        return space.id
    }

    func testTheRulesMapToTheAppsTargetsWithTheirPlaceInTheirTarget() async throws {
        let store = try await TemporaryStore()
        let early = DataCoreReadModel(session: store.session)
        XCTAssertNil(DataCoreRuleRows.rules(early.rules, targets: targets))
        try await store.writeFirstRows()
        let model = await started(store)
        XCTAssertEqual(rules(model), [])
        let work = try await space(store, "Work")
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let outcome = try await writer.editRules(upserts: [
            // The app's editors give every new rule its place; creations in one
            // batch without one are ordered by the IDs that the core mints.
            upsert("n1", "a.test", target: work, order: 1),
            upsert("n2", "b.test", target: work, order: 2, path: "/x", ask: true),
            upsert("n3", "c.test", target: "default-space"),
            upsert("n4", "d.test", target: "__phi_kiosk__"),
            upsert("n5", "e.test", target: "space.incognito"),
            upsert("n6", "f.test", target: work, order: 0),
        ], deletes: [], targets: targets)
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(outcome))
        await eventually { self.rules(model)?.count == 6 }
        let mapped = try XCTUnwrap(rules(model))
        let byHost = Dictionary(uniqueKeysWithValues: mapped.map { ($0.host, $0) })
        XCTAssertEqual(byHost["c.test"]?.spaceId, "default-space")
        XCTAssertEqual(byHost["d.test"]?.spaceId, "__phi_kiosk__")
        XCTAssertEqual(byHost["e.test"]?.spaceId, "space.incognito")
        // Inside its target, each rule has its place; the placed one is first.
        let workRules = mapped.filter { $0.spaceId == work }.sorted { $0.sortOrder < $1.sortOrder }
        XCTAssertEqual(workRules.map(\.host), ["f.test", "a.test", "b.test"])
        XCTAssertEqual(workRules.map(\.sortOrder), [0, 1, 2])
        XCTAssertEqual(byHost["b.test"]?.pathPrefix, "/x")
        XCTAssertEqual(byHost["b.test"]?.askBeforeRouting, true)
        XCTAssertEqual(byHost["c.test"]?.sortOrder, 0)
        // The core minted the IDs.
        XCTAssertFalse(mapped.contains { $0.id.hasPrefix("n") && $0.id.count == 2 })
        model.end()
        await store.close()
    }

    func testAnEditSetEditsMovesCreatesAndDeletesAndRefusesAnIncompleteCreation() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let work = try await space(store, "Work")
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        _ = try await writer.editRules(upserts: [upsert("x", "a.test", target: work),
                                                 upsert("y", "b.test", target: work)],
                                       deletes: [], targets: targets)
        await eventually { self.rules(model)?.count == 2 }
        let a = try XCTUnwrap(rules(model)?.first { $0.host == "a.test" })
        let b = try XCTUnwrap(rules(model)?.first { $0.host == "b.test" })
        // b moves first; a's content changes and it moves to the default Space;
        // a new rule; a deletion of b and of an unknown rule.
        let outcome = try await writer.editRules(
            upserts: [upsert(a.id, "a2.test", target: "default-space", ask: true),
                      upsert("new", "c.test", target: work, order: 0)],
            deletes: [b.id, "unknown"], targets: targets)
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(outcome))
        await eventually { self.rules(model)?.map(\.host).sorted() == ["a2.test", "c.test"] }
        let edited = try XCTUnwrap(rules(model)?.first { $0.id == a.id })
        XCTAssertEqual(edited.spaceId, "default-space")
        XCTAssertEqual(edited.askBeforeRouting, true)
        // A move inside a target by its index.
        _ = try await writer.editRules(upserts: [upsert("d", "d.test", target: work)], deletes: [], targets: targets)
        await eventually { self.rules(model)?.count == 3 }
        let d = try XCTUnwrap(rules(model)?.first { $0.host == "d.test" })
        _ = try await writer.editRules(upserts: [upsert(d.id, nil, target: nil, order: 0)], deletes: [],
                                       targets: targets)
        await eventually {
            self.rules(model)?.filter { $0.spaceId == work }.sorted { $0.sortOrder < $1.sortOrder }.map(\.host)
                == ["d.test", "c.test"]
        }
        // Nothing to send: nil, and no write.
        let nothing = try await writer.editRules(upserts: [], deletes: ["unknown"], targets: targets)
        XCTAssertNil(nothing)
        // A creation without its content is refused before anything is sent.
        do {
            _ = try await writer.editRules(upserts: [upsert("z", nil, target: work)], deletes: [], targets: targets)
            XCTFail("an incomplete creation was sent")
        } catch {
            XCTAssertEqual(error as? DataCoreRuleCommands.Refusal, .incompleteCreation("z"))
        }
        model.end()
        await store.close()
    }

    /// A rule for an app ("app:" and a bundle ID) goes to the core and comes
    /// back with its host as it is: it is created, edited and moved as an
    /// app rule beside a rule of a URL host, and nothing turns its host into
    /// a URL host (no path, no changed spelling).
    func testAnAppRuleKeepsItsHostThroughACreationAndAnEdit() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = await started(store)
        let work = try await space(store, "Work")
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        let app = "app:com.example.mail"
        let made = try await writer.editRules(upserts: [upsert("n1", app, target: work),
                                                        upsert("n2", "example.test", target: work)],
                                              deletes: [], targets: targets)
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(made))
        await eventually { self.rules(model)?.count == 2 }
        let rule = try XCTUnwrap(rules(model)?.first { $0.host == app })
        XCTAssertNil(rule.pathPrefix)
        XCTAssertEqual(rule.spaceId, work)
        // Its content changes to another app with "ask", and it moves to the
        // default Space: an edit of the same rule, not a new one.
        let other = "app:com.example.chat"
        let edited = try await writer.editRules(
            upserts: [upsert(rule.id, other, target: "default-space", ask: true)], deletes: [], targets: targets)
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(edited))
        await eventually { self.rules(model)?.first { $0.id == rule.id }?.host == other }
        let after = try XCTUnwrap(rules(model)?.first { $0.id == rule.id })
        XCTAssertEqual(after.spaceId, "default-space")
        XCTAssertEqual(after.askBeforeRouting, true)
        XCTAssertNil(after.pathPrefix)
        XCTAssertEqual(rules(model)?.map(\.host).sorted(), [other, "example.test"])
        model.end()
        await store.close()
    }

    func testTheUpdatesFollowTheModelAndADeletedSpaceTakesItsRules() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let windows = FakeWindows()
        let effects = DataCoreEffects(answers: store.session, endpoint: endpoint(token: nil),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      spaces: DataCoreSpaceEffects(windows: windows))
        store.session.onEffect { effects.handle($0) }
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        var seen: [[String]] = []
        let watch = DataCoreRuleRows.updates(models: models.eraseToAnyPublisher(), targets: targets)
            .sink { seen.append($0.map(\.host).sorted()) }
        XCTAssertTrue(seen.isEmpty)
        let model = await started(store)
        models.send(model)
        XCTAssertEqual(seen.last, [])
        let work = try await space(store, "Work")
        await eventually { model.spaces?.spaces.count == 2 }
        let writer = DataCoreSpaceWriter(model: model, session: store.session)
        _ = try await writer.editRules(upserts: [upsert("w", "work.test", target: work),
                                                 upsert("h", "home.test", target: "default-space")],
                                       deletes: [], targets: targets)
        await eventually { seen.last == ["home.test", "work.test"] }
        // The core deletes a Space with the rules that it owns.
        let deleted = await writer.delete(space: work, deletions: DataCoreSpaceDeletions())
        XCTAssertEqual(deleted, .deleted)
        await eventually { seen.last == ["home.test"] }
        watch.cancel()
        effects.closeStreams()
        model.end()
        await store.close()
    }

    func testOnlyAChangeOrACreationIsATakenRuleBatch() {
        var created = Phi_Host_V1_Outcome()
        created.rulesCreated = Phi_Host_V1_LocalIds()
        var changed = Phi_Host_V1_Outcome()
        changed.changed = Phi_Host_V1_Empty()
        var rejected = Phi_Host_V1_Outcome()
        rejected.rejected.code = .staleRevision
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(created))
        XCTAssertTrue(DataCoreSpaceWrites.rulesTaken(changed))
        XCTAssertFalse(DataCoreSpaceWrites.rulesTaken(rejected))
        XCTAssertFalse(DataCoreSpaceWrites.rulesTaken(nil))
    }
}
