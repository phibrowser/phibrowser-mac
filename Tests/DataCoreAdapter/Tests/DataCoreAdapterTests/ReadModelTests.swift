// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Combine
import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// A real session of the core on a temporary store.
final class TemporaryStore {
    let directory: URL
    let session: AccountSession

    /// In `directory`, or in a new temporary one.
    init(account: String = "synthetic-account", in place: URL? = nil) async throws {
        directory = place ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-read-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var request = Phi_Host_V1_OpenRequest()
        request.controlDirectory = try CoreClient.resolvedPath(directory)
        request.backendIdentity = "staging"
        request.accountStorageID = account
        request.dataFile = "data.sqlite"
        request.noLegacySource = true
        session = try await AccountSession.open(request)
    }

    /// The first rows of an empty account: the Profile `Default` (or the
    /// native `profiles`, as the app gives them) and the default Space, with
    /// the host's ten settings.
    func writeFirstRows(profiles: [DataCoreNativeProfile] = [DataCoreNativeProfile(id: "Default", name: "Person 1")])
        async throws {
        let outcome = try await session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = profiles.map(\.message)
            $0.initializeAccount.owner = "Default"
            $0.initializeAccount.rootTitle = "Bookmarks"
            func captured(_ key: Phi_Host_V1_SettingKey,
                          _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
                var setting = Phi_Host_V1_EditSetting()
                setting.key = key
                fill(&setting)
                return setting
            }
            $0.initializeAccount.preferences = [
                captured(.openNewTabPageOnCmdT) { $0.boolean = true },
                captured(.alwaysShowURLPath) { $0.boolean = false },
                captured(.alwaysShowBookmarkBar) { $0.boolean = false },
                captured(.showBookmarkBarOnNewTabPage) { $0.boolean = true },
                captured(.suppressCloseIncognitoSpaceWarning) { $0.boolean = false },
                captured(.layoutMode) { $0.text = "balanced" },
                captured(.autoPictureInPictureMode) { $0.text = "normal" },
                captured(.appearance) { $0.integer = 0 },
                captured(.theme) { $0.text = "default" },
                captured(.selectionTint) { $0.boolean = true },
                captured(.newTabsAtTop) { $0.boolean = false },
            ]
        }
        guard case .changed? = outcome.kind else {
            XCTFail("first rows: \(outcome)")
            return
        }
    }

    func close() async {
        _ = try? await session.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A command that creates a Space of `Default` named `name`.
func createSpace(_ name: String) -> (inout Phi_Host_V1_Command) -> Void {
    { command in
        command.createSpace.profile = "Default"
        command.createSpace.name = name
        command.createSpace.colorHex = "#3A6FF8"
        command.createSpace.iconName = "phi:phi-icon-view-grid-add"
        command.createSpace.rootTitle = "Bookmarks"
    }
}

@MainActor
final class ReadModelTests: XCTestCase {
    private func loaded(_ model: DataCoreReadModel) async {
        await eventually { DataCoreReadModel.families.allSatisfy { model.isLoaded($0) } }
    }

    func testNotLoadedDiffersFromNoRowsYet() async throws {
        let store = try await TemporaryStore()
        let model = DataCoreReadModel(session: store.session)
        // Before the first load nothing is loaded.
        XCTAssertFalse(model.isLoaded(.spaces))
        XCTAssertNil(model.spaces)
        model.start()
        await loaded(model)
        // Loaded and empty: the account has no rows yet.
        XCTAssertEqual(model.spaces?.spaces, [])
        XCTAssertEqual(model.profiles?.profiles, [])
        // The default role names its Space before the strip holds it.
        XCTAssertEqual(model.spaces?.defaultSpace, "default-space")
        // The first rows arrive through the change that they announce.
        try await store.writeFirstRows()
        await eventually { model.spaces?.spaces.isEmpty == false }
        XCTAssertEqual(model.spaces?.spaces.map(\.id), ["default-space"])
        XCTAssertEqual(model.spaces?.defaultSpace, "default-space")
        XCTAssertEqual(model.profiles?.profiles,
                       [DataCoreProfileValue(id: "Default", displayName: "Person 1", available: true)])
        await eventually { model.settings?.settings.count == 11 }
        model.end()
        await store.close()
    }

    /// The Profiles' values carry the store's device-only mark (core ABI
    /// 1.63, `ProfileRow.device_only`), as the first rows' marked list asked.
    func testTheProfileValuesCarryTheDeviceOnlyMark() async throws {
        let store = try await TemporaryStore()
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await loaded(model)
        try await store.writeFirstRows(profiles: [
            DataCoreNativeProfile(id: "Default", name: "Person 1"),
            DataCoreNativeProfile(id: "Profile 2", name: "Helper", deviceOnly: true),
        ])
        await eventually { model.profiles?.profiles.count == 2 }
        let values = Dictionary(uniqueKeysWithValues: (model.profiles?.profiles ?? []).map { ($0.id, $0) })
        XCTAssertEqual(values["Default"], DataCoreProfileValue(id: "Default", displayName: "Person 1", available: true))
        XCTAssertEqual(values["Profile 2"],
                       DataCoreProfileValue(id: "Profile 2", displayName: "Helper", available: true, deviceOnly: true))
        model.end()
        await store.close()
    }

    /// The Profiles settings pane follows the rows (`DataCoreProfileRows`):
    /// the list of the current model when it loads and when a row changes in
    /// place, nil without a model.
    func testTheProfileRowsFollowTheCurrentModelAndAChangeOfARow() async throws {
        let store = try await TemporaryStore()
        let models = CurrentValueSubject<DataCoreReadModel?, Never>(nil)
        var seen: [String] = []
        let watch = DataCoreProfileRows.updates(models: models.eraseToAnyPublisher()).sink { list in
            seen.append(list.map { $0.profiles.map { "\($0.id)\($0.deviceOnly ? "*" : "")" }.joined(separator: ",") }
                ?? "none")
        }
        XCTAssertEqual(seen, ["none"])
        // A model that is not loaded yet says nothing new.
        let model = DataCoreReadModel(session: store.session)
        models.send(model)
        XCTAssertEqual(seen, ["none"])
        model.start()
        await eventually { seen.last == "" }
        try await store.writeFirstRows(profiles: [
            DataCoreNativeProfile(id: "Default", name: "Person 1"),
            DataCoreNativeProfile(id: "Profile 1", name: "Work"),
        ])
        await eventually { seen.last == "Default,Profile 1" }
        // A flag of a row changes while the view is open: it is delivered.
        let marked = try await store.session.makeProfileDeviceOnly(profile: "Profile 1", removeFromAccount: false)
        XCTAssertEqual(marked.outcome, .marked)
        await eventually { seen.last == "Default,Profile 1*" }
        // The mount's close: nothing is held.
        models.send(nil)
        XCTAssertEqual(seen.last, "none")
        watch.cancel()
        model.end()
        await store.close()
    }

    func testTheStripOrderTheDefaultSpaceAndAChangeBeforeItsCompletion() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await loaded(model)
        var shown: [String: UUID] = [:]
        var created: [String] = []
        for name in ["Work", "Play"] {
            let outcome = try await model.write(
                decide: { createSpace(name) },
                optimistic: { operation, planned in shown[planned.spaceCreated.id] = operation },
                withdraw: { operation in shown = shown.filter { $0.value != operation } })
            guard case .spaceCreated(let space)? = outcome?.kind else { return XCTFail("\(String(describing: outcome))") }
            created.append(space.id)
            // The command's change came before its completion.
            XCTAssertGreaterThanOrEqual(model.announced, outcome!.revision)
        }
        // The optimistic value was named by the planned ID, and it stays.
        XCTAssertEqual(Set(shown.keys), Set(created))
        await eventually { model.spaces?.spaces.count == 3 }
        XCTAssertEqual(model.spaces?.spaces.map(\.id), ["default-space"] + created)
        XCTAssertEqual(model.spaces?.spaces.map(\.sortOrder), [0, 1, 2])
        XCTAssertEqual(model.spaces?.spaces[1].name, "Work")
        XCTAssertEqual(model.spaces?.spaces[1].profileAvailable, true)
        XCTAssertNil(model.spaces?.spaces[1].appearance)
        // The core's order and default role.
        let reordered = try await model.write(decide: {
            { $0.reorderSpaces.spaces = [created[1], "default-space", created[0]] }
        })
        XCTAssertEqual(reordered?.kind, .changed(Phi_Host_V1_Empty()))
        let defaulted = try await model.write(decide: { { $0.setDefaultSpace.space = created[0] } })
        XCTAssertEqual(defaulted?.kind, .changed(Phi_Host_V1_Empty()))
        await eventually { model.spaces?.defaultSpace == created[0] }
        XCTAssertEqual(model.spaces?.spaces.map(\.id), [created[1], "default-space", created[0]])
        model.end()
        await store.close()
    }

    func testARejectionWithdrawsTheOptimisticValue() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await loaded(model)
        var shown: Set<UUID> = []
        var withdrawn: [UUID] = []
        let outcome = try await model.write(
            decide: { { $0.editSpace.space = "missing"; $0.editSpace.name = "Nowhere" } },
            optimistic: { operation, _ in shown.insert(operation) },
            withdraw: { operation in
                shown.remove(operation)
                withdrawn.append(operation)
            })
        XCTAssertEqual(outcome?.rejected.code, .notFound)
        XCTAssertEqual(shown, [])
        XCTAssertEqual(withdrawn.count, 1)
        // A caller that gives up sends nothing.
        let nothing = try await model.write(decide: { nil })
        XCTAssertNil(nothing)
        model.end()
        await store.close()
    }

    func testAStaleRevisionIsDecidedAgainUnderANewOperation() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await loaded(model)
        // Another writer moves the store while the model does not hear of it.
        store.session.onChange { _, _ in }
        let other = try await store.session.execute(operation: UUID(), createSpace("Elsewhere"))
        guard case .spaceCreated? = other.kind else { return XCTFail("\(other)") }
        var decisions = 0
        var operations: [UUID] = []
        var withdrawn: [UUID] = []
        let outcome = try await model.write(
            decide: {
                decisions += 1
                return createSpace("Desk")
            },
            optimistic: { operation, _ in operations.append(operation) },
            withdraw: { withdrawn.append($0) })
        guard case .spaceCreated? = outcome?.kind else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(decisions, 2)
        XCTAssertEqual(operations.count, 2)
        XCTAssertNotEqual(operations[0], operations[1])
        XCTAssertEqual(withdrawn, [operations[0]])
        // The retry read the loaded families again.
        XCTAssertEqual(model.spaces?.spaces.map(\.name).contains("Elsewhere"), true)
        // With one attempt the rejection is the answer.
        _ = try await store.session.execute(operation: UUID(), createSpace("Again"))
        let rejected = try await model.write(attempts: 1, decide: { createSpace("Late") })
        XCTAssertEqual(rejected?.rejected.code, .staleRevision)
        model.end()
        await store.close()
    }

    func testTheEndOfTheMountPublishesNothing() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let model = DataCoreReadModel(session: store.session)
        model.start()
        await loaded(model)
        let before = model.spaces
        var published: [DataCoreReadModel.Family] = []
        let subscription = model.published.sink { published.append($0) }
        model.end()
        let outcome = try await store.session.execute(operation: UUID(), createSpace("After"))
        guard case .spaceCreated? = outcome.kind else { return XCTFail("\(outcome)") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.spaces, before)
        XCTAssertEqual(published, [])
        do {
            _ = try await model.write(decide: { createSpace("Never") })
            XCTFail("an ended model writes")
        } catch let error as DataCoreReadModel.WriteError {
            XCTAssertEqual(error, .ended)
        }
        subscription.cancel()
        await store.close()
    }

    func testTwoMountsInARowNeverShowThePreviousAccount() async throws {
        let first = try await TemporaryStore(account: "account-1")
        try await first.writeFirstRows()
        let firstModel = DataCoreReadModel(session: first.session)
        firstModel.start()
        await loaded(firstModel)
        _ = try await firstModel.write(decide: { createSpace("First account only") })
        await eventually { firstModel.spaces?.spaces.count == 2 }
        firstModel.end()
        await first.close()
        // The next mount of another account starts with nothing loaded and
        // shows only its own rows.
        let second = try await TemporaryStore(account: "account-2")
        let secondModel = DataCoreReadModel(session: second.session)
        XCTAssertNil(secondModel.spaces)
        XCTAssertNil(secondModel.profiles)
        secondModel.start()
        await loaded(secondModel)
        XCTAssertEqual(secondModel.spaces?.spaces, [])
        try await second.writeFirstRows()
        await eventually { secondModel.spaces?.spaces.count == 1 }
        XCTAssertFalse(secondModel.spaces!.spaces.contains { $0.name == "First account only" })
        XCTAssertEqual(firstModel.spaces?.spaces.count, 2)
        secondModel.end()
        await second.close()
    }

    /// An unknown commit outcome is settled by the receipt of the same
    /// operation, asked once; no other failure asks, and nothing is sent
    /// again.
    func testAnUnknownCommitOutcomeIsSettledByTheReceiptOfTheSameOperation() async throws {
        var unknown = Phi_Host_V1_StoreError()
        unknown.code = .commitOutcomeUnknown
        var busy = Phi_Host_V1_StoreError()
        busy.code = .busy
        var committed = Phi_Host_V1_Outcome()
        committed.revision = 7
        committed.changed = Phi_Host_V1_Empty()
        final class Asked: @unchecked Sendable { var count = 0 }
        let asked = Asked()

        // The store kept a receipt: the command committed, and its outcome is the answer.
        let outcome = try await DataCoreUnknownOutcome.settle(AccountSessionError.failed(unknown)) {
            asked.count += 1
            return committed
        }
        XCTAssertEqual(outcome, committed)
        XCTAssertEqual(asked.count, 1)

        // No receipt: the command did not commit, and the failure is the answer.
        do {
            _ = try await DataCoreUnknownOutcome.settle(AccountSessionError.failed(unknown)) {
                asked.count += 1
                return nil
            }
            XCTFail("a command without a receipt has no outcome")
        } catch {
            XCTAssertTrue(DataCoreUnknownOutcome.isUnknown(error))
        }
        XCTAssertEqual(asked.count, 2)

        // A receipt that cannot be read leaves the failure as the answer.
        do {
            _ = try await DataCoreUnknownOutcome.settle(AccountSessionError.failed(unknown)) {
                asked.count += 1
                throw AccountSessionError.closed
            }
            XCTFail("an unread receipt gives no outcome")
        } catch {
            XCTAssertTrue(DataCoreUnknownOutcome.isUnknown(error))
        }
        XCTAssertEqual(asked.count, 3)

        // Another failure, and a poisoned runtime, ask for nothing.
        for failure in [AccountSessionError.failed(busy), .interrupted, .retired, .cancelled] {
            do {
                _ = try await DataCoreUnknownOutcome.settle(failure) {
                    asked.count += 1
                    return committed
                }
                XCTFail("only an unknown commit outcome is settled by a receipt")
            } catch {
                XCTAssertFalse(DataCoreUnknownOutcome.isUnknown(error))
            }
        }
        XCTAssertEqual(asked.count, 3)
    }

    /// A command that committed has a receipt with its outcome, and one that
    /// was never sent has none: what `executeSettled` reads after an unknown
    /// outcome.
    func testACommittedCommandHasAReceiptAndAnUnsentOneHasNone() async throws {
        let store = try await TemporaryStore()
        try await store.writeFirstRows()
        let operation = UUID()
        let profile = try await store.session.refresh(.profiles).profiles.profiles[0].id
        let fill = DataCoreSpaceCommands.create(profile: profile, name: "Receipt", colorHex: "#000000",
                                                iconName: "", rootTitle: "Receipt", after: nil)
        let outcome = try await store.session.executeSettled(operation: operation, fill)
        let receipt = try await store.session.receipt(operation: operation)
        XCTAssertEqual(receipt, outcome)
        let none = try await store.session.receipt(operation: UUID())
        XCTAssertNil(none)
        await store.close()
    }
}
