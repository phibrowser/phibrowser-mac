// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// Synthetic windows: which Spaces show a window, whether the windows are the
/// mount's, and how a hide ends.
final class FakeWindows: DataCoreSpaceWindows, @unchecked Sendable {
    enum Hide { case leaves, fails, staysShown, neverEnds }

    private let lock = NSLock()
    var current = true
    var importingAnswer: Bool? = false
    var shown: Set<String> = []
    var observable = true
    var hide: Hide = .leaves
    private var _hides: [String] = []
    var hides: [String] { lock.withLock { _hides } }

    func isCurrent() async -> Bool { lock.withLock { current } }
    func importing() async -> Bool? { lock.withLock { importingAnswer } }
    func showsSpace(_ space: String) async -> Bool? {
        lock.withLock { observable ? shown.contains(space) : nil }
    }

    func takeWindowsOff(_ space: String) async -> Bool {
        let hide = lock.withLock { () -> Hide in
            _hides.append(space)
            return self.hide
        }
        switch hide {
        case .leaves:
            _ = lock.withLock { shown.remove(space) }
            return true
        case .fails:
            return false
        case .staysShown:
            return true
        case .neverEnds:
            try? await Task.sleep(for: .seconds(60))
            return true
        }
    }
}

func observeSpaceEffect(_ space: String) -> Phi_Host_V1_Effect {
    var effect = Phi_Host_V1_Effect()
    effect.token = token(serial: 50)
    effect.observeSpace.space = space
    return effect
}

func hideSpaceEffect(_ space: String, lookup: Bool = false) -> Phi_Host_V1_Effect {
    var effect = Phi_Host_V1_Effect()
    effect.token = token(serial: 51)
    effect.hideSpace.operation = Data(repeating: 9, count: 16)
    effect.hideSpace.space = space
    effect.hideSpace.profile = "Default"
    effect.hideSpace.lookup = lookup
    return effect
}

final class SpaceEffectTests: XCTestCase {
    func testObservingASpace() async {
        let windows = FakeWindows()
        let effects = DataCoreSpaceEffects(windows: windows)
        var answer = await effects.answer(observeSpaceEffect("s1"))
        XCTAssertEqual(answer, observeSpaceEffect("s1").spacePresent(importing: false))
        windows.importingAnswer = true
        answer = await effects.answer(observeSpaceEffect("s1"))
        XCTAssertEqual(answer.spaceObserved.kind, .present(answer.spaceObserved.present))
        XCTAssertTrue(answer.spaceObserved.present.importing)
        // An import that the app cannot read, and another account's windows.
        windows.importingAnswer = nil
        answer = await effects.answer(observeSpaceEffect("s1"))
        XCTAssertEqual(answer, observeSpaceEffect("s1").spaceUnavailable())
        windows.importingAnswer = false
        windows.current = false
        answer = await effects.answer(observeSpaceEffect("s1"))
        XCTAssertEqual(answer, observeSpaceEffect("s1").spaceUnavailable())
    }

    func testAHideIsHiddenOnlyWhenNoWindowIsLeft() async {
        let windows = FakeWindows()
        windows.shown = ["s1"]
        let effects = DataCoreSpaceEffects(windows: windows, deadline: .milliseconds(200))
        let hidden = await effects.answer(hideSpaceEffect("s1"))
        XCTAssertEqual(hidden.spaceHidden.outcome, .hidden)
        XCTAssertEqual(windows.hides, ["s1"])
        // A retreat that fails, windows that stay, and a hide past its
        // deadline cannot tell; none is "not hidden".
        for (hide, space) in [(FakeWindows.Hide.fails, "s2"), (.staysShown, "s3"), (.neverEnds, "s4")] {
            windows.hide = hide
            windows.shown.insert(space)
            let answer = await effects.answer(hideSpaceEffect(space))
            XCTAssertEqual(answer.spaceHidden.outcome, .unknown, "\(hide)")
        }
        // Another account's windows are not taken off.
        windows.current = false
        windows.hide = .leaves
        let other = await effects.answer(hideSpaceEffect("s2"))
        XCTAssertEqual(other.spaceHidden.outcome, .unknown)
        XCTAssertEqual(windows.hides, ["s1", "s2", "s3", "s4"])
    }

    func testALookupAnswersFromWhatShowsNow() async {
        let windows = FakeWindows()
        let effects = DataCoreSpaceEffects(windows: windows, deadline: .milliseconds(200))
        // No window shows the Space: the windows left.
        var answer = await effects.answer(hideSpaceEffect("s1", lookup: true))
        XCTAssertEqual(answer.spaceHidden.outcome, .hidden)
        XCTAssertEqual(windows.hides, [])
        // A window still shows it: the app takes them off now.
        windows.shown = ["s1"]
        answer = await effects.answer(hideSpaceEffect("s1", lookup: true))
        XCTAssertEqual(answer.spaceHidden.outcome, .hidden)
        XCTAssertEqual(windows.hides, ["s1"])
        // The app cannot see its windows: it cannot tell.
        windows.observable = false
        answer = await effects.answer(hideSpaceEffect("s1", lookup: true))
        XCTAssertEqual(answer.spaceHidden.outcome, .unknown)
    }

    func testTheEffectsRouteTheSpaceEffects() async throws {
        let windows = FakeWindows()
        let answers = FakeAnswers()
        let effects = DataCoreEffects(answers: answers, endpoint: endpoint(),
                                      transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                      deviceKeys: MemoryDeviceKeys(key: nil),
                                      streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                      spaces: DataCoreSpaceEffects(windows: windows))
        effects.handle(observeSpaceEffect("s1"))
        await eventually { answers.completions.count == 1 }
        XCTAssertEqual(answers.completions.first, observeSpaceEffect("s1").spacePresent(importing: false))
        effects.closeStreams()
    }
}

/// What the app told Chromium.
final class FakeHintSink: DataCoreChromiumHintSink, @unchecked Sendable {
    struct Call: Equatable {
        let account: String
        let profile: String
        let dataTypes: [UInt32]
        let excluding: String
        let userInitiated: Bool?
    }

    private let lock = NSLock()
    var signedIn: String? = "account-1"
    private var _calls: [Call] = []
    var calls: [Call] { lock.withLock { _calls } }

    func isCurrent(accountID: String) async -> Bool { lock.withLock { signedIn == accountID } }

    func notify(accountID: String, profile: String, dataTypes: [UInt32], excludingClient: String,
                userInitiated: Bool?) async {
        lock.withLock {
            _calls.append(Call(account: accountID, profile: profile, dataTypes: dataTypes,
                               excluding: excludingClient, userInitiated: userInitiated))
        }
    }
}

func catchUp(userInitiated: Bool) -> Phi_Host_V1_ChromiumInvalidation {
    var invalidation = Phi_Host_V1_ChromiumInvalidation()
    invalidation.catchUp.userInitiated = userInitiated
    return invalidation
}

func hints(_ profiles: [(String, [UInt32], String)]) -> Phi_Host_V1_ChromiumInvalidation {
    var invalidation = Phi_Host_V1_ChromiumInvalidation()
    invalidation.profiles.profiles = profiles.map { profile, types, excluding in
        var hint = Phi_Host_V1_ChromiumProfileHint()
        hint.profile = profile
        hint.dataTypes = types.map {
            var type = Phi_Host_V1_ChromiumDataType()
            type.id = $0
            return type
        }
        hint.excludingClient = excluding
        return hint
    }
    return invalidation
}

final class ChromiumHintTests: XCTestCase {
    func testHintsAreMappedAsTheLegacyCoordinatorMapsThem() async {
        let sink = FakeHintSink()
        await DataCoreChromiumHints.forward(catchUp(userInitiated: true), accountID: "account-1", sink: sink)
        await DataCoreChromiumHints.forward(catchUp(userInitiated: false), accountID: "account-1", sink: sink)
        await DataCoreChromiumHints.forward(hints([("p-1", [1, 3], "client-a"), ("p-2", [7], "")]),
                                            accountID: "account-1", sink: sink)
        XCTAssertEqual(sink.calls, [
            .init(account: "account-1", profile: "", dataTypes: [], excluding: "", userInitiated: true),
            .init(account: "account-1", profile: "", dataTypes: [], excluding: "", userInitiated: nil),
            .init(account: "account-1", profile: "p-1", dataTypes: [1, 3], excluding: "client-a", userInitiated: nil),
            .init(account: "account-1", profile: "p-2", dataTypes: [7], excluding: "", userInitiated: nil),
        ])
    }

    func testHintsOfAnotherAccountAreDropped() async {
        let sink = FakeHintSink()
        sink.signedIn = "account-2"
        await DataCoreChromiumHints.forward(catchUp(userInitiated: true), accountID: "account-1", sink: sink)
        sink.signedIn = nil
        await DataCoreChromiumHints.forward(hints([("p-1", [1], "")]), accountID: "account-1", sink: sink)
        XCTAssertEqual(sink.calls, [])
    }

    func testTheForwarderKeepsTheOrder() async {
        let sink = FakeHintSink()
        let forwarder = DataCoreChromiumHintForwarder(accountID: "account-1", sink: sink)
        for n in 1...20 {
            forwarder.take(hints([("p-\(n)", [UInt32(n)], "")]))
        }
        await eventually { sink.calls.count == 20 }
        XCTAssertEqual(sink.calls.map(\.profile), (1...20).map { "p-\($0)" })
        forwarder.finish()
    }
}
