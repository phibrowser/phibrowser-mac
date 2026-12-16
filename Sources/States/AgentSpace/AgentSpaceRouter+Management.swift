// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PostHog

/// The management slice of the `agentSpace.*` message surface: operating the
/// browser's user-facing features (Spaces, profiles, URL rules, tab groups,
/// split view, pinned tabs, bookmarks) rather than the agent-task lifecycle
/// handled in AgentSpaceRouter.swift.
///
/// Conventions match the lifecycle handlers: messages arrive on the main
/// thread (main-actor state via `MainActor.assumeIsolated`), replies are JSON
/// with the `ok`/`error` shape. App-level data operations (Spaces, profiles,
/// URL rules, pinned tabs, bookmarks) are informational-origin like
/// `agentSpace.listProfiles` — they act on shared app state that both origins
/// may manage. Window-scoped operations (tab groups, split view) are
/// task-scoped and origin-guarded: they act inside the calling task's own
/// agent window only.
extension AgentSpaceRouter {
    static func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"encode_failed\"}"
        }
        return text
    }

    /// Settings ▸ Developer ▸ Agent permissions gate: when the toggle is off,
    /// agent tooling may only operate inside its own agent Spaces — every
    /// user-space management message refuses with this response. nil means
    /// allowed.
    ///
    /// `exemptingCompanion` is set for a verified first-party companion app's
    /// channel: the toggle governs agent tooling, not a companion app, whose
    /// channel only ever reaches its allowlisted types. The guest-transition
    /// block still applies to it.
    static func userSpaceOperationsRefusal(exemptingCompanion: Bool = false) -> String? {
        if BrowserWindowControllersManager.shared
            .isGuestTransitionInteractionBlocked {
            return failure("guest_account_transition_in_progress")
        }
        if exemptingCompanion { return nil }
        guard !PhiPreferences.AgentSpaces.userSpaceOperationsEnabled else { return nil }
        return failure("user_space_operations_disabled")
    }

    static func failure(_ error: String) -> String {
        encode(["ok": false, "error": error])
    }

    // MARK: - Spaces

    /// `agentSpace.spaces.list` — the user's normal Spaces. Agent Spaces and
    /// Incognito Spaces are excluded: the former have their own lifecycle
    /// surface, the latter are runtime-only and not managed via this API.
    /// `windowIds` lists the Space's open windows (empty when none) so a
    /// caller can address one specific window when several show the Space.
    static func handleSpacesList(context: ExtensionMessageContext) -> String? {
        let spaces = MainActor.assumeIsolated { () -> [[String: Any]] in
            let manager = SpaceManager.shared
            let activeId = manager.activeSpaceId
            let controllers = BrowserWindowControllersManager.shared.getAllWindows()
            return manager.spaces
                .filter { !$0.isAgentSpace && !SpaceManager.isIncognitoSpaceId($0.spaceId) }
                .map { space in
                    [
                        "spaceId": space.spaceId,
                        "name": space.name,
                        "colorHex": space.colorHex,
                        "themeId": manager.resolvedThemeId(forSpaceId: space.spaceId),
                        "iconName": space.iconName,
                        "profileId": space.profileId,
                        "sortOrder": space.sortOrder,
                        "isDefault": space.spaceId == SpaceManager.shared.currentDefaultSpaceId,
                        "isActive": space.spaceId == activeId,
                        "windowIds": controllers
                            .filter { $0.spaceId == space.spaceId && $0.browserType == .normal }
                            .map(\.windowId),
                    ]
                }
        }
        return encode(["ok": true, "spaces": spaces])
    }

    /// `agentSpace.spaces.create` — create a normal user Space. `profileId`
    /// accepts a profile id or display name; defaults to the active Space's
    /// profile (matching the UI's one-click "+" path). An agent-only profile
    /// is refused (`profile_agent_only`): a user Space must not be bound to a
    /// profile the user cannot see. `activate: true`
    /// surfaces the new Space in the focused window — off by default so a
    /// background create never yanks the user's window.
    static func handleSpacesCreate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let rawName = obj["name"] as? String else { return invalid() }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return invalid() }
        let requestedTheme: String?
        let iconName: String
        do {
            requestedTheme = try requestedThemeId(in: obj)
            iconName = try requestedIconName(in: obj)
                ?? IconPickerSelection.defaultSelection.storageValue
        } catch let error as SpacePayloadError {
            return failure(error.code)
        } catch {
            return invalid()
        }
        let activate = obj["activate"] as? Bool ?? false
        let requestedProfile = (obj["profileId"] as? String) ?? ""

        return MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            ProfileManager.shared.refresh()
            let profiles = ProfileManager.shared.profiles
            let userProfiles = ProfileManager.shared.userAssignableProfiles
            let profileId: String
            if !requestedProfile.isEmpty {
                guard let match = profiles.first(where: {
                    $0.profileId == requestedProfile || $0.displayName == requestedProfile
                }) else { return failure("unknown_profile") }
                guard userProfiles.contains(match) else { return failure("profile_agent_only") }
                profileId = match.profileId
            } else if let active = manager.activeSpaceId,
                      let activeSpace = manager.spaces.first(where: { $0.spaceId == active }),
                      !SpaceManager.isIncognitoSpaceId(active) {
                profileId = activeSpace.profileId
            } else {
                profileId = userProfiles.first?.profileId ?? LocalStore.defaultProfileId
            }
            // Every Space owns a pinned theme, as the create panel does; with
            // none requested the new Space keeps the look it would render
            // with today (the global theme). `setTheme` re-derives the
            // stored `colorHex` from it.
            let themeId = requestedTheme ?? ThemeManager.shared.currentTheme.id
            guard let spaceId = manager.createSpace(name: name,
                                                    colorHex: BrowserMigrationSpaceTheme.overlayHex(ofThemeID: themeId),
                                                    iconName: iconName,
                                                    profileId: profileId,
                                                    makeDefaultActive: false) else {
                return failure("no_account")
            }
            manager.setTheme(forSpaceId: spaceId, themeId: themeId)
            if activate {
                manager.activateInFocusedWindow(spaceId: spaceId)
            }
            return encode(["ok": true, "spaceId": spaceId, "profileId": profileId,
                           "themeId": themeId, "iconName": iconName])
        }
    }

    /// `agentSpace.spaces.update` — rename / retheme / change icon. All
    /// fields optional and independent. `themeId` or `colorHex` pins a
    /// theme (see `requestedThemeId`); the reply echoes the pinned `themeId`
    /// and the normalized `iconName` so the caller can see what landed.
    static func handleSpacesUpdate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let spaceId = obj["spaceId"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard let space = manager.spaces.first(where: { $0.spaceId == spaceId }) else {
                return failure("unknown_space")
            }
            guard !space.isAgentSpace else { return failure("agent_space") }
            // Validate everything before writing anything, so a bad field
            // never leaves a half-applied update behind.
            let themeId: String?
            let iconName: String?
            do {
                themeId = try requestedThemeId(in: obj)
                iconName = try requestedIconName(in: obj)
            } catch let error as SpacePayloadError {
                return failure(error.code)
            } catch {
                return invalid()
            }
            if let name = (obj["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                manager.renameSpace(spaceId: spaceId, to: name)
            }
            if let themeId {
                manager.setTheme(forSpaceId: spaceId, themeId: themeId)
            }
            if let iconName {
                manager.changeIcon(spaceId: spaceId, iconName: iconName)
            }
            var reply: [String: Any] = ["ok": true,
                                        "themeId": manager.resolvedThemeId(forSpaceId: spaceId)]
            if let iconName { reply["iconName"] = iconName }
            return encode(reply)
        }
    }

    struct SpacePayloadError: Error {
        let code: String
    }

    /// The theme a `spaces.create` / `spaces.update` payload asks to pin, or
    /// nil when it names none. A Space's color IS its pinned theme — the
    /// stored `colorHex` is a cache `setTheme` re-derives and nothing on
    /// screen reads it — so writing the hex alone reported success while the
    /// window kept its old color (PHI-1648). `themeId` names a built-in theme
    /// by id or display name; a bare `colorHex` snaps to the nearest built-in
    /// by hue, exactly as browser import does. `themeId` wins when both are
    /// given.
    static func requestedThemeId(in obj: [String: Any]) throws -> String? {
        if let raw = (obj["themeId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let theme = Theme.builtInThemes.first(where: {
                $0.id.caseInsensitiveCompare(raw) == .orderedSame
                    || $0.name.caseInsensitiveCompare(raw) == .orderedSame
            }) else { throw SpacePayloadError(code: "unknown_theme") }
            return theme.id
        }
        if let raw = (obj["colorHex"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard raw.range(of: "^#?[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else {
                throw SpacePayloadError(code: "invalid_color")
            }
            let hex = raw.hasPrefix("#") ? raw : "#" + raw
            return BrowserMigrationSpaceTheme.resolved(forSourceColorHex: hex).themeID
        }
        return nil
    }

    /// The payload's `iconName` normalized to a storage value the strip can
    /// draw, or nil when it names none. Throws `invalid_icon` for anything
    /// the catalogs don't know: such a value used to be stored verbatim and
    /// rendered as a blank icon (PHI-1649).
    static func requestedIconName(in obj: [String: Any]) throws -> String? {
        guard let raw = obj["iconName"] as? String,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let value = normalizedIconStorageValue(raw) else {
            throw SpacePayloadError(code: "invalid_icon")
        }
        return value
    }

    /// Maps the icon spellings an agent plausibly sends to an
    /// `IconPickerSelection` storage value: the storage forms themselves
    /// ("phi:phi-icon-mail", "emoji:1F680"), a Phi icon by catalog name,
    /// asset name, or legacy number with or without the "phi:" prefix
    /// ("mail", "phi-icon-mail", "phi:22"), and an emoji by lowercase
    /// codepoints or by the character itself ("🚀", "emoji:🚀"). nil when
    /// nothing matches.
    static func normalizedIconStorageValue(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let selection = IconPickerSelection.fromStorageValue(value) {
            return selection.storageValue
        }
        var body = value
        for prefix in ["phi:", "emoji:"] where body.hasPrefix(prefix) {
            body = String(body.dropFirst(prefix.count))
        }
        if let id = PhiIconCatalog.canonicalId(for: body)
            ?? PhiIconCatalog.icon(named: body)?.assetName
            ?? PhiIconCatalog.canonicalId(for: "phi-icon-" + body) {
            return IconPickerSelection.phiIcon(id: id).storageValue
        }
        let catalog = EmojiCatalog.shared
        if catalog.text(for: body.uppercased()) != nil {
            return "emoji:" + body.uppercased()
        }
        if let id = catalog.id(forText: body) {
            return "emoji:" + id
        }
        return nil
    }

    /// `agentSpace.spaces.delete` — delete a normal user Space (closes its
    /// windows, cascade-deletes its bookmarks and URL rules). The last user
    /// Space and agent Spaces are refused; an import in progress is reported
    /// as an error instead of tripping `deleteSpace`'s modal alert.
    static func handleSpacesDelete(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let spaceId = obj["spaceId"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard let space = manager.spaces.first(where: { $0.spaceId == spaceId }) else {
                return failure("unknown_space")
            }
            // Incognito ids pass through: `deleteSpace` redirects them to a
            // close, the behavior this surface has always had for them.
            guard SpaceManager.isIncognitoSpaceId(spaceId)
                    || manager.canDeleteSpace(spaceId: spaceId) else {
                return failure("last_space")
            }
            guard !space.isAgentSpace else { return failure("agent_space") }
            guard !ImportTargetLock.shared.isImporting(into: spaceId) else {
                return failure("import_in_progress")
            }
            manager.deleteSpace(spaceId: spaceId)
            return ok()
        }
    }

    /// `agentSpace.spaces.listTabs` — a user Space's open tabs (its window's
    /// full listable inventory: normal, open pinned, and bookmark-opened
    /// tabs alike), as {tabId, url, title, active, kind} with `kind` one of
    /// normal|pinned|bookmark. Fails when the Space has no open window
    /// (only live windows have a tab strip to read) and `window_not_ready`
    /// when the window exists but its state has not attached yet — a
    /// transient worth retrying, never a silent empty list. An optional
    /// `windowId` reads one specific window's strip instead of the
    /// key-window default, failing `window_not_open` when that window does
    /// not show the Space; with `windowId` alone the Space is derived from
    /// the window. The reply echoes the resolved `spaceId` either way.
    static func handleSpacesListTabs(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload) else { return invalid() }
        let spaceId = obj["spaceId"] as? String
        let windowId = obj["windowId"] as? Int
        guard spaceId != nil || windowId != nil else { return invalid() }
        return MainActor.assumeIsolated {
            let target: (windowId: Int, state: BrowserState?, spaceId: String)?
            if let spaceId {
                target = spaceWindow(spaceId: spaceId, windowId: windowId)
                    .map { ($0.windowId, $0.state, spaceId) }
            } else {
                target = windowSpace(windowId: windowId!)
            }
            guard let target else {
                return failure(windowId == nil ? "space_not_open" : "window_not_open")
            }
            guard let state = target.state else {
                return failure("window_not_ready")
            }
            let tabs = state.agentTabInventory().map { entry -> [String: Any] in
                [
                    "tabId": entry.tab.guid,
                    "url": entry.tab.url ?? "",
                    "title": entry.tab.title,
                    "active": entry.tab.isActive,
                    "kind": entry.kind,
                ]
            }
            return encode(["ok": true, "windowId": target.windowId,
                           "spaceId": target.spaceId, "tabs": tabs])
        }
    }

    /// `agentSpace.spaces.openTab` — open a URL as a new tab in a user
    /// Space's window: the direct user-Space counterpart of the task-scoped
    /// `agentSpace.openTab`. `activate` (default true) selects the new tab —
    /// the common caller is opening a page *for* the user to see. A Space
    /// with no open window gets one first (a closed window is not a closed
    /// Space; this is the one way to reach a Space when the user has no
    /// browser window at all), surfaced when `activate` is set and opened
    /// behind the user's windows otherwise; that path answers asynchronously,
    /// once the window exists. While windowless, `activate` restores the
    /// session first, and the Space may then land in a restored window. The
    /// reply carries `windowOpened`, true only when this request opened the
    /// window fresh: the caller closes the New Tabs it has not seen in such a
    /// window, which in a restored one would close the user's. Asking a
    /// windowless Space for a New Tab is satisfied by the window this opens
    /// (seeded with one) or restores rather than doubled — "open a New Tab
    /// there" and "open the Space" are the same ask, and phi-cdp's
    /// `openSpaceWindow` relies on it. An optional `windowId` targets
    /// one specific window instead of the key-window default and never opens
    /// one (`window_not_open` when it does not show the Space). Returns nil
    /// when the reply is sent asynchronously.
    static func handleSpacesOpenTab(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let spaceId = obj["spaceId"] as? String,
              let url = obj["url"] as? String, !url.isEmpty else { return invalid() }
        let activate = obj["activate"] as? Bool ?? true
        let windowId = obj["windowId"] as? Int
        let requestId = context.requestId
        return MainActor.assumeIsolated { () -> String? in
            if let target = spaceWindow(spaceId: spaceId, windowId: windowId) {
                createUserSpaceTab(url: url, spaceId: spaceId, windowId: target.windowId,
                                   activate: activate, context: context)
                return encode(["ok": true, "windowId": target.windowId])
            }
            guard windowId == nil else { return failure("window_not_open") }
            let manager = SpaceManager.shared
            guard let space = manager.spaces.first(where: { $0.spaceId == spaceId }),
                  !space.isAgentSpace, !SpaceManager.isIncognitoSpaceId(spaceId) else {
                return failure("unknown_space")
            }
            manager.openWindow(forSpaceId: spaceId, activate: activate) { openedWindowId, windowOpened, error in
                MainActor.assumeIsolated {
                    guard let openedWindowId else {
                        ExtensionMessaging.shared.sendResponse(
                            failure(error ?? "create_failed"), requestId: requestId)
                        return
                    }
                    if !url.isNTP {
                        createUserSpaceTab(url: url, spaceId: spaceId, windowId: openedWindowId,
                                           activate: activate, context: context)
                    }
                    ExtensionMessaging.shared.sendResponse(
                        encode(["ok": true, "windowId": openedWindowId,
                                "windowOpened": windowOpened]),
                        requestId: requestId)
                }
            }
            return nil
        }
    }

    /// The tab creation both `spaces.openTab` paths share. Opening a tab
    /// here IS the agent operating the user's Space, but the app performs
    /// it itself — no CDP command is sent, so the browser's drive reports
    /// never see it. Arm the operating mask from this side instead, matched
    /// to the tab Chromium is about to create. Agent Spaces keep deriving
    /// their own mask from the task.
    @MainActor
    private static func createUserSpaceTab(url: String, spaceId: String, windowId: Int,
                                           activate: Bool, context: ExtensionMessageContext) {
        let isAgentSpace = SpaceManager.shared.spaces
            .first { $0.spaceId == spaceId }?.isAgentSpace ?? false
        if !isAgentSpace {
            AgentUserSpaceDriveRegistry.shared.agentWillOpenTab(
                inWindow: windowId,
                principalId: context.driverPrincipalId,
                driverName: context.agentName)
        }
        ChromiumLauncher.sharedInstance().bridge?
            .createNewTab(withUrl: url,
                          windowId: Int64(windowId),
                          customGuid: nil,
                          focusAfterCreate: activate)
    }

    /// `agentSpace.spaces.activate` — surface a user Space in the focused
    /// window, opening its window there when it has none: the programmatic
    /// counterpart of clicking the Space in the switcher. On-screen change,
    /// so callers invoke it only on the user's ask (or when a Space they
    /// were asked to work in has no window to drive). With no user window
    /// open at all there is nothing to switch, and that is reported as
    /// `no_focused_window` rather than as a switch that happened — a caller
    /// that needs the Space reachable regardless opens a tab in it
    /// (`spaces.openTab` opens the window).
    static func handleSpacesActivate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let spaceId = obj["spaceId"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard let space = manager.spaces.first(where: { $0.spaceId == spaceId }) else {
                return failure("unknown_space")
            }
            guard !space.isAgentSpace else { return failure("agent_space") }
            guard manager.keySlot != nil || !manager.slots.isEmpty else {
                return failure("no_focused_window")
            }
            manager.activateInFocusedWindow(spaceId: spaceId)
            return ok()
        }
    }

    /// `agentSpace.spaces.focus` — where the user currently is: the active
    /// Space (same source as `spaces.list`'s `isActive`) plus its window and
    /// selected tab when the Space has an open window. The tab detail is
    /// withheld for Incognito Spaces — they are runtime-only and not part of
    /// the managed surface.
    static func handleSpacesFocus(context: ExtensionMessageContext) -> String? {
        return MainActor.assumeIsolated {
            let manager = SpaceManager.shared
            guard let spaceId = manager.activeSpaceId else {
                return failure("no_active_space")
            }
            let space = manager.spaces.first { $0.spaceId == spaceId }
            var reply: [String: Any] = [
                "ok": true,
                "spaceId": spaceId,
                "spaceName": space?.name ?? "",
                "isAgentSpace": space?.isAgentSpace ?? false,
                "isIncognito": SpaceManager.isIncognitoSpaceId(spaceId),
            ]
            if !SpaceManager.isIncognitoSpaceId(spaceId),
               let target = spaceWindow(spaceId: spaceId) {
                reply["windowId"] = target.windowId
                if let tab = (target.state?.normalTabs ?? []).first(where: { $0.isActive }) {
                    reply["tab"] = ["tabId": tab.guid,
                                    "url": tab.url ?? "",
                                    "title": tab.title]
                }
            }
            return encode(reply)
        }
    }

    // MARK: - Profiles

    /// `agentSpace.profiles.create` — async, then reply with the new profile
    /// id. By default the profile is an ordinary user profile (the user asked
    /// the agent for one), made through the store's creation of a Profile
    /// (`ProfileManager.addProfile`). `agentOnly: true` makes it an agent-only
    /// profile instead — for an agent that needs an isolated browsing
    /// environment of its own: it is hidden from every user-facing profile
    /// list (Settings, pickers, menus) and never synced, and
    /// `agentSpace.listProfiles` marks it `agentOnly`. Such a profile is made
    /// on the device (`ProfileManager.createProfile(agentOnly:)`) and marked
    /// before the list is published, so the data core takes it in as
    /// device-only (docs/phi-data-core.md, "Device-only Profiles").
    static func handleProfilesCreate(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let name = (obj["displayName"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        let agentOnly = obj["agentOnly"] as? Bool ?? false
        MainActor.assumeIsolated {
            let reply: (String?) -> Void = { newId in
                if let newId {
                    ExtensionMessaging.shared.sendResponse(
                        encode(["ok": true, "profileId": newId, "agentOnly": agentOnly]),
                        requestId: requestId)
                } else {
                    // addProfile fails on empty/duplicate names, a missing
                    // bridge or data core mount, or a creation that the core
                    // left open; the name checks are the common case.
                    ExtensionMessaging.shared.sendResponse(
                        failure("invalid_or_duplicate_name"), requestId: requestId)
                }
            }
            if agentOnly {
                ProfileManager.shared.createProfile(displayName: name, agentOnly: true, completion: reply)
            } else {
                ProfileManager.shared.addProfile(displayName: name, completion: reply)
            }
        }
    }

    /// `agentSpace.profiles.rename` — async: bridge round-trip, then ok.
    static func handleProfilesRename(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let profileId = obj["profileId"] as? String,
              let name = (obj["displayName"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        MainActor.assumeIsolated {
            guard ProfileManager.shared.profile(for: profileId) != nil else {
                ExtensionMessaging.shared.sendResponse(
                    failure("unknown_profile"), requestId: requestId)
                return
            }
            ProfileManager.shared.renameLocalProfile(profileId, to: name) { success, error in
                if success {
                    ExtensionMessaging.shared.sendResponse(ok(), requestId: requestId)
                } else {
                    ExtensionMessaging.shared.sendResponse(
                        failure(error ?? "invalid_or_duplicate_name"), requestId: requestId)
                }
            }
        }
    }

    /// `agentSpace.profiles.markAgent` / `markUser` — async: converts an
    /// existing profile between agent-only and user ownership
    /// (`ProfileManager.setProfileAgentOnly`; the data core answers the
    /// conversion to an agent profile). An agent never takes a profile out of
    /// the account: a profile in it is refused with `profile_synced`, and only
    /// the user does that in Settings.
    static func handleProfilesMark(context: ExtensionMessageContext, agentOnly: Bool) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let profileId = obj["profileId"] as? String, !profileId.isEmpty else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        Task { @MainActor in
            let reply: String
            if let error = await ProfileManager.shared.setProfileAgentOnly(profileId, agentOnly: agentOnly) {
                reply = failure(error)
            } else {
                reply = encode(["ok": true, "profileId": profileId, "agentOnly": agentOnly])
            }
            ExtensionMessaging.shared.sendResponse(reply, requestId: requestId)
        }
    }

    /// `agentSpace.profiles.delete` — async: deletes an AGENT-ONLY profile
    /// (the dedicated agent profile, or one made with `agentOnly: true`) and
    /// everything in it, so agents can clean up the isolated profiles they
    /// create. A user profile is refused (`profile_not_agent_only`): deleting
    /// the user's profiles stays a user-driven UI flow. Refused while an agent
    /// Space or shadow window still uses the profile (`profile_in_use`) —
    /// `complete()` / close those first. Agent profiles are never synced, so
    /// the deletion is local only. Deleting the dedicated agent profile is
    /// allowed; the next `agentProfile: true` request creates a fresh one.
    static func handleProfilesDelete(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let profileId = obj["profileId"] as? String, !profileId.isEmpty else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        MainActor.assumeIsolated {
            let reply: (String) -> Void = {
                ExtensionMessaging.shared.sendResponse($0, requestId: requestId)
            }
            let manager = ProfileManager.shared
            manager.refresh()
            guard let profile = manager.profile(for: profileId) else {
                return reply(failure("unknown_profile"))
            }
            guard PhiPreferences.AgentSpaces.isAgentProfile(profileId: profile.profileId,
                                                            displayName: profile.displayName) else {
                return reply(failure("profile_not_agent_only"))
            }
            let shadowInUse = AgentSpaceManager.shared.shadowWindowsByTaskId.values
                .contains { $0.profileId == profileId }
            guard !shadowInUse, !SpaceManager.shared.isProfileInUse(profileId) else {
                return reply(failure("profile_in_use"))
            }
            manager.deleteProfile(profileId, sync: .none) { success, error in
                if success {
                    reply(encode(["ok": true, "profileId": profileId]))
                } else {
                    reply(failure(error?.reasonText ?? "delete_failed"))
                }
            }
        }
    }

    // MARK: - URL rules

    /// One existing row as a draft that names itself: `id` / `syncId` keep the
    /// row's identity across the write (R-M3-4a-13), `spaceId` is its current
    /// bucket and `sortOrder` the caller's per-bucket index.
    private static func draft(from rule: SpaceRoutingRule, sortOrder: Int) -> LocalStore.URLRuleDraft {
        LocalStore.URLRuleDraft(id: rule.id,
                                host: rule.host,
                                pathPrefix: rule.pathPrefix,
                                askBeforeRouting: rule.askBeforeRouting,
                                spaceId: rule.spaceId,
                                sortOrder: sortOrder,
                                createdDate: rule.createdDate,
                                syncId: rule.syncId)
    }

    /// `spaceId`'s rows in bucket order (`sortOrder`, then `id` — the same
    /// order the store's dense renumbering would produce).
    private static func bucket(_ spaceId: String, in all: [SpaceRoutingRule]) -> [SpaceRoutingRule] {
        all.filter { $0.spaceId == spaceId }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.id < rhs.id
            }
    }

    /// Pure: the edit set for `urlRules.add`. The target bucket is re-sent in
    /// full with its own ids (so nothing there misses the index) plus one new
    /// draft at the tail — no `id` / `syncId` on the new row, the store mints
    /// them at the insertion point (R-M3-4a-23). Buckets not touched send nothing.
    static func urlRuleAddEdits(all: [SpaceRoutingRule], spaceId: String, host: String,
                                pathPrefix: String?, ask: Bool) -> URLRulesEditor.EditSet {
        let existing = bucket(spaceId, in: all)
        var upserts = existing.enumerated().map { index, rule in draft(from: rule, sortOrder: index) }
        upserts.append(LocalStore.URLRuleDraft(host: host,
                                               pathPrefix: pathPrefix,
                                               askBeforeRouting: ask,
                                               spaceId: spaceId,
                                               sortOrder: existing.count))
        return URLRulesEditor.EditSet(upserts: upserts, deletedIds: [])
    }

    /// Pure: the edit set for `urlRules.update`. Same Space ⇒ the bucket is
    /// re-sent in place with the edited row swapped in at its own index. A
    /// different Space ⇒ the source bucket is re-sent without the row and the
    /// target bucket with it appended; each bucket is indexed on its own.
    static func urlRuleUpdateEdits(all: [SpaceRoutingRule], existing: SpaceRoutingRule, host: String,
                                   pathPrefix: String?, ask: Bool,
                                   spaceId: String) -> URLRulesEditor.EditSet {
        func edited(sortOrder: Int) -> LocalStore.URLRuleDraft {
            LocalStore.URLRuleDraft(id: existing.id,
                                    host: host,
                                    pathPrefix: pathPrefix,
                                    askBeforeRouting: ask,
                                    spaceId: spaceId,
                                    sortOrder: sortOrder,
                                    createdDate: existing.createdDate,
                                    syncId: existing.syncId)
        }
        var upserts: [LocalStore.URLRuleDraft] = []
        if spaceId == existing.spaceId {
            for (index, rule) in bucket(spaceId, in: all).enumerated() {
                upserts.append(rule.id == existing.id ? edited(sortOrder: index)
                                                      : draft(from: rule, sortOrder: index))
            }
        } else {
            let source = bucket(existing.spaceId, in: all).filter { $0.id != existing.id }
            upserts += source.enumerated().map { index, rule in draft(from: rule, sortOrder: index) }
            let target = bucket(spaceId, in: all)
            upserts += target.enumerated().map { index, rule in draft(from: rule, sortOrder: index) }
            upserts.append(edited(sortOrder: target.count))
        }
        return URLRulesEditor.EditSet(upserts: upserts, deletedIds: [])
    }

    /// Committed rule rows, straight from the store. The manager's
    /// `allRules` cache lags a background write until the publisher
    /// round-trips, so a mutation based on it could silently drop a change
    /// a client made moments earlier; the store fetch is authoritative.
    @MainActor
    private static func storedRules() -> [SpaceRoutingRule] {
        // The store's rules (the core's on this branch); none while not loaded.
        AccountController.shared.localDataAccount.flatMap { SpaceManager.shared.storeURLRules(of: $0) } ?? []
    }

    /// A rule may target any existing normal Space, or the Incognito rule
    /// target ("route to an Incognito Space, created on demand").
    @MainActor
    private static func isValidRuleTarget(_ spaceId: String) -> Bool {
        if spaceId == SpaceManager.incognitoRuleTargetId { return true }
        return SpaceManager.shared.spaces.contains {
            $0.spaceId == spaceId && !$0.isAgentSpace &&
            !SpaceManager.isIncognitoSpaceId($0.spaceId)
        }
    }

    /// `agentSpace.urlRules.list` — every Space's rules. Row ids are stable
    /// across writes (rows are upserted in place, R-M3-4a-13), so
    /// list-then-mutate within one round is the intended use.
    static func handleUrlRulesList(context: ExtensionMessageContext) -> String? {
        let rules = MainActor.assumeIsolated {
            storedRules().map { rule -> [String: Any] in
                [
                    "id": rule.id,
                    "spaceId": rule.spaceId,
                    "host": rule.host,
                    "pathPrefix": rule.pathPrefix as Any? ?? NSNull(),
                    "ask": rule.askBeforeRouting,
                    "sortOrder": rule.sortOrder,
                ]
            }
        }
        return encode(["ok": true, "rules": rules])
    }

    /// `agentSpace.urlRules.add` — append one rule to `spaceId`'s rule set.
    /// `host` accepts the three matcher forms ("github.com", "*.figma.com",
    /// "*git*"); `pathPrefix` is canonicalized by the draft. Async: the
    /// reply follows the committed write.
    static func handleUrlRulesAdd(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let spaceId = obj["spaceId"] as? String,
              let rawHost = obj["host"] as? String,
              case let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        MainActor.assumeIsolated {
            guard isValidRuleTarget(spaceId) else {
                ExtensionMessaging.shared.sendResponse(failure("unknown_space"), requestId: requestId)
                return
            }
            let edits = urlRuleAddEdits(all: storedRules(),
                                        spaceId: spaceId,
                                        host: host,
                                        pathPrefix: obj["pathPrefix"] as? String,
                                        ask: obj["ask"] as? Bool ?? false)
            // Delay the reply: ok means committed; failures return write_failed, distinct from an unapplied
            // write (R-M3-3-14).
            guard let expectedStoreIdentifier = SpaceManager.shared.storeIdentifier else {
                ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                return
            }
            Task { @MainActor in
                do {
                    try await SpaceManager.shared.applyRuleEdits(upserts: edits.upserts,
                                                                 deletedIds: edits.deletedIds,
                                                                 expectedStoreIdentifier: expectedStoreIdentifier)
                    ExtensionMessaging.shared.sendResponse(ok(), requestId: requestId)
                } catch {
                    AppLogError("[AgentSpaceRouter] urlRules write failed: \(ErrorLogDescription.describe(error))")
                    ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                }
            }
        }
    }

    /// `agentSpace.urlRules.update` — modify one rule by id (from a fresh
    /// `urlRules.list`). Optional `host` / `pathPrefix` / `ask` / `spaceId`
    /// (the latter moves the rule to another Space's set). Position is
    /// preserved when the Space is unchanged. Async: the reply follows the
    /// committed write.
    static func handleUrlRulesUpdate(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let id = obj["id"] as? String else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        MainActor.assumeIsolated {
            let all = storedRules()
            guard let existing = all.first(where: { $0.id == id }) else {
                ExtensionMessaging.shared.sendResponse(failure("unknown_rule"), requestId: requestId)
                return
            }
            let newHost = ((obj["host"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()) ?? existing.host
            guard !newHost.isEmpty else {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
                return
            }
            // Distinguish "pathPrefix absent" (keep) from "pathPrefix: null
            // or empty" (clear) — the draft's normalizer maps empty to nil.
            let newPath: String?
            if obj.keys.contains("pathPrefix") {
                newPath = obj["pathPrefix"] as? String
            } else {
                newPath = existing.pathPrefix
            }
            let newAsk = obj["ask"] as? Bool ?? existing.askBeforeRouting
            let newSpace = obj["spaceId"] as? String ?? existing.spaceId
            if newSpace != existing.spaceId {
                guard isValidRuleTarget(newSpace) else {
                    ExtensionMessaging.shared.sendResponse(failure("unknown_space"), requestId: requestId)
                    return
                }
            }
            let edits = urlRuleUpdateEdits(all: all,
                                           existing: existing,
                                           host: newHost,
                                           pathPrefix: newPath,
                                           ask: newAsk,
                                           spaceId: newSpace)
            // Delay the reply: ok means committed; failures return write_failed, distinct from an unapplied
            // write (R-M3-3-14).
            guard let expectedStoreIdentifier = SpaceManager.shared.storeIdentifier else {
                ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                return
            }
            Task { @MainActor in
                do {
                    try await SpaceManager.shared.applyRuleEdits(upserts: edits.upserts,
                                                                 deletedIds: edits.deletedIds,
                                                                 expectedStoreIdentifier: expectedStoreIdentifier)
                    ExtensionMessaging.shared.sendResponse(ok(), requestId: requestId)
                } catch {
                    AppLogError("[AgentSpaceRouter] urlRules write failed: \(ErrorLogDescription.describe(error))")
                    ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                }
            }
        }
    }

    /// `agentSpace.urlRules.delete` — remove one rule by id. One soft delete,
    /// no bucket rebuild: the store keeps the bucket dense (R-M3-4a-41 /
    /// R-M3-4a-56). Async: the reply follows the committed write.
    static func handleUrlRulesDelete(context: ExtensionMessageContext) {
        let requestId = context.requestId
        guard let obj = json(context.payload),
              let id = obj["id"] as? String else {
            MainActor.assumeIsolated {
                ExtensionMessaging.shared.sendResponse(invalid(), requestId: requestId)
            }
            return
        }
        MainActor.assumeIsolated {
            guard storedRules().contains(where: { $0.id == id }) else {
                ExtensionMessaging.shared.sendResponse(failure("unknown_rule"), requestId: requestId)
                return
            }
            let edits = URLRulesEditor.EditSet(upserts: [], deletedIds: [id])
            // Delay the reply: ok means committed; failures return write_failed, distinct from an unapplied
            // write (R-M3-3-14).
            guard let expectedStoreIdentifier = SpaceManager.shared.storeIdentifier else {
                ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                return
            }
            Task { @MainActor in
                do {
                    try await SpaceManager.shared.applyRuleEdits(upserts: edits.upserts,
                                                                 deletedIds: edits.deletedIds,
                                                                 expectedStoreIdentifier: expectedStoreIdentifier)
                    ExtensionMessaging.shared.sendResponse(ok(), requestId: requestId)
                } catch {
                    AppLogError("[AgentSpaceRouter] urlRules write failed: \(ErrorLogDescription.describe(error))")
                    ExtensionMessaging.shared.sendResponse(failure("write_failed"), requestId: requestId)
                }
            }
        }
    }

    // MARK: - Tab groups / split view

    /// Resolves a task-scoped window operation's target. Origin-guarded like
    /// every other task-scoped control message.
    @MainActor
    private static func taskWindow(taskId: String)
        -> (windowId: Int, state: BrowserState?)? {
        guard let task = AgentSpaceManager.shared.task(forTaskId: taskId),
              task.windowId != 0 else { return nil }
        return (task.windowId,
                BrowserWindowControllersManager.shared.getBrowserState(for: task.windowId))
    }

    /// Resolves a user Space's open window (its slot's registered controller,
    /// visible or not). A caller-supplied `windowId` narrows to that exact
    /// window (nil when it does not show the Space); otherwise the key window
    /// wins when several show the Space. Agent Spaces are refused here: their
    /// windows are ownership-guarded and must be addressed through the taskId
    /// path. Only the Space's own user-facing windows count: a shadow window
    /// carries the active Space's id as its placeholder, and resolving it
    /// here would list it under that Space — or land the user's tab in an
    /// invisible window.
    @MainActor
    private static func spaceWindow(spaceId: String, windowId: Int? = nil)
        -> (windowId: Int, state: BrowserState?)? {
        guard !AgentSpaceManager.shared.isAgentSpace(spaceId) else { return nil }
        let controllers = BrowserWindowControllersManager.shared.getAllWindows()
            .filter { $0.spaceId == spaceId && $0.browserType == .normal }
        if let windowId {
            guard let chosen = controllers.first(where: { $0.windowId == windowId })
            else { return nil }
            return (chosen.windowId, chosen.browserState)
        }
        guard let chosen = controllers.first(where: {
                $0.isPresentedOrLegacy && $0.window?.isKeyWindow == true
            }) ?? controllers.first else { return nil }
        return (chosen.windowId, chosen.browserState)
    }

    /// The reverse of `spaceWindow`: resolves an open window to it plus the
    /// user Space it shows. Nil for unknown ids and for agent-Space windows
    /// (ownership-guarded — taskId path only, same as `spaceWindow`).
    @MainActor
    private static func windowSpace(windowId: Int)
        -> (windowId: Int, state: BrowserState?, spaceId: String)? {
        guard let chosen = BrowserWindowControllersManager.shared.getAllWindows()
            .first(where: { $0.windowId == windowId }),
            chosen.browserType == .normal,
            !AgentSpaceManager.shared.isAgentSpace(chosen.spaceId) else { return nil }
        return (chosen.windowId, chosen.browserState, chosen.spaceId)
    }

    /// Routes a tab-layout message to its target window: `spaceId` addresses
    /// a user Space's open window (app-level, like the rest of the management
    /// surface; an optional `windowId` narrows to one specific window),
    /// `taskId` keeps the origin-guarded agent-window path. The same
    /// operation body runs against either.
    private static func withLayoutWindow(
        _ obj: [String: Any],
        context: ExtensionMessageContext,
        _ body: @MainActor ((windowId: Int, state: BrowserState?)) -> String?
    ) -> String? {
        if let spaceId = obj["spaceId"] as? String {
            if let denied = userSpaceOperationsRefusal() { return denied }
            let windowId = obj["windowId"] as? Int
            // The spaceId path targets a USER Space's window (the taskId path
            // below is the agent's own window) — count it as user-space usage.
            PostHogSDK.shared.capture("agent_user_space_command", properties: [
                "command": context.type,
                "agent_name": AgentDriverBadge.telemetryName(context.agentName),
            ])
            return MainActor.assumeIsolated {
                guard let target = spaceWindow(spaceId: spaceId, windowId: windowId) else {
                    return failure(windowId == nil ? "space_not_open" : "window_not_open")
                }
                guard let state = target.state,
                      state.permitsUserTabOperation(intArray(obj["tabIds"]) ?? []) else {
                    return failure("window_unavailable")
                }
                return body(target)
            }
        }
        guard let taskId = obj["taskId"] as? String else { return invalid() }
        guard callerMayControl(taskId: taskId, context: context) else { return unknownTask() }
        return MainActor.assumeIsolated {
            guard let target = taskWindow(taskId: taskId) else { return unknownTask() }
            return body(target)
        }
    }

    private static func intArray(_ value: Any?) -> [Int]? {
        guard let raw = value as? [Any] else { return nil }
        let ints = raw.compactMap { ($0 as? NSNumber)?.intValue }
        return ints.count == raw.count ? ints : nil
    }

    /// `agentSpace.tabGroups.list` — the target window's groups with their
    /// member tab ids.
    static func handleTabGroupsList(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload) else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state else { return encode(["ok": true, "groups": []]) }
            let groups = state.groups.map { token, info -> [String: Any] in
                [
                    "token": token,
                    "title": info.title,
                    "color": info.color.rawValue,
                    "collapsed": info.isCollapsed,
                    "tabIds": state.normalTabs
                        .filter { $0.groupToken == token }
                        .map(\.guid),
                ]
            }
            return encode(["ok": true, "groups": groups])
        }
    }

    /// `agentSpace.tabGroups.create` — group the given tabs in the target
    /// window. Optional `title` and `color` (Chromium wire strings:
    /// grey/blue/red/yellow/green/pink/purple/cyan/orange).
    static func handleTabGroupsCreate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let tabIds = intArray(obj["tabIds"]), !tabIds.isEmpty else { return invalid() }
        if let color = obj["color"] as? String, GroupColor(rawValue: color) == nil {
            return failure("unknown_color")
        }
        return withLayoutWindow(obj, context: context) { target in
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            let token = bridge.createGroupFromTabs(
                withWindowId: Int64(target.windowId),
                tabIds: tabIds.map { NSNumber(value: Int64($0)) },
                title: obj["title"] as? String,
                color: obj["color"] as? String)
            guard !token.isEmpty else { return failure("create_failed") }
            return encode(["ok": true, "token": token])
        }
    }

    /// `agentSpace.tabGroups.update` — title / color / collapsed, each
    /// optional and independent.
    static func handleTabGroupsUpdate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let token = obj["token"] as? String else { return invalid() }
        if let color = obj["color"] as? String, GroupColor(rawValue: color) == nil {
            return failure("unknown_color")
        }
        return withLayoutWindow(obj, context: context) { target in
            guard target.state?.groups[token] != nil else { return failure("unknown_group") }
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            let windowId = Int64(target.windowId)
            if let title = obj["title"] as? String {
                bridge.updateTabGroupTitle(withWindowId: windowId, tokenHex: token, title: title)
            }
            if let color = obj["color"] as? String {
                bridge.updateTabGroupColor(withWindowId: windowId, tokenHex: token, color: color)
            }
            if let collapsed = obj["collapsed"] as? Bool {
                bridge.updateTabGroupCollapsed(withWindowId: windowId, tokenHex: token,
                                               isCollapsed: collapsed)
            }
            return ok()
        }
    }

    /// `agentSpace.tabGroups.addTabs` — add tabs to an existing group.
    static func handleTabGroupsAddTabs(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let token = obj["token"] as? String,
              let tabIds = intArray(obj["tabIds"]), !tabIds.isEmpty else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard target.state?.groups[token] != nil else { return failure("unknown_group") }
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            bridge.addTabsToGroup(withWindowId: Int64(target.windowId),
                                  tabIds: tabIds.map { NSNumber(value: Int64($0)) },
                                  tokenHex: token)
            return ok()
        }
    }

    /// `agentSpace.tabGroups.removeTabs` — remove tabs from whichever group
    /// they belong to (a group whose last member leaves closes itself).
    static func handleTabGroupsRemoveTabs(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let tabIds = intArray(obj["tabIds"]), !tabIds.isEmpty else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            bridge.removeTabsFromGroup(withWindowId: Int64(target.windowId),
                                       tabIds: tabIds.map { NSNumber(value: Int64($0)) })
            return ok()
        }
    }

    /// `agentSpace.tabGroups.ungroup` — dissolve a group, keeping its tabs.
    static func handleTabGroupsUngroup(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let token = obj["token"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state, state.groups[token] != nil else {
                return failure("unknown_group")
            }
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            let members = state.normalTabs.filter { $0.groupToken == token }.map(\.guid)
            guard !members.isEmpty else { return ok() }
            bridge.removeTabsFromGroup(withWindowId: Int64(target.windowId),
                                       tabIds: members.map { NSNumber(value: Int64($0)) })
            return ok()
        }
    }

    /// `agentSpace.tabGroups.close` — close a group AND all of its tabs.
    static func handleTabGroupsClose(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let token = obj["token"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard target.state?.groups[token] != nil else { return failure("unknown_group") }
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            bridge.closeGroup(withWindowId: Int64(target.windowId), tokenHex: token)
            return ok()
        }
    }

    /// `agentSpace.splitView.list` — the target window's splits. Each entry
    /// carries `tabIds` (the panes in slot order, two to four) and
    /// `fractions` (each pane's share, same order); `primaryTabId`,
    /// `secondaryTabId` and `ratio` keep the pair-era JSON shape as the first
    /// two panes and the first pane's share.
    static func handleSplitViewList(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload) else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            let splits = (target.state?.splits ?? []).map { split -> [String: Any] in
                [
                    "splitId": split.id,
                    "tabIds": split.tabIds,
                    "paneCount": split.paneCount,
                    "primaryTabId": split.tabIds[0],
                    "secondaryTabId": split.tabIds[1],
                    "layout": split.layout.rawValue,
                    "fractions": split.fractions,
                    "ratio": split.fractions[0],
                ]
            }
            return encode(["ok": true, "splits": splits])
        }
    }

    /// `agentSpace.splitView.create` — split two to four of the target
    /// window's tabs. `tabIds` lists them in pane order (left to right, or
    /// top to bottom); the pair-era `primaryTabId` / `secondaryTabId` are
    /// still accepted. `layout`: "vertical" (side-by-side, default) or
    /// "horizontal" (stacked). Routes through BrowserState, whose split
    /// creation pivots on the active tab (renderer-visibility nuance).
    static func handleSplitViewCreate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload) else { return invalid() }
        let tabIds: [Int]
        if let listed = obj["tabIds"] as? [NSNumber] {
            tabIds = listed.map(\.intValue)
        } else if let primary = (obj["primaryTabId"] as? NSNumber)?.intValue,
                  let secondary = (obj["secondaryTabId"] as? NSNumber)?.intValue {
            tabIds = [primary, secondary]
        } else {
            return invalid()
        }
        guard tabIds.count >= 2, tabIds.count <= SplitGroup.maxPaneCount,
              Set(tabIds).count == tabIds.count else { return invalid() }
        let layoutRaw = obj["layout"] as? String ?? SplitLayout.vertical.rawValue
        guard let layout = SplitLayout(rawValue: layoutRaw) else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state else { return failure("window_unavailable") }
            guard let splitId = state.createSplit(tabIds: tabIds, layout: layout) else {
                return failure("create_failed")
            }
            return encode(["ok": true, "splitId": splitId])
        }
    }

    /// `agentSpace.splitView.update` — pane shares and/or layout.
    /// `fractions` (one share per pane, in pane order) sizes any split;
    /// `ratio` (0–1, the first pane's share) is the pair form and is refused
    /// for a wider split. `fractions` wins when both are given.
    static func handleSplitViewUpdate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let splitId = obj["splitId"] as? String else { return invalid() }
        let layout: SplitLayout?
        if let layoutRaw = obj["layout"] as? String {
            guard let parsed = SplitLayout(rawValue: layoutRaw) else { return invalid() }
            layout = parsed
        } else {
            layout = nil
        }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state,
                  let group = state.splitGroup(forId: splitId) else { return failure("unknown_split") }
            if let fractions = obj["fractions"] as? [NSNumber] {
                guard fractions.count == group.paneCount else {
                    return failure("fraction_count_mismatch")
                }
                state.updateSplitFractions(splitId, fractions: fractions.map(\.doubleValue))
            } else if let ratio = (obj["ratio"] as? NSNumber)?.doubleValue {
                guard group.isPair else { return failure("ratio_requires_pair") }
                state.updateSplitRatio(splitId, ratio: ratio)
            }
            if let layout {
                state.updateSplitLayout(splitId, layout: layout)
            }
            return ok()
        }
    }

    /// `agentSpace.splitView.swap` — reverse the pane order (a pair swaps).
    static func handleSplitViewSwap(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let splitId = obj["splitId"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state,
                  state.splitGroup(forId: splitId) != nil else { return failure("unknown_split") }
            state.reverseTabsInSplit(splitId)
            return ok()
        }
    }

    /// `agentSpace.splitView.remove` — disband the split; its tabs stay open.
    static func handleSplitViewRemove(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let splitId = obj["splitId"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let state = target.state,
                  state.splitGroup(forId: splitId) != nil else { return failure("unknown_split") }
            state.removeSplit(splitId)
            return ok()
        }
    }

    // MARK: - Pinned tabs

    /// Resolves an optional profile reference (id or display name) to a
    /// profileId; nil/empty falls back to the active Space's profile, then
    /// the first user profile.
    @MainActor
    private static func resolveProfileId(_ requested: String?) -> String? {
        ProfileManager.shared.refresh()
        let profiles = ProfileManager.shared.profiles
        if let requested, !requested.isEmpty {
            return profiles.first(where: {
                $0.profileId == requested || $0.displayName == requested
            })?.profileId
        }
        let manager = SpaceManager.shared
        if let active = manager.activeSpaceId,
           !SpaceManager.isIncognitoSpaceId(active),
           let activeSpace = manager.spaces.first(where: { $0.spaceId == active }) {
            return activeSpace.profileId
        }
        return ProfileManager.shared.userAssignableProfiles.first?.profileId
            ?? LocalStore.defaultProfileId
    }

    private static func resolvePinnedTabSpaceId(_ requested: String?, profileId: String) -> String {
        let manager = SpaceManager.shared
        if let requested,
           manager.spaces.contains(where: { $0.spaceId == requested && $0.profileId == profileId }) {
            return requested
        }
        if let activeSpaceId = manager.activeSpaceId,
           manager.spaces.contains(where: { $0.spaceId == activeSpaceId && $0.profileId == profileId }) {
            return activeSpaceId
        }
        return manager.spaces.first(where: { $0.profileId == profileId })?.spaceId
            ?? SpaceManager.shared.currentDefaultSpaceId
    }

    /// `agentSpace.pinnedTabs.list` — pinned-tab records visible in the
    /// requested profile and Space under the user's configured scope.
    static func handlePinnedTabsList(context: ExtensionMessageContext) -> String? {
        let object = json(context.payload)
        let requested = object?["profileId"] as? String
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let profileId = resolveProfileId(requested) else {
                return failure("unknown_profile")
            }
            let spaceId = resolvePinnedTabSpaceId(object?["spaceId"] as? String, profileId: profileId)
            let place = PinPlace(profileId: profileId, spaceId: spaceId)
            let pinned = store.pinStore.pins(at: place).rows.map { record -> [String: Any] in
                [
                    "guid": record.id,
                    "url": record.url,
                    "title": record.title,
                    "index": record.index,
                    "profileId": profileId,
                    "spaceId": spaceId,
                ]
            }
            return encode(["ok": true, "pinnedTabs": pinned])
        }
    }

    /// `agentSpace.pinnedTabs.add` — create a pinned-tab record from a URL.
    /// It appears in every window covered by the configured pinned-tab scope.
    /// Optional `index` positions it.
    static func handlePinnedTabsAdd(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let url = obj["url"] as? String,
              URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
        else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let profileId = resolveProfileId(obj["profileId"] as? String) else {
                return failure("unknown_profile")
            }
            let spaceId = resolvePinnedTabSpaceId(obj["spaceId"] as? String, profileId: profileId)
            // The store answers the new Pin's ID at once (open point 19, decision C).
            let ticket = store.pinStore.submit(.create(
                PinUnitContent([PinContent(url: url, title: (obj["title"] as? String) ?? "")]),
                at: PinPlace(profileId: profileId, spaceId: spaceId),
                position: .index((obj["index"] as? NSNumber)?.intValue)))
            guard let guid = ticket.ids.first else { return failure("invalid_url") }
            return encode(["ok": true, "guid": guid, "profileId": profileId, "spaceId": spaceId])
        }
    }

    /// `agentSpace.pinnedTabs.update` — change a pinned record's URL and/or
    /// title.
    static func handlePinnedTabsUpdate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        if let url = obj["url"] as? String,
           URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) == nil {
            return invalid()
        }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard store.pinStore.record(id: guid) != nil else {
                return failure("unknown_pinned_tab")
            }
            let url = (obj["url"] as? String).flatMap {
                URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            // The exact row of the active scope (no place).
            store.pinStore.submit(.edit(id: guid, at: nil,
                                        PinEdit(url: url?.absoluteString, title: obj["title"] as? String)))
            return ok()
        }
    }

    /// `agentSpace.pinnedTabs.remove` — delete a pinned record.
    static func handlePinnedTabsRemove(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard store.pinStore.record(id: guid) != nil else {
                return failure("unknown_pinned_tab")
            }
            // One row, as the agent API always removed it: the exact row of the
            // active scope; the rest of a split stays.
            store.pinStore.submit(.deletePanes(ids: [guid], at: nil))
            return ok()
        }
    }

    // MARK: - Bookmarks

    /// Resolves the (profileId, spaceId) pair bookmark rows are keyed by.
    /// `spaceId` defaults to the default Space; the profile is the Space's
    /// bound profile.
    @MainActor
    private static func bookmarkScope(_ requestedSpaceId: String?)
        -> (profileId: String, spaceId: String)? {
        let spaceId = (requestedSpaceId?.isEmpty == false)
            ? requestedSpaceId! : SpaceManager.shared.currentDefaultSpaceId
        guard let space = SpaceManager.shared.spaces.first(where: { $0.spaceId == spaceId })
        else { return nil }
        return (space.profileId, spaceId)
    }

    /// `agentSpace.bookmarks.list` — the Space's bookmark tree (bookmarks are
    /// per-Space). Folders carry `children`; leaves carry `url`. Read through
    /// the bookmark facade; `index` is the row's place among its siblings.
    static func handleBookmarksList(context: ExtensionMessageContext) -> String? {
        let requestedSpace = json(context.payload)?["spaceId"] as? String
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let scope = bookmarkScope(requestedSpace) else {
                return failure("unknown_space")
            }
            let tree = store.bookmarkStore.tree(of: BookmarkOwner(profileId: scope.profileId, spaceId: scope.spaceId))
            let childrenByParent = Dictionary(grouping: tree.rows, by: \.parentId)
            func nodes(under parentId: String?, depth: Int) -> [[String: Any]] {
                (childrenByParent[parentId] ?? []).enumerated().map { index, record in
                    var out: [String: Any] = [
                        "guid": record.id,
                        "title": record.title,
                        "index": index,
                    ]
                    if record.isFolder {
                        out["isFolder"] = true
                        // Bookmark trees are shallow in practice; the depth cap
                        // only guards against a pathological/corrupt cycle.
                        out["children"] = depth < 20 ? nodes(under: record.id, depth: depth + 1) : []
                    } else {
                        out["isFolder"] = false
                        out["url"] = record.url
                        if let secondary = record.secondaryUrl {
                            out["secondaryUrl"] = secondary
                        }
                    }
                    return out
                }
            }
            return encode(["ok": true, "spaceId": scope.spaceId,
                           "profileId": scope.profileId, "bookmarks": nodes(under: nil, depth: 0)])
        }
    }

    /// The folder an agent names as a parent, or the root for none; nil when
    /// the ID is not a folder.
    @MainActor
    private static func bookmarkParent(_ parentGuid: String?, in store: LocalStore) -> BookmarkParent? {
        guard let parentGuid else { return .root }
        guard let parent = store.bookmarkStore.record(id: parentGuid), parent.isFolder else { return nil }
        return .folder(parentGuid)
    }

    /// `agentSpace.bookmarks.add` — create a bookmark. `parentGuid` nil means
    /// the Space's root; `index` positions it among siblings (appended when
    /// omitted). The write is asynchronous; the returned guid is the one the
    /// bookmark store answered for the creation, and it is final.
    static func handleBookmarksAdd(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let url = obj["url"] as? String, !url.isEmpty else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let scope = bookmarkScope(obj["spaceId"] as? String) else {
                return failure("unknown_space")
            }
            guard store.normalizedURL(from: url) != nil else { return failure("invalid_url") }
            guard let parent = bookmarkParent(obj["parentGuid"] as? String, in: store) else {
                return failure("unknown_folder")
            }
            let destination = BookmarkDestination(owner: BookmarkOwner(profileId: scope.profileId, spaceId: scope.spaceId),
                                                  parent: parent)
            let ticket = store.bookmarkStore.submit(.createBookmark(
                BookmarkContent(url: url, title: obj["title"] as? String),
                at: destination, index: (obj["index"] as? NSNumber)?.intValue))
            guard let guid = ticket.ids.first else { return failure("no_account") }
            return encode(["ok": true, "guid": guid])
        }
    }

    /// `agentSpace.bookmarks.addFolder` — create a bookmark folder.
    static func handleBookmarksAddFolder(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let title = (obj["title"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let scope = bookmarkScope(obj["spaceId"] as? String) else {
                return failure("unknown_space")
            }
            guard let parent = bookmarkParent(obj["parentGuid"] as? String, in: store) else {
                return failure("unknown_folder")
            }
            let destination = BookmarkDestination(owner: BookmarkOwner(profileId: scope.profileId, spaceId: scope.spaceId),
                                                  parent: parent)
            let ticket = store.bookmarkStore.submit(.createFolder(
                title: title, at: destination, index: (obj["index"] as? NSNumber)?.intValue))
            guard let guid = ticket.ids.first else { return failure("no_account") }
            return encode(["ok": true, "guid": guid])
        }
    }

    /// The bookmark or folder an agent names, unless it is a tree's root.
    @MainActor
    private static func agentBookmark(_ guid: String, in store: LocalStore,
                                      allowsRoot: Bool = false) -> BookmarkRecord? {
        guard let record = store.bookmarkStore.record(id: guid),
              allowsRoot || !record.isRoot,
              !record.owner.profileId.isEmpty else { return nil }
        return record
    }

    /// `agentSpace.bookmarks.update` — retitle any node; change a bookmark's
    /// URL (folders have none).
    static func handleBookmarksUpdate(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let record = agentBookmark(guid, in: store, allowsRoot: true) else {
                return failure("unknown_bookmark")
            }
            let url = obj["url"] as? String
            if url != nil {
                guard !record.isFolder else { return failure("not_a_bookmark") }
                guard store.normalizedURL(from: url) != nil else { return failure("invalid_url") }
            }
            store.bookmarkStore.submit(.edit(id: guid, owner: record.owner,
                                             BookmarkEdit(title: obj["title"] as? String, url: url)))
            return encode(["ok": true, "spaceId": record.owner.spaceId])
        }
    }

    /// `agentSpace.bookmarks.move` — reparent and/or reorder. `parentGuid`
    /// nil targets the Space's root; `index` omitted appends.
    static func handleBookmarksMove(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let record = agentBookmark(guid, in: store) else {
                return failure("unknown_bookmark")
            }
            let parentGuid = obj["parentGuid"] as? String
            guard parentGuid != guid, let parent = bookmarkParent(parentGuid, in: store) else {
                return failure("unknown_folder")
            }
            store.bookmarkStore.submit(.move(id: guid, owner: record.owner, to: parent,
                                             index: (obj["index"] as? NSNumber)?.intValue))
            return encode(["ok": true, "spaceId": record.owner.spaceId])
        }
    }

    /// `agentSpace.bookmarks.remove` — delete a bookmark, or a folder with
    /// everything in it.
    static func handleBookmarksRemove(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return MainActor.assumeIsolated {
            guard let store = AccountController.shared.localDataAccount?.localStorage else {
                return failure("no_account")
            }
            guard let record = agentBookmark(guid, in: store) else {
                return failure("unknown_bookmark")
            }
            store.bookmarkStore.submit(.delete(ids: [guid], owner: record.owner))
            return encode(["ok": true, "spaceId": record.owner.spaceId])
        }
    }

    // MARK: - Downloads

    /// Serializes one Chromium download item into the agent-facing shape.
    /// `state` is normalized to a wire string; times are ms-since-epoch (start
    /// is always set once known, `endTime` is 0 until the item finishes).
    @MainActor
    private static func downloadDict(_ item: DownloadItemWrapper) -> [String: Any] {
        let state: String
        switch item.state {
        case 0: state = "in_progress"
        case 1: state = "complete"
        case 2: state = "cancelled"
        case 3: state = "interrupted"
        default: state = "unknown"
        }
        return [
            "guid": item.guid,
            "url": item.url,
            "filename": item.fileNameToReportUser,
            "mimeType": item.mimeType,
            "state": state,
            "paused": item.isPaused,
            "done": item.isDone,
            "canResume": item.canResume,
            "totalBytes": item.totalBytes,
            "receivedBytes": item.receivedBytes,
            "percentComplete": item.percentComplete,
            "currentSpeed": item.currentSpeed,
            "startTime": item.startTime,
            "endTime": item.endTime,
            "targetPath": item.targetFilePath,
            "currentPath": item.currentPath,
            "dangerous": item.isDangerous,
            "insecure": item.isInsecure,
        ]
    }

    /// Shared body for the download control actions (pause/resume/cancel/
    /// remove): routes to the target window like every layout op, resolves the
    /// bridge, and runs `perform`. The control is asynchronous inside Chromium,
    /// so the reply only echoes the guid — poll `downloads.get` for new state.
    private static func downloadAction(
        context: ExtensionMessageContext,
        _ perform: @MainActor (any PhiChromiumBridgeProtocol, String, Int64) -> Void
    ) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            perform(bridge, guid, Int64(target.windowId))
            return encode(["ok": true, "guid": guid])
        }
    }

    /// `agentSpace.downloads.list` — the target window's profile downloads
    /// (downloads are per-profile, shared by every Space of that profile),
    /// newest first.
    static func handleDownloadsList(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload) else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            let items = bridge.getAllDownloadItems(withWindowId: Int64(target.windowId))
                .sorted { $0.startTime > $1.startTime }
                .map { downloadDict($0) }
            return encode(["ok": true, "downloads": items])
        }
    }

    /// `agentSpace.downloads.get` — a single download by `guid`.
    static func handleDownloadsGet(context: ExtensionMessageContext) -> String? {
        guard let obj = json(context.payload),
              let guid = obj["guid"] as? String else { return invalid() }
        return withLayoutWindow(obj, context: context) { target in
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
                return failure("bridge_unavailable")
            }
            guard let item = bridge.getDownloadItem(withGuid: guid,
                                                    windowId: Int64(target.windowId)) else {
                return failure("unknown_download")
            }
            return encode(["ok": true, "download": downloadDict(item)])
        }
    }

    /// `agentSpace.downloads.pause` — pause an in-progress download.
    static func handleDownloadsPause(context: ExtensionMessageContext) -> String? {
        downloadAction(context: context) { bridge, guid, windowId in
            bridge.pauseDownload(withGuid: guid, windowId: windowId)
        }
    }

    /// `agentSpace.downloads.resume` — resume a paused/interrupted download.
    static func handleDownloadsResume(context: ExtensionMessageContext) -> String? {
        downloadAction(context: context) { bridge, guid, windowId in
            bridge.resumeDownload(withGuid: guid, windowId: windowId)
        }
    }

    /// `agentSpace.downloads.cancel` — cancel an in-progress download.
    static func handleDownloadsCancel(context: ExtensionMessageContext) -> String? {
        downloadAction(context: context) { bridge, guid, windowId in
            bridge.cancelDownload(withGuid: guid, windowId: windowId)
        }
    }

    /// `agentSpace.downloads.remove` — drop a download from the list. Does not
    /// delete the file on disk.
    static func handleDownloadsRemove(context: ExtensionMessageContext) -> String? {
        downloadAction(context: context) { bridge, guid, windowId in
            bridge.removeDownload(withGuid: guid, windowId: windowId)
        }
    }
}
