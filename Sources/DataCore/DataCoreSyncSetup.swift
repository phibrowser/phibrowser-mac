// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore

/// The core's works of the first-time setup that the app's flow uses
/// (`AccountSession`, ABI 1.38). A protocol so that the hostless witnesses can
/// script answers that a synthetic service cannot produce.
protocol DataCoreSetupWorks: AnyObject, Sendable {
    func inspectSetup() async throws -> Phi_Host_V1_SetupState
    func createAccountKeys(show: (UnsafeRawBufferPointer) throws -> Void) async throws -> Phi_Host_V1_AccountKeysState
    func confirmRecovery(_ code: String) async throws -> Phi_Host_V1_RecoveryOutcome
    func registerDevice(name: String, platform: String) async throws -> Phi_Host_V1_DeviceRegistrationOutcome
    func reviewPairing() async throws -> Phi_Host_V1_PairingReview
    func confirmPairing(choices: Phi_Host_V1_PairingChoices?) async throws -> Phi_Host_V1_PairingOutcome
}

extension AccountSession: DataCoreSetupWorks {}

/// Who may set up and unlock the core's sync (step A4): an account's store in
/// a build with sign-in. The guest's store never syncs, and the open-source
/// build (no sign-in) mounts only the guest's store (`DataCoreAdmission.admits`).
enum DataCoreSyncStart {
    static func allowed(_ owner: DataCoreMountOwner, buildSupportsAuthentication: Bool) -> Bool {
        buildSupportsAuthentication && owner.syncs
    }
}

/// What stops the setup of this version (docs/phi-data-core.md, "The first-time
/// setup"): each needs a later step (A5, the join and the pairing review).
enum DataCoreSetupStop: Equatable, Sendable {
    /// The account's keys were made by another device: this Mac would join.
    case joinRequired
    /// This Mac joined the account earlier and its setup was not finished.
    case joined
    /// The service removed this Mac from the account.
    case revoked
    /// The account holds data of another device, so the pairing has choices.
    case accountHoldsData
}

/// A step that did not go through, with a retry.
enum DataCoreSetupProblem: Equatable, Sendable {
    case notSignedIn
    /// The service did not answer, or not usably.
    case unavailable
    case deviceKeyMissing
    case deviceKeyChanged
    /// Another work of the setup runs.
    case busy
    /// The native Profile list could not be read.
    case profilesUnavailable
    /// An answer this flow does not expect.
    case failed
}

/// The pages of the first-time setup (the page plan is the app's, core open
/// point 24).
enum DataCoreSetupPage: Equatable, Sendable {
    case checking
    case introduction
    /// The recovery code of the new keys. It lives only in this value, so only
    /// while this page shows: leaving the page drops it, and showing it again
    /// asks the core again (the same code while this mount lasts).
    case recoveryCode(String)
    /// The code typed again. `wrongCode` after a code that opens nothing;
    /// `canShowAgain` while the core still holds the code of this mount.
    case confirmCode(wrongCode: Bool, canShowAgain: Bool)
    case working
    case done
    case stop(DataCoreSetupStop)
    case problem(DataCoreSetupProblem)

    /// The page's name for the log. The code never reaches a log.
    var logName: String {
        switch self {
        case .checking: "checking"
        case .introduction: "introduction"
        case .recoveryCode: "recoveryCode"
        case .confirmCode(let wrong, _): wrong ? "confirmCode(wrong)" : "confirmCode"
        case .working: "working"
        case .done: "done"
        case .stop(let stop): "stop(\(stop))"
        case .problem(let problem): "problem(\(problem))"
        }
    }
}

/// The first-time setup of an account that holds no keys (step A3), over the
/// core's works: where it stands, the keys with their recovery code, the
/// confirmation of the code, the registration of this Mac and the pairing of
/// an account that holds nothing of another device. Main actor.
@MainActor
final class DataCoreSetupFlow: ObservableObject {
    @Published private(set) var page: DataCoreSetupPage = .checking
    private let works: DataCoreSetupWorks
    private let deviceName: String
    private let platform: String
    private let note: (String) -> Void
    private let onPaired: () -> Void
    /// Whether this mount's core still holds the code it handed out.
    private var codeWaitsInCore = false

    init(works: DataCoreSetupWorks, deviceName: String, platform: String = "macos",
         note: @escaping (String) -> Void = { _ in }, onPaired: @escaping () -> Void = {}) {
        self.works = works
        self.deviceName = deviceName
        self.platform = platform
        self.note = note
        self.onPaired = onPaired
    }

    /// Asks the core where the setup stands and shows its page; a setup that an
    /// earlier mount left goes on where it stands.
    func start() async {
        show(.checking)
        do {
            let state = try await works.inspectSetup()
            if state.busy { return show(.problem(.busy)) }
            switch state.stage {
            case .notBegun: show(.introduction)
            case .recoveryCode: await createKeys()
            case .confirmRecovery: show(.confirmCode(wrongCode: false, canShowAgain: false))
            case .keysConfirmed, .pairingStaged: await finish()
            case .joined: show(.stop(.joined))
            case .joinRequired: show(.stop(.joinRequired))
            case .revoked: show(.stop(.revoked))
            case .paired: paired()
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// The introduction's Continue: the core makes the keys in memory and hands
    /// out their recovery code. Nothing is written or sent yet.
    func begin() async { await createKeys() }

    /// "I've saved it": the code page closes and its code is dropped.
    func codeSaved() {
        guard case .recoveryCode = page else { return }
        show(.confirmCode(wrongCode: false, canShowAgain: codeWaitsInCore))
    }

    /// Back from the confirmation: the core hands out the same code again.
    func showCodeAgain() async {
        guard case .confirmCode(_, true) = page else { return }
        await createKeys()
    }

    /// The code typed again: with a code that opens the keys, the core creates
    /// them with the service. The caller clears its field.
    func confirm(_ code: String) async {
        guard case .confirmCode(_, let canShowAgain) = page else { return }
        show(.working)
        do {
            switch try await works.confirmRecovery(code) {
            case .confirmed:
                codeWaitsInCore = false
                await finish()
            case .wrongCode: show(.confirmCode(wrongCode: true, canShowAgain: canShowAgain))
            case .nothingToConfirm: await start()
            case .joinRequired: show(.stop(.joinRequired))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// A problem page's Try again: where the setup stands now.
    func retry() async { await start() }

    private func createKeys() async {
        show(.working)
        var code: String?
        do {
            let state = try await works.createAccountKeys { bytes in
                code = String(decoding: bytes, as: UTF8.self)
            }
            switch state {
            case .recoveryCode:
                guard let code, !code.isEmpty else { return show(.problem(.failed)) }
                codeWaitsInCore = true
                show(.recoveryCode(code))
            case .confirmRecovery: show(.confirmCode(wrongCode: false, canShowAgain: false))
            case .confirmed: await finish()
            case .joinRequired: show(.stop(.joinRequired))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .busy: show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    /// Registers this Mac, reviews the account and pairs an account that holds
    /// nothing of another device.
    private func finish() async {
        show(.working)
        do {
            switch try await works.registerDevice(name: deviceName, platform: platform) {
            case .registered: break
            case .nothingToRegister, .confirmRecovery: return await start()
            case .joinRequired: return show(.stop(.joinRequired))
            case .revoked: return show(.stop(.revoked))
            case .notSignedIn: return show(.problem(.notSignedIn))
            case .unavailable: return show(.problem(.unavailable))
            case .deviceKeyMissing: return show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: return show(.problem(.deviceKeyChanged))
            case .busy: return show(.problem(.busy))
            case .unspecified, .UNRECOGNIZED(_): return show(.problem(.failed))
            }
            let review = try await works.reviewPairing()
            switch review.state {
            case .nothingToChoose: break
            case .paired: return paired()
            case .choicesRequired: return show(.stop(.accountHoldsData))
            case .profilesUnavailable: return show(.problem(.profilesUnavailable))
            case .notSignedIn: return show(.problem(.notSignedIn))
            case .unavailable: return show(.problem(.unavailable))
            case .deviceKeyMissing: return show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: return show(.problem(.deviceKeyChanged))
            case .busy: return show(.problem(.busy))
            case .registerDevice, .profileUnresolved, .profileNotCreated, .unspecified, .UNRECOGNIZED(_):
                return show(.problem(.failed))
            }
            switch try await works.confirmPairing(choices: nil) {
            case .paired: paired()
            case .choicesRequired: show(.stop(.accountHoldsData))
            case .profilesUnavailable: show(.problem(.profilesUnavailable))
            case .notSignedIn: show(.problem(.notSignedIn))
            case .unavailable: show(.problem(.unavailable))
            case .deviceKeyMissing: show(.problem(.deviceKeyMissing))
            case .deviceKeyChanged: show(.problem(.deviceKeyChanged))
            case .busy: show(.problem(.busy))
            case .nothingReviewed, .registerDevice, .choicesIncomplete, .choicesRefused, .profileUnresolved,
                 .profileNotCreated, .choicesDiffer, .unspecified, .UNRECOGNIZED(_):
                show(.problem(.failed))
            }
        } catch {
            fail(error)
        }
    }

    private func paired() {
        codeWaitsInCore = false
        show(.done)
        onPaired()
    }

    private func fail(_ error: Error) {
        // The type only: an error of a work carries no code, but nothing of
        // it is needed here.
        note("[DataCoreSetup] a work failed: \(type(of: error))")
        show(.problem(.failed))
    }

    private func show(_ next: DataCoreSetupPage) {
        page = next
        note("[DataCoreSetup] page \(next.logName)")
    }
}
