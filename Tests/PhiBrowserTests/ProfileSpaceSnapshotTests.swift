// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import XCTest
@testable import Phi

@MainActor
final class ProfileSpaceSnapshotTests: XCTestCase {
    func testDefaultProfileCountsEvenWithNoOpenWindowAndAgentProfilesAreExcluded() {
        let initial = PhiBrowserProfile(profileId: "Default", displayName: "Default",
                                        isLoaded: false, isInUse: false)
        let agent = PhiBrowserProfile(profileId: "agent-test", displayName: PhiPreferences.AgentSpaces.agentFallbackProfileName,
                                      isLoaded: true, isInUse: true)
        let agentOnly = PhiBrowserProfile(profileId: UUID().uuidString, displayName: "Research",
                                          isLoaded: true, isInUse: true)
        XCTAssertEqual(ProfileManager.userAssignableProfiles(in: [initial], agentOnly: []), [initial])
        XCTAssertEqual(
            ProfileManager.userAssignableProfiles(in: [initial, agent, agentOnly],
                                                  agentOnly: [agentOnly.profileId]),
            [initial]
        )
    }

    func testDefaultAndOrdinarySpacesCountAcrossProfiles() {
        let initial = space(LocalStore.defaultSpaceId)
        XCTAssertEqual(SpaceManager.userSpaceCountForAnalytics(in: [initial], hidden: []), 1)
        let work = space("work", profile: "Profile 1")
        XCTAssertEqual(SpaceManager.userSpaceCountForAnalytics(in: [initial, work], hidden: []), 2)
    }

    func testInternalAndHiddenSpacesDoNotIncreaseTheCount() {
        let temporary = space("agent", name: AgentSpaceManager.agentSpaceName(1),
                              color: AgentSpaceManager.spaceColorHex, icon: AgentSpaceManager.spaceIconName)
        let persistent = space("persistent", name: "task-id", color: AgentSpaceManager.persistentSpaceColorHex,
                               icon: AgentSpaceManager.spaceIconName)
        let spaces = [space(LocalStore.defaultSpaceId), space("hidden"), space("space.incognito.2"),
                      temporary, persistent]
        XCTAssertEqual(SpaceManager.userSpaceCountForAnalytics(in: spaces, hidden: ["hidden"]), 1)
    }

    private func space(_ id: String, profile: String = "Default", name: String = "Personal",
                       color: String = "#3A6FF8", icon: String = "emoji:1F680") -> Space {
        Space(spaceId: id, profileId: profile, name: name, colorHex: color, iconName: icon, sortOrder: 0)
    }
}

/// The reporting rules of `profile_space_snapshot`, on a clock the test
/// advances by hand.
@MainActor
final class ProfileSpaceSnapshotReportingTests: XCTestCase {
    private let account = UUID()
    private let otherAccount = UUID()

    func testAReadingIsReportedOnceItHasSettled() {
        let harness = Harness(store: account)
        harness.readings.send(nil)
        harness.settle()
        XCTAssertEqual(harness.reported, [])

        harness.read(account, profiles: 1, spaces: 1)
        harness.scheduler.advance(by: .seconds(1))
        XCTAssertEqual(harness.reported, [])
        harness.scheduler.advance(by: .seconds(1))
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1)])
    }

    /// An unbind publishes an unready reading; it must not withdraw the
    /// reading that is already settling.
    func testAnUnreadyReadingDoesNotWithdrawTheOneSettling() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 1)
        harness.readings.send(nil)
        harness.settle()
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1)])
    }

    func testEqualCountsAreReportedOncePerStore() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 1)
        harness.settle()
        harness.read(account, profiles: 1, spaces: 1)
        harness.settle()
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1)])
    }

    /// The lists republish on every rename, reorder and activation. With the
    /// counts unchanged, none of that may push the report back.
    func testARepeatedReadingDoesNotRestartTheSettle() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 3)
        harness.scheduler.advance(by: .seconds(1))
        harness.read(account, profiles: 1, spaces: 3)
        harness.scheduler.advance(by: .seconds(1))
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 3)])
    }

    func testABurstReportsWhereItEnds() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 1)
        harness.settle()

        harness.read(account, profiles: 1, spaces: 2)
        harness.scheduler.advance(by: .seconds(1))
        harness.read(account, profiles: 1, spaces: 3)
        harness.scheduler.advance(by: .seconds(1))
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1)])
        harness.scheduler.advance(by: .seconds(1))
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1), snapshot(account, 1, 3)])

        // A create undone by a delete ends on the reported counts.
        harness.read(account, profiles: 1, spaces: 4)
        harness.read(account, profiles: 1, spaces: 3)
        harness.settle()
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1), snapshot(account, 1, 3)])
    }

    func testAnotherStoreStartsANewBaseline() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 1)
        harness.settle()

        harness.currentStore = otherAccount
        harness.read(otherAccount, profiles: 1, spaces: 1)
        harness.settle()
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 1), snapshot(otherAccount, 1, 1)])
    }

    func testAReadingIsDroppedWhenItsStoreIsNoLongerCurrent() {
        let harness = Harness(store: account)
        harness.read(account, profiles: 1, spaces: 2)
        harness.currentStore = otherAccount
        harness.settle()
        XCTAssertEqual(harness.reported, [])

        // Coming back publishes an unready reading first (the unbind, then
        // the rebind's seed), so the same counts are taken again.
        harness.currentStore = account
        harness.readings.send(nil)
        harness.read(account, profiles: 1, spaces: 2)
        harness.settle()
        XCTAssertEqual(harness.reported, [snapshot(account, 1, 2)])
    }

    func testASignedInAccountWaitsForItsOwnSyncTable() {
        XCTAssertFalse(ProfileSpaceSnapshot.knowsHiddenSpaces(
            of: "user", signedInAccountID: "user", syncTableAccountID: nil))
        XCTAssertFalse(ProfileSpaceSnapshot.knowsHiddenSpaces(
            of: "user", signedInAccountID: "user", syncTableAccountID: "previous"))
        XCTAssertTrue(ProfileSpaceSnapshot.knowsHiddenSpaces(
            of: "user", signedInAccountID: "user", syncTableAccountID: "user"))
    }

    func testGuestDataHasNoSyncTableToWaitFor() {
        XCTAssertTrue(ProfileSpaceSnapshot.knowsHiddenSpaces(
            of: "guest", signedInAccountID: nil, syncTableAccountID: nil))
    }

    private func snapshot(_ store: UUID, _ profiles: Int, _ spaces: Int) -> ProfileSpaceSnapshot {
        ProfileSpaceSnapshot(storeID: store, profiles: profiles, spaces: spaces)
    }
}

private final class Harness {
    static let settleInterval: DispatchQueue.SchedulerTimeType.Stride = .seconds(2)

    let scheduler = ManualScheduler()
    let readings = PassthroughSubject<ProfileSpaceSnapshot?, Never>()
    var currentStore: UUID
    private(set) var reported: [ProfileSpaceSnapshot] = []
    private var observation: AnyCancellable?

    init(store: UUID) {
        currentStore = store
        observation = ProfileSpaceSnapshot
            .reportable(from: readings, settlingFor: Self.settleInterval, on: scheduler,
                        isCurrentStore: { [unowned self] in $0 == self.currentStore })
            .sink { [unowned self] in self.reported.append($0) }
    }

    func read(_ store: UUID, profiles: Int, spaces: Int) {
        readings.send(ProfileSpaceSnapshot(storeID: store, profiles: profiles, spaces: spaces))
    }

    func settle() {
        scheduler.advance(by: Self.settleInterval)
    }
}

/// A Combine scheduler whose clock moves only when the test advances it.
/// Repeating work fires once: `debounce` cancels its timer after the first
/// tick, and nothing else is scheduled here.
private final class ManualScheduler: Scheduler {
    typealias SchedulerTimeType = DispatchQueue.SchedulerTimeType
    typealias SchedulerOptions = Never

    private(set) var now = DispatchQueue.SchedulerTimeType(.now())
    let minimumTolerance: SchedulerTimeType.Stride = .zero
    private var pending: [(id: Int, due: SchedulerTimeType, action: () -> Void)] = []
    private var nextID = 0

    func schedule(options: Never?, _ action: @escaping () -> Void) {
        enqueue(due: now, action)
    }

    func schedule(after date: SchedulerTimeType, tolerance: SchedulerTimeType.Stride,
                  options: Never?, _ action: @escaping () -> Void) {
        enqueue(due: date, action)
    }

    func schedule(after date: SchedulerTimeType, interval: SchedulerTimeType.Stride,
                  tolerance: SchedulerTimeType.Stride, options: Never?,
                  _ action: @escaping () -> Void) -> Cancellable {
        let id = enqueue(due: date, action)
        return AnyCancellable { [weak self] in self?.pending.removeAll { $0.id == id } }
    }

    func advance(by stride: SchedulerTimeType.Stride) {
        now = now.advanced(by: stride)
        while let next = pending.filter({ $0.due <= now }).min(by: { $0.due < $1.due }) {
            pending.removeAll { $0.id == next.id }
            next.action()
        }
    }

    @discardableResult
    private func enqueue(due: SchedulerTimeType, _ action: @escaping () -> Void) -> Int {
        nextID += 1
        pending.append((nextID, due, action))
        return nextID
    }
}
