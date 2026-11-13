// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#if !PHI_OSS_BUILD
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
}
#endif
