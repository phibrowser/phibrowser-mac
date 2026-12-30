import Foundation

// The registry of the ordinary synced preferences, kept from the legacy sync engine for the
// data core's settings cache (docs/phi-data-core.md, "The synced settings" and "The removal of
// the legacy layers"). The engine's half of this file (the sidecar stamps, snapshot, merge and
// apply) and its two mirror members (the pinned-tab scope and the default-Space role, which the
// core keeps with the Pins and the Spaces) went with the engine. The sidecar entries
// (`<key>.phiSyncTs`, `<key>.phiSyncVal`) that the engine wrote stay in `UserDefaults` as legacy
// data; nothing reads or writes them.

extension Notification.Name {
    /// Posted by the settings cache (`DataCoreSettings.cache`), on the main queue, after a
    /// delivery of the mounted store or a refused write wrote values into `UserDefaults`,
    /// carrying the keys under `SyncableSettings.appliedKeysUserInfoKey` (`[String]`).
    ///
    /// It exists because writing the preference domain is not the same as applying the
    /// preference: components that cache a value in memory at launch — `ThemeManager` reads
    /// `PhiUserAppearanceChoice` / `PhiCurrentThemeId` once and thereafter only writes them —
    /// see nothing when the stored value changes, so the setting would only take effect on the
    /// next launch. Components whose readers already run off
    /// `UserDefaults.didChangeNotification` need nothing from this. The notification names keys,
    /// never values: observers re-read the preference they own.
    static let phiSyncedSettingsDidApply = Notification.Name("PhiSyncedSettingsDidApply")
}

/// One synced preference.
///
/// `key` IS the `UserDefaults` raw key, 1:1 — there is no separate sync
/// namespace. The same string is the map key inside `Phi_PhiSettingEntity`, so
/// what the server stores (encrypted) mirrors the local preference domain.
///
/// Both closures take the `UserDefaults` they operate on rather than reaching
/// for `.standard`, so the settings cache and the unit tests can inject a suite.
struct SyncableSetting {
    /// The `UserDefaults` key, which is also the entity map key.
    let key: String
    /// Resolves the current local value *through the preference's own
    /// default*, never branching on whether the key has ever been set: the app
    /// registers a registration-domain default for most of these keys, so
    /// `object(forKey:) != nil` means something different in the app than in a
    /// fresh test suite. The returned value carries no timestamp.
    let read: (UserDefaults) -> Phi_PhiSettingValue?
    /// Writes a value back to the local key. Must silently drop a value whose
    /// oneof case or contents do not fit the preference.
    let write: (Phi_PhiSettingValue, UserDefaults) -> Void
}

/// The registry of the ordinary synced preferences: how the app reads and
/// writes each value in its `UserDefaults` place (`DataCoreSettings`).
enum SyncableSettings {

    // MARK: - Registry

    /// The M3-1 starter set: the cross-device Theme / layout / General
    /// preferences that are Bool, String or Int.
    ///
    /// Deliberately excluded:
    /// - `ThemeSettings.themeSnapshots` (`PhiThemeSnapshots`) holds archived
    ///   `Data`, and `Phi_PhiSettingValue`'s oneof has no bytes case. Out of
    ///   scope until the proto gains one.
    /// - `GeneralSettings.spacesFeatureEnabled` and everything under
    ///   `AgentSpaces` / `AISettings` are feature gates or device-local, not
    ///   user preferences to propagate.
    /// - `GeneralSettings.navigationAtTop` / `.traditionalLayout` are the
    ///   superseded dual-bool encoding of `layoutMode`; syncing both encodings
    ///   would let them disagree. They are still *read* as `layoutMode`'s
    ///   fallback, exactly as `loadLayoutMode()` does.
    ///
    /// The legacy engine's registry also held two mirror members, the pinned-tab
    /// scope and the default-Space role; the core keeps both with the Pins and the
    /// Spaces, and they went with the engine.
    static let all: [SyncableSetting] = generalBools
        + [layoutMode, autoPictureInPictureMode]
        + themeSettings

    // MARK: General (Bool)

    private static let generalBoolCases: [PhiPreferences.GeneralSettings] = [
        .openNewTabPageOnCmdT,
        .newTabsAtTop,
        .alwaysShowURLPath,
        .alwaysShowBookmarkBar,
        .showBookmarkBarOnNewTabPage,
        .suppressCloseIncognitoSpaceWarning,
    ]

    private static let generalBools: [SyncableSetting] = generalBoolCases.map { setting in
        boolSetting(key: setting.rawValue, default: setting.defaultValue)
    }

    private static func boolSetting(key: String, default defaultValue: Bool) -> SyncableSetting {
        SyncableSetting(
            key: key,
            read: { defaults in
                var value = Phi_PhiSettingValue()
                value.boolValue = defaults.bool(forKey: key, default: defaultValue)
                return value
            },
            write: { value, defaults in
                guard case .boolValue(let flag) = value.v else { return }
                defaults.set(flag, forKey: key)
            }
        )
    }

    // MARK: Layout (String)

    /// Mirrors `GeneralSettings.loadLayoutMode()`, which is the single source
    /// of truth for the layout the window actually uses: the explicit
    /// `layoutMode` key first, then the superseded dual-bool encoding.
    ///
    /// The fallback is expressed through `traditionalLayout` /
    /// `navigationAtTop`'s **own** `defaultValue`s (via
    /// `UserDefaults.bool(forKey:default:)`), never through key presence, so a
    /// fresh `UserDefaults(suiteName:)` and the app's registration domain agree
    /// — `navigationAtTop` defaults to `true`, so a device whose user never
    /// opened the layout picker is on `.balanced`, and that is what it must
    /// push. Reading only the explicit key would emit `.performance` for every
    /// such device and, once committed, apply it back over the user's (and
    /// every peer's) real layout.
    ///
    /// `write` sets only the explicit key: `loadLayoutMode()` prefers it, so
    /// the stale legacy bools are unreachable afterwards.
    private static let layoutMode = SyncableSetting(
        key: PhiPreferences.GeneralSettings.layoutModeKey,
        read: { defaults in
            let raw = defaults.string(forKey: PhiPreferences.GeneralSettings.layoutModeKey) ?? ""
            let mode: LayoutMode
            if let explicit = LayoutMode(rawValue: raw) {
                mode = explicit
            } else if defaults.bool(
                forKey: PhiPreferences.GeneralSettings.traditionalLayout.rawValue,
                default: PhiPreferences.GeneralSettings.traditionalLayout.defaultValue
            ) {
                mode = .comfortable
            } else if defaults.bool(
                forKey: PhiPreferences.GeneralSettings.navigationAtTop.rawValue,
                default: PhiPreferences.GeneralSettings.navigationAtTop.defaultValue
            ) {
                mode = .balanced
            } else {
                mode = .performance
            }
            var value = Phi_PhiSettingValue()
            value.stringValue = mode.rawValue
            return value
        },
        write: { value, defaults in
            guard case .stringValue(let raw) = value.v, LayoutMode(rawValue: raw) != nil else { return }
            defaults.set(raw, forKey: PhiPreferences.GeneralSettings.layoutModeKey)
        }
    )

    /// The one preference pair whose existing accessors already thread an
    /// injected `UserDefaults`, so they are reused verbatim.
    private static let autoPictureInPictureMode = SyncableSetting(
        key: PhiPreferences.GeneralSettings.autoPictureInPictureModeKey,
        read: { defaults in
            var value = Phi_PhiSettingValue()
            value.stringValue = PhiPreferences.GeneralSettings
                .loadAutoPictureInPictureMode(from: defaults).rawValue
            return value
        },
        write: { value, defaults in
            guard case .stringValue(let raw) = value.v,
                  let mode = AutoPictureInPictureMode(rawValue: raw) else { return }
            PhiPreferences.GeneralSettings.saveAutoPictureInPictureMode(mode, to: defaults)
        }
    )

    // MARK: Theme

    /// `ThemeManager` caches `userAppearanceChoice` and `currentTheme` in memory and reads the
    /// two `UserDefaults` keys only in its initializer, so writing them here is not enough for
    /// a delivered value to take effect: it re-reads them on
    /// ``Notification/Name/phiSyncedSettingsDidApply``, which the settings cache posts.
    /// (The other registered keys need nothing — their readers already run off
    /// `UserDefaults.didChangeNotification`.)
    private static let themeSettings: [SyncableSetting] = [
        // 0 = system, 1 = light, 2 = dark.
        SyncableSetting(
            key: PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue,
            read: { defaults in
                var value = Phi_PhiSettingValue()
                value.intValue = Int64(defaults.integer(
                    forKey: PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue
                ))
                return value
            },
            write: { value, defaults in
                guard case .intValue(let choice) = value.v, (0...2).contains(choice) else { return }
                defaults.set(Int(choice), forKey: PhiPreferences.ThemeSettings.userAppearanceChoice.rawValue)
            }
        ),
        SyncableSetting(
            key: PhiPreferences.ThemeSettings.currentThemeId.rawValue,
            read: { defaults in
                var value = Phi_PhiSettingValue()
                value.stringValue = defaults.string(
                    forKey: PhiPreferences.ThemeSettings.currentThemeId.rawValue
                ) ?? "default"
                return value
            },
            write: { value, defaults in
                guard case .stringValue(let themeId) = value.v, !themeId.isEmpty else { return }
                defaults.set(themeId, forKey: PhiPreferences.ThemeSettings.currentThemeId.rawValue)
            }
        ),
        boolSetting(key: PhiPreferences.ThemeSettings.selectionTintEnabled.rawValue, default: true),
    ]

    /// `userInfo` key of ``Notification/Name/phiSyncedSettingsDidApply``; the value is a
    /// `[String]` of `UserDefaults` keys.
    static let appliedKeysUserInfoKey = "phiSyncedSettingsAppliedKeys"
}
