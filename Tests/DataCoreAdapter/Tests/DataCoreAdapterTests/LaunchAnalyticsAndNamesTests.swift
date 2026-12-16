// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

@testable import DataCoreAdapter
import Foundation
import PhiDataCore
import XCTest

/// C1: the launch snapshot reports what the core said about the last mount,
/// never the legacy key layer's cached values.
final class LaunchAnalyticsTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "data-core-launch-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// Values that the legacy key layer cached before step A2.
    private func seedLegacy() {
        defaults.set(true, forKey: "metrics.sync.enabled")
        defaults.set(4, forKey: "metrics.sync.activeDeviceCount")
        defaults.set(["a", "b"], forKey: "metrics.sync.accountProfileUuids")
        defaults.set(["a": true, "b": false], forKey: "metrics.sync.profileDefaultFlags")
    }

    func testStaleLegacyCachesAreNeverReported() {
        seedLegacy()
        let properties = DataCoreLaunchAnalytics.snapshotProperties(defaults: defaults)
        XCTAssertEqual(properties as NSDictionary, ["sync_enabled": false])
    }

    func testTheSnapshotReportsOnlyWhetherTheLastMountWasPaired() {
        seedLegacy()
        DataCoreLaunchAnalytics.record(paired: true, defaults: defaults)
        XCTAssertEqual(DataCoreLaunchAnalytics.snapshotProperties(defaults: defaults) as NSDictionary,
                       ["sync_enabled": true])
        // The legacy caches are gone with the first mirror.
        for key in DataCoreLaunchAnalytics.legacyDefaultsKeys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        DataCoreLaunchAnalytics.record(paired: false, defaults: defaults)
        XCTAssertEqual(DataCoreLaunchAnalytics.snapshotProperties(defaults: defaults) as NSDictionary,
                       ["sync_enabled": false])
        DataCoreLaunchAnalytics.record(paired: true, defaults: defaults)
        DataCoreLaunchAnalytics.reset(defaults: defaults)
        XCTAssertEqual(DataCoreLaunchAnalytics.snapshotProperties(defaults: defaults) as NSDictionary,
                       ["sync_enabled": false])
    }

    func testEachStateAndUnlockAnswerSaysWhatItKnows() {
        let states: [DataCoreSyncState: Bool?] = [
            .notStarted: nil, .unlocking: true, .resolving: true, .ready: true, .waiting: true,
            .notSignedIn: true, .deviceKeyMissing: true, .needsJoin: false, .stopped: false,
            .deviceKeyUnavailable: true,
        ]
        XCTAssertEqual(Set(states.keys), Set(DataCoreSyncState.allCases))
        for (state, paired) in states {
            XCTAssertEqual(DataCoreLaunchAnalytics.paired(state), paired, "\(state)")
        }
        XCTAssertEqual(DataCoreLaunchAnalytics.paired(Phi_Host_V1_SyncUnlockStart.started), true)
        XCTAssertEqual(DataCoreLaunchAnalytics.paired(Phi_Host_V1_SyncUnlockStart.notEnrolled), false)
        XCTAssertNil(DataCoreLaunchAnalytics.paired(Phi_Host_V1_SyncUnlockStart.unspecified))
    }
}

/// C4: the suffix rule of a taken Profile name, which the legacy
/// `SyncKeyController.uniqueDisplayName` now calls.
final class ProfileNameRuleTests: XCTestCase {
    func testAFreeNameStandsAndATakenOneGetsTheFirstFreeSuffix() {
        XCTAssertEqual(DataCoreProfileNames.unique(basedOn: "Work") { _ in false }, "Work")
        let taken: Set<String> = ["Work", "Work (2)", "Work (3)"]
        XCTAssertEqual(DataCoreProfileNames.unique(basedOn: "Work") { taken.contains($0) }, "Work (4)")
    }

    func testFiftySuffixesTakenFallBackToARandomOne() {
        let name = DataCoreProfileNames.unique(basedOn: "Work") { $0 == "Work" || $0.hasPrefix("Work (") && $0.count <= 9 }
        XCTAssertTrue(name.hasPrefix("Work ("), name)
        XCTAssertEqual(name.count, "Work (abcd)".count, name)
    }
}
