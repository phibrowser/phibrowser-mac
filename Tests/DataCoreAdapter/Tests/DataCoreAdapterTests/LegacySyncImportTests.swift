// Copyright 2026 Phinomenon Inc.
import CryptoKit
import Foundation
import PhiDataCore
import Security
import SwiftData
import XCTest

@testable import DataCoreAdapter

/// The import of a legacy account that synced (core M6-4, the Mac half): a
/// synthetic legacy store written by the kept models of store format 15, with
/// the legacy sync engine's `sync/` files and the account's and the device's
/// defaults in the shapes that the legacy client writes (Mac `52a6f6e2`;
/// key names as a real device holds them), exported by the Mac exporter,
/// imported, verified and activated by the real core, mounted, and unlocked
/// against the synthetic key service with the legacy client's device key.
/// The account and its device registration are made by a first device of the
/// same synthetic service. Every directory is temporary, the device's
/// defaults are a suite of the test, every key lives in memory; nothing
/// reaches the network, the Keychain or the user's data.
final class LegacySyncImportTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        super.tearDown()
    }

    // MARK: The legacy account at the service

    /// The account as a legacy client left it at the synthetic service: its
    /// keys, the device `key` registered with its envelope of the account
    /// key, the key record of its one Profile, and the account's recovery
    /// code.
    private struct ServiceAccount {
        let key: Curve25519.KeyAgreement.PrivateKey
        let deviceID: String
        let profile: String
        let code: String
    }

    @MainActor
    private func serviceAccount() async throws -> ServiceAccount {
        FakeKeyService.reset()
        let key = Curve25519.KeyAgreement.PrivateKey()
        let first = try await SyncDevice(names: [("Default", "Person 1")], key: key)
        let made = DataCoreSetupFlow(works: first.session, deviceName: "Legacy Mac")
        await made.start()
        await made.begin()
        guard case .recoveryCode(let code) = made.page else { throw CocoaError(.featureUnsupported) }
        made.codeSaved()
        await made.confirm(code)
        XCTAssertEqual(made.page, .done)
        await first.close()
        let deviceID = try XCTUnwrap(FakeKeyService.thisDeviceID)
        let profile = try XCTUnwrap(FakeKeyService.profileIDs.first)
        // The legacy client's device key ID (`DeviceKeyStore.deviceKeyId`):
        // the first 16 bytes of the public key's SHA-256, base64url without
        // padding, 22 characters. The service holds the same ID.
        XCTAssertEqual(Self.legacyKeyID(key), deviceID)
        XCTAssertEqual(deviceID.count, 22)
        return ServiceAccount(key: key, deviceID: deviceID, profile: profile, code: code)
    }

    private static func legacyKeyID(_ key: Curve25519.KeyAgreement.PrivateKey) -> String {
        Data(SHA256.hash(data: key.publicKey.rawRepresentation).prefix(16)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: A synthetic synced legacy account on this Mac

    private struct Account {
        let directory: URL
        let device: UserDefaults
        let suite: String
        let owner: DataCoreMountOwner
    }

    private func account() throws -> Account {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-core-legacy-sync-import-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        let directory = root.appendingPathComponent("users/legacy-account", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "data-core-legacy-sync-import-\(UUID().uuidString)"
        suites.append(suite)
        return Account(directory: directory, device: UserDefaults(suiteName: suite)!, suite: suite,
                       owner: DataCoreMountOwner(accountID: "legacy-account", accountBackend: "staging"))
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: 780_000_000 + seconds) }

    /// A date's milliseconds since 1970, as the wire's `created_at_ms`.
    private static func milliseconds(_ seconds: Double) -> Int64 {
        Int64((date(seconds).timeIntervalSince1970 * 1000).rounded())
    }

    /// The sync identities of the published bookmark and of a bookmark that
    /// no cursor claims.
    private static let published = "0b0e0d1c-0000-4000-8000-000000000001"
    private static let orphan = "0b0e0d1c-0000-4000-8000-000000000009"
    private static let replayToken = "7A1C6E2B-0000-4000-8000-00000000000C"

    /// How the legacy client's sync setup stood.
    enum Setup {
        /// Paired: the enrollment is imported active.
        case paired
        /// No enrollment record (form A).
        case noEnrollment
        /// The first device whose recovery code was not confirmed (state 5).
        case unconfirmed
    }

    /// The legacy store: the default Profile and Space, the Space's bookmark
    /// root, a bookmark that the legacy client published (with its sync
    /// identity) and one it never published; with `orphan`, one more bookmark
    /// with a sync identity that no cursor claims.
    private func writeStore(_ account: Account, orphan: Bool = false) throws {
        let directory = account.directory.appendingPathComponent("localDB", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = try ModelContainer(
            for: TabDataModel.self, ProfileModel.self, SpaceModel.self, SpaceURLRule.self,
            BrowserDataSettingsModel.self, TabArchiveModel.self, TabArchivePreferenceModel.self,
            TabArchiveActivityModel.self,
            migrationPlan: TabDataModelMigrationPlan.self,
            configurations: ModelConfiguration(url: directory.appendingPathComponent("LocalStore.sqlite")))
        let context = ModelContext(container)
        let profile = ProfileModel(guid: "profile-guid", profileId: "Default", displayName: "Person 1")
        profile.createdDate = Self.date(1)
        context.insert(profile)
        context.insert(SpaceModel(spaceId: "default-space", profileId: "Default", name: "Space",
                                  colorHex: "#808080", iconName: "default", sortOrder: 0,
                                  createdDate: Self.date(2), updatedDate: Self.date(3)))
        var index = 0
        func row(_ guid: String, _ type: Int, _ title: String, url: String, created: Double,
                 parent: TabDataModel? = nil) -> TabDataModel {
            index += 1
            let tab = TabDataModel(title: title, guid: guid, index: index, url: URL(string: url)!, favicon: nil,
                                   createdDate: Self.date(created), updatedDate: Self.date(created + 10))
            tab.type = type
            tab.profileId = "Default"
            tab.spaceId = "default-space"
            tab.profile = profile
            tab.parent = parent
            context.insert(tab)
            return tab
        }
        let root = row("root-default", 3, "Bookmarks", url: "https://example.com/", created: 10)
        profile.bookmarkRoot = root
        let published = row("published", 2, "Published", url: "https://published.example/", created: 11,
                            parent: root)
        published.syncId = Self.published
        _ = row("unpublished", 2, "Unpublished", url: "https://unpublished.example/", created: 12, parent: root)
        if orphan {
            let lost = row("orphan", 2, "Orphan", url: "https://orphan.example/", created: 13, parent: root)
            lost.syncId = Self.orphan
        }
        context.insert(BrowserDataSettingsModel(pinnedTabScopeRawValue: "profile"))
        try context.save()
        try Data("{\"manifestVersion\":1,\"activeStoreFormatVersion\":15,\"backups\":[]}".utf8)
            .write(to: directory.appendingPathComponent("LocalStoreCompatibility.json"))
    }

    /// The wire bytes of the published bookmark (`PhiEntity` with a
    /// `BookmarkEntity`), as the legacy client keeps them in its cursor.
    private static func publishedBookmark() -> Data {
        let stamp: Int64 = 5
        let bookmark = Proto.string(1, published)
            + Proto.setting(2, "default-space", stamp: stamp) + Proto.setting(3, "", stamp: stamp)
            + Proto.setting(4, "U", stamp: stamp) + Proto.setting(6, "Published", stamp: stamp)
            + Proto.setting(7, "https://published.example/", stamp: stamp) + Proto.setting(8, "", stamp: stamp)
            + Proto.setting(9, "", stamp: stamp) + Proto.int(11, milliseconds(11))
        return Proto.bytes(3, bookmark)
    }

    /// The bare `SpaceEntity` of the default Space that the legacy client
    /// keeps as its Space cursor's baseline.
    private static func defaultSpace(profile: String) -> Data {
        let stamp: Int64 = 5
        return Proto.string(1, "default-space") + Proto.setting(2, "Space", stamp: stamp)
            + Proto.setting(3, "default", stamp: stamp) + Proto.setting(4, "#808080", stamp: stamp)
            + Proto.setting(5, "U", stamp: stamp) + Proto.setting(6, profile, stamp: stamp)
            + Proto.int(10, milliseconds(2))
    }

    /// The account names of a real device's account defaults (the shape of
    /// the evidence of the device run, key names only): the exporter carries
    /// the listed ones and leaves the others out by its rule.
    static let realAccountDefaultsKeys: Set<String> = [
        "activeSpaceId", "cachedProfile", "cachedUserName", "defaultSpaceId", "loginPhase", "profileCardStyle",
        "slotsRestoreSnapshot", "spaceOverlayOpacities", "spaceThemeIds", "sync.lastCoordinatedSuccess",
        "sync.pairingEnrollment", "sync.phiSpaces", "sync.profileGlobalUuids", "sync.spaceGlobalUuids",
    ]

    /// The legacy sync engine's files and the account's defaults, in the
    /// shapes that the legacy client writes, for `service`'s account; with
    /// `pinCursor`, a Pin cursor whose owner names no Profile or Space.
    private func writeSyncState(_ account: Account, service: ServiceAccount, setup: Setup,
                                pinCursor: String? = nil) throws {
        let sync = account.directory.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: sync, withIntermediateDirectories: true)
        func json(_ object: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let bookmark = Self.publishedBookmark().base64EncodedString()
        try json(["formatVersion": 1, "cursors": [Self.published: [
            "entityId": "server-bookmark-1", "ownerUuid": "default-space", "version": 1,
            "reconciled": bookmark, "server": bookmark, "pendingTombstone": false, "pendingDelete": false,
            "deleteDecidedAtMs": 0, "deleteRejectRounds": 0,
        ]]]).write(to: sync.appendingPathComponent("bookmarks-cursors.json"))
        var pins: [String: Any] = [:]
        if let pinCursor {
            let pin = Proto.bytes(4, Proto.string(1, "lineage-lost")).base64EncodedString()
            pins[pinCursor] = ["entityId": "server-pin-1", "ownerUuid": "nobody", "version": 1, "reconciled": pin,
                               "server": pin, "pendingTombstone": false, "pendingDelete": false,
                               "deleteDecidedAtMs": 0, "deleteRejectRounds": 0]
        }
        try json(["formatVersion": 1, "cursors": pins]).write(to: sync.appendingPathComponent("pins-cursors.json"))
        try json(["formatVersion": 1, "marker": Data("v1|legacy".utf8).base64EncodedString(),
                  "storeBirthday": "birthday"])
            .write(to: sync.appendingPathComponent("marker.json"))
        let space = Self.defaultSpace(profile: service.profile).base64EncodedString()
        let spaces: [String: Any] = [
            "formatVersion": 2, "inboundAcceptanceVersion": 1,
            "cursors": ["default-space": [
                "entityId": "server-space-1", "version": 1, "reconciled": space, "server": space,
                "pendingDelete": false, "deleteRejectRounds": 0, "pendingTombstone": false, "hidden": false,
            ]],
            "profileCursors": [String: Any](), "drainInProgress": false, "hasDrainedFullReplay": true,
            "hadRecords": true, "spaceSectionEnabled": true, "markerMovedWhileGateShut": false,
            "didReplayForEmptyTable": false, "unreadableTagHashes": [String: Any](), "bookmarksHadRecords": true,
            "pinsHadRecords": false, "urlRulesHadRecords": false, "lastEnrollmentReplayToken": Self.replayToken,
            "lastDrainedBirthday": "birthday", "bookmarksReplayedForEmptyTable": false,
            "pinsReplayedForEmptyTable": false, "urlRulesReplayedForEmptyTable": false,
            "profilesReplayedForEmptyTable": false, "unmatchedTombstones": [Any](),
        ]
        // The account's defaults file with exactly the key names of a real
        // device: the codable values of the legacy sync engine as data
        // objects (JSON), the others as the app writes them.
        var defaults: [String: Any] = [
            "activeSpaceId": "default-space",
            "cachedProfile": try json(["name": "Synthetic User", "picture": ""]),
            "cachedUserName": "Synthetic User",
            "defaultSpaceId": "default-space",
            "loginPhase": 2,
            "profileCardStyle": try json(["style": "plain"]),
            "slotsRestoreSnapshot": [["slot": 1]],
            "spaceOverlayOpacities": [String: Any](),
            "spaceThemeIds": ["default-space": "phi.theme.ocean"],
            "sync.lastCoordinatedSuccess": Self.date(100),
            "sync.phiSpaces": try json(spaces),
            "sync.profileGlobalUuids": try json(["Default": service.profile]),
            "sync.spaceGlobalUuids": try json([String: String]()),
        ]
        switch setup {
        case .paired:
            defaults["sync.pairingEnrollment"] = try json([
                "version": 1, "deviceKeyID": service.deviceID, "paired": true, "spaceReplayToken": Self.replayToken,
                "recoveryConfirmationRequired": false,
            ])
        case .unconfirmed:
            defaults["sync.pairingEnrollment"] = try json([
                "version": 1, "deviceKeyID": service.deviceID, "paired": false, "recoveryConfirmationRequired": true,
            ])
        case .noEnrollment:
            // The real shape holds the key; form A of a device without a
            // record differs only by its absence.
            defaults["sync.pairingEnrollment"] = nil
        }
        let file = account.directory.appendingPathComponent("defaults", isDirectory: true)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: defaults, format: .binary, options: 0)
            .write(to: file.appendingPathComponent("account_defaults.plist"))
    }

    /// The device's defaults of the legacy client for this account: the
    /// settings engine's state with `phi.sync.cursorAccount` naming the
    /// account, one setting with its sidecars, one without, and the parked
    /// device registration (secret material, never exported).
    private func writeDeviceDefaults(_ account: Account) {
        let device = account.device
        device.set(account.owner.storageID, forKey: "phi.sync.cursorAccount")
        device.set(true, forKey: "phi.sync.hasAdopted")
        device.set("settings-entity", forKey: "phi.sync.entityId")
        device.set(4, forKey: "phi.sync.version")
        device.set(1_000, forKey: "phi.sync.hlcMax")
        device.set("comfortable", forKey: "layoutMode")
        device.set(7, forKey: "layoutMode.phiSyncTs")
        device.set(Proto.bytes(3, Data("comfortable".utf8)), forKey: "layoutMode.phiSyncVal")
        device.set(true, forKey: "alwaysShowURLPath")
        device.set(Data(Self.parkedRegistration.utf8), forKey: "phi.sync.pendingDeviceRegistration.DEVICE")
    }

    private static let parkedRegistration = "PARKED-REGISTRATION-SEALED-ACCOUNT-KEY"

    /// SHA-256 of every file of the legacy store, of `sync/` and of the
    /// account's defaults, by path.
    private func legacyDigests(_ account: Account) -> [String: Data] {
        var out: [String: Data] = [:]
        for name in ["localDB", "sync", "defaults"] {
            let directory = account.directory.appendingPathComponent(name)
            for entry in (try? FileManager.default.subpathsOfDirectory(atPath: directory.path)) ?? [] {
                if let data = try? Data(contentsOf: directory.appendingPathComponent(entry)) {
                    out["\(name)/\(entry)"] = Data(SHA256.hash(data: data))
                }
            }
        }
        return out
    }

    private func driver(_ account: Account, build: String = "1", isStopped: @escaping () -> Bool = { false },
                        note: @escaping (String) -> Void = { _ in }) -> DataCoreMigrationDriver {
        // As the app's first `AccountDataCore.shared(for:)` of a process.
        sealDevice(account)
        return DataCoreMigrationDriver(accountDirectory: account.directory, backend: account.owner.backend,
                                       storageID: account.owner.storageID, appBuild: build,
                                       isStopped: isStopped, note: note,
                                       devicePersistentDomain: { [suite = account.suite] in
                                           UserDefaults().persistentDomain(forName: suite)
                                       })
    }

    /// The device-level seal of `account`'s data root, unless it exists.
    @discardableResult
    private func sealDevice(_ account: Account) -> Bool {
        DataCoreDeviceDefaultsSeal.ensure(dataRoot: dataRoot(account),
                                          persistentDomain: { [suite = account.suite] in
                                              UserDefaults().persistentDomain(forName: suite)
                                          })
    }

    private func dataRoot(_ account: Account) -> URL {
        DataCoreDeviceDefaultsSeal.dataRoot(ofAccountDirectory: account.directory)
    }

    /// The per-source seal of the device's defaults that the driver made.
    private func sourceDeviceSeal(_ account: Account) throws -> [String: Any] {
        let work = account.directory.appendingPathComponent("core/migration")
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: work.path)
            .first { $0.hasPrefix("device-defaults-") })
        let data = try Data(contentsOf: work.appendingPathComponent(name))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    /// A synthetic service account for imports that are not unlocked: the
    /// enrollment names a fresh key, the mapping a fresh Profile UUID.
    private func offlineService() -> ServiceAccount {
        let key = Curve25519.KeyAgreement.PrivateKey()
        return ServiceAccount(key: key, deviceID: Self.legacyKeyID(key), profile: UUID().uuidString.lowercased(),
                              code: "")
    }

    /// The layout mode that the mounted imported store holds, if any.
    @MainActor
    private func importedLayout(_ account: Account) async throws -> String? {
        let mounted = try await Mounted(account, key: nil)
        let settings = await mounted.snapshots()[.settings]?.settings.settings ?? []
        await mounted.close()
        return settings.first { $0.key == .layoutMode }?.text
    }

    /// A synced legacy account, imported and activated.
    private func importedAccount(_ setup: Setup, service: ServiceAccount) throws -> (Account, [String: Data]) {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: service, setup: setup)
        writeDeviceDefaults(account)
        let before = legacyDigests(account)
        var notes: [String] = []
        XCTAssertEqual(driver(account, note: { notes.append($0) }).run(), .activated, "\(notes)")
        XCTAssertEqual(legacyDigests(account), before, "the legacy files are only read")
        return (account, before)
    }

    // MARK: The imported store, mounted

    /// The imported store mounted as the app mounts it (the admission's
    /// request), with the app's own executors in front of the synthetic
    /// service and the device key `key` in memory.
    @MainActor
    private final class Mounted {
        let session: AccountSession
        let effects: DataCoreEffects
        let keys: RecordingKeyStore
        let profiles: FakeProfiles
        let feed = DataCoreSyncStatusFeed()
        /// The app's cleanup work over the account's record, as
        /// `AccountDataCore` runs it.
        let work: DataCoreCleanupWork

        init(_ account: Account, key: Curve25519.KeyAgreement.PrivateKey?, unreadable: OSStatus? = nil) async throws {
            let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
            XCTAssertFalse(request.noLegacySource)
            let relay = DataCoreEffectRelay()
            session = try await AccountSession.open(request, onEffect: { relay.handle($0) })
            profiles = try FakeProfiles(names: [("Default", "Person 1")])
            keys = RecordingKeyStore(MemoryKeyStore(active: key))
            keys.unreadable = unreadable
            let record = DataCoreCleanupRecord(fileURL: account.directory.appendingPathComponent("core/sync-cleanup.json"))
            let tally = DataCoreEffectTally()
            work = DataCoreCleanupWork(record: record, tally: tally)
            let chromiumKeys = DataCoreChromiumKeys(notify: {})
            effects = DataCoreEffects(
                answers: session, endpoint: endpoint(),
                transport: DataCoreURLSessionTransport(configuration: FakeKeyService.configuration()),
                deviceKeys: keys,
                streamTransport: DataCoreURLSessionStreams(configuration: FakeKeyService.configuration()),
                profiles: DataCoreProfiles(record: DataCoreProfileRecord(fileURL: account.directory
                                               .appendingPathComponent(DataCoreProfileRecord.fileName)),
                                           bridge: profiles, store: session.mounted.store),
                spaces: DataCoreSpaceEffects(windows: FakeWindows(), deadline: .seconds(2)),
                cleanup: DataCoreCleanupEffects(record: record,
                                                artifacts: DataCoreBranchSyncArtifacts(keys: chromiumKeys),
                                                keys: keys, handover: session,
                                                quiesce: { chromiumKeys.dropAll() }, note: { _ in }),
                tally: tally)
            relay.attach { [effects] in effects.handle($0) }
            feed.begin(mount: 1)
            session.onSyncStatus { [feed] in feed.take($0, mount: 1) }
        }

        /// A cleanup as the Sync pane sends it (`AccountDataCore.runCleanupResult`).
        func cleanup(_ mode: Phi_Host_V1_SyncCleanupMode) async
            -> Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure> {
            await work.run(mode, on: session)
        }

        /// What the app does at each mount (`AccountDataCore.install`): it
        /// asks to unlock (a refusal is only logged there), then sends the
        /// cleanup that its record keeps as pending again. The answer of that
        /// cleanup, nil when none was sent.
        func mountWork() async throws -> Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure>? {
            _ = try? await session.unlockSync()
            guard let mode = work.pendingMode else { return nil }
            return await cleanup(mode)
        }

        func snapshots() async -> [Phi_Host_V1_Family: Phi_Host_V1_Snapshot] {
            await DataCoreFirstData.read(session, families: [.profiles, .spaces, .bookmarks, .settings]).snapshots
        }

        /// The titles of every bookmark row, sorted: a merge that doubles a
        /// row or loses one changes them.
        func bookmarkTitles() async -> [String] {
            (await snapshots()[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? []).sorted()
        }

        /// Waits until the unlock reaches `state` or `seconds` pass.
        func waitFor(_ state: DataCoreSyncState, seconds: Double = 15) async {
            let end = Date().addingTimeInterval(seconds)
            while feed.state != state, Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        }

        func close() async {
            effects.closeStreams()
            _ = try? await session.close()
        }
    }

    // MARK: Witnesses

    /// The synced account end to end: the Mac exporter carries the `sync/`
    /// files and the listed defaults (a real device's account defaults key
    /// names; the unlisted ones are left out by the exporter's rule, so the
    /// core accepts the export), the core imports the enrollment active and
    /// activates; the store mounts with every row and the proven settings,
    /// and its first unlock reads the legacy client's key from the same item
    /// (never creates one) and reaches ready. The legacy files keep their
    /// digests, and a second launch mounts by the claim without importing
    /// again, also after the device's defaults changed.
    @MainActor
    func testASyncedLegacyAccountIsImportedAndUnlocksWithItsLegacyKey() async throws {
        let service = try await serviceAccount()
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: service, setup: .paired)
        writeDeviceDefaults(account)
        let live = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: account.directory.appendingPathComponent("defaults/account_defaults.plist")),
            format: nil) as? [String: Any]
        XCTAssertEqual(Set(live.map { Array($0.keys) } ?? []), Self.realAccountDefaultsKeys)
        let before = legacyDigests(account)
        var notes: [String] = []
        XCTAssertEqual(driver(account, note: { notes.append($0) }).run(), .activated, "\(notes)")
        XCTAssertEqual(legacyDigests(account), before, "the legacy files are only read")
        let claim = try JSONSerialization.jsonObject(with: Data(contentsOf: account.directory
            .appendingPathComponent("core/claim.json"))) as? [String: Any]
        XCTAssertNotNil(claim?["imported_migration"] as? String)
        XCTAssertFalse(notes.contains { $0.contains(Self.parkedRegistration) })

        let mounted = try await Mounted(account, key: service.key)
        let snapshots = await mounted.snapshots()
        XCTAssertEqual(snapshots[.profiles]?.profiles.profiles.map(\.id), ["Default"])
        XCTAssertEqual(snapshots[.spaces]?.spaces.spaces.map(\.id), ["default-space"])
        let titles = Set(snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? [])
        XCTAssertTrue(titles.isSuperset(of: ["Published", "Unpublished"]), "\(titles)")
        let settings = snapshots[.settings]?.settings.settings ?? []
        XCTAssertEqual(settings.first { $0.key == .layoutMode }?.text, "comfortable",
                       "the proven account's sealed setting: \(settings)")
        XCTAssertEqual(settings.first { $0.key == .alwaysShowURLPath }?.boolean, true)
        // Every ordinary key has a register; one without a persistent value
        // holds its default as a derived seed (the coordinator's ruling of
        // 2026-12-03).
        XCTAssertEqual(DataCoreSettingRows.registers(snapshots[.settings]?.settings)?.keys,
                       Set(DataCoreSettingRows.ordinary))
        XCTAssertEqual(settings.first { $0.key == .theme }?.text, "default")
        XCTAssertEqual(snapshots[.spaces]?.spaces.spaces.first?.appearance.theme, "phi.theme.ocean")

        let made = FakeKeyService.requests.count
        let start = try await mounted.session.unlockSync()
        XCTAssertEqual(start, .started)
        await mounted.waitFor(.ready)
        XCTAssertEqual(mounted.feed.state, .ready, "\(FakeKeyService.requests)")
        XCTAssertTrue(mounted.keys.asked.contains(false), "the unlock read the device key")
        XCTAssertFalse(mounted.keys.asked.contains(true), "no key is created for an imported enrollment")
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, service.key.rawRepresentation)
        let unlock = Array(FakeKeyService.requests.dropFirst(made))
        XCTAssertFalse(unlock.contains { $0.hasPrefix("POST /keys/v1/devices") || $0.hasPrefix("PUT /keys/v1/account") },
                       "the legacy device is not registered again and no keys are made: \(unlock)")
        XCTAssertTrue(unlock.contains("GET /keys/v1/devices"), "\(unlock)")
        await mounted.close()

        // A second launch: the claim decides; the driver is not run, also
        // when the device's defaults changed since (a new seal would give a
        // new source digest).
        account.device.set("balanced", forKey: "layoutMode")
        let request = try DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory)
        XCTAssertFalse(request.noLegacySource)
        XCTAssertEqual(legacyDigests(account), before)
        let again = try await Mounted(account, key: service.key)
        let reread = await again.snapshots()
        XCTAssertEqual(reread[.settings]?.settings.settings.first { $0.key == .layoutMode }?.text, "comfortable")
        await again.close()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: account.directory.appendingPathComponent("core/migration").path), ["marker.json"])
    }

    /// The seal of the device's defaults (the coordinator's ruling R8): the
    /// listed keys from the persistent domain only (a registered default
    /// that `object(forKey:)` answers is absent), never the parked
    /// registration, taken before anything else and part of the source
    /// digest that the core records; a later change of the device's defaults
    /// does not reach the export.
    func testTheDeviceDefaultsAreSealedFromThePersistentDomainAndDigested() throws {
        let account = try account()
        try writeStore(account)
        writeDeviceDefaults(account)
        let registration = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        defer { UserDefaults.standard.setVolatileDomain(registration, forName: UserDefaults.registrationDomain) }
        account.device.register(defaults: ["suppressCloseIncognitoSpaceWarning": true])
        XCTAssertEqual(account.device.object(forKey: "suppressCloseIncognitoSpaceWarning") as? Bool, true)

        let listed = DataCoreLegacyExport.listedDeviceDefaults(
            persistentDomain: UserDefaults().persistentDomain(forName: account.suite))
        XCTAssertEqual(Set(listed.keys), ["phi.sync.cursorAccount", "phi.sync.hasAdopted", "phi.sync.entityId",
                                          "phi.sync.version", "phi.sync.hlcMax", "layoutMode",
                                          "layoutMode.phiSyncTs", "layoutMode.phiSyncVal", "alwaysShowURLPath"])
        XCTAssertTrue(DataCoreLegacyExport.listedDeviceDefaults(persistentDomain: nil).isEmpty)

        // The driver seals before it opens the session.
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        let work = account.directory.appendingPathComponent("core/migration")
        let seals = try FileManager.default.contentsOfDirectory(atPath: work.path)
            .filter { $0.hasPrefix("device-defaults-") }
        XCTAssertEqual(seals.count, 1)
        let seal = work.appendingPathComponent(seals[0])
        let sealed = try PropertyListSerialization.propertyList(from: Data(contentsOf: seal), format: nil)
            as? [String: Any]
        XCTAssertEqual(Set(sealed.map { Array($0.keys) } ?? []),
                       Set(listed.keys).union([DataCoreDeviceDefaultsSeal.sourceMark]))
        XCTAssertEqual(sealed?["layoutMode"] as? String, "comfortable")
        XCTAssertNil(try Data(contentsOf: seal).range(of: Data(Self.parkedRegistration.utf8)))
        // Taken from the device-level seal of the data root, trusted because
        // no store of this branch was mounted there before.
        XCTAssertTrue(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(account)).trusted)
        XCTAssertNil(try Data(contentsOf: DataCoreDeviceDefaultsSeal.url(dataRoot: dataRoot(account)))
            .range(of: Data(Self.parkedRegistration.utf8)))

        // The seal is part of the digest: the source with it differs from
        // the files alone, and its copy in a sealed source digests the same.
        let files = try DataCoreLegacySource.discover(in: account.directory)
        let source = files.including(deviceDefaults: seal)
        XCTAssertNotEqual(try source.digest(), try files.digest())
        let copy = try source.seal(into: work.appendingPathComponent("probe", isDirectory: true))
        XCTAssertEqual(try copy.digest(), try source.digest())
        XCTAssertEqual(copy.deviceDefaults?.lastPathComponent, DataCoreLegacySource.deviceDefaultsName)

        // A later change of the device's defaults is not sealed again.
        account.device.set("balanced", forKey: "layoutMode")
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        let resealed = try PropertyListSerialization.propertyList(from: Data(contentsOf: seal), format: nil)
            as? [String: Any]
        XCTAssertEqual(resealed?["layoutMode"] as? String, "comfortable")
    }

    /// The device-level seal (the coordinator's ruling of 2026-12-03): taken
    /// once, before any store of the branch could write the settings, so a
    /// change of the device's defaults afterwards (the settings mirror
    /// following the guest's store, or a guest session's edit) does not
    /// reach the account's import; the proven setting is the legacy one.
    @MainActor
    func testAChangeAfterTheDeviceSealDoesNotReachTheImport() async throws {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: offlineService(), setup: .paired)
        writeDeviceDefaults(account)
        XCTAssertTrue(sealDevice(account))
        XCTAssertFalse(sealDevice(account), "never rewritten")
        // The guest's store mounted and its values were written meanwhile.
        account.device.set("balanced", forKey: "layoutMode")
        account.device.set(false, forKey: "alwaysShowURLPath")
        XCTAssertEqual(driver(account).run(), .activated)
        let layout = try await importedLayout(account)
        XCTAssertEqual(layout, "comfortable")
    }

    /// A device where a store of this branch was mounted before the
    /// device-level seal (an earlier build ran: some `users/*/core/claim.json`
    /// exists) cannot prove its settings: the seal is untrusted, the
    /// per-source seal leaves `phi.sync.cursorAccount` out, and the import
    /// attributes none of the device's values to the account: they are the
    /// store's first values without a stamp (derived seeds, the owner's
    /// decision of 2026-12-03 on question 2), and the sidecar's stamp is not
    /// carried. An unreadable device-level seal counts as untrusted too, and
    /// the device's values then come from the live domain, without the proof.
    @MainActor
    func testAnUntrustedDeviceSealProvesNoSettings() async throws {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: offlineService(), setup: .paired)
        writeDeviceDefaults(account)
        let guest = dataRoot(account).appendingPathComponent("users/default-account-id/core", isDirectory: true)
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        try Data("{\"no_legacy_source\":true}\n".utf8).write(to: guest.appendingPathComponent("claim.json"))
        XCTAssertTrue(sealDevice(account))
        XCTAssertFalse(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(account)).trusted)
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        let seal = try sourceDeviceSeal(account)
        XCTAssertNil(seal[DataCoreDeviceDefaultsSeal.cursorAccountKey])
        XCTAssertEqual(seal["layoutMode"] as? String, "comfortable", "the values are exported")
        XCTAssertEqual(driver(account).run(), .activated)
        let layout = try await importedLayout(account)
        XCTAssertEqual(layout, "comfortable", "the device's value as a first value")
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory)["layoutMode"], [0, 0],
                       "a derived seed, not the sidecar's stamp")

        let other = try self.account()
        writeDeviceDefaults(other)
        let file = DataCoreDeviceDefaultsSeal.url(dataRoot: dataRoot(other))
        try Data("not a property list".utf8).write(to: file)
        XCTAssertFalse(sealDevice(other), "an existing file is never rewritten")
        XCTAssertFalse(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(other)).trusted)
        XCTAssertNil(DataCoreDeviceDefaultsSeal.stored(dataRoot: dataRoot(other)))
        let live = DataCoreDeviceDefaultsSeal.sourceSeal(dataRoot: dataRoot(other), persistentDomain: {
            UserDefaults().persistentDomain(forName: other.suite)
        })
        XCTAssertNil(live[DataCoreDeviceDefaultsSeal.cursorAccountKey])
        XCTAssertEqual(live["layoutMode"] as? String, "comfortable", "the live values, without the proof")
        XCTAssertEqual(live[DataCoreDeviceDefaultsSeal.sourceMark] as? Bool, true)
        XCTAssertNil(live["phi.sync.pendingDeviceRegistration.DEVICE"])
    }

    /// A restore of an archive from before the core (docs/phi-data-core.md,
    /// "Backup and restore of the data folder"): no store was mounted in the
    /// restored folder, so the next launch would take a trusted seal of this
    /// installation's settings and publish them as the user's edits. The seal
    /// that the restore leaves is untrusted: the import takes the values as
    /// first values without a stamp. The archive's own values go before the
    /// running installation's.
    @MainActor
    func testARestoredLegacyFolderNeverProvesTheRunningInstallationsSettings() async throws {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: offlineService(), setup: .paired)
        writeDeviceDefaults(account)
        let running = try self.account()
        writeDeviceDefaults(running)
        XCTAssertTrue(sealDevice(running))
        XCTAssertTrue(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(running)).trusted)
        running.device.set("balanced", forKey: "layoutMode")

        try DataCoreDeviceDefaultsSeal.distrust(
            restored: dataRoot(account), running: dataRoot(running),
            persistentDomain: { XCTFail("the running folder's file goes before the live domain"); return nil })
        let left = DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(account))
        XCTAssertFalse(left.trusted)
        XCTAssertEqual(left.values["layoutMode"] as? String, "comfortable")
        XCTAssertFalse(sealDevice(account), "the next launch takes no seal of its own")
        XCTAssertEqual(driver(account).run(), .activated)
        let layout = try await importedLayout(account)
        XCTAssertEqual(layout, "comfortable", "the value is not lost")
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory)["layoutMode"], [0, 0],
                       "a first value without a stamp, never published")

        // The folder's own trusted file: its values stay, its trust does not.
        let own = try self.account()
        writeDeviceDefaults(own)
        own.device.set("compact", forKey: "layoutMode")
        XCTAssertTrue(sealDevice(own))
        try DataCoreDeviceDefaultsSeal.distrust(restored: dataRoot(own), running: dataRoot(running),
                                                persistentDomain: { nil })
        XCTAssertFalse(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(own)).trusted)
        XCTAssertEqual(DataCoreDeviceDefaultsSeal.read(dataRoot: dataRoot(own)).values["layoutMode"] as? String,
                       "compact")
    }

    /// An absent device-level seal (its write failed): the import still
    /// carries the device's values, from the live domain and without
    /// `phi.sync.cursorAccount`, so they are the store's first values and
    /// none is lost (the coordinator's ruling of 2026-12-03).
    @MainActor
    func testWithoutADeviceSealTheLiveValuesAreFirstValues() async throws {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: offlineService(), setup: .paired)
        writeDeviceDefaults(account)
        // No device-level seal is taken (`sealDevice` is not called).
        func unsealedDriver(stopped: Bool) -> DataCoreMigrationDriver {
            DataCoreMigrationDriver(accountDirectory: account.directory, backend: account.owner.backend,
                                    storageID: account.owner.storageID, appBuild: "1",
                                    isStopped: { stopped }, note: { _ in },
                                    devicePersistentDomain: { [suite = account.suite] in
                                        UserDefaults().persistentDomain(forName: suite)
                                    })
        }
        XCTAssertEqual(unsealedDriver(stopped: true).run(), .stopped)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: DataCoreDeviceDefaultsSeal.url(dataRoot: dataRoot(account)).path))
        let seal = try sourceDeviceSeal(account)
        XCTAssertNil(seal[DataCoreDeviceDefaultsSeal.cursorAccountKey])
        XCTAssertEqual(seal["layoutMode"] as? String, "comfortable")
        XCTAssertEqual(unsealedDriver(stopped: false).run(), .activated)
        let layout = try await importedLayout(account)
        XCTAssertEqual(layout, "comfortable")
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory)["layoutMode"], [0, 0])
    }

    /// A per-source seal that an earlier build of the branch took from the
    /// live domain (unmarked, with `phi.sync.cursorAccount`) is not trusted:
    /// with an untrusted device-level seal it is replaced from that seal,
    /// without the proof, and the import attributes none of the device's
    /// values to the account: they are first values without a stamp.
    @MainActor
    func testAnEarlierBuildsPerSourceSealIsReplacedFromTheDeviceSeal() async throws {
        let account = try account()
        try writeStore(account)
        try writeSyncState(account, service: offlineService(), setup: .paired)
        writeDeviceDefaults(account)
        let files = try DataCoreLegacySource.discover(in: account.directory).digest()
        let work = account.directory.appendingPathComponent("core/migration", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let earlier = DataCoreLegacyExport.listedDeviceDefaults(
            persistentDomain: UserDefaults().persistentDomain(forName: account.suite))
        XCTAssertNotNil(earlier[DataCoreDeviceDefaultsSeal.cursorAccountKey])
        try PropertyListSerialization.data(fromPropertyList: earlier, format: .binary, options: 0)
            .write(to: work.appendingPathComponent("device-defaults-\(files.map { String(format: "%02x", $0) }.joined()).plist"))
        // An earlier build of the branch also mounted a store here.
        let claimed = dataRoot(account).appendingPathComponent("users/other-account/core", isDirectory: true)
        try FileManager.default.createDirectory(at: claimed, withIntermediateDirectories: true)
        try Data("{\"no_legacy_source\":true}\n".utf8).write(to: claimed.appendingPathComponent("claim.json"))
        XCTAssertEqual(driver(account, isStopped: { true }).run(), .stopped)
        let seal = try sourceDeviceSeal(account)
        XCTAssertEqual(seal[DataCoreDeviceDefaultsSeal.sourceMark] as? Bool, true)
        XCTAssertNil(seal[DataCoreDeviceDefaultsSeal.cursorAccountKey])
        XCTAssertEqual(driver(account).run(), .activated)
        let layout = try await importedLayout(account)
        XCTAssertEqual(layout, "comfortable")
        XCTAssertEqual(try settingRegisterStates(accountDirectory: account.directory)["layoutMode"], [0, 0])
    }

    /// Form A (no enrollment record): the import activates with the local
    /// data, the store mounts, the unlock answers "not enrolled" and asks for
    /// no key, and the setup offers the join by recovery code, which is
    /// admitted.
    @MainActor
    func testAFormAImportShowsSetupRequiredAndJoinsByRecoveryCode() async throws {
        let service = try await serviceAccount()
        let (account, before) = try importedAccount(.noEnrollment, service: service)
        let mounted = try await Mounted(account, key: service.key)
        let read = await mounted.snapshots()
        let titles = Set(read[.bookmarks]?.bookmarks.bookmarks.map(\.title) ?? [])
        XCTAssertTrue(titles.isSuperset(of: ["Published", "Unpublished"]), "\(titles)")
        let start = try await mounted.session.unlockSync()
        XCTAssertEqual(start, .notEnrolled)
        XCTAssertEqual(mounted.feed.state, .notStarted)
        XCTAssertTrue(mounted.keys.asked.isEmpty, "no key is read or created")
        try await joins(mounted, code: service.code)
        XCTAssertEqual(legacyDigests(account), before)
        await mounted.close()
    }

    /// State 5 (the first device whose code was not confirmed): imported
    /// with the inactive record; the unlock answers "not enrolled" and asks
    /// for no key; the reset is admitted and replaces the device key; the
    /// join by recovery code is admitted as well (a second import).
    @MainActor
    func testAnUnconfirmedFirstDeviceIsImportedInactiveWithResetAndJoinAdmitted() async throws {
        let service = try await serviceAccount()
        let (account, _) = try importedAccount(.unconfirmed, service: service)
        let mounted = try await Mounted(account, key: service.key)
        let answer1 = try await mounted.session.unlockSync()
        XCTAssertEqual(answer1, .notEnrolled)
        XCTAssertTrue(mounted.keys.asked.isEmpty, "no key is read or created while inactive")
        // The pane offers Remove and Reset in this state by the account's
        // list, which shows this Mac active.
        let devices = try await mounted.session.listDevices()
        XCTAssertEqual(devices.outcome, .listed)
        XCTAssertTrue(DataCoreCleanupOffer.removeAndReset(state: mounted.feed.state, devices: devices.devices),
                      "\(devices.devices)")
        let reset = try await mounted.session.resetAccountSyncData()
        XCTAssertEqual(reset.outcome, .accountSyncDataDeleted)
        XCTAssertNotEqual(mounted.keys.activeKey?.rawRepresentation, service.key.rawRepresentation,
                          "the reset's linked rotation replaced the device key")
        XCTAssertFalse(mounted.keys.asked.contains(true))
        await mounted.close()

        let other = try await serviceAccount()
        let (second, _) = try importedAccount(.unconfirmed, service: other)
        let join = try await Mounted(second, key: other.key)
        let answer2 = try await join.session.unlockSync()
        XCTAssertEqual(answer2, .notEnrolled)
        try await joins(join, code: other.code)
        await join.close()
    }

    /// The Keychain holds a key of another ID than the record names: the
    /// data is shown, the unlock ends at "needs join" without creating or
    /// replacing a key, and the report asks for a setup (the pane's setup
    /// row). The pane offers no Remove or Reset there; the core refuses both
    /// before any request reaches the service (core M6-4 fix C), and nothing
    /// changes. The setup row's join by recovery code is admitted directly
    /// (core M6-4 fix A: the core runs the reconfiguration first) and pairs
    /// with the Keychain's key, which stays the one item; the next unlock
    /// reaches ready and nothing is doubled.
    @MainActor
    func testAKeyOfAnotherIDJoinsDirectlyAndRefusesARemovalOrResetBeforeTheService() async throws {
        let service = try await serviceAccount()
        let (account, _) = try importedAccount(.paired, service: service)
        let other = Curve25519.KeyAgreement.PrivateKey()
        let mounted = try await Mounted(account, key: other)
        let before = await mounted.bookmarkTitles()
        XCTAssertTrue(before.contains("Published"), "\(before)")
        let started = try await mounted.session.unlockSync()
        XCTAssertEqual(started, .started)
        await mounted.waitFor(.needsJoin)
        XCTAssertEqual(mounted.feed.state, .needsJoin, "\(FakeKeyService.requests)")
        XCTAssertEqual(mounted.feed.state.title, "This Mac isn’t set up for sync")
        await eventually(5) { mounted.session.syncReport?.setupRequired == true }
        XCTAssertEqual(mounted.session.syncReport?.setupRequired, true, "the setup row shows")
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: mounted.feed.state, devices: nil))
        XCTAssertFalse(mounted.keys.asked.contains(true))
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, other.rawRepresentation, "the item is untouched")

        let sent = FakeKeyService.requests.count
        for mode in [Phi_Host_V1_SyncCleanupMode.resetAccountSyncData, .removeThisDevice] {
            do {
                let answer = mode == .removeThisDevice
                    ? try await mounted.session.removeThisDevice()
                    : try await mounted.session.resetAccountSyncData()
                XCTFail("\(mode) admitted: \(answer.outcome)")
            } catch AccountSessionError.failed(let error) {
                XCTAssertEqual(error.code, .recoveryRequired, "\(mode)")
            } catch {
                XCTFail("\(mode): \(error)")
            }
        }
        XCTAssertEqual(FakeKeyService.requests.count, sent,
                       "no request reached the service: \(FakeKeyService.requests.dropFirst(sent))")
        XCTAssertEqual(mounted.feed.state, .needsJoin)
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, other.rawRepresentation)
        XCTAssertTrue(mounted.keys.stagedRaw.isEmpty, "nothing minted")
        XCTAssertFalse(mounted.keys.asked.contains(true))

        let (page, notes) = await tryJoin(mounted, code: service.code)
        XCTAssertEqual(page, .done, "\(notes)")
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, other.rawRepresentation,
                       "the join registers the Keychain's key; nothing replaced it")
        XCTAssertTrue(mounted.keys.stagedRaw.isEmpty)
        XCTAssertEqual(FakeKeyService.thisDeviceID, Self.legacyKeyID(other))
        _ = try await mounted.session.unlockSync()
        await mounted.waitFor(.ready)
        XCTAssertEqual(mounted.feed.state, .ready, "\(FakeKeyService.requests.dropFirst(sent))")
        let after = await mounted.bookmarkTitles()
        XCTAssertEqual(after, before, "nothing doubled or lost")
        await mounted.close()
    }

    /// No key in the Keychain, the account's only device: the store mounts
    /// and shows its data, the unlock ends at "the sync key is missing"
    /// reading the item once and creating nothing, and the pane offers
    /// Remove and Reset. The removal is refused by the service (the last
    /// active device) and changes no key. The reset completes (core M6-4 fix
    /// B: the rotation mints the new key and the app's ACTIVATE takes it
    /// over the absence), with exactly one new key. The first setup of the
    /// new account follows with that key, and the next unlock reaches ready
    /// with the data once.
    @MainActor
    func testAMissingKeyIsResetWithOneNewKeyAndTheFirstSetupFollows() async throws {
        let service = try await serviceAccount()
        let (account, _) = try importedAccount(.paired, service: service)
        let mounted = try await Mounted(account, key: nil)
        let before = await mounted.bookmarkTitles()
        XCTAssertTrue(Set(before).isSuperset(of: ["Published", "Unpublished"]), "\(before)")
        let started = try await mounted.session.unlockSync()
        XCTAssertEqual(started, .started)
        await mounted.waitFor(.deviceKeyMissing)
        XCTAssertEqual(mounted.feed.state, .deviceKeyMissing)
        XCTAssertEqual(mounted.feed.state.title, "This Mac’s sync key is missing")
        XCTAssertEqual(mounted.feed.state.detail,
                       "Nothing is synced. Remove this Mac or reset sync, then set it up again.")
        XCTAssertEqual(mounted.keys.asked, [false], "read once, never created")
        XCTAssertNil(mounted.keys.activeKey)
        XCTAssertTrue(DataCoreCleanupOffer.removeAndReset(state: mounted.feed.state, devices: nil))
        XCTAssertFalse(DataCoreCleanupOffer.setUpAgain(state: mounted.feed.state))

        let removal = try await cleanup(mounted, .removeThisDevice)
        XCTAssertEqual(removal, [.lastActiveDevice])
        XCTAssertNil(mounted.keys.activeKey)
        XCTAssertTrue(mounted.keys.stagedRaw.isEmpty)
        let reset = try await cleanup(mounted, .resetAccountSyncData)
        XCTAssertEqual(reset.last, .accountSyncDataDeleted, "\(reset)")
        let minted = try XCTUnwrap(mounted.keys.activeKey, "the reset's rotation activated a key")
        XCTAssertEqual(Set(mounted.keys.stagedRaw), [minted.rawRepresentation], "one new key")
        XCTAssertFalse(mounted.keys.asked.contains(true), "the host created no key of its own")
        XCTAssertTrue(FakeKeyService.profileIDs.isEmpty, "the account's sync data is deleted")

        let (page, notes) = await setsUp(mounted)
        XCTAssertEqual(page, .done, "\(notes)")
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, minted.rawRepresentation, "no other key")
        XCTAssertEqual(FakeKeyService.thisDeviceID, Self.legacyKeyID(minted))
        _ = try await mounted.session.unlockSync()
        await mounted.waitFor(.ready)
        XCTAssertEqual(mounted.feed.state, .ready, "\(FakeKeyService.requests)")
        let after = await mounted.bookmarkTitles()
        XCTAssertEqual(after, before, "nothing doubled or lost")
        await mounted.close()
    }

    /// No key in the Keychain beside another active device of the account:
    /// the removal completes (the service revokes exactly this device, and
    /// the rotation mints one new key that the app activates over the
    /// absence); the setup row's join by recovery code then pairs with that
    /// key, the next unlock reaches ready, and nothing is doubled.
    @MainActor
    func testAMissingKeyBesideAnotherDeviceIsRemovedAndJoinsWithoutDoubling() async throws {
        let service = try await serviceAccount()
        FakeKeyService.addOtherDevice()
        let (account, _) = try importedAccount(.paired, service: service)
        let mounted = try await Mounted(account, key: nil)
        let before = await mounted.bookmarkTitles()
        let started = try await mounted.session.unlockSync()
        XCTAssertEqual(started, .started)
        await mounted.waitFor(.deviceKeyMissing)
        XCTAssertEqual(mounted.feed.state, .deviceKeyMissing)
        XCTAssertEqual(mounted.keys.asked, [false])
        XCTAssertTrue(DataCoreCleanupOffer.removeAndReset(state: mounted.feed.state, devices: nil))

        let removal = try await cleanup(mounted, .removeThisDevice)
        XCTAssertEqual(removal.last, .deviceRemoved, "\(removal)")
        XCTAssertEqual(FakeKeyService.revokedIDs, [service.deviceID])
        let minted = try XCTUnwrap(mounted.keys.activeKey)
        XCTAssertEqual(Set(mounted.keys.stagedRaw), [minted.rawRepresentation], "one new key")
        XCTAssertFalse(mounted.keys.asked.contains(true))

        let (page, notes) = await tryJoin(mounted, code: service.code)
        XCTAssertEqual(page, .done, "\(notes)")
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, minted.rawRepresentation)
        XCTAssertEqual(FakeKeyService.thisDeviceID, Self.legacyKeyID(minted))
        _ = try await mounted.session.unlockSync()
        await mounted.waitFor(.ready)
        XCTAssertEqual(mounted.feed.state, .ready, "\(FakeKeyService.requests)")
        let after = await mounted.bookmarkTitles()
        XCTAssertEqual(after, before, "nothing doubled or lost")
        await mounted.close()
    }

    /// A Keychain that cannot be read now (core ABI 1.67) beside another
    /// active device, where a missing key would be removed and replaced: the
    /// unlock ends at its own state, reading the item once and creating
    /// nothing; the pane offers neither Remove nor Reset, and a removal or a
    /// reset sent anyway answers `pending` and sends, stages and replaces
    /// nothing. Once the Keychain can be read, a new unlock (the pane's Try
    /// Again) reaches ready with the same key.
    @MainActor
    func testAnUnreadableKeychainReplacesNoKeyAndANewUnlockReachesReady() async throws {
        let service = try await serviceAccount()
        FakeKeyService.addOtherDevice()
        let (account, _) = try importedAccount(.paired, service: service)
        let mounted = try await Mounted(account, key: service.key)
        mounted.keys.unreadable = errSecInteractionNotAllowed
        let started = try await mounted.session.unlockSync()
        XCTAssertEqual(started, .started)
        await mounted.waitFor(.deviceKeyUnavailable)
        XCTAssertEqual(mounted.feed.state, .deviceKeyUnavailable)
        XCTAssertEqual(mounted.keys.asked, [false], "read once, never created")
        XCTAssertTrue(mounted.feed.state.offersUnlockRetry)
        XCTAssertFalse(DataCoreCleanupOffer.removeAndReset(state: mounted.feed.state, devices: nil))

        mounted.keys.unreadable = errSecAuthFailed
        let sent = FakeKeyService.requests.count
        let removal = try await mounted.session.removeThisDevice()
        XCTAssertEqual(removal.outcome, .pending)
        let reset = try await mounted.session.resetAccountSyncData()
        XCTAssertEqual(reset.outcome, .pending)
        XCTAssertEqual(FakeKeyService.requests.count, sent,
                       "nothing reached the service: \(FakeKeyService.requests.dropFirst(sent))")
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, service.key.rawRepresentation, "no key replaced")
        XCTAssertTrue(mounted.keys.stagedRaw.isEmpty, "nothing minted")
        XCTAssertFalse(mounted.keys.asked.contains(true))

        mounted.keys.unreadable = nil
        _ = try await mounted.session.unlockSync()
        await mounted.waitFor(.ready)
        XCTAssertEqual(mounted.feed.state, .ready, "\(FakeKeyService.requests.dropFirst(sent))")
        XCTAssertEqual(mounted.keys.activeKey?.rawRepresentation, service.key.rawRepresentation)
        await mounted.close()
    }

    /// What the Sync pane says for a cleanup's result.
    private static func shown(_ result: Result<Phi_Host_V1_SyncCleanup, DataCoreCleanupFailure>) -> String {
        switch result {
        case .success(let answer): DataCoreCleanupText.message(answer)
        case .failure(let failure): DataCoreCleanupText.message(failure)
        }
    }

    private static let keychainNothingChanged =
        "Phi can’t read this Mac’s sync key right now, so nothing was changed. Unlock your keychain and try again."

    /// The user confirms a removal or a reset while the Keychain cannot be
    /// read (core ABI 1.67): the core changes nothing and answers `pending`.
    /// The app says that nothing was changed and keeps nothing to send again:
    /// a launch with the Keychain still locked sends no cleanup and offers
    /// only the unlock's Try Again; once the Keychain can be read the unlock
    /// reaches ready and sync runs; a later launch sends no cleanup, so the
    /// service removes and deletes nothing without a new confirmation. Sync
    /// was never stopped, and nothing says that it was.
    @MainActor
    private func confirmWithAnUnreadableKeychain(_ mode: Phi_Host_V1_SyncCleanupMode,
                                                 otherDevice: Bool) async throws {
        let service = try await serviceAccount()
        if otherDevice { FakeKeyService.addOtherDevice() }
        let (account, _) = try importedAccount(.paired, service: service)
        let path = mode == .removeThisDevice ? "revoke-operations" : "reset-operations"
        let first = try await Mounted(account, key: service.key)
        let firstMount = try await first.mountWork()
        XCTAssertNil(firstMount)
        await first.waitFor(.ready)
        XCTAssertEqual(first.feed.state, .ready)
        first.keys.unreadable = errSecInteractionNotAllowed
        let confirmed = await first.cleanup(mode)
        XCTAssertEqual(Self.shown(confirmed), Self.keychainNothingChanged, "\(mode)")
        XCTAssertNil(first.work.pendingMode, "\(mode): nothing is kept to send again")
        // Sync was not stopped, and Sync Now still runs a round.
        XCTAssertEqual(first.feed.state, .ready)
        let asked = try await first.session.requestSync(.user)
        XCTAssertEqual(asked, .requested)
        await first.close()

        // A launch with the Keychain still locked.
        let second = try await Mounted(account, key: service.key, unreadable: errSecInteractionNotAllowed)
        let atMount = try await second.mountWork()
        XCTAssertNil(atMount, "\(mode): no cleanup is sent at the mount")
        await second.waitFor(.deviceKeyUnavailable)
        XCTAssertEqual(second.feed.state, .deviceKeyUnavailable)
        XCTAssertTrue(second.feed.state.offersUnlockRetry)
        XCTAssertNil(second.work.pendingMode, "\(mode): no continue button beside the unlock's Try Again")
        // The unlock's Try Again once the Keychain can be read.
        second.keys.unreadable = nil
        _ = try await second.session.unlockSync()
        await second.waitFor(.ready)
        XCTAssertEqual(second.feed.state, .ready)
        let again = try await second.session.requestSync(.user)
        XCTAssertEqual(again, .requested)
        await second.close()

        // A later launch sends nothing and deletes nothing.
        let third = try await Mounted(account, key: service.key)
        let later = try await third.mountWork()
        XCTAssertNil(later, "\(mode): no cleanup is sent at a later mount")
        await third.waitFor(.ready)
        XCTAssertEqual(third.feed.state, .ready, "\(mode)")
        XCTAssertFalse(FakeKeyService.requests.contains { $0.contains(path) },
                       "\(mode): \(FakeKeyService.requests.filter { $0.contains("operations") })")
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty, "\(mode)")
        XCTAssertTrue(FakeKeyService.holdsAccountKeys, "\(mode): the account's keys are kept")
        XCTAssertFalse(FakeKeyService.profileIDs.isEmpty, "\(mode): the account's sync data is kept")
        XCTAssertEqual(third.keys.activeKey?.rawRepresentation, service.key.rawRepresentation, "\(mode)")
        XCTAssertTrue(third.keys.stagedRaw.isEmpty, "\(mode)")
        await third.close()
    }

    @MainActor
    func testAResetConfirmedWhileTheKeychainCannotBeReadIsNeverSentAgain() async throws {
        try await confirmWithAnUnreadableKeychain(.resetAccountSyncData, otherDevice: false)
    }

    @MainActor
    func testARemovalConfirmedWhileTheKeychainCannotBeReadIsNeverSentAgain() async throws {
        try await confirmWithAnUnreadableKeychain(.removeThisDevice, otherDevice: true)
    }

    /// A removal that the core journaled and that answered `pending` for
    /// another reason (the service's answer went missing) keeps today's
    /// behaviour: it is kept, its button continues it, and each mount sends
    /// it again, also one with the Keychain locked, until it finishes.
    @MainActor
    func testARemovalPendingForAnotherReasonIsStillContinued() async throws {
        let service = try await serviceAccount()
        FakeKeyService.addOtherDevice()
        let (account, _) = try importedAccount(.paired, service: service)
        let first = try await Mounted(account, key: service.key)
        let firstMount = try await first.mountWork()
        XCTAssertNil(firstMount)
        await first.waitFor(.ready)
        FakeKeyService.dropNext("/keys/v1/revoke-operations")
        let confirmed = await first.cleanup(.removeThisDevice)
        XCTAssertEqual(try confirmed.get().outcome, .pending)
        XCTAssertEqual(first.work.pendingMode, .removeThisDevice)
        XCTAssertEqual(Self.shown(confirmed),
                       "This didn’t finish yet. Phi continues it the next time it starts, or now with the button below. Sync stays off until it finishes.")
        XCTAssertEqual(DataCoreCleanupText.continueTitle(.removeThisDevice), "Continue Removing This Mac")
        // What the message says: the journaled cleanup stopped the unlock
        // (the pane offers no Sync Now then), and the store runs no round.
        await first.waitFor(.stopped)
        XCTAssertEqual(first.feed.state, .stopped)
        let asked = try await first.session.requestSync(.user)
        XCTAssertEqual(asked, .notReady)
        await first.close()

        // A launch with the Keychain locked sends it again (the core resumes
        // its journal, and the rotation cannot read the Keychain): it is
        // still pending and kept. The store refuses the unlock while the
        // cleanup is journaled, so the status is not `deviceKeyUnavailable`
        // and the pane shows the continue button alone.
        let second = try await Mounted(account, key: service.key, unreadable: errSecInteractionNotAllowed)
        let locked = try await second.mountWork()
        XCTAssertEqual(try locked?.get().outcome, .pending)
        XCTAssertEqual(second.work.pendingMode, .removeThisDevice)
        XCTAssertEqual(second.feed.state, .notStarted)
        XCTAssertFalse(second.feed.state.offersUnlockRetry)
        await second.close()

        // Once the Keychain can be read, the next mount finishes it.
        let third = try await Mounted(account, key: service.key)
        let finished = try await third.mountWork()
        XCTAssertEqual(try finished?.get().outcome, .deviceRemoved)
        XCTAssertNil(third.work.pendingMode)
        XCTAssertEqual(FakeKeyService.revokedIDs, [service.deviceID])
        await third.close()
    }

    /// The mounts after a cleanup that kept nothing: none sends a cleanup,
    /// the unlock reaches `state` (ready with the account's key), and the
    /// service removed and deleted nothing.
    @MainActor
    private func laterMountsSendNothing(_ account: Account, service: ServiceAccount, path: String,
                                        key: Curve25519.KeyAgreement.PrivateKey?? = .none,
                                        state: DataCoreSyncState = .ready, _ label: String) async throws {
        for _ in 0..<2 {
            let mounted = try await Mounted(account, key: key ?? service.key)
            let atMount = try await mounted.mountWork()
            XCTAssertNil(atMount, "\(label): no cleanup is sent at a later mount")
            await mounted.waitFor(state)
            XCTAssertEqual(mounted.feed.state, state, "\(label)")
            await mounted.close()
        }
        XCTAssertFalse(FakeKeyService.requests.contains { $0.contains(path) },
                       "\(label): \(FakeKeyService.requests.filter { $0.contains("operations") })")
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty, "\(label)")
        XCTAssertTrue(FakeKeyService.holdsAccountKeys, "\(label): the account's keys are kept")
        XCTAssertFalse(FakeKeyService.profileIDs.isEmpty, "\(label): the account's sync data is kept")
    }

    /// The user confirms a removal or a reset while the Keychain's answer is
    /// still outstanding, and the mount closes (a sign-out, a quit) before it
    /// comes: the core answers `pending` for a work that it never began.
    /// Nothing is kept, and no later mount sends it.
    @MainActor
    private func closeWhileTheKeyCheckWaits(_ mode: Phi_Host_V1_SyncCleanupMode, otherDevice: Bool) async throws {
        let service = try await serviceAccount()
        if otherDevice { FakeKeyService.addOtherDevice() }
        let (account, _) = try importedAccount(.paired, service: service)
        let path = mode == .removeThisDevice ? "revoke-operations" : "reset-operations"
        let first = try await Mounted(account, key: service.key)
        let firstMount = try await first.mountWork()
        XCTAssertNil(firstMount)
        await first.waitFor(.ready)
        let release = first.keys.holdNextRead()
        let sent = Task { await first.cleanup(mode) }
        await eventually(5) { first.keys.holding }
        XCTAssertTrue(first.keys.holding, "\(mode): the key check waits for the Keychain")
        let closing = Task { await first.close() }
        try await Task.sleep(for: .milliseconds(150))
        release.signal()
        await closing.value
        let result = await sent.value
        XCTAssertEqual(result.failure, .unavailable, "\(mode): \(result)")
        XCTAssertNil(first.work.pendingMode, "\(mode): nothing is kept to send again")
        try await laterMountsSendNothing(account, service: service, path: path, "\(mode)")
    }

    @MainActor
    func testAResetCutOffByACloseBeforeTheKeyCheckIsNeverSentAgain() async throws {
        try await closeWhileTheKeyCheckWaits(.resetAccountSyncData, otherDevice: false)
    }

    @MainActor
    func testARemovalCutOffByACloseBeforeTheKeyCheckIsNeverSentAgain() async throws {
        try await closeWhileTheKeyCheckWaits(.removeThisDevice, otherDevice: true)
    }

    /// The device list that a removal or a reset of an imported account
    /// whose key the store does not know reads before anything is staged (here
    /// the Keychain holds no key, so the store never learned it) gets no
    /// answer: the core answers `pending` with nothing journaled. Nothing is
    /// kept; the user starts it again.
    @MainActor
    func testADeviceListThatGetsNoAnswerKeepsNothing() async throws {
        for (mode, otherDevice) in [(Phi_Host_V1_SyncCleanupMode.resetAccountSyncData, false),
                                    (.removeThisDevice, true)] {
            let service = try await serviceAccount()
            if otherDevice { FakeKeyService.addOtherDevice() }
            let (account, _) = try importedAccount(.paired, service: service)
            let path = mode == .removeThisDevice ? "revoke-operations" : "reset-operations"
            let first = try await Mounted(account, key: nil)
            let firstMount = try await first.mountWork()
            XCTAssertNil(firstMount)
            await first.waitFor(.deviceKeyMissing)
            let before = FakeKeyService.requests.count
            FakeKeyService.dropNext("/keys/v1/devices")
            let result = await first.cleanup(mode)
            XCTAssertTrue(FakeKeyService.requests.dropFirst(before).contains("GET /keys/v1/devices"),
                          "\(mode): \(FakeKeyService.requests.dropFirst(before))")
            XCTAssertEqual(result.failure, .unavailable, "\(mode): \(result)")
            XCTAssertNil(first.work.pendingMode, "\(mode)")
            await first.close()
            try await laterMountsSendNothing(account, service: service, path: path, key: .some(nil),
                                             state: .deviceKeyMissing, "\(mode)")
        }
    }

    /// A reset whose PUT got no answer was begun by the core (it is
    /// journaled): it is kept and the next mount sends it again, which
    /// finishes it.
    @MainActor
    func testAResetWhosePutGotNoAnswerIsKeptAndContinued() async throws {
        let service = try await serviceAccount()
        let (account, _) = try importedAccount(.paired, service: service)
        let first = try await Mounted(account, key: service.key)
        let firstMount = try await first.mountWork()
        XCTAssertNil(firstMount)
        await first.waitFor(.ready)
        FakeKeyService.dropNext("/keys/v1/reset-operations")
        let result = await first.cleanup(.resetAccountSyncData)
        XCTAssertEqual(try result.get().outcome, .pending)
        XCTAssertEqual(first.work.pendingMode, .resetAccountSyncData)
        await first.close()
        let second = try await Mounted(account, key: service.key)
        let finished = try await second.mountWork()
        XCTAssertEqual(try finished?.get().outcome, .accountSyncDataDeleted)
        XCTAssertNil(second.work.pendingMode)
        await second.close()
    }

    /// A store with a reset under way and no record of it, as a crafted
    /// backup can bring one: no mount sends the reset by itself, neither the
    /// core nor the app, also not after the core named it to another cleanup
    /// of the user. It is offered, and only its own confirmation sends it.
    @MainActor
    func testAResetThatOnlyTheStoreHoldsWaitsForItsConfirmation() async throws {
        let service = try await serviceAccount()
        let (account, _) = try importedAccount(.paired, service: service)
        let first = try await Mounted(account, key: service.key)
        _ = try await first.mountWork()
        await first.waitFor(.ready)
        FakeKeyService.dropNext("/keys/v1/reset-operations")
        let begun = await first.cleanup(.resetAccountSyncData)
        XCTAssertEqual(try begun.get().outcome, .pending)
        await first.close()
        let record = account.directory.appendingPathComponent("core/sync-cleanup.json")
        try FileManager.default.removeItem(at: record)
        func resets() -> Int { FakeKeyService.requests.filter { $0.contains("reset-operations") }.count }
        let sent = resets()

        let second = try await Mounted(account, key: service.key)
        let unasked = try await second.mountWork()
        XCTAssertNil(unasked)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(second.work.namedMode)
        let other = await second.cleanup(.removeThisDevice)
        XCTAssertEqual(try other.get().outcome, .otherPending)
        XCTAssertNil(second.work.pendingMode)
        XCTAssertEqual(second.work.namedMode, .resetAccountSyncData)
        await second.close()

        let third = try await Mounted(account, key: service.key)
        let still = try await third.mountWork()
        XCTAssertNil(still)
        XCTAssertEqual(third.work.namedMode, .resetAccountSyncData, "the pane's button names it")
        XCTAssertEqual(resets(), sent, "\(FakeKeyService.requests)")
        XCTAssertTrue(FakeKeyService.revokedIDs.isEmpty)
        let confirmed = await third.cleanup(.resetAccountSyncData)
        XCTAssertEqual(try confirmed.get().outcome, .accountSyncDataDeleted)
        XCTAssertNil(third.work.pendingMode)
        XCTAssertNil(third.work.namedMode)
        await third.close()
    }

    /// A mount that closes while a removal's PUT is outstanding: the core
    /// began the cleanup, so it is kept and the next mount finishes it.
    @MainActor
    func testAMountClosedWhileTheRemovalsPutWaitsKeepsIt() async throws {
        let service = try await serviceAccount()
        FakeKeyService.addOtherDevice()
        let (account, _) = try importedAccount(.paired, service: service)
        let first = try await Mounted(account, key: service.key)
        let firstMount = try await first.mountWork()
        XCTAssertNil(firstMount)
        await first.waitFor(.ready)
        let release = FakeKeyService.holdNext("/keys/v1/revoke-operations")
        let sent = Task { await first.cleanup(.removeThisDevice) }
        await eventually(10) { FakeKeyService.heldRequests == 1 }
        XCTAssertEqual(FakeKeyService.heldRequests, 1, "the PUT waits")
        let closing = Task { await first.close() }
        try await Task.sleep(for: .milliseconds(150))
        release.signal()
        await closing.value
        let result = await sent.value
        XCTAssertEqual(try result.get().outcome, .pending)
        XCTAssertEqual(first.work.pendingMode, .removeThisDevice)
        let second = try await Mounted(account, key: service.key)
        let finished = try await second.mountWork()
        XCTAssertEqual(try finished?.get().outcome, .deviceRemoved)
        XCTAssertNil(second.work.pendingMode)
        XCTAssertEqual(FakeKeyService.revokedIDs, [service.deviceID])
        await second.close()
    }

    /// A pending cleanup's button says what it continues, so that it is
    /// never taken for the unlock's "Try Again"; the Keychain case has its
    /// own message.
    func testAPendingCleanupsButtonSaysWhatItContinues() {
        XCTAssertEqual(DataCoreCleanupText.continueTitle(.removeThisDevice), "Continue Removing This Mac")
        XCTAssertEqual(DataCoreCleanupText.continueTitle(.resetAccountSyncData), "Continue Reset")
        XCTAssertEqual(DataCoreCleanupText.continueTitle(.reconfigure), "Continue Setting Up Again")
        XCTAssertEqual(DataCoreCleanupText.message(.deviceKeyUnavailable), Self.keychainNothingChanged)
    }

    /// A cleanup that the user confirmed here stays the one to send again
    /// when the core names it to another one.
    func testAnotherCleanupDoesNotTakeAConfirmedOneBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = DataCoreCleanupRecord(fileURL: directory.appendingPathComponent(DataCoreCleanupRecord.fileName))
        let work = DataCoreCleanupWork(record: record, tally: DataCoreEffectTally())
        try record.update { $0.pending = Phi_Host_V1_SyncCleanupMode.removeThisDevice.rawValue }
        for named in [Phi_Host_V1_SyncCleanupMode.removeThisDevice, .resetAccountSyncData] {
            _ = await work.run(.reconfigure) { _ in
                .with { ($0.mode, $0.outcome) = (named, .otherPending) }
            }
            // The core holds one cleanup at a time: another one than the
            // record's is not the confirmed one.
            XCTAssertEqual(work.pendingMode, named == .removeThisDevice ? named : nil)
            XCTAssertEqual(work.namedMode, named == .removeThisDevice ? nil : named)
        }
        _ = await work.run(.reconfigure) { _ in .with { $0.outcome = .busy } }
        XCTAssertEqual(work.namedMode, .resetAccountSyncData)
    }

    /// The rule that keeps a pending removal or reset only on evidence that
    /// the core began it, case by case.
    func testOnlyAStartedRemovalOrResetWithoutACleanupStepIsUnbegun() {
        let modes: [Phi_Host_V1_SyncCleanupMode] = [.removeThisDevice, .resetAccountSyncData, .reconfigure]
        let outcomes: [Phi_Host_V1_SyncCleanupOutcome] = [.pending, .otherPending, .busy, .deviceRemoved]
        for mode in modes {
            for outcome in outcomes {
                for resent in [false, true] {
                    for step in [false, true] {
                        let expected = mode != .reconfigure && outcome == .pending && !resent && !step
                        XCTAssertEqual(DataCoreCleanupWork.unbegun(
                            mode: mode, outcome: outcome, resent: resent, cleanupStepDuringWork: step),
                                       expected, "\(mode) \(outcome) resent \(resent) step \(step)")
                    }
                }
            }
        }
    }

    /// The cleanup steps are the two documented PUTs and the three cleanup
    /// effects; a GET of the device list, another PUT and other effects are not.
    func testOnlyTheJournaledStepsOfACleanupCountAsEvidence() {
        func http(_ method: Phi_Host_V1_HttpMethod, _ path: String) -> Phi_Host_V1_Effect {
            var effect = Phi_Host_V1_Effect()
            effect.http.method = method
            effect.http.path = path
            return effect
        }
        XCTAssertTrue(DataCoreEffectTally.isCleanupStep(http(.put, "/keys/v1/revoke-operations/1f03")))
        XCTAssertTrue(DataCoreEffectTally.isCleanupStep(http(.put, "/keys/v1/reset-operations/a1f7")))
        XCTAssertFalse(DataCoreEffectTally.isCleanupStep(http(.get, "/keys/v1/revoke-operations/1f03")))
        XCTAssertFalse(DataCoreEffectTally.isCleanupStep(http(.get, "/keys/v1/devices")))
        XCTAssertFalse(DataCoreEffectTally.isCleanupStep(http(.put, "/keys/v1/account")))
        var quiesce = Phi_Host_V1_Effect()
        quiesce.quiesceSync = Phi_Host_V1_QuiesceSync()
        var artifacts = Phi_Host_V1_Effect()
        artifacts.syncArtifacts = Phi_Host_V1_SyncArtifacts()
        var rotation = Phi_Host_V1_Effect()
        rotation.deviceKeyRotation = Phi_Host_V1_DeviceKeyRotation()
        var read = Phi_Host_V1_Effect()
        read.readDeviceKey = Phi_Host_V1_Empty()
        XCTAssertTrue(DataCoreEffectTally.isCleanupStep(quiesce))
        XCTAssertTrue(DataCoreEffectTally.isCleanupStep(artifacts))
        XCTAssertTrue(DataCoreEffectTally.isCleanupStep(rotation))
        XCTAssertFalse(DataCoreEffectTally.isCleanupStep(read))
    }

    /// Damaged sync bookkeeping never refuses a store: a bookmark whose sync
    /// identity no cursor claims and a Pin cursor whose owner names no
    /// Profile or Space. The account's rows import, and the source stays.
    @MainActor
    func testDamagedSyncBookkeepingImportsTheRowsAndLeavesTheSourceUntouched() async throws {
        let service = try await serviceAccount()
        for (orphan, pin) in [(true, nil), (false, "lineage-lost:nobody")] {
            let account = try account()
            try writeStore(account, orphan: orphan)
            try writeSyncState(account, service: service, setup: .paired, pinCursor: pin)
            writeDeviceDefaults(account)
            let before = legacyDigests(account)
            XCTAssertEqual(driver(account).run(), .activated, "orphan \(orphan)")
            XCTAssertEqual(legacyDigests(account), before)
            let session = try await AccountSession.open(
                DataCoreAdmission.request(owner: account.owner, accountDirectory: account.directory))
            let first = await DataCoreFirstData.read(session, families: [.bookmarks])
            _ = try await session.close()
            let ids = Set(first.snapshots[.bookmarks]?.bookmarks.bookmarks.map(\.id) ?? [])
            XCTAssertTrue(ids.isSuperset(of: orphan ? ["published", "unpublished", "orphan"]
                : ["published", "unpublished"]), "\(ids)")
        }
    }

    /// The setup over the imported store: the flow offers the join choice and the
    /// join by recovery code, the join is admitted and pairs.
    @MainActor
    private func joins(_ mounted: Mounted, code: String) async throws {
        let (page, notes) = await tryJoin(mounted, code: code)
        XCTAssertEqual(page, .done, "\(notes)")
    }

    /// The setup's join choice and the join by recovery code over the imported
    /// store, through the pairing pages: the page it ends on, and the pages
    /// that the flow logged.
    @MainActor
    private func tryJoin(_ mounted: Mounted, code: String) async -> (DataCoreSetupPage, [String]) {
        let notes = NoteLines()
        let flow = DataCoreSetupFlow(works: mounted.session, deviceName: "Imported Mac", note: { notes.add($0) })
        await flow.start()
        if flow.page == .introduction { await flow.begin() }
        XCTAssertEqual(flow.page, .joinMethod)
        flow.chooseRecoveryCode()
        await flow.join(code)
        for _ in 0..<6 {
            guard case .pairing(let step, _) = flow.page else { break }
            if step == .review { await flow.confirmPairing() } else { flow.pairingContinue() }
        }
        return (flow.page, notes.all)
    }

    /// The first setup of a new account over the mounted store (after a
    /// reset): the introduction, the new keys' code and its confirmation,
    /// through the pairing pages. The page it ends on, and the pages that the
    /// flow logged (no code reaches a log).
    @MainActor
    private func setsUp(_ mounted: Mounted) async -> (DataCoreSetupPage, [String]) {
        let notes = NoteLines()
        let flow = DataCoreSetupFlow(works: mounted.session, deviceName: "Imported Mac", note: { notes.add($0) })
        await flow.start()
        XCTAssertEqual(flow.page, .introduction, "\(notes.all)")
        await flow.begin()
        guard case .recoveryCode(let code) = flow.page else { return (flow.page, notes.all) }
        flow.codeSaved()
        await flow.confirm(code)
        for _ in 0..<6 {
            guard case .pairing(let step, _) = flow.page else { break }
            if step == .review { await flow.confirmPairing() } else { flow.pairingContinue() }
        }
        return (flow.page, notes.all)
    }

    @MainActor
    private func eventually(_ seconds: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A cleanup work, sent again while it answers `pending` (as the pane's
    /// Try again and the next mount do), at most three times: its answers.
    private func cleanup(_ mounted: Mounted, _ mode: Phi_Host_V1_SyncCleanupMode) async throws
        -> [Phi_Host_V1_SyncCleanupOutcome] {
        var outcomes: [Phi_Host_V1_SyncCleanupOutcome] = []
        for _ in 0..<3 {
            let answer = mode == .removeThisDevice
                ? try await mounted.session.removeThisDevice()
                : try await mounted.session.resetAccountSyncData()
            outcomes.append(answer.outcome)
            if answer.outcome != .pending { break }
        }
        return outcomes
    }
}

private extension Result {
    /// The failure, or nil for a success.
    var failure: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}

private final class NoteLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// A device key storage in memory that records each ask of the active key
/// and whether it asked to create one.
final class RecordingKeyStore: DataCoreDeviceKeyStore, @unchecked Sendable {
    private let inner: MemoryKeyStore
    private let lock = NSLock()
    private var creates: [Bool] = []
    private var failure: OSStatus?
    private var hold: DispatchSemaphore?
    private var waiting = false

    init(_ inner: MemoryKeyStore) { self.inner = inner }

    /// `create` of every ask of the active key, in order.
    var asked: [Bool] { lock.withLock { creates } }
    var activeKey: Curve25519.KeyAgreement.PrivateKey? { inner.activeKey }
    /// Every key that a rotation's STAGE handed over, in order.
    var stagedRaw: [Data] { inner.stagedRaw }
    /// While set, every ask of the active key throws this Keychain status,
    /// as a locked or denied Keychain does.
    var unreadable: OSStatus? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }

    /// The next ask of the active key waits until the answered semaphore is
    /// signalled, as a slow or locked Keychain does.
    func holdNextRead() -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        lock.withLock { hold = release }
        return release
    }

    /// Whether an ask waits for its release now.
    var holding: Bool { lock.withLock { waiting } }

    func deviceKey(create: Bool) throws -> Curve25519.KeyAgreement.PrivateKey? {
        let (failure, held) = lock.withLock { () -> (OSStatus?, DispatchSemaphore?) in
            creates.append(create)
            let held = hold
            hold = nil
            if held != nil { waiting = true }
            return (self.failure, held)
        }
        if let held {
            held.wait()
            lock.withLock { waiting = false }
        }
        if let failure { throw NSError(domain: NSOSStatusErrorDomain, code: Int(failure)) }
        return try inner.deviceKey(create: create)
    }

    func candidate(reference: String) throws -> Curve25519.KeyAgreement.PrivateKey? {
        try inner.candidate(reference: reference)
    }

    func stage(reference: String, raw: Data) throws { try inner.stage(reference: reference, raw: raw) }
    func activate(reference: String) throws { try inner.activate(reference: reference) }
    func hasOld(reference: String) throws -> Bool { try inner.hasOld(reference: reference) }
    func retire(reference: String) throws { try inner.retire(reference: reference) }
    func removeRotationItems() throws -> Int { try inner.removeRotationItems() }

    func accountItems(references: [String]) throws -> (accountItemAbsent: Bool, absentReferences: [String]) {
        try inner.accountItems(references: references)
    }

    func removeAccountItems(references: [String]) throws { try inner.removeAccountItems(references: references) }
}

/// Protocol buffer encoding of the few wire fields that the synthetic legacy
/// cursors hold (`crates/phi-core/src/wire.rs` of the core).
enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        while value >= 0x80 {
            out.append(UInt8(value & 0x7f) | 0x80)
            value >>= 7
        }
        out.append(UInt8(value))
        return out
    }

    static func bytes(_ field: UInt64, _ data: Data) -> Data {
        varint(field << 3 | 2) + varint(UInt64(data.count)) + data
    }

    static func string(_ field: UInt64, _ text: String) -> Data {
        text.isEmpty ? Data() : bytes(field, Data(text.utf8))
    }

    static func int(_ field: UInt64, _ value: Int64) -> Data {
        value == 0 ? Data() : varint(field << 3) + varint(UInt64(bitPattern: value))
    }

    /// A `SettingValue` with a string value and its stamp, as field `field`.
    static func setting(_ field: UInt64, _ text: String, stamp: Int64) -> Data {
        bytes(field, int(1, stamp) + bytes(3, Data(text.utf8)))
    }
}
