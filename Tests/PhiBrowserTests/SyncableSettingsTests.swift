import XCTest
@testable import Phi

/// The registry of the ordinary synced settings (`SyncableSettings`), which
/// `DataCoreSettings` uses to read and write each value in its `UserDefaults`
/// place. The legacy engine's half (sidecar stamps, snapshot, merge, apply)
/// and its two mirror members are removed on this branch; the core keeps the
/// values, their stamps and their sync (docs/phi-data-core.md, "The synced
/// settings"; hostless `SyncedSettingsTests`).
final class SyncableSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var defaultsSuiteName: String!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "SyncableSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        defaultsSuiteName = nil
        defaults = nil
        super.tearDown()
    }

    func testNewTabPositionSyncUsesBottomDefaultAndAppliesTopChoice() throws {
        let key = PhiPreferences.GeneralSettings.newTabsAtTop.rawValue
        let setting = try XCTUnwrap(SyncableSettings.all.first { $0.key == key })
        XCTAssertEqual(setting.read(defaults)?.boolValue, false)
        setting.write(boolValue(true), defaults)
        XCTAssertTrue(defaults.bool(forKey: key))
        XCTAssertEqual(setting.read(defaults)?.boolValue, true)
    }

    /// The registry holds the eleven settings that the core syncs, keyed by
    /// their `UserDefaults` raw key. The legacy engine's mirror members
    /// (`PhiPinnedTabScope`, `PhiDefaultSpaceUuid`) are not among them: the
    /// core keeps the Pin scope with the Pins and the default role with the
    /// Spaces.
    func testRegistryHoldsTheElevenSyncedSettings() {
        let keys = SyncableSettings.all.map(\.key)

        XCTAssertEqual(
            Set(keys),
            [
                "openNewTabPageOnCmdT",
                "newTabsAtTop",
                "alwaysShowURLPath",
                "alwaysShowBookmarkBar",
                "showBookmarkBarOnNewTabPage",
                "suppressCloseIncognitoSpaceWarning",
                "layoutMode",
                "autoPictureInPictureMode",
                "PhiUserAppearanceChoice",
                "PhiCurrentThemeId",
                "PhiSelectionTintEnabled",
            ]
        )
        XCTAssertEqual(Set(keys).count, keys.count, "no duplicate keys")
        XCTAssertFalse(keys.contains(PhiPreferences.ThemeSettings.themeSnapshots.rawValue))
        XCTAssertFalse(keys.contains(PhiPreferences.GeneralSettings.spacesFeatureEnabled.rawValue))
    }

    /// The layout's read follows the legacy dual-bool fallback through the
    /// two cases' own defaults, and an explicit value beats it.
    func testLayoutModeReadFollowsTheLegacyDualBoolFallback() throws {
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let traditionalKey = PhiPreferences.GeneralSettings.traditionalLayout.rawValue
        let navigationAtTopKey = PhiPreferences.GeneralSettings.navigationAtTop.rawValue
        let setting = try XCTUnwrap(SyncableSettings.all.first { $0.key == layoutKey })

        XCTAssertEqual(setting.read(defaults)?.stringValue, LayoutMode.balanced.rawValue)
        defaults.set(true, forKey: traditionalKey)
        XCTAssertEqual(setting.read(defaults)?.stringValue, LayoutMode.comfortable.rawValue)
        defaults.set(false, forKey: traditionalKey)
        defaults.set(false, forKey: navigationAtTopKey)
        XCTAssertEqual(setting.read(defaults)?.stringValue, LayoutMode.performance.rawValue)
        defaults.set(LayoutMode.balanced.rawValue, forKey: layoutKey)
        XCTAssertEqual(setting.read(defaults)?.stringValue, LayoutMode.balanced.rawValue)
        defaults.set("hyperspace", forKey: layoutKey)
        XCTAssertEqual(setting.read(defaults)?.stringValue, LayoutMode.performance.rawValue,
                       "an unparseable explicit value falls back to the legacy encoding")
    }

    /// A value whose contents do not fit the preference is dropped, not
    /// written through.
    func testWriteDropsAnUnknownLayoutModeAndAMismatchedType() throws {
        let layoutKey = PhiPreferences.GeneralSettings.layoutModeKey
        let layout = try XCTUnwrap(SyncableSettings.all.first { $0.key == layoutKey })
        var unknown = Phi_PhiSettingValue()
        unknown.stringValue = "hyperspace"
        layout.write(unknown, defaults)
        XCTAssertNil(defaults.object(forKey: layoutKey))

        let barKey = PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.rawValue
        let bar = try XCTUnwrap(SyncableSettings.all.first { $0.key == barKey })
        var mismatched = Phi_PhiSettingValue()
        mismatched.stringValue = "true"
        bar.write(mismatched, defaults)
        XCTAssertNil(defaults.object(forKey: barKey))
    }

    private func boolValue(_ b: Bool) -> Phi_PhiSettingValue {
        var v = Phi_PhiSettingValue()
        v.boolValue = b
        return v
    }
}
