# Analytics

Scope: native event semantics and the framework-to-native relay. Official builds
configure analytics; the open-source build excludes initialization.

Phi Browser supports Countly and PostHog analytics. During migration, existing
Countly events and their PostHog equivalents can coexist.

## Initialization

| Pipeline | Init site | Config source |
| --- | --- | --- |
| PostHog | `AppController.applicationWillFinishLaunching` (`Sources/Application/AppController.swift`) | `PostHogEnv` → `PostHogGeneratedConfig` (compiled-in constants from `Sources/Utilities/PostHogConfig.generated.swift`) |
| Countly | `EventTracker.initTracker()` (`Sources/Utilities/EventTrack/EventTracker.swift`) | Hardcoded in source, split by `NIGHTLY_BUILD || DEBUG` |

The `OpenSource` configuration compiles the PostHog initialization block out
and removes its resource bundle from the final app. See
[Open-source build](open-source-build.md) for the complete build boundary.

PostHog SDK config uses `captureApplicationLifecycleEvents = true`, so `$app_installed`, `$app_updated`, `$app_opened`, `$app_backgrounded` are auto-captured — these power DAU and retention.

If the project token or host is empty, `AppController` logs a warning and skips PostHog init; the app runs without analytics rather than crashing.

### Build configuration boundary

`Sources/Utilities/PostHogConfig.generated.swift` is the checked-in empty-default
configuration. `PostHogEnv` reads its `projectToken` and `host`; missing values
skip initialization. Official packaging supplies these values through separate
release tooling, which is not part of this checkout. No private build input or
dashboard access is required to work on native event semantics.

The open-source configuration excludes PostHog setup regardless of these values.
Do not add production credentials or tenant-specific dashboard links to this
document. Client-side configuration should not be treated as a secret vault.

## Sentinel telemetry consent contract

Chromium owns the device-level metrics preference. Phi publishes its current
value to the `group.com.phibrowser.shared` App Group so Sentinel and its managed
services can apply the same consent without duplicating the preference.

| Channel | Shared file | Notification |
| --- | --- | --- |
| Stable | `telemetry-consent.plist` | `com.phibrowser.telemetryConsentDidChange` |
| Canary | `telemetry-consent-canary.plist` | `com.phibrowser.canary.telemetryConsentDidChange` |
| Dev | `telemetry-consent-dev.plist` | `com.phibrowser.dev.telemetryConsentDidChange` |

The atomically written plist contains `SchemaVersion` (1), `Enabled`, a UUID
`Revision`, and `UpdatedAtMillis`. While metrics are disabled, it also contains
`AnonymousDistinctID` when PostHog has an anonymous identity. Phi preserves the
SDK's exact UUID string so anonymous counts use the same identity in both
processes. The field is omitted when metrics are enabled or the ID is unavailable.

Phi reads Chromium's effective preference at startup and publishes changes from
the bridge delegate. Resetting the PostHog identity also synchronizes the
snapshot immediately. Changes to either value rotate the revision and wake
consumers through a distributed notification after the atomic write. Consumers
reread the plist. Unchanged snapshots retain their revision across restarts.

## Identity

| Boundary | PostHog call | Location |
| --- | --- | --- |
| Active account changed | `identify(auth0.sub, userProperties)` | `Sources/AccountController/Account.swift` |
| Logout | `capture("user_logged_out")` then `reset()` | `Sources/UserInterface/Onboarding/AuthManager.swift` |
| Effective metrics reporting change | Capture anonymous `metrics_reporting_changed`, then identify only after opt-in | `Sources/ChromiumBridge/PhiChromiumCoordinator.swift` |

Distinct ID == Auth0 `sub`. When Chromium metrics reporting is enabled, identify also sets `chromium_metrics_client_id` to Chromium's UMA client ID. A temporarily unavailable client ID does not prevent identification.

Phi explicitly sets `reuseAnonymousId` to `false`. An anonymous identity is
stable across app launches until `reset()` ends that anonymous phase. A
successful `identify()` sends `$anon_distinct_id`, associating events from the
current anonymous phase with the account being identified. After a reset,
events cannot be associated with the account that was active before the reset,
but can be associated with the next account that completes `identify()`.

If a Guest or metrics-disabled launch finds a residual authenticated identity
from an earlier version or abnormal shutdown, Phi drops the synchronous
`Application Installed` or `Application Updated` event that PostHog emits
during setup, then resets before capturing the launch snapshot and later
anonymous events.

## Super properties

We don't register any custom super properties. Everything we need is auto-attached by the SDK: `$app_version` (from `CFBundleShortVersionString`), `$app_build` (from `CFBundleVersion`), `$app_namespace` (the bundle identifier — filter on `contains '.canary.'` to split canary vs. release), `$app_name`, `$os_name`, `$os_version`, `$lib`, `$lib_version`, `$device_*`, `$locale`, `$timezone`.

## Feature flags

Feature flag payloads are resolved through `ExperimentConfigProvider`. The live provider uses `getFeatureFlagResult(_:)` so reading a payload also records the feature flag exposure for experiment attribution.

| Flag key | Payload keys | Defaults | Allowed range | Consumer |
| --- | --- | --- | --- | --- |
| `auth0-refresh-timing` | `refresh_check_interval_seconds`, `refresh_urgent_window_seconds` | `3600`, `3600` | check interval: `300...86400`; urgent window: `300...604800` | `AuthManager` refresh timer and renew preflight |
| `data-core-import-check` | none (boolean) | off: in a release build an unknown, unloaded or disabled flag keeps the check from running; the Canary build runs the check without asking the flag | — | `DataCoreImportCheckScheduler`; an operational switch, not an experiment, so it is read with `isFeatureEnabled(_:sendFeatureFlagEvent: false)` and records no exposure ([Data core import check](data-core-import-check.md)) |

## Events

All custom events are snake_case. The custom-event rows below inventory names
emitted by shipping Phi source, with duplicate call sites consolidated. Events
prefixed `$` are auto-captured by the SDK; Countly-only and SDK-internal events
are out of scope.

| Event | Trigger | File |
|-------|---------|------|
| `$app_opened` | SDK lifecycle auto-capture; enriched with `layout_mode` (`balanced` / `performance` / `comfortable`), `ai_enabled` (bool), and `is_guest_mode` (bool) via a `beforeSend` hook | `Sources/Application/AppController.swift` |
| `$app_installed` / `$app_updated` / `$app_backgrounded` | SDK lifecycle auto-capture | — |
| `user_logged_in` | Auth0 login completed | `Sources/UserInterface/Onboarding/Login/LoginViewController.swift` |
| `login_retried` | User tapped "Go back and try again" after failed/timed-out login | `Sources/UserInterface/Onboarding/Login/LoginViewController.swift` |
| `user_logged_out` | User logged out; identity reset follows | `Sources/UserInterface/Onboarding/AuthManager.swift` |
| `metrics_reporting_changed` | Chromium reports an effective metrics and crash-reporting consent transition. The event contains only `enabled` and is captured under the current anonymous identity. A later metrics-enabled authenticated activation may associate that anonymous phase with the account. Initial-state synchronization does not emit it. | `Sources/ChromiumBridge/PhiChromiumCoordinator.swift` |
| `guest_mode_entered` | User successfully crossed the local credential boundary and entered Guest Mode | `Sources/UserInterface/Onboarding/LoginController.swift` |
| `guest_mode_exited` | Guest account migration and authenticated account publication completed; `trigger` is `account_setting` or `ai_setting` | `Sources/UserInterface/Onboarding/LoginController.swift` |
| `oobe_step_viewed` | OOBE presents a semantic step; includes stable `step`, one-based `step_index`, and `is_guest` | `Sources/UserInterface/Onboarding/OOBEAnalyticsSession.swift` |
| `oobe_step_completed` | The current OOBE step accepts its user action; includes the step properties and monotonic `duration_seconds` | `Sources/UserInterface/Onboarding/OOBEAnalyticsSession.swift` |
| `oobe_finished` | Authenticated browser access is published or Guest entry succeeds; includes `is_guest`, `steps_completed`, and active `total_duration_seconds` | `Sources/UserInterface/Onboarding/OOBEAnalyticsSession.swift` |
| `oobe_interrupted` | The user directly closes the OOBE window before success, or Phi terminates while it is active; includes the last step, active duration, and `reason` (`window_closed` or `app_terminated`) | `Sources/UserInterface/Onboarding/OOBEAnalyticsSession.swift` |
| `onboarding_completed` | **Legacy compatibility event:** user tapped Next on the theme welcome screen. Its historical name and trigger remain unchanged; new OOBE events use the `oobe_` prefix | `Sources/UserInterface/Onboarding/Welcome/OnboardingWelcomeViewController.swift` |
| `import_viewed` | The browser-data import window is presented or brought forward; `entry_point` is always `menu` | `Sources/UserInterface/MainBrowserWindow/BrowserWindowController.swift` |
| `import_types_selected` | The user commits an import; emitted once per selected source with normalized `types`. File imports use an empty array because Chromium detects their contents | `Sources/UserInterface/Onboarding/Importer/BrowserDataImporter.swift` |
| `import_started` | The importer accepts a non-reentrant run and locks its target; includes sorted `source_browsers` | `Sources/UserInterface/Onboarding/Importer/BrowserDataImporter.swift` |
| `import_finished` | All selected Chromium sources and deferred bookmark persistence finish; includes aggregate success, stable failed sources, duration, and an optional low-cardinality `error_code` | `Sources/UserInterface/Onboarding/Importer/BrowserDataImporter.swift` |
| `browser_migration_finished` | A Migration run (the one-click wizard) reaches its end, however much of the plan landed; includes `source_browser` (`arc` / `zen`), `profiles_created` and `spaces_created` — counts only, never Profile or Space names or source paths | `Sources/States/BrowserMigrationRunner.swift` |
| `first_time_action` | An eligible product action first succeeds on this installation; `action` is one of `space_created`, `ai_sidebar_opened`, `import_finished`, `memory_opened`, `agent_task`, `connector_connected`, or `phi_link_paired`, with `seconds_since_install` | `Sources/Utilities/FirstTimeActionTracker.swift` |
| `profile_space_snapshot` | Local `total_profiles` and `total_spaces` once both lists are ready after launch, then whenever either count settles at a new value for the current local store | `Sources/Application/AppControlle+LaunchInfo.swift` |
| `space_created` | A user-created Space succeeds; includes `total_spaces`, whether it uses a non-default profile, and `surface` (`sidebar`, `standalone_window`, or `library`) | `Sources/UserInterface/Sidebar/Spaces/CreateSpacePanel.swift` |
| `profile_created` | A user profile is successfully created (never an agent profile); includes `total_profiles` (user profiles only) | `Sources/States/ProfileManager.swift` |
| `space_profile_changed` | A validated Space profile change begins; includes `total_profiles` | `Sources/States/Space/SpaceManager.swift` |
| `space_switched` | A user-initiated switch activates a different Space; includes `total_spaces` | `Sources/States/Space/SpaceManager.swift` |
| `space_deleted` | The user confirms deletion of a non-default Space from the sidebar or Settings | `Sources/UserInterface/Sidebar/Spaces/SpacesStripView.swift`, `Sources/UserInterface/Preferences/Spaces/SpacesSettingsView.swift` |
| `ai_features_toggled` | User enabled/disabled AI features in settings | `Sources/UserInterface/Preferences/AISettings/AISettingView.swift` |
| `connector_status` | Snapshot of each AI connector's connected/disconnected state, fired on refresh | `Sources/UserInterface/Preferences/AISettings/AISettingsConnectorViewModel.swift` |
| `ai_sidebar_opened` | A tab's AI sidebar changed from collapsed to expanded; `trigger` is `button`, `shortcut`, or `restore` | `Sources/UserInterface/WebContent/WebContentViewController.swift` |
| `ai_sidebar_closed` | A tab's AI sidebar changed from expanded to collapsed; includes that tab's `duration_seconds` dwell time | `Sources/UserInterface/WebContent/WebContentViewController.swift` |
| `kiosk_opened` | A Kiosk window's first tab becomes ready to display; profile-replacement windows do not emit it | `Sources/UserInterface/Kiosk/KioskBrowserWindowController.swift` |
| `kiosk_opened_in_space` | A Kiosk page starts transferring into a Space; includes `total_spaces` without Space identifiers | `Sources/States/Space/SpaceManager.swift` |
| `kiosk_profile_changed` | A Kiosk profile replacement is revealed; includes `total_profiles` without profile identifiers | `Sources/UserInterface/Kiosk/KioskBrowserWindowController.swift` |
| `agent_task_started` | An agent task record is created or rebound; includes `origin`, `persistent`, and normalized `agent_name` | `Sources/States/AgentSpace/AgentSpaceManager.swift` |
| `agent_task_completed` | An active task ends through the completion path; includes the start properties and `success` | `Sources/States/AgentSpace/AgentSpaceManager.swift` |
| `agent_user_space_command` | An agent command passes the user-space browsing-data permission gate; includes `command` and normalized `agent_name` | `Sources/Notifications/MessageCard/ExtensionMessageRouter.swift`, `Sources/States/AgentSpace/AgentSpaceRouter+Management.swift` |
| `agent_credential_access_requested` | Agent credential access is evaluated; includes `kind`, `approved`, `prompted`, and normalized `agent_name` without credential scope or content | `Sources/States/CredentialAccessCoordinator.swift` |
| `agent_credential_access_approved` | Credential access is approved by a prompt or existing grant; includes `kind`, `approval_type`, and normalized `agent_name` | `Sources/States/CredentialAccessCoordinator.swift` |
| `scripting_command_invoked` | An allowlisted AppleScript command other than version checking returns; includes command, outcome, success, and bounded client attribution | `Sources/Application/Apple Scripts/PhiScriptCommands.swift` |
| `language_changed` | Phi's General settings picker changes from one stored language preference to another; includes only `from` and `to` | `Sources/UserInterface/Preferences/General/GeneralSettingView.swift` |
| `feature_entry_tapped` | A visible Chat, Memory, Download, or Organize Tabs entry accepts a tap; `button` is `chat`, `memory`, `download`, or `organize_tabs`, and `surface` is `sidebar` or `web_content_header` | `Sources/UserInterface/Sidebar/SidebarViewController.swift`, `Sources/UserInterface/Sidebar/TabList/Views/SidebarCellViews.swift`, `Sources/UserInterface/WebContent/FloatingSidebar/FloatingSidebarViewController.swift`, `Sources/UserInterface/WebContent/Header/WebContentHeader.swift`, `Sources/UserInterface/HorizontalBar/TabStrip/TabStripRightButtons.swift` |
| `library_section_viewed` | A Library section comes up, on opening Library or selecting another section; `section` is `spaces`, `history`, `downloads`, or `media`, with `is_standalone_window` | `Sources/UserInterface/Library/LibraryViewModule.swift` |
| `library_section_left` | The section's stay ends because another section was selected or Library closed; the viewed properties plus `duration_seconds`. Quitting Phi with Library open does not emit it | `Sources/UserInterface/Library/LibraryViewModule.swift` |
| `adaptive_tint_offer_accepted` / `adaptive_tint_offer_declined` | The user clicks Turn On or Cancel in the one-time Adaptive Tint toast; no properties | `Sources/UserInterface/WebContent/AdaptiveDarkModePrompt.swift` |
| `adaptive_tint_button_tapped` | The user clicks the address bar's Adaptive Tint button, which covers the current website only; `enabled` is the state after the click. Never the website | `Sources/UserInterface/Common/Tabs/Tab.swift` |
| `profile_memory_collection_toggled` | Memory collection is turned on or off for a whole browser profile, in Settings or a website menu; includes only the resulting `enabled` | `Sources/States/MemoryManagement/SiteMemoryService.swift` |
| `bookmark_manager_opened` | A native Bookmark Manager page session starts | `Sources/UserInterface/WebContent/BookmarkManager/BookmarkManagerViewController.swift` |
| `bookmark_manager_edited` | A Bookmark Manager page session ends after the user performed at least one edit; the event carries no bookmark or edit details | `Sources/UserInterface/WebContent/BookmarkManager/BookmarkManagerViewController.swift` |
| `highlight_link_copied` | A highlight link is copied while `shortHighlightLinksEnabled` is enabled at callback time; includes only `is_short_link` (bool), covering short-link success and long-link fallback | `Sources/ChromiumBridge/PhiChromiumCoordinator.swift` |
| `user_defaults_snapshot` | Launch-time snapshot of new-tab behavior, layout mode, edge-to-edge content (`edge_to_edge_content_enabled`; reads `edgeToEdgeWebContent`, default false), active process language (`app_language`), appearance, default browser, proactive suggestions, automatic current-tab context, short highlight links (`short_highlight_links_enabled`), Peek/Kiosk preferences, double-click tab renaming (`double_click_to_rename_tabs_enabled`, defaults to true and reports false whenever double-click closing is enabled), Group tabs opened from links (`auto_tab_groups_enabled`), and the content blocking switches (`block_ads_enabled`, `block_cookie_banners_enabled`, `block_trackers_enabled`; true when any profile has the switch on), Adaptive Tint (`adaptive_tint_enabled`; the switch for all websites, omitted until a launch has mirrored it), and sync: `sync_enabled` (always present; the pairing gate's `isPaired`, which reads this device's persisted `SyncPairingRecord` in account defaults `sync.pairingEnrollment`, as last mirrored into `metrics.sync.enabled`), `sync_paired_device_count` (active, unrevoked devices in the account as of this client's last device listing), `sync_account_profile_count` (account Profiles as of the last mapping pass), `sync_default_flagged_profile_count` (account Profiles whose envelope carries `default: true`, as of the last mapping pass; 2 or more is the two-defaults condition). Each count is omitted when unknown (never listed, a flag not yet read for every listed Profile, or sync not enabled); 0 is never a stand-in | `Sources/Application/AppControlle+LaunchInfo.swift`, `Sources/DataCore/DataCoreLaunchAnalytics.swift` (on the data core's integration branch only `sync_enabled` is sent; see `docs/phi-data-core.md`, "The launch snapshot (C1)") |
| `sync_attention_entered` | A sync Needs attention problem has been present for 60 seconds; once per problem, persisted across launches. Properties `sync_context` (`phi` / `chromium` / `helper`), `sync_kind` (a `SyncKind` raw value or `none`), `sync_reason` (a `SyncAttentionReason` raw value) and `held_count`. Not sent on the data core's integration branch, which removed the reporter with the legacy engine (`docs/phi-data-core.md`, "The removal of the legacy layers") | `Sources/Sync/SyncAttentionReporter.swift` |
| `sync_attention_snapshot` | An entered problem is still present 24 hours after entry or the last snapshot; the entry properties plus `age_seconds` since entry. Not sent on the data core's integration branch, which removed the reporter with the legacy engine (`docs/phi-data-core.md`, "The removal of the legacy layers") | `Sources/Sync/SyncAttentionReporter.swift` |
| `sync_attention_cleared` | An entered problem has been absent for 60 seconds; the entry properties plus `duration_seconds` since entry and `cleared_by` (`resolved` / `upgrade`). Not sent on the data core's integration branch, which removed the reporter with the legacy engine (`docs/phi-data-core.md`, "The removal of the legacy layers") | `Sources/Sync/SyncAttentionReporter.swift` |
| `data_core_import_check_finished` | Builds with `PHI_DATA_CORE_IMPORT_CHECK` only: the background check of whether the signed-in account's legacy store would import into the data core ended, was skipped, or an earlier run never finished; at most once per account, app build and core revision. See [Data core import check](#data-core-import-check). Not sent on the data core's integration branch, where no configuration compiles the check (`docs/data-core-import-check.md`) | `Sources/DataCore/ImportCheck/DataCoreImportCheck.swift` |
| `data_core_import_finished` | An import of an account's (or the guest's) legacy store into the data core ended, or an earlier run of it never ended by itself; once for each different end per app build and source, not at every launch. See [Data core import](#data-core-import) | `Sources/DataCore/LegacyExport/DataCoreImportReport.swift` |
| *Framework-originated events* | Received through the bridge delegate; see [Framework-originated events](#framework-originated-events) | `Sources/ChromiumBridge/ChromiumAnalyticsRelay.swift` |

For `highlight_link_copied`, the fraction of events with `is_short_link = true`
measures short-link success within Chromium's one-second deadline among completed
copies. Canceled copies and clipboard-policy replacements do not produce this
callback. The event contains no URL or selected text.

For the local inventory distribution, use each person's latest
`profile_space_snapshot`. Switching to a different local store starts a new
baseline. Within a store, equal counts are deduplicated across activations,
renames, and switches. A reading is sent after it has stood for two seconds,
so an import, a Migration run or a first sync download reports where it ends,
not every step, and a change undone within that time reports nothing. Both
totals include the default and ordinary local
items, including imported or synced items available here. Profiles use the
user-assignable list, which excludes Phi Chat, the dedicated agent Profile, and agent-only Profiles.
Spaces exclude sync-hidden, incognito, and both temporary and persistent agent
Spaces. Space action events use the same count starting with the build that
introduces this snapshot. Older action events included internal Spaces.
The snapshot does not wait for sync. The sync state loads an account's
hidden-Space set only after the launch login refresh, or after a sign-in
completes, so until then the count leaves out the Spaces named by that
account's stored sync table and Space mapping
(`PhiSpaceSyncState.hiddenSpaceIdsForCounting`; see `docs/sync.md`, "Launch
snapshot caches"). Once loaded it uses the set the Space list is filtered by.
A session in which sync never starts still reports, with those Spaces left out.
`sync_account_profile_count` measures the separately cached sync account list.

Import analytics never include source paths, browser profile names, Arc Space
names, file names, or imported item counts. The Migration event holds the
same line: the source kind and two counts, nothing else. The current Chromium delegate
reports only source and aggregate success, so per-type counts are unsupported.
Bookmark persistence success uses the completion reported by the existing
LocalStore async API; lower-level model save failures remain local logs rather
than analytics failures.

The content blocking switches live in Chromium's profile prefs, which are not
readable when the snapshot is captured. `ContentBlockingSettings` mirrors them
into UserDefaults (`metrics.contentBlocking.switchesByProfile`) whenever it
learns them, and the snapshot reads that mirror
(`Sources/States/ContentBlockingAnalytics.swift`). A profile whose settings were never
opened on this version reports off. No list, URL or site is reported.

Adaptive Tint's switch lives in Chromium's local state and is mirrored the same
way (`metrics.adaptiveTint.enabled`), after each launch and whenever it changes.

The `sync_attention_*` events carry enum raw values and counts only, never a Profile or Space
name, identifier, URL or account. Their dedupe rules and the reasons that also reach Sentry are in
[sync.md](sync.md), "Sync status contract". Sync off drops their state without a cleared event.

`language_changed` is emitted only by Phi's picker. A language change made in
macOS System Settings is not observable as a user action inside the running
process; the next launch's `user_defaults_snapshot.app_language` reports the
language actually active for that process.

## Data core import

`data_core_import_finished` reports how one attempt to import an account's
legacy store into the data core ended ([Phi data core](phi-data-core.md), "The
import of legacy data"). It carries numbers and closed names only: never a
title, address, name, identifier, path or account, and nothing that says which
Space or Profile. Users with metrics reporting off are reported anonymously, as
for every native event. The build is told by the automatic `$app_namespace`
(Canary or release) and `$app_version`.

One app build reports the same end of the same source once, however often the
import is tried again: the end is `outcome`, with `last_step` for `failed`, and
`failure`. A run that a sign-out or quit stopped in time reports nothing.

| Property | When | Type and values |
| --- | --- | --- |
| `outcome` | always | String: `completed` (the data is the core's now), `refused` (the core refused the store: it needs a repair), `not_mountable` (the core would not open the result), `source_unreadable` (the legacy store cannot be read), `failed` (a step failed), `interrupted` (an earlier run never ended by itself: quit, crash or kill; the run that sends it goes on and reports its own end) |
| `report_version` | always | Integer, `1`; raised when this event's meaning changes |
| `core_version`, `core_abi` | always | Strings: the linked core's version (`0.8.0`) and ABI (`1.71`), or `unknown` |
| `is_guest` | always | Boolean: the guest's store, not an account's |
| `resumed` | always | Boolean: this run went on with an attempt that an earlier run began |
| `interrupted_runs` | always | Integer: runs of this import, by this build, that never ended by themselves |
| `duration_seconds` | not `interrupted` | Number, one decimal: this run, without earlier ones |
| `last_step` | not `completed` | String: `discovery`, `defaults`, `session`, `begin`, `export`, `manifest`, `chunks`, `build`, `verify`, `activate`, `claim`, `abort`; for `interrupted` the step that the lost run had reached |
| `failure` | `failed` | String: `host_error`, `session_not_opened`, `not_submitted`, `not_polled`, `not_taken`, `no_status`, `unknown_core_store`, `too_many_steps`, `verification_failed`, `invalid_export`, `unexpected_stage_<stage>`, `answer_<outcome>` (names of the core's schema) |
| `error_domain`, `error_code` | an error of the system or the app is behind the end | String: the error's domain, for a Swift error its type's name; integer: its code |
| `source_problem` | `source_unreadable` | String: `two_stores`, `unreadable_files`, `no_store`, `unreadable_store`; absent when the answer is an earlier run's |
| `export_problem` | `failure` is `invalid_export` | String: the core's `LegacyExportProblem` |
| `mismatch_total`, `mismatch_fields` | `failure` is `verification_failed` | Integer; list of at most 20 strings `Entity.property` of the legacy schema |
| `mount_refusal` | `not_mountable` | String: the core's `MigrationMountRefusal` |
| `refusal_<class>`, `refusal_total` | `refused` | Integers: records per refusal class of the core (`dangling_reference`, `wrong_kind`, `folder_cycle`, `duplicate_identity`, `default_space`, `unsupported_value`, `unplaced`, `profile_deletion_in_progress`, `pin_scope_migration_pending`, `pin_identity_divergent`, `sync_state_unsupported`), and their sum |
| `refusal_details` | the core answered the build step in this run | List of at most 64 strings `"<reason>:<record kind>:<count>"`: decimal codes of `MigrationRefusalReason` and `MigrationRecordKind` in the linked core's `include/phi_host.proto`, sorted by the codes; empty when nothing was refused |
| `refusal_details_truncated` | with `refusal_details` | Boolean: entries beyond 64 were cut |
| `dispositions` | the core answered the build step in this run | What the import changed or left out: list of at most 64 strings `"<reason>:<record kind>:<action>:<count>"` (the action is a code of `MigrationDispositionAction`: 1 left out because the legacy client did not show it, 2 repaired, 3 sync bookkeeping dropped, 4 left out although shown, 5 a pending deletion given up); empty for a healthy store |
| `dispositions_truncated` | with `dispositions` | Boolean: entries beyond 64 were cut |
| `shown_differences` | the core compared, in this run | How what the import shows differs from what the legacy client showed: list of strings `"<surface>:<kind>:<count>"` (codes of `MigrationShownSurface` and `MigrationShownDifferenceKind`); empty when both show the same |
| `shown_difference_total` | with `shown_differences` | Integer: the sum of the counts |
| `store_size_bucket` | the source was read | String: `lt_1mb`, `1mb_10mb`, `10mb_100mb`, `100mb_1gb`, `ge_1gb`: the legacy store with its sidecars and sync files |
| `has_sync_state` | the source was read | Boolean: listed `sync/` files exist |
| `store_format`, `other_sync_entries` | the export began | Integers: the legacy store format (15 is the last); entries of `sync/` that the import does not know |
| `rows_profile`, `rows_space`, `rows_tab`, `rows_url_rule`, `rows_data_settings`, `rows_file_part`, `rows_default` | this run built, read or sent the export | Integers: exported records by kind |
| `rows_tab_archive`, `rows_tab_archive_preference`, `rows_tab_archive_activity` | the store was read | Integers: rows that the core does not hold; the app carries the archives over itself |

## Data core import check

`data_core_import_check_finished` reports one run of the
[data core import check](data-core-import-check.md). It carries enum tags and
counts only: never a title, address, name, identifier, path or account. Users
with metrics reporting off are reported anonymously, as for every native event.

| Property | When | Values |
| --- | --- | --- |
| `outcome` | always | `would_import`, `needs_repair`, `would_not_mount`, `source_unreadable`, `failed`, `store_busy`, `timed_out`, `no_legacy_data`, `skipped`, `interrupted` |
| `check_version` | always | `2` (`1` before the dispositions and the comparison); raised when the check's logic or this event changes |
| `core_revision`, `core_abi` | always | The pinned core revision (12 hex digits) and the linked library's ABI (`1.70`) |
| `store_size_bucket` | not `interrupted` | `lt_1mb`, `1mb_10mb`, `10mb_100mb`, `100mb_1gb`, `ge_1gb`: the legacy store with its sidecars and sync files |
| `skip_reason` | `skipped` | `low_disk_space`, `store_too_large` |
| `duration_seconds` | a run | Seconds, one decimal |
| `copy_attempts` | a run | Copies of the source taken until one held |
| `refusal_<class>`, `refusal_total` | `needs_repair` | Count per refusal class of the core (`dangling_reference`, `wrong_kind`, `folder_cycle`, `duplicate_identity`, `default_space`, `unsupported_value`, `unplaced`, `profile_deletion_in_progress`, `pin_scope_migration_pending`, `pin_identity_divergent`, `sync_state_unsupported`) |
| `refusal_details` | `would_import`, `needs_repair`, `would_not_mount` | The core's refusal detail: one string `"<reason>:<record kind>:<count>"` (decimal codes of `MigrationRefusalReason` and `MigrationRecordKind` in the pinned core's `include/phi_host.proto`, unknown codes by their number), sorted by reason then record kind, at most 64; empty when the build passed |
| `refusal_details_truncated` | with `refusal_details` | `true` only when entries beyond 64 were cut |
| `dispositions` | the core answered the build step | What the import would change or leave out: one string `"<reason>:<record kind>:<action>:<count>"` (codes of `MigrationRefusalReason`, `MigrationRecordKind` and `MigrationDispositionAction`), sorted by the codes, at most 64; empty for a healthy store |
| `dispositions_truncated` | with `dispositions` | `true` only when entries beyond 64 were cut |
| `shown_differences` | `would_import`, when the core compared | How what the import shows differs from what the legacy client showed: one string `"<surface>:<kind>:<count>"` (codes of `MigrationShownSurface` and `MigrationShownDifferenceKind`); empty when both show the same |
| `shown_difference_total` | with `shown_differences` | The sum of the counts |
| `mount_refusal` | `would_not_mount` | `invalid_data`, `unsupported_state`, `other` |
| `source_problem`, `source_error_type` | `source_unreadable` | `no_store`, `two_stores`, `unreadable_store`; the error's type name |
| `failed_step`, `failure` | `failed`, `timed_out` | The step (`prepare` … `verify`) and a closed tag such as `verification_failed`, `invalid_export`, `empty_export` |
| `export_problem` | `invalid_export` | The core's export problem class |
| `mismatch_total`, `mismatch_fields` | `verification_failed` | The count, and up to 20 schema names `Entity.property` |
| `store_format` | the store's compatibility record was read | The legacy store format (15 on this line) |
| `rows_profile`, `rows_space`, `rows_tab`, `rows_url_rule`, `rows_data_settings`, `rows_file_part`, `rows_default` | the export was built | Records by kind |
| `rows_tab_archive`, `rows_tab_archive_preference`, `rows_tab_archive_activity` | the store was read | Rows that the import does not carry |
| `other_sync_entries`, `has_sync_state` | the source was discovered | `sync/` entries outside the export's list; whether listed sync files exist |
| `settings_proven`, `device_seal_source` | the defaults were sealed | Whether the device's settings name this account; `simulated_trusted`, `simulated_untrusted` or `existing_file` |

Naming rule: **don't reuse PostHog-reserved names** (anything starting with `$`, or that collides with SDK-auto events like "app installed"). For features that could be ambiguous with app-level concepts (e.g. downloads), prefix with the feature scope (`file_download_*`, not `download_*`).

## Framework-originated events

The framework calls the bridge delegate's
`captureAnalyticsEvent:module:properties:`. The native
`ChromiumAnalyticsRelay` stamps `event_source: "chromium"` and `module`, drops
reserved `$`-prefixed names, logs accepted captures and skips the SDK call when
PostHog was not initialized. The relay does not gate event delivery on the metrics
preference: that preference gates identity association, as for native events.
Delivery is best-effort; events racing browser exit may be lost.

Framework producers are outside this repository. Their absence from the native
event inventory is not evidence that they emit no events. Native changes should
preserve the bridge payload and event-name validation contract.

## Adding a new event

1. Call `PostHogSDK.shared.capture("snake_case_name", properties: [...])` at the action site. Import `PostHog` in the file.
2. If a matching Countly event already exists, keep both calls side-by-side during migration.
3. Add a row to the Events table above.

For a framework-originated event, coordinate producer changes with the framework
maintainer. This repository owns the delegate and relay contract.
