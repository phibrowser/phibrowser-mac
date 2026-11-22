// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore
import XCTest
@testable import DataCoreAdapter

/// The name of an effect's kind, without its contents.
func kindName(_ effect: Phi_Host_V1_Effect) -> String {
    guard let kind = effect.kind else { return "none" }
    return String(String(describing: kind).prefix { $0 != "(" })
}

/// One mount of a store whose sync never unlocked, with the S1 Profile
/// executors answering its effects through synthetic native Profiles, and
/// the kinds of the effects that the core asked, in order. The handler is
/// set right after `open`, as `AccountDataCore` sets it.
final class ProfileMount {
    let session: AccountSession
    let effects: DataCoreEffects
    let asked = LockedLines()
    var writer: DataCoreProfileWriter { DataCoreProfileWriter(session: session) }

    /// `record` is the record's file; a new mount is a new process run. The
    /// handler is given to `open` through the app's relay, as
    /// `AccountDataCore` gives it (ABI 1.36).
    init(_ request: Phi_Host_V1_OpenRequest, fake: FakeProfiles, record: URL) async throws {
        let relay = DataCoreEffectRelay()
        session = try await AccountSession.open(request, onEffect: { relay.handle($0) })
        let profiles = DataCoreProfiles(record: DataCoreProfileRecord(fileURL: record), bridge: fake,
                                        store: session.mounted.store)
        effects = DataCoreEffects(answers: session, endpoint: endpoint(),
                                  transport: DataCoreURLSessionTransport(configuration: FakeHost.configuration()),
                                  deviceKeys: MemoryDeviceKeys(key: nil),
                                  streamTransport: DataCoreURLSessionStreams(configuration: FakeHost.configuration()),
                                  profiles: profiles)
        let asked = asked
        let effects = effects
        relay.attach {
            asked.append(kindName($0))
            effects.handle($0)
        }
    }

    func close() async {
        effects.closeStreams()
        _ = try? await session.close()
    }

    /// A Space of `profile`, as the app creates one.
    func createSpace(of profile: String) async throws -> Phi_Host_V1_Outcome {
        try await session.execute(operation: UUID()) {
            $0.createSpace.profile = profile
            $0.createSpace.name = "Space of \(profile)"
            $0.createSpace.colorHex = "#3A6FF8"
            $0.createSpace.iconName = "phi:phi-icon-view-grid-add"
            $0.createSpace.rootTitle = "Bookmarks"
        }
    }

    /// The ID of a Space that the core created, or nil when it refused it.
    func createdSpace(of profile: String) async throws -> String? {
        guard case .spaceCreated(let created)? = try await createSpace(of: profile).kind else { return nil }
        return created.id
    }

    func row(_ profile: String) async throws -> Phi_Host_V1_ProfileRow? {
        try await session.refresh(.profiles).profiles.profiles.first { $0.id == profile }
    }

    func spaceRow(_ space: String) async throws -> Phi_Host_V1_SpaceRow? {
        try await session.refresh(.spaces).spaces.spaces.first { $0.id == space }
    }
}

/// A store in a temporary directory, mounted with the Profile executors over
/// synthetic native Profiles (`ProfileMount`).
class ProfileMountTestCase: XCTestCase {
    var directory: URL!
    var record: URL { directory.appendingPathComponent(DataCoreProfileRecord.fileName) }
    var storeDirectory: URL { directory.appendingPathComponent("store", isDirectory: true) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-profile-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        FakeHost.reset(.fail(.notConnectedToInternet))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func request() throws -> Phi_Host_V1_OpenRequest {
        var request = Phi_Host_V1_OpenRequest()
        request.controlDirectory = try CoreClient.resolvedPath(storeDirectory)
        request.backendIdentity = "staging"
        request.accountStorageID = "synthetic-account"
        request.dataFile = "data.sqlite"
        request.noLegacySource = true
        return request
    }

    /// The first rows of an empty account with the device's native Profiles
    /// as the fake lists them and `owner` as the owner of the default Space;
    /// nothing unlocks sync.
    func mountWithFirstRows(_ fake: FakeProfiles, owner: String = "Default") async throws -> ProfileMount {
        let mount = try await ProfileMount(try request(), fake: fake, record: record)
        let natives = (await fake.profiles() ?? []).map { native -> Phi_Host_V1_NativeProfile in
            var profile = Phi_Host_V1_NativeProfile()
            profile.id = native.id
            profile.name = native.name
            return profile
        }
        let rows = try await mount.session.execute(operation: UUID()) {
            $0.initializeAccount.profiles = natives
            $0.initializeAccount.owner = owner
            $0.initializeAccount.rootTitle = "Bookmarks"
            $0.initializeAccount.preferences = Self.preferences
        }
        guard case .changed? = rows.kind else {
            XCTFail("first rows: \(rows)")
            return mount
        }
        return mount
    }

    /// The host's capture of the ten ordinary settings.
    static var preferences: [Phi_Host_V1_EditSetting] {
        func captured(_ key: Phi_Host_V1_SettingKey,
                      _ fill: (inout Phi_Host_V1_EditSetting) -> Void) -> Phi_Host_V1_EditSetting {
            var setting = Phi_Host_V1_EditSetting()
            setting.key = key
            fill(&setting)
            return setting
        }
        return [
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

    /// Nothing reached the sync service and no effect of sync was asked.
    func assertNoSync(_ mount: ProfileMount, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(FakeHost.requests.isEmpty, file: file, line: line)
        let syncKinds: Set<String> = ["http", "readDeviceKey", "createDeviceKey", "openInvalidationStream"]
        XCTAssertTrue(Set(mount.asked.lines).isDisjoint(with: syncKinds), "\(mount.asked.lines)", file: file, line: line)
    }
}

final class ProfileWriterSessionTests: ProfileMountTestCase {
    func testANewProfileHasItsRowAtOnceAndTakesASpace() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        mount.asked.removeAll()
        let added = await mount.writer.add(name: " Work ")
        XCTAssertEqual(added, .added(profile: "Profile 1", name: "Work"))
        // The effects in the order of the core: the name, the creation, then
        // the list, which the S1 executors answered.
        XCTAssertEqual(mount.asked.lines, ["checkProfileNames", "createProfile", "observeProfiles"])
        XCTAssertEqual(fake.calls, ["create"])
        XCTAssertEqual(fake.names["Profile 1"], "Work")
        let row = try await mount.row("Profile 1")
        XCTAssertEqual(row?.displayName, "Work")
        XCTAssertEqual(row?.available, true)
        // The Space that a caller creates right after the answer is accepted
        // (the `UNAVAILABLE_OWNER` of the earlier pin is gone).
        let space = try await mount.createdSpace(of: "Profile 1")
        XCTAssertNotNil(space)
        let pending = try await mount.session.pendingProfileAdditions()
        XCTAssertTrue(pending.additions.isEmpty)
        assertNoSync(mount)
        await mount.close()
    }

    /// (B) A native Profile made outside the core after the mount's list:
    /// the store does not know it, so its Space is refused, until a new
    /// Profile's check follows the device's list and takes it in.
    func testANewProfileBesideAProfileMadeOutsideTheCore() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        try fake.make("Profile 7", "Outside")
        let refused = try await mount.createSpace(of: "Profile 7")
        XCTAssertEqual(refused.rejected.code, .unavailableOwner)
        let added = await mount.writer.add(name: "Work")
        XCTAssertEqual(added, .added(profile: "Profile 1", name: "Work"))
        let outside = try await mount.row("Profile 7")
        XCTAssertEqual(outside?.available, true)
        let outsideSpace = try await mount.createdSpace(of: "Profile 7")
        XCTAssertNotNil(outsideSpace)
        let newSpace = try await mount.createdSpace(of: "Profile 1")
        XCTAssertNotNil(newSpace)
        assertNoSync(mount)
        await mount.close()
    }

    /// (C) The user's rename beside a Profile made outside the core, and of
    /// that Profile itself: both go through the core. The rename of a known
    /// Profile follows the list and takes the outside Profile in; since ABI
    /// 1.36 the rename of an outside Profile that no work has followed yet
    /// follows the list first and then renames it.
    func testTheUsersRenameBesideAndOfAProfileMadeOutsideTheCore() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        guard case .added(let profile, _) = await mount.writer.add(name: "Work") else { return XCTFail() }
        try fake.make("Profile 7", "Outside")
        mount.asked.removeAll()
        let renamed = await mount.writer.rename(profile: profile, to: "Desk")
        XCTAssertEqual(renamed, .renamed(name: "Desk"))
        XCTAssertEqual(mount.asked.lines, ["observeProfile", "checkProfileNames", "renameProfile"])
        let outsideRow = try await mount.row("Profile 7")
        XCTAssertEqual(outsideRow?.available, true)
        let inside = await mount.writer.rename(profile: "Profile 7", to: "Inside")
        XCTAssertEqual(inside, .renamed(name: "Inside"))
        let insideRow = try await mount.row("Profile 7")
        XCTAssertEqual(insideRow?.displayName, "Inside")
        // A Profile made outside the core that no work has followed yet: the
        // core does not hold it, so the rename follows the device's list
        // first (the core asks for it), takes the Profile in, and renames it.
        try fake.make("Profile 8", "Second")
        let before = try await mount.row("Profile 8")
        XCTAssertNil(before)
        mount.asked.removeAll()
        let early = await mount.writer.rename(profile: "Profile 8", to: "Third")
        XCTAssertEqual(early, .renamed(name: "Third"))
        XCTAssertEqual(mount.asked.lines.first, "observeProfiles")
        let earlyRow = try await mount.row("Profile 8")
        XCTAssertEqual(earlyRow?.displayName, "Third")
        // A new Profile beside it still goes through the core.
        let play = await mount.writer.add(name: "Play")
        XCTAssertEqual(play, .added(profile: "Profile 2", name: "Play"))
        XCTAssertEqual(fake.names, ["Default": "Person 1", "Profile 1": "Desk", "Profile 7": "Inside",
                                    "Profile 2": "Play", "Profile 8": "Third"])
        assertNoSync(mount)
        await mount.close()
    }

    /// (D) A core-known Profile deleted natively (outside the core): a new
    /// Profile and a rename both succeed, and the lost Profile becomes
    /// unavailable with its Space kept and shown unavailable.
    func testANewProfileAndARenameAfterANativeDeletion() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        guard case .added(let work, _) = await mount.writer.add(name: "Work") else { return XCTFail() }
        let space = try await mount.createdSpace(of: work)
        try fake.remove(work)
        let again = await mount.writer.add(name: "Play")
        XCTAssertEqual(again, .added(profile: "Profile 2", name: "Play"))
        let lostRow = try await mount.row(work)
        XCTAssertEqual(lostRow?.available, false)
        let spaceRow = try await mount.spaceRow(try XCTUnwrap(space))
        XCTAssertEqual(spaceRow?.profileAvailable, false)
        let home = await mount.writer.rename(profile: "Default", to: "Home")
        XCTAssertEqual(home, .renamed(name: "Home"))
        // The lost Profile is not renamed.
        let lost = await mount.writer.rename(profile: work, to: "Lost")
        XCTAssertNotEqual(lost, .renamed(name: "Lost"))
        XCTAssertNil(fake.names[work])
        assertNoSync(mount)
        await mount.close()
    }

    /// Before the store's first rows the core makes no Profile and renames
    /// none: the work fails and nothing native is touched.
    func testBeforeTheFirstRowsNoProfileIsMadeAndNothingIsRenamed() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await ProfileMount(try request(), fake: fake, record: record)
        let added = await mount.writer.add(name: "Work")
        guard case .unavailable = added else { return XCTFail("\(added)") }
        let renamed = await mount.writer.rename(profile: "Default", to: "Home")
        guard case .unavailable = renamed else { return XCTFail("\(renamed)") }
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(fake.names, ["Default": "Person 1"])
        await mount.close()
    }

    func testTheOutcomesOfANewProfile() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        // A name that another Profile has: nothing is made.
        let taken = await mount.writer.add(name: "person 1")
        XCTAssertEqual(taken, .nameTaken)
        XCTAssertEqual(fake.calls, [])
        // Chromium's creation fails: the creation ends, no row.
        fake.createFails = true
        let failed = await mount.writer.add(name: "Play")
        XCTAssertEqual(failed, .notCreated)
        XCTAssertEqual(fake.calls, ["create"])
        fake.createFails = false
        // The same name again, under a new operation, is made.
        let operation = UUID()
        let made = await mount.writer.add(name: "Play", operation: operation)
        guard case .added(let profile, "Play") = made else { return XCTFail("\(made)") }
        // The operation again answers from the store's record and makes
        // nothing; with another name it is refused.
        let again = await mount.writer.add(name: "Play", operation: operation)
        XCTAssertEqual(again, made)
        let reused = await mount.writer.add(name: "Desk", operation: operation)
        XCTAssertEqual(reused, .unavailable("operation reused"))
        XCTAssertEqual(fake.calls, ["create", "create"])
        let madeRow = try await mount.row(profile)
        XCTAssertNotNil(madeRow)
        // An empty name fails the work: nothing is made.
        let empty = await mount.writer.add(name: "   ")
        guard case .unavailable = empty else { return XCTFail("\(empty)") }
        assertNoSync(mount)
        // The mount is gone: nothing is made.
        await mount.close()
        let closed = await mount.writer.add(name: "Desk")
        guard case .unavailable = closed else { return XCTFail("\(closed)") }
        XCTAssertEqual(fake.calls, ["create", "create"])
    }

    func testACreationLeftOpenIsListedAndAddedAtTheNextMount() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let first = try await mountWithFirstRows(fake)
        // Chromium made the Profile, and then the app could not read its list:
        // the core leaves the creation open.
        fake.unreadableAfterCreate = true
        let operation = UUID()
        let open = await first.writer.add(name: "Desk", operation: operation)
        XCTAssertEqual(open, .open)
        XCTAssertEqual(fake.names["Profile 1"], "Desk")
        let openRow = try await first.row("Profile 1")
        XCTAssertNil(openRow)
        let listed = try await first.session.pendingProfileAdditions()
        XCTAssertEqual(listed.additions.map(\.name), ["Desk"])
        XCTAssertEqual(listed.additions.first.flatMap { DataCoreProfileWriter.uuid($0.operation) }, operation)
        await first.close()
        // The next mount, a new process run of the record: the app takes
        // the open creation forward under its operation, and the core proves
        // the Profile again; nothing native is made a second time.
        fake.readable = true
        let next = try await ProfileMount(try request(), fake: fake, record: record)
        let resumed = await next.writer.resumeOpenAdditions()
        XCTAssertEqual(resumed, [.added(profile: "Profile 1", name: "Desk")])
        XCTAssertEqual(fake.calls, ["create"])
        let resumedRow = try await next.row("Profile 1")
        XCTAssertEqual(resumedRow?.available, true)
        let none = await next.writer.resumeOpenAdditions()
        XCTAssertEqual(none, [])
        let space = try await next.createdSpace(of: "Profile 1")
        XCTAssertNotNil(space)
        assertNoSync(next)
        await next.close()
    }

    func testTheUsersRenameOnAStoreThatNeverUnlocked() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let mount = try await mountWithFirstRows(fake)
        guard case .added(let profile, _) = await mount.writer.add(name: "Work") else { return XCTFail() }
        mount.asked.removeAll()
        let renamed = await mount.writer.rename(profile: profile, to: " Desk ")
        XCTAssertEqual(renamed, .renamed(name: "Desk"))
        // The core observes the physical Profile, checks the name and has
        // the S1 executor rename it bound to the incarnation.
        XCTAssertEqual(mount.asked.lines, ["observeProfile", "checkProfileNames", "renameProfile"])
        XCTAssertEqual(fake.names[profile], "Desk")
        let renamedRow = try await mount.row(profile)
        XCTAssertEqual(renamedRow?.displayName, "Desk")
        // The name that the Profile has: nothing changes.
        let unchanged = await mount.writer.rename(profile: profile, to: "Desk")
        XCTAssertEqual(unchanged, .unchanged)
        // A name that another Profile has: refused, nothing renamed.
        let taken = await mount.writer.rename(profile: profile, to: "PERSON 1")
        XCTAssertEqual(taken, .nameTaken)
        XCTAssertEqual(fake.calls, ["create", "rename"])
        // The default Profile of the first rows goes through the core too.
        let home = await mount.writer.rename(profile: "Default", to: "Home")
        XCTAssertEqual(home, .renamed(name: "Home"))
        // An empty name fails the work: nothing is renamed.
        let empty = await mount.writer.rename(profile: profile, to: " ")
        guard case .unavailable = empty else { return XCTFail("\(empty)") }
        XCTAssertEqual(fake.calls, ["create", "rename", "rename"])
        assertNoSync(mount)
        await mount.close()
        let closed = await mount.writer.rename(profile: profile, to: "Later")
        guard case .unavailable = closed else { return XCTFail("\(closed)") }
    }

    /// At its next mount a store follows the device by itself: the mount
    /// asks for the native list right after `Ready` (answered by the
    /// executors through the handler set right after `open`), takes in a
    /// Profile made outside the core, whose Space it then accepts, and marks
    /// absent a Profile that the device lost, whose Space stays unavailable.
    /// It is the case of a store that a backup import put in place: the
    /// import's new native Profiles come in, and the store's Profiles that
    /// the device does not have are absent. The mount's first ask can be
    /// declined by the binding before the handler is set (it declines an
    /// effect without a handler at once); the core asks again about ten
    /// seconds later, so this witness waits up to fifteen seconds.
    func testAtTheNextMountTheStoreFollowsTheDevice() async throws {
        let fake = try FakeProfiles(names: [("Default", "Person 1")])
        let first = try await mountWithFirstRows(fake)
        guard case .added(let work, _) = await first.writer.add(name: "Work") else { return XCTFail() }
        let spaceMade = try await first.createdSpace(of: work)
        let space = try XCTUnwrap(spaceMade)
        await first.close()
        try fake.remove(work)
        try fake.make("Profile 7", "Outside")
        let next = try await ProfileMount(try request(), fake: fake, record: record)
        let started = Date()
        var followed = false
        while Date().timeIntervalSince(started) < 15 {
            let rows = try await next.session.refresh(.profiles).profiles.profiles
            if rows.contains(where: { $0.id == "Profile 7" }) {
                followed = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        print("The next mount followed the device's list after \(Date().timeIntervalSince(started)) s; "
            + "asked: \(next.asked.lines)")
        XCTAssertTrue(followed)
        // ABI 1.36 and the relay: the mount's first ask is answered, so the
        // store follows at once instead of about ten seconds later.
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertTrue(next.asked.lines.contains("observeProfiles"))
        let outside = try await next.row("Profile 7")
        XCTAssertEqual(outside?.available, true)
        let lost = try await next.row(work)
        XCTAssertEqual(lost?.available, false)
        let lostSpace = try await next.spaceRow(space)
        XCTAssertEqual(lostSpace?.profileAvailable, false)
        let outsideSpace = try await next.createdSpace(of: "Profile 7")
        XCTAssertNotNil(outsideSpace)
        assertNoSync(next)
        await next.close()
    }
}

/// The pure rules of the writer.
final class ProfileWriterRuleTests: XCTestCase {
    private func addition(_ outcome: Phi_Host_V1_ProfileAdditionOutcome, profile: String = "",
                          name: String = "") -> Phi_Host_V1_ProfileAddition {
        var answer = Phi_Host_V1_ProfileAddition()
        answer.outcome = outcome
        answer.profile = profile
        answer.name = name
        return answer
    }

    private func pending(_ operation: Data, _ name: String) -> Phi_Host_V1_PendingProfileAddition {
        var pending = Phi_Host_V1_PendingProfileAddition()
        pending.operation = operation
        pending.name = name
        return pending
    }

    private func page(_ additions: [Phi_Host_V1_PendingProfileAddition], more: Bool) -> Phi_Host_V1_ProfileAdditions {
        var page = Phi_Host_V1_ProfileAdditions()
        page.additions = additions
        page.more = more
        return page
    }

    private func bytes(_ uuid: UUID) -> Data { withUnsafeBytes(of: uuid.uuid) { Data($0) } }

    func testTheOutcomesOfTheCoresAnswers() {
        XCTAssertEqual(DataCoreProfileAddition.of(addition(.added, profile: "Profile 2", name: "Work")),
                       .added(profile: "Profile 2", name: "Work"))
        XCTAssertEqual(DataCoreProfileAddition.of(addition(.nameTaken)), .nameTaken)
        XCTAssertEqual(DataCoreProfileAddition.of(addition(.notCreated)), .notCreated)
        XCTAssertEqual(DataCoreProfileAddition.of(addition(.gone)), .gone)
        XCTAssertEqual(DataCoreProfileAddition.of(addition(.unresolved)), .open)
        for outcome in [Phi_Host_V1_ProfileAdditionOutcome.unavailable, .notNow, .operationReused, .unspecified] {
            guard case .unavailable = DataCoreProfileAddition.of(addition(outcome)) else {
                return XCTFail("\(outcome)")
            }
        }
        func rename(_ outcome: Phi_Host_V1_LocalProfileRenameOutcome, _ name: String = "") -> DataCoreProfileRenaming {
            var answer = Phi_Host_V1_LocalProfileRename()
            answer.outcome = outcome
            answer.name = name
            return .of(answer)
        }
        XCTAssertEqual(rename(.renamed, "Desk (2)"), .renamed(name: "Desk (2)"))
        XCTAssertEqual(rename(.unchanged), .unchanged)
        XCTAssertEqual(rename(.nameTaken), .nameTaken)
        XCTAssertEqual(rename(.notRenamed), .notRenamed)
        XCTAssertEqual(rename(.gone), .notRenamed)
        XCTAssertEqual(rename(.unresolved), .open)
        for outcome in [Phi_Host_V1_LocalProfileRenameOutcome.unavailable, .notNow, .operationReused, .unspecified] {
            guard case .unavailable = rename(outcome) else { return XCTFail("\(outcome)") }
        }
    }

    func testAnOperationIsTheBindingsUUID() {
        let uuid = UUID()
        XCTAssertEqual(DataCoreProfileWriter.uuid(bytes(uuid)), uuid)
        XCTAssertNil(DataCoreProfileWriter.uuid(Data(repeating: 1, count: 15)))
    }

    func testTheResumeReadsPagesWhileTheyFinishSomething() async {
        let one = UUID(), two = UUID(), three = UUID()
        // The first page finishes one of two and says there are more; the
        // second finishes its one. Each creation goes under its operation.
        var pages = [page([pending(bytes(one), "A"), pending(bytes(two), "B")], more: true),
                     page([pending(bytes(three), "C")], more: false)]
        var sent: [String] = []
        var operations: [UUID] = []
        var outcomes = await DataCoreProfileWriter.resume(pages: 8, list: {
            pages.removeFirst()
        }, add: { operation, name in
            sent.append(name)
            operations.append(operation)
            return self.addition(operation == two ? .unresolved : .added, profile: "P-\(name)", name: name)
        })
        XCTAssertEqual(sent, ["A", "B", "C"])
        XCTAssertEqual(operations, [one, two, three])
        XCTAssertEqual(outcomes, [.added(profile: "P-A", name: "A"), .open, .added(profile: "P-C", name: "C")])
        // A page that finishes nothing is not followed, though more are said.
        var lists = 0
        outcomes = await DataCoreProfileWriter.resume(pages: 8, list: {
            lists += 1
            return self.page([self.pending(self.bytes(two), "B")], more: true)
        }, add: { _, _ in self.addition(.unresolved) })
        XCTAssertEqual(lists, 1)
        XCTAssertEqual(outcomes, [.open])
        // At most `pages` pages.
        lists = 0
        outcomes = await DataCoreProfileWriter.resume(pages: 2, list: {
            lists += 1
            return self.page([self.pending(self.bytes(UUID()), "N")], more: true)
        }, add: { _, _ in self.addition(.gone) })
        XCTAssertEqual(lists, 2)
        XCTAssertEqual(outcomes, [.gone, .gone])
        // An operation that is no UUID is skipped; a failed work ends it.
        sent = []
        outcomes = await DataCoreProfileWriter.resume(pages: 8, list: {
            self.page([self.pending(Data([1, 2]), "X"), self.pending(self.bytes(one), "A"),
                       self.pending(self.bytes(three), "C")], more: true)
        }, add: { _, name in
            sent.append(name)
            throw AccountSessionError.closed
        })
        XCTAssertEqual(sent, ["A"])
        XCTAssertEqual(outcomes.count, 2)
        // A list that fails ends it with nothing.
        outcomes = await DataCoreProfileWriter.resume(pages: 8, list: { throw AccountSessionError.closed },
                                                      add: { _, _ in self.addition(.added) })
        XCTAssertEqual(outcomes, [])
    }
}
