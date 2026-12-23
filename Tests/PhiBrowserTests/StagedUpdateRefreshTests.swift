// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
import XCTest
@testable import Phi

final class UpdateFeedProbeTests: XCTestCase {
    private func appcast(_ items: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>
            <title>Phi Update</title>
            \(items)
          </channel>
        </rss>
        """.utf8)
    }

    private func item(version: String, extra: String = "", enclosure: Bool = true) -> String {
        """
        <item>
          <title>build \(version)</title>
          <sparkle:version>\(version)</sparkle:version>
          <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
          \(extra)
          \(enclosure ? "<enclosure url=\"https://example.invalid/Phi_\(version).zip\" length=\"1\" type=\"application/zip\" sparkle:version=\"\(version)\" />" : "")
          <sparkle:deltas>
            <enclosure url="https://example.invalid/a.delta" sparkle:deltaFrom="1" sparkle:version="9999" length="1" />
          </sparkle:deltas>
        </item>
        """
    }

    func testReadsTheBuildNumberOfTheFeedShapePhiPublishes() {
        let data = appcast(item(version: "1135"))
        XCTAssertEqual(UpdateFeedProbe.newestVersion(inAppcast: data, systemVersion: "15.1.0"), "1135")
    }

    func testPicksTheNewestOfSeveralItemsByBuildOrderNotTextOrder() {
        let data = appcast(item(version: "998") + item(version: "1135") + item(version: "1128"))
        XCTAssertEqual(UpdateFeedProbe.newestVersion(inAppcast: data, systemVersion: "14.0.0"), "1135")
    }

    func testIgnoresABuildThisSystemCannotInstall() {
        let tooNew = item(version: "1200", extra: "<sparkle:minimumSystemVersion>16.0</sparkle:minimumSystemVersion>")
        let tooOld = item(version: "1300", extra: "<sparkle:maximumSystemVersion>13.9</sparkle:maximumSystemVersion>")
        let data = appcast(tooNew + tooOld + item(version: "1135"))
        XCTAssertEqual(UpdateFeedProbe.newestVersion(inAppcast: data, systemVersion: "15.1.0"), "1135")
    }

    func testIgnoresBuildsBehindAGateItDoesNotJudge() {
        let gates = [
            "<sparkle:channel>beta</sparkle:channel>",
            "<sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>",
            "<sparkle:minimumUpdateVersion>1000</sparkle:minimumUpdateVersion>",
            "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>",
            "<sparkle:informationalUpdate />",
        ]
        for gate in gates {
            let data = appcast(item(version: "1200", extra: gate) + item(version: "1135"))
            XCTAssertEqual(UpdateFeedProbe.newestVersion(inAppcast: data, systemVersion: "15.1.0"), "1135", gate)
        }
    }

    func testIgnoresAnItemWithNothingToDownload() {
        let data = appcast(item(version: "1200", enclosure: false) + item(version: "1135"))
        XCTAssertEqual(UpdateFeedProbe.newestVersion(inAppcast: data, systemVersion: "15.1.0"), "1135")
    }

    func testAnUnreadableFeedHasNoNewestBuild() {
        XCTAssertNil(UpdateFeedProbe.newestVersion(inAppcast: Data("<html>502".utf8), systemVersion: "15.1.0"))
        XCTAssertNil(UpdateFeedProbe.newestVersion(inAppcast: appcast(""), systemVersion: "15.1.0"))
    }

    func testComparesBuildNumbersNumerically() {
        XCTAssertTrue(UpdateFeedProbe.isVersion("1135", newerThan: "998"))
        XCTAssertFalse(UpdateFeedProbe.isVersion("1135", newerThan: "1135"))
        XCTAssertFalse(UpdateFeedProbe.isVersion("1128", newerThan: "1135"))
    }
}

@MainActor
final class StagedUpdateRefreshTests: XCTestCase {
    private func refresh(feed newest: String?) -> StagedUpdateRefresh {
        StagedUpdateRefresh { newest }
    }

    /// Drops build 1128 for 1135 and ends the cycle of the dropping reply.
    private func droppedRefresh(userInitiated: Bool = true) async -> StagedUpdateRefresh {
        let refresh = refresh(feed: "1135")
        let decision = await refresh.decide(version: "1128", userInitiated: userInitiated)
        XCTAssertEqual(decision, .replace)
        refresh.cycleFound(version: "1128")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .probe)
        return refresh
    }

    func testOffersTheHeldUpdateWhenTheFeedHasNothingNewer() async {
        let refresh = refresh(feed: "1128")
        let decision = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertEqual(decision, .present)
        XCTAssertFalse(refresh.isReplacing)
        XCTAssertNil(refresh.cycleEnded(resumeFailed: false))
    }

    func testOffersTheHeldUpdateWhenTheFeedCannotBeRead() async {
        let refresh = refresh(feed: nil)
        let decision = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertEqual(decision, .present)
        XCTAssertNil(refresh.cycleEnded(resumeFailed: false))
    }

    func testChecksForTheNewestBuildOnceSparkleStopsResumingTheDroppedOne() async {
        let refresh = await droppedRefresh()
        XCTAssertTrue(refresh.isReplacing)

        // The probe read the feed: the dropped installer is gone.
        refresh.cycleFound(version: "1135")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .check(userInitiated: true))

        // The cycle of that check ends the replacement.
        XCTAssertNil(refresh.cycleEnded(resumeFailed: false))
        XCTAssertFalse(refresh.isReplacing)
    }

    func testAReminderThatWasNotAskedForIsReplacedInTheBackground() async {
        let refresh = await droppedRefresh(userInitiated: false)
        refresh.cycleFound(version: "1135")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .check(userInitiated: false))
    }

    func testProbesAgainWhileSparkleStillResumesTheDroppedInstaller() async {
        let refresh = await droppedRefresh()
        refresh.cycleFound(version: "1128")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .probe)
    }

    func testProbesAgainWhenTheInstallerExitsWhileSparkleIsAskingIt() async {
        let refresh = await droppedRefresh()
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: true), .probe)
    }

    func testChecksWhenTheProbeFindsNothingOrCannotReachTheFeed() async {
        // No resumed installer and no build found: the real check reports why.
        let refresh = await droppedRefresh()
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .check(userInitiated: true))
    }

    func testAFoundBuildDoesNotCarryOverToTheNextCycle() async {
        let refresh = await droppedRefresh()
        refresh.cycleFound(version: "1128")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .probe)
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .check(userInitiated: true))
    }

    /// Ends probe cycles that still resume build 1128 until the replacement is
    /// abandoned, and returns the step of the last one.
    private func exhaustProbes(_ refresh: StagedUpdateRefresh) -> StagedUpdateRefresh.Step? {
        // `droppedRefresh` has started the first probe.
        for _ in 1..<StagedUpdateRefresh.maximumProbes {
            refresh.cycleFound(version: "1128")
            XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .probe)
        }
        refresh.cycleFound(version: "1128")
        return refresh.cycleEnded(resumeFailed: false)
    }

    func testOffersTheHeldUpdateWhenTheDroppedInstallerNeverGoesAway() async {
        let refresh = await droppedRefresh()
        XCTAssertEqual(exhaustProbes(refresh), .offerHeld)
        XCTAssertFalse(refresh.isReplacing)

        // The feed still lists the newer build, but the held one stays installable.
        let again = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertEqual(again, .present)
        XCTAssertFalse(refresh.isReplacing)
    }

    func testKeepsQuietWhenAReminderCouldNotBeReplaced() async {
        let refresh = await droppedRefresh(userInitiated: false)
        XCTAssertNil(exhaustProbes(refresh))
        let again = await refresh.decide(version: "1128", userInitiated: false)
        XCTAssertEqual(again, .present)
    }

    func testOnlyTheDroppingReplyCountsAsDroppingTheHeldUpdate() async {
        let refresh = refresh(feed: "1135")
        _ = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertTrue(refresh.isDroppingHeldUpdate)

        // From the first probe on, a skip is the user's own.
        refresh.cycleFound(version: "1128")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .probe)
        XCTAssertFalse(refresh.isDroppingHeldUpdate)
        refresh.cycleFound(version: "1135")
        XCTAssertEqual(refresh.cycleEnded(resumeFailed: false), .check(userInitiated: true))
        XCTAssertTrue(refresh.isReplacing)
        XCTAssertFalse(refresh.isDroppingHeldUpdate)
    }

    func testDoesNotStartAReplacementWhenTheOfferEndedWhileTheFeedWasRead() async {
        var refresh: StagedUpdateRefresh!
        refresh = StagedUpdateRefresh {
            // Sparkle ends the cycle before the feed answers.
            XCTAssertNil(refresh.cycleEnded(resumeFailed: false))
            return "1135"
        }
        let decision = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertEqual(decision, .present)
        XCTAssertFalse(refresh.isReplacing)
    }

    func testOffersNothingWhileTheSameUpdateIsBeingDropped() async {
        let refresh = await droppedRefresh()
        let again = await refresh.decide(version: "1128", userInitiated: true)
        XCTAssertEqual(again, .wait)
        XCTAssertTrue(refresh.isReplacing)
    }
}
#endif
