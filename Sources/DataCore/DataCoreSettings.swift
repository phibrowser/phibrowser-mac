// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PhiDataCore

/// The synced settings as the data core names them (docs/phi-data-core.md).
enum DataCoreSettings {
    /// The core's key of each ordinary synced preference, by its preference
    /// key. The pinned-tab scope and the default-Space role are not in this
    /// list: the core keeps them with the Pins and the Spaces.
    static let keys: [(preference: String, key: Phi_Host_V1_SettingKey)] = [
        (PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.rawValue, .openNewTabPageOnCmdT),
        (PhiPreferences.GeneralSettings.alwaysShowURLPath.rawValue, .alwaysShowURLPath),
        (PhiPreferences.GeneralSettings.alwaysShowBookmarkBar.rawValue, .alwaysShowBookmarkBar),
        (PhiPreferences.GeneralSettings.showBookmarkBarOnNewTabPage.rawValue,
         .showBookmarkBarOnNewTabPage),
        (PhiPreferences.GeneralSettings.suppressCloseIncognitoSpaceWarning.rawValue,
         .suppressCloseIncognitoSpaceWarning),
        (PhiPreferences.GeneralSettings.layoutModeKey, .layoutMode),
        (PhiPreferences.GeneralSettings.autoPictureInPictureModeKey, .autoPictureInPictureMode),
        (PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue, .appearance),
        (PhiPreferences.ThemeSettings.currentThemeId.rawValue, .theme),
        (PhiPreferences.ThemeSettings.selectionTintEnabled.rawValue, .selectionTint),
        // ABI 1.41, the eleventh (owner's decision of 2026-11-22): it follows
        // the account like the other ten.
        (PhiPreferences.GeneralSettings.newTabsAtTop.rawValue, .newTabsAtTop),
    ]

    /// The app's current value of every ordinary setting: the capture that
    /// the first rows of an empty account carry. Nil when one value cannot be
    /// read, because the core refuses an incomplete capture as a whole.
    ///
    /// Each value is read as the legacy sync registry reads it, through the
    /// preference's own default and fallbacks.
    static func capture(from defaults: UserDefaults = .standard) -> [Phi_Host_V1_EditSetting]? {
        var captured: [Phi_Host_V1_EditSetting] = []
        for (preference, key) in keys {
            guard let setting = SyncableSettings.all.first(where: { $0.key == preference }),
                  let value = setting.read(defaults) else {
                return nil
            }
            var entry = Phi_Host_V1_EditSetting()
            entry.key = key
            switch value.v {
            case .boolValue(let flag)?:
                entry.boolean = flag
            case .stringValue(let text)?:
                entry.text = text
            case .intValue(let number)?:
                entry.integer = number
            case nil:
                return nil
            }
            captured.append(entry)
        }
        return captured
    }

    // MARK: - The cache of the synced settings (docs/phi-data-core.md, "The synced settings")

    /// The legacy registry's entry of a core key: how the app reads and
    /// writes the value in its `UserDefaults` place.
    private static func registered(_ key: Phi_Host_V1_SettingKey) -> SyncableSetting? {
        guard let preference = keys.first(where: { $0.key == key })?.preference else { return nil }
        return SyncableSettings.all.first { $0.key == preference }
    }

    static func settingValue(_ value: Phi_PhiSettingValue) -> DataCoreSettingValue? {
        switch value.v {
        case .boolValue(let flag)?: return .boolean(flag)
        case .stringValue(let text)?: return .text(text)
        case .intValue(let number)?: return .integer(number)
        case nil: return nil
        }
    }

    static func legacyValue(_ value: DataCoreSettingValue) -> Phi_PhiSettingValue {
        var legacy = Phi_PhiSettingValue()
        switch value {
        case .boolean(let flag): legacy.boolValue = flag
        case .text(let text): legacy.stringValue = text
        case .integer(let number): legacy.intValue = number
        }
        return legacy
    }

    /// The eleven values' `UserDefaults` places as the cache of the mounted
    /// store's settings. They are read and written as the legacy registry
    /// reads and writes them (`SyncableSettings`), and a write is told as
    /// the legacy engine told a pulled value: the readers that follow
    /// `UserDefaults.didChangeNotification` see the write, and
    /// `.phiSyncedSettingsDidApply` names the keys for `ThemeManager`, which
    /// keeps the appearance and the theme in memory. The notification is
    /// posted on a later turn of the main queue, as the legacy engine's
    /// apply reached its main-queue observers, so a write during the bind
    /// does not run `ThemeManager`'s subscribers inside the bind.
    static func cache(_ defaults: UserDefaults = .standard) -> DataCoreSettingsCache {
        DataCoreSettingsCache(
            read: { key in
                DataCoreSettings.registered(key).flatMap { $0.read(defaults) }.flatMap(DataCoreSettings.settingValue)
            },
            store: { values in
                var landed: [String] = []
                for key in DataCoreSettingRows.ordinary {
                    guard let value = values[key], let setting = DataCoreSettings.registered(key) else { continue }
                    setting.write(DataCoreSettings.legacyValue(value), defaults)
                    landed.append(setting.key)
                }
                guard !landed.isEmpty else { return }
                let applied = landed
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .phiSyncedSettingsDidApply, object: nil,
                                                    userInfo: [SyncableSettings.appliedKeysUserInfoKey: applied])
                }
            })
    }

    /// The app's one mirror of the synced settings. Every writer of the ten
    /// values writes their `UserDefaults` place (the settings views through
    /// `@AppStorage`, the menus, onboarding, `ThemeManager`), so the mirror
    /// watches the places instead of each writer: after every change of the
    /// defaults it compares the eleven values with the core's and sends what
    /// differs (`DataCoreSettingsMirror.cacheChanged`).
    @MainActor
    static func makeMirror(_ defaults: UserDefaults = .standard) -> DataCoreSettingsMirror {
        let mirror = DataCoreSettingsMirror(cache: cache(defaults))
        mirror.observation = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
        ) { [weak mirror] _ in
            guard let mirror else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { _ = mirror.cacheChanged() }
            }
        }
        return mirror
    }
}
