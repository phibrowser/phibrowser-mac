// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The interim Space lookup of the legacy bookmark and Pin code (open point 49).
final class LegacySpaceDecisionTests: XCTestCase {
    private let facts = [LegacySpaceFact(spaceId: "default-space", profileId: "Default"),
                         LegacySpaceFact(spaceId: "work", profileId: "Profile 1")]

    func testAWriteGoesOnlyIntoAKnownSpaceOfItsProfileAndNoneBeforeTheSpacesAreKnown() {
        XCTAssertTrue(LegacySpaceDecisions.importTargetIsWritable(facts, profileId: "Profile 1", spaceId: "work",
                                                                  defaultSpaceId: "default-space"))
        XCTAssertFalse(LegacySpaceDecisions.importTargetIsWritable(facts, profileId: "Default", spaceId: "work",
                                                                   defaultSpaceId: "default-space"))
        XCTAssertFalse(LegacySpaceDecisions.importTargetIsWritable(facts, profileId: "Profile 1", spaceId: "gone",
                                                                   defaultSpaceId: "default-space"))
        // Not loaded: refused, as a deleted Space is; the default Space always takes writes.
        XCTAssertFalse(LegacySpaceDecisions.importTargetIsWritable(nil, profileId: "Profile 1", spaceId: "work",
                                                                   defaultSpaceId: "default-space"))
        XCTAssertTrue(LegacySpaceDecisions.importTargetIsWritable(nil, profileId: "Default", spaceId: "default-space",
                                                                  defaultSpaceId: "default-space"))
    }

    func testAProfileIsKnownOnlyForAKnownSpace() {
        XCTAssertEqual(LegacySpaceDecisions.profileId(facts, spaceId: "work"), "Profile 1")
        XCTAssertNil(LegacySpaceDecisions.profileId(facts, spaceId: "gone"))
        XCTAssertNil(LegacySpaceDecisions.profileId(nil, spaceId: "work"))
    }

    func testARootIsTheTaggedTopLevelFolderAndEveryOneIsProtectedBeforeTheSpacesAreKnown() {
        func root(_ facts: [LegacySpaceFact]?, space: String? = "work", profile: String? = "Profile 1",
                  topLevel: Bool = true, folder: Bool = true, chromium: Bool = false) -> Bool {
            LegacySpaceDecisions.isSpaceRoot(facts, spaceId: space, profileId: profile, isTopLevel: topLevel,
                                             isFolder: folder, isCreatedByChromium: chromium)
        }
        XCTAssertTrue(root(facts))
        XCTAssertFalse(root(facts, profile: "Default"))
        XCTAssertFalse(root(facts, space: "gone"))
        XCTAssertFalse(root(facts, topLevel: false))
        XCTAssertFalse(root(facts, folder: false))
        XCTAssertFalse(root(facts, chromium: true))
        XCTAssertFalse(root(facts, space: nil))
        // Not loaded: every tagged top-level folder stays protected.
        XCTAssertTrue(root(nil, space: "gone"))
        XCTAssertFalse(root(nil, topLevel: false))
    }

    func testThePinScopeOwnersAreTheSpacesAndNoneBeforeTheyAreKnown() {
        XCTAssertEqual(LegacySpaceDecisions.spaceScopeOwners(facts), facts)
        XCTAssertNil(LegacySpaceDecisions.spaceScopeOwners(nil))
    }

    func testAWaitForANewSpaceEndsWhenItIsKnownOrAtItsTimeout() async {
        let snapshot = LegacySpaceFactsSnapshot(nil)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
            snapshot.replace([LegacySpaceFact(spaceId: "new", profileId: "Default")])
        }
        let known = await snapshot.waitUntilKnown("new", timeout: .seconds(5))
        XCTAssertTrue(known)
        let start = ContinuousClock.now
        let missing = await snapshot.waitUntilKnown("other", timeout: .milliseconds(150))
        XCTAssertFalse(missing)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(150))
    }

    func testTheSnapshotIsReadSafelyWhileItIsReplaced() {
        let snapshot = LegacySpaceFactsSnapshot()
        let rounds = 2_000
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            for round in 0..<rounds {
                if worker == 0 {
                    snapshot.replace(round.isMultiple(of: 2) ? nil : [LegacySpaceFact(spaceId: "s\(round)", profileId: "p")])
                } else if let read = snapshot.spaceFacts() {
                    // A read is always one whole replacement.
                    XCTAssertEqual(read.count, 1)
                }
            }
        }
        snapshot.replace(facts)
        XCTAssertEqual(snapshot.spaceFacts(), facts)
    }
}

@MainActor
final class LegacySpaceFactsFollowTests: XCTestCase {
    func testTheFactsFollowTheReadModelAndADeletedSpaceDisappears() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        let snapshot = LegacySpaceFactsSnapshot([LegacySpaceFact(spaceId: "stale", profileId: "x")])
        let follow = snapshot.follow(models.eraseToAnyPublisher())
        // No model: not loaded.
        XCTAssertNil(snapshot.spaceFacts())
        let model = DataCoreReadModel(session: store.session)
        models.send(model)
        // A model before its first snapshot: not loaded.
        XCTAssertNil(snapshot.spaceFacts())
        model.start()
        await eventually { snapshot.spaceFacts() == [LegacySpaceFact(spaceId: "default-space", profileId: "Default")] }
        let made = try await store.session.execute(operation: UUID(), createSpace("Work"))
        guard case .spaceCreated(let work)? = made.kind else { return XCTFail("\(made)") }
        await eventually { snapshot.spaceFacts()?.map(\.spaceId) == ["default-space", work.id] }
        // A deleted Space disappears (deleted here without windows to take off).
        let windows = FakeWindows()
        let effects = DataCoreEffects(answers: store.session, endpoint: endpoint(token: nil),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      spaces: DataCoreSpaceEffects(windows: windows))
        store.session.onEffect { effects.handle($0) }
        let deletion = try await store.session.deleteSpace(operation: UUID(), space: work.id)
        XCTAssertEqual(deletion.state, .deleted)
        await eventually { snapshot.spaceFacts()?.map(\.spaceId) == ["default-space"] }
        // The mount's close: not loaded again.
        models.send(nil)
        XCTAssertNil(snapshot.spaceFacts())
        follow.cancel()
        effects.closeStreams()
        model.end()
        await store.close()
    }
}
