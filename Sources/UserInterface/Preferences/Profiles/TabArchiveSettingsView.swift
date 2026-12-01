// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

import SwiftUI

struct TabArchiveSettingsView: View {
    let profileId: String
    @State private var interval = TabArchivePreference.Interval.off
    @State private var loadedStore: LocalStore?
    @State private var loadedProfileId: String?
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        SettingsDetailCard {
            SettingsDetailRow(NSLocalizedString("tabArchive.settings.title", value: "Archive tabs after", comment: "Profile settings - Automatic idle tab archiving"), systemImage: "archivebox") {
                Menu {
                    Picker(selection: Binding(get: { interval }, set: save)) {
                        ForEach(TabArchivePreference.Interval.allCases, id: \.self) { value in
                            Text(verbatim: title(value)).tag(value)
                        }
                    } label: { Text(timingLabel) }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    SettingsTrailingControlPill {
                        Text(verbatim: title(interval))
                            .font(.system(size: 13))
                            .themedForeground(.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .medium))
                            .themedForeground(.textSecondary)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(timingLabel)
                .disabled(loadedProfileId != profileId || saving)
            }
            if let errorMessage { Text(verbatim: errorMessage).font(.caption).foregroundStyle(.red) }
        }
        .task(id: profileId) {
            loadedProfileId = nil
            loadedStore = nil
            errorMessage = nil
            let requested = profileId
            guard let store = AccountController.shared.localDataAccount?.localStorage else { return }
            do {
                let preference = try await store.tabArchivePreferences()[requested] ?? TabArchivePreference()
                guard !Task.isCancelled else { return }
                interval = preference.interval
                loadedProfileId = requested
                loadedStore = store
            } catch { showError() }
        }
    }

    private var timingLabel: String {
        NSLocalizedString("tabArchive.settings.timing", value: "Archive inactive tabs after", comment: "Profile settings - Idle time before automatic tab archiving")
    }

    private func title(_ interval: TabArchivePreference.Interval) -> String {
        switch interval {
        case .off: return NSLocalizedString("tabArchive.settings.off", value: "Off", comment: "Profile settings - Disable automatic tab archiving")
        #if DEBUG || NIGHTLY_BUILD
        case .fifteenSeconds: return "15 seconds (Debug / Nightly)"
        case .oneMinute: return "1 minute (Debug / Nightly)"
        #endif
        case .twelveHours: return NSLocalizedString("tabArchive.settings.twelveHours", value: "12 hours", comment: "Profile settings - Auto archive after twelve idle hours")
        case .oneDay: return NSLocalizedString("tabArchive.settings.oneDay", value: "1 day", comment: "Profile settings - Auto archive after one idle day")
        case .threeDays: return NSLocalizedString("tabArchive.settings.threeDays", value: "3 days", comment: "Profile settings - Auto archive after three idle days")
        case .oneWeek: return NSLocalizedString("tabArchive.settings.oneWeek", value: "7 days", comment: "Profile settings - Auto archive after seven idle days")
        case .thirtyDays: return NSLocalizedString("tabArchive.settings.thirtyDays", value: "30 days", comment: "Profile settings - Auto archive after thirty idle days")
        }
    }

    private func save(_ value: TabArchivePreference.Interval) {
        guard let store = loadedStore, loadedProfileId == profileId,
              AccountController.shared.localDataAccount?.localStorage === store else { return }
        saving = true
        let requested = profileId
        Task { @MainActor in
            defer { saving = false }
            do {
                try await store.setTabArchivePreference(profileId: requested, interval: value)
                if profileId == requested { interval = value; errorMessage = nil }
            } catch { if profileId == requested { showError() } }
        }
    }

    private func showError() {
        errorMessage = NSLocalizedString("tabArchive.settings.error", value: "The auto archive setting could not be saved or loaded.", comment: "Profile settings - Local archive preference read or write failed")
    }
}
