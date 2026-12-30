// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import PostHog

struct ExtensionMessageContext {
    let type: String
    let payload: String
    let requestId: String
    /// The sender's extension id, or a synthetic id for non-extension origins
    /// ("cdp" for the PhiAgentSpace DevTools tunnel, "debug-extension" for the
    /// debug panel). Empty when the bridge didn't attribute a sender.
    let senderId: String
    /// The authenticated identity of the connecting code agent (signing id or
    /// process name), for a direct `/phi-agent` connection. Empty for the
    /// Chromium tunnel and extension senders. Used to badge the Space with who
    /// is driving it (see `agentSpace.create`).
    let agentName: String
    /// Opaque app-issued identity for one logical external-agent session.
    /// Shared by that agent's reconnecting/sandboxed helpers, distinct from
    /// every other approved agent session. Nil for extensions and the legacy
    /// Chromium message tunnel, which therefore cannot own CDP tasks.
    let driverPrincipalId: String?
    /// The `/phi-agent` channel a direct request arrived on
    /// (`AgentDirectConnection.id`), for state that belongs to that channel
    /// and ends with it (page actions). Nil for every other sender.
    let directChannelId: String?
    /// True when that channel belongs to a verified first-party companion app
    /// (`AgentPeerIdentity.firstPartyCompanion`). Only its allowlisted types
    /// get this far, and those are exempt from the Agent permissions switch.
    let isCompanion: Bool

    init(type: String, payload: String, requestId: String,
         senderId: String, agentName: String = "", driverPrincipalId: String? = nil,
         directChannelId: String? = nil, isCompanion: Bool = false) {
        self.type = type
        self.payload = payload
        self.requestId = requestId
        self.senderId = senderId
        self.agentName = agentName
        self.driverPrincipalId = driverPrincipalId
        self.directChannelId = directChannelId
        self.isCompanion = isCompanion
    }
}

typealias ExtensionMessageHandler = (ExtensionMessageContext) -> String?

final class ExtensionMessageRouter {
    static let shared = ExtensionMessageRouter()

    private var handlers: [String: ExtensionMessageHandler] = [:]
    private var configured = false

    /// Registers a management type that operates the USER's browsing data
    /// (Spaces, profiles, URL rules, pinned tabs, bookmarks). The Developer
    /// settings "Agent permissions" toggle gates them as one unit. Tab-layout
    /// types register plainly: only their spaceId path is user-space, gated
    /// inside `AgentSpaceRouter.withLayoutWindow` so the agent-window path
    /// keeps working with the toggle off. A first-party companion app is not
    /// agent tooling, so the toggle does not gate it (`isCompanion`).
    private func registerUserSpaceManaged(type: String,
                                          handler: @escaping ExtensionMessageHandler) {
        register(type: type) { context in
            if let denied = AgentSpaceRouter.userSpaceOperationsRefusal(
                    exemptingCompanion: context.isCompanion) {
                return denied
            }
            if !Self.untrackedUserSpaceCommands.contains(context.type) {
                PostHogSDK.shared.capture("agent_user_space_command", properties: [
                    "command": context.type,
                    "agent_name": AgentDriverBadge.telemetryName(context.agentName),
                ])
            }
            return handler(context)
        }
    }

    /// Managed types that read state or probe liveness rather than change
    /// anything. They are not counted as `agent_user_space_command`: the
    /// metric is meant to say "an agent touched the user's browsing data",
    /// and these ride machine loops — the browser-use-sonic CDP connection
    /// heartbeats with `agentSpace.spaces.list` every 30s for as long as the
    /// browser is up, and the shadow-window keep-alive pings every 45s — so
    /// they were 98.7% of a 2.2M-event week with no user action behind them.
    /// `credentials.get` / `credentials.getTotp` stay tracked: reading a
    /// secret is consequential even though it mutates nothing.
    static let untrackedUserSpaceCommands: Set<String> = [
        "agentSpace.bookmarks.list",
        "agentSpace.pinnedTabs.list",
        "agentSpace.shadow.list",
        "agentSpace.shadow.ping",
        "agentSpace.spaces.list",
        "agentSpace.spaces.listTabs",
        "agentSpace.urlRules.list",
        "credentials.status",
    ]

    func register(type: String, handler: @escaping ExtensionMessageHandler) {
        handlers[type] = handler
    }

    func handle(type: String, payload: String, requestId: String, senderId: String = "",
                agentName: String = "", driverPrincipalId: String? = nil,
                directChannelId: String? = nil, isCompanion: Bool = false) -> String? {
        configureIfNeeded()
        let context = ExtensionMessageContext(
            type: type, payload: payload, requestId: requestId, senderId: senderId,
            agentName: agentName, driverPrincipalId: driverPrincipalId,
            directChannelId: directChannelId, isCompanion: isCompanion)
        if let handler = handlers[type] {
            return handler(context)
        }
        return CommonMessageRouter.shared.handle(context)
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true

        // The bridge refuses any single message over 1 MiB, and some replies
        // are legitimately bigger (a reader article with its pictures
        // inlined). A sender splits such a payload into `bridge.chunk`
        // messages; the last one is answered with whatever the original
        // type's handler returns, so the sender sees one round trip.
        register(type: "bridge.chunk") { [weak self] context in
            self?.handleChunk(context) ?? #"{"error":"invalid"}"#
        }

        register(type: "notification") { context in
            NotificationCardManager.shared.handleRequest(context: context)
            return nil
        }

        register(type: "notification.show") { context in
            NotificationCardManager.shared.handleAgentRequest(context: context)
        }

        register(type: "notification.working") { context in
            NotificationCardManager.shared.handleAgentWorkingRequest(context: context)
        }

        register(type: "notification.revoke") { context in
            NotificationCardManager.shared.handleAgentRevokeRequest(context: context)
        }

        // Page actions (PageActionRegistry): menu rows a direct channel asks
        // Phi to show while it is open; invocations go back to that channel.
        register(type: "pageActions.register") { context in
            PageActionRegistry.shared.handleRegister(context)
        }

        register(type: "imagePreview") { context in
            ImagePreviewMessageHandler.handle(context)
            return nil  // The handler replies after presentation or validation failure.
        }

        register(type: "showDialog") { context in
            ExtensionDialogManager.shared.handleRequest(context: context)
            return nil
        }

        #if ATHENA_CANARY_TRIAL
        register(type: "sidecar.focusSelection") { context in
            MainActor.assumeIsolated { EmbeddedChatViewController.focusSelection(context) }
            return "{}"
        }
        register(type: "sidecar.openAthena") { context in
            MainActor.assumeIsolated { AppController.shared.openTrialAthena(for: context) }
        }
        register(type: "sidecar.chatAttention") { context in
            MainActor.assumeIsolated { ChatAttentionStore.shared.handle(context) }
        }
        #endif

        register(type: "sidecar.nativeMenu") { context in
            MainActor.assumeIsolated { SidebarNativeMenu.handle(context) }
        }

        register(type: SiteMemoryMessageRouter.queryType) { context in
            SiteMemoryMessageRouter.handle(context)
            return nil
        }

        register(type: "getServiceExports") { context in
            Task {
                do {
                    let exports = try await SentinelIPCClient.shared.getComponentExports()
                    await ExtensionMessaging.shared.sendResponse(exports.exportsJSON, requestId: context.requestId)
                } catch {
                    await ExtensionMessaging.shared.sendError(error.localizedDescription, requestId: context.requestId)
                }
            }
            return nil
        }

        for type in ServiceBrokerExtensionProtocol.messageTypes {
            register(type: type) { context in
                Task {
                    let reply = await ServiceBrokerExtensionProtocol.shared.handle(context)
                    await ExtensionMessaging.shared.sendResponse(reply, requestId: context.requestId)
                }
                return nil
            }
        }

        // Site Preview replies are correlated by requestId; ack at once.
        register(type: SitePreviewStore.describeResultType) { context in
            guard context.senderId == ReaderExtensionBridge.extensionId else { return "{}" }
            MainActor.assumeIsolated {
                SitePreviewStore.shared.handleDescribeResult(payload: context.payload)
            }
            return "{}"
        }
        register(type: SitePreviewStore.queryResultType) { context in
            guard context.senderId == ReaderExtensionBridge.extensionId else { return "{}" }
            MainActor.assumeIsolated {
                SitePreviewStore.shared.handleQueryResult(payload: context.payload)
            }
            return "{}"
        }

        // Both reader types ack synchronously — the extension's reports are
        // fire-and-forget, and a nil return would leave its sendMessageToApp
        // promise pending until the bridge's 30s timeout rejects it.
        register(type: "reader.offerable") { context in
            ReaderExtensionBridge.handleOfferable(context)
            return "{}"
        }
        register(type: "reader.state") { context in
            ReaderExtensionBridge.handleState(context)
            return "{}"
        }
        register(type: "reader.getStyle") { context in
            return ReaderExtensionBridge.handleGetStyle(context)
        }
        register(type: "reader.setStyle") { context in
            ReaderExtensionBridge.handleSetStyle(context)
            return "{}"
        }
        register(type: "reader.extractResult") { context in
            ReaderExtensionBridge.handleExtractResult(context)
            return "{}"
        }

        register(type: "sidecar.getCustomIcon") { context in
            guard context.senderId == SidecarAIOutputStateStore.extensionId,
                  context.payload.utf8.count <= 1024,
                  let request = try? JSONDecoder().decode([String: String].self, from: Data(context.payload.utf8)),
                  let icon = request["icon"], icon.utf8.count <= 128 else { return "{}" }
            return MainActor.assumeIsolated {
                if icon.hasPrefix(OmniboxCommand.sidecarIconPrefix) {
                    let commandID = String(icon.dropFirst(OmniboxCommand.sidecarIconPrefix.count))
                    return OmniboxCommandItem.iconName(ofCommand: commandID)
                        .flatMap(OmniboxCommandItem.sidecarIconReply(iconName:)) ?? "{}"
                }
                guard let url = IconPickerSelection.fromStorageValue(icon)?.pngDataURL() else { return "{}" }
                return #"{"dataUrl":"\#(url)"}"#
            }
        }

        // The new tab page's search box got Cmd-Z with nothing of its own to undo.
        register(type: "sidecar.performUndo") { context in
            guard context.senderId == SidecarAIOutputStateStore.extensionId,
                  let request = try? JSONDecoder().decode([String: Bool].self, from: Data(context.payload.utf8)),
                  let redo = request["redo"] else { return "{}" }
            MainActor.assumeIsolated {
                _ = SpaceUndoCenter.shared.performInKeyWindow(redo: redo, newTabPageDeferred: true)
            }
            return "{}"
        }

        register(type: "sidecar.chat.profiles") { context in
            MainActor.assumeIsolated {
                guard context.senderId == SidecarAIOutputStateStore.extensionId,
                      ApplicationState.shared.isAuthenticated,
                      PhiPreferences.AISettings.phiAIEnabled.loadValue(),
                      ChromiumLauncher.sharedInstance().bridge != nil else {
                    return "{\"error\":\"unavailable\"}"
                }
                let manager = ProfileManager.shared
                guard manager.refresh() else { return "{\"error\":\"unavailable\"}" }
                let profiles = manager.userAssignableProfiles.map {
                    ["profileId": $0.profileId, "displayName": $0.displayName]
                }
                guard !profiles.isEmpty,
                      let data = try? JSONSerialization.data(withJSONObject: ["profiles": profiles]),
                      let reply = String(data: data, encoding: .utf8) else {
                    return "{\"error\":\"unavailable\"}"
                }
                return reply
            }
        }

        for type in TravelBackMessageHandler.messageTypes {
            register(type: type) { context in
                Task { @MainActor in
                    let reply = await TravelBackMessageHandler.handle(context)
                    ExtensionMessaging.shared.sendResponse(reply, requestId: context.requestId)
                }
                return nil
            }
        }

        register(type: "sidecar.aiOutputState") { context in
            MainActor.assumeIsolated {
                SidecarAIOutputStateStore.shared.handle(context)
            }
            return "{}"
        }

        // Save for Later's site-action auto-save (SaveForLaterService): the
        // extension pulls the armed state on boot and reports trigger
        // activations; the service re-checks arming on every trigger.
        register(type: "saveForLater.getArmed") { context in
            return SaveForLaterService.handleGetArmed(context)
        }
        register(type: "saveForLater.trigger") { context in
            SaveForLaterService.handleTrigger(context)
            return "{}"
        }
        // The Save for Later library page's folder access; replies are async
        // (file IO) via ExtensionMessaging.
        // An older Mirage still asks the app to do the highlight; answer
        // with a visible message rather than dropping it (see
        // handleLegacyHighlight).
        register(type: "saveForLater.highlight") { context in
            SaveForLaterService.handleLegacyHighlight(context)
            return "{}"
        }
        register(type: "saveForLater.delete") { context in
            SaveForLaterService.handleLibraryDelete(context)
            return nil
        }
        register(type: "saveForLater.reveal") { context in
            SaveForLaterService.handleLibraryReveal(context)
            return "{}"
        }
        // The capture RPC's report leg and the file broker's chunked write
        // path (Mirage streams MHTML archives through it).
        register(type: "saveForLater.fs.writeBegin") { context in
            SaveForLaterService.handleFSWriteBegin(context)
            return nil
        }
        register(type: "saveForLater.fs.writeChunk") { context in
            SaveForLaterService.handleFSWriteChunk(context)
            return nil
        }
        register(type: "saveForLater.fs.writeEnd") { context in
            SaveForLaterService.handleFSWriteEnd(context)
            return nil
        }
        register(type: "saveForLater.fs.list") { context in
            SaveForLaterService.handleFSList(context)
            return nil
        }
        register(type: "saveForLater.fs.read") { context in
            SaveForLaterService.handleFSRead(context)
            return nil
        }
        register(type: "saveForLater.fs.writeText") { context in
            SaveForLaterService.handleFSWriteText(context)
            return nil
        }
        register(type: "saveForLater.fs.rename") { context in
            SaveForLaterService.handleFSRename(context)
            return nil
        }
        // Mirage runs the save itself and reports back; the app keeps the
        // toast (window chrome) and the authenticated video-gist call.
        register(type: "saveForLater.saveResult") { context in
            return SaveForLaterService.handleSaveResult(context)
        }
        register(type: "saveForLater.toast") { context in
            SaveForLaterService.handleToast(context)
            return "{}"
        }
        register(type: "saveForLater.videoGist") { context in
            SaveForLaterService.handleVideoGist(context)
            return nil
        }
        register(type: "saveForLater.videoArticles") { context in
            return SaveForLaterService.handleVideoArticles(context)
        }

        register(type: "agentSpace.create") { context in
            AgentSpaceRouter.handleCreate(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        register(type: "agentSpace.list") { context in
            return AgentSpaceRouter.handleList(context: context)
        }
        register(type: "agentSpace.listProfiles") { context in
            return AgentSpaceRouter.handleListProfiles(context: context)
        }
        register(type: "agentSpace.setState") { context in
            return AgentSpaceRouter.handleSetState(context: context)
        }
        register(type: "agentSpace.cursor") { context in
            return AgentSpaceRouter.handleCursor(context: context)
        }
        register(type: "agentSpace.effect") { context in
            return AgentSpaceRouter.handleEffect(context: context)
        }
        register(type: "agentSpace.log") { context in
            return AgentSpaceRouter.handleLog(context: context)
        }
        register(type: "agentSpace.readUserMessages") { context in
            return AgentSpaceRouter.handleReadUserMessages(context: context)
        }
        register(type: "agentSpace.markError") { context in
            return AgentSpaceRouter.handleMarkError(context: context)
        }
        register(type: "agentSpace.complete") { context in
            return AgentSpaceRouter.handleComplete(context: context)
        }
        register(type: "agentSpace.getOwnership") { context in
            return AgentSpaceRouter.handleGetOwnership(context: context)
        }
        register(type: "agentSpace.panelSize") { context in
            return AgentSpaceRouter.handlePanelSize(context: context)
        }
        register(type: "agentSpace.ping") { context in
            return AgentSpaceRouter.handlePing(context: context)
        }
        register(type: "agentSpace.app.info") { context in
            return AgentSpaceRouter.handleAppInfo(context: context)
        }
        register(type: "agentSpace.handoff") { context in
            return AgentSpaceRouter.handleHandoff(context: context)
        }
        register(type: "agentSpace.takeover") { context in
            return AgentSpaceRouter.handleTakeover(context: context)
        }
        register(type: "agentSpace.openTab") { context in
            return AgentSpaceRouter.handleOpenTab(context: context)
        }
        register(type: "agentSpace.readerArticle") { context in
            AgentSpaceRouter.handleReaderArticle(context: context)
        }
        register(type: "agentSpace.readerDocument") { context in
            AgentSpaceRouter.handleReaderDocument(context: context)
        }

        register(type: "agentSpace.captureWindow") { context in
            return AgentSpaceRouter.handleCaptureWindow(context: context)
        }

        // Shadow windows (AgentSpaceRouter+Shadow.swift): invisible background
        // windows with no pip, no transcript and no takeover. Registered as
        // user-space-managed so the whole feature sits behind the same "Agent
        // control" consent as operating the user's Spaces — a user who has not
        // granted agents reach beyond their own visible Spaces must not get
        // invisible ones.
        registerUserSpaceManaged(type: "agentSpace.shadow.create") { context in
            AgentSpaceRouter.handleShadowCreate(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.shadow.list") { context in
            return AgentSpaceRouter.handleShadowList(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.shadow.openTab") { context in
            return AgentSpaceRouter.handleShadowOpenTab(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.shadow.ping") { context in
            return AgentSpaceRouter.handleShadowPing(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.shadow.close") { context in
            return AgentSpaceRouter.handleShadowClose(context: context)
        }

        // Management surface (AgentSpaceRouter+Management.swift): browser
        // features operated over the same tunnel — Spaces, profiles, URL
        // rules, tab groups, split view, pinned tabs, bookmarks. User-data
        // types register through the "Agent permissions" gate.
        registerUserSpaceManaged(type: "agentSpace.spaces.list") { context in
            return AgentSpaceRouter.handleSpacesList(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.create") { context in
            return AgentSpaceRouter.handleSpacesCreate(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.update") { context in
            return AgentSpaceRouter.handleSpacesUpdate(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.delete") { context in
            return AgentSpaceRouter.handleSpacesDelete(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.listTabs") { context in
            return AgentSpaceRouter.handleSpacesListTabs(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.openTab") { context in
            return AgentSpaceRouter.handleSpacesOpenTab(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.activate") { context in
            return AgentSpaceRouter.handleSpacesActivate(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.spaces.focus") { context in
            return AgentSpaceRouter.handleSpacesFocus(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.profiles.create") { context in
            AgentSpaceRouter.handleProfilesCreate(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.profiles.rename") { context in
            AgentSpaceRouter.handleProfilesRename(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.profiles.markAgent") { context in
            AgentSpaceRouter.handleProfilesMark(context: context, agentOnly: true)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.profiles.markUser") { context in
            AgentSpaceRouter.handleProfilesMark(context: context, agentOnly: false)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.profiles.delete") { context in
            AgentSpaceRouter.handleProfilesDelete(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.urlRules.list") { context in
            return AgentSpaceRouter.handleUrlRulesList(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.urlRules.add") { context in
            AgentSpaceRouter.handleUrlRulesAdd(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.urlRules.update") { context in
            AgentSpaceRouter.handleUrlRulesUpdate(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        registerUserSpaceManaged(type: "agentSpace.urlRules.delete") { context in
            AgentSpaceRouter.handleUrlRulesDelete(context: context)
            return nil  // async reply via ExtensionMessaging
        }
        register(type: "agentSpace.tabGroups.list") { context in
            return AgentSpaceRouter.handleTabGroupsList(context: context)
        }
        register(type: "agentSpace.tabGroups.create") { context in
            return AgentSpaceRouter.handleTabGroupsCreate(context: context)
        }
        register(type: "agentSpace.tabGroups.update") { context in
            return AgentSpaceRouter.handleTabGroupsUpdate(context: context)
        }
        register(type: "agentSpace.tabGroups.addTabs") { context in
            return AgentSpaceRouter.handleTabGroupsAddTabs(context: context)
        }
        register(type: "agentSpace.tabGroups.removeTabs") { context in
            return AgentSpaceRouter.handleTabGroupsRemoveTabs(context: context)
        }
        register(type: "agentSpace.tabGroups.ungroup") { context in
            return AgentSpaceRouter.handleTabGroupsUngroup(context: context)
        }
        register(type: "agentSpace.tabGroups.close") { context in
            return AgentSpaceRouter.handleTabGroupsClose(context: context)
        }
        register(type: "agentSpace.splitView.list") { context in
            return AgentSpaceRouter.handleSplitViewList(context: context)
        }
        register(type: "agentSpace.splitView.create") { context in
            return AgentSpaceRouter.handleSplitViewCreate(context: context)
        }
        register(type: "agentSpace.splitView.update") { context in
            return AgentSpaceRouter.handleSplitViewUpdate(context: context)
        }
        register(type: "agentSpace.splitView.swap") { context in
            return AgentSpaceRouter.handleSplitViewSwap(context: context)
        }
        register(type: "agentSpace.splitView.remove") { context in
            return AgentSpaceRouter.handleSplitViewRemove(context: context)
        }
        // Downloads are per-profile; the target window (agent task or a user
        // Space via {spaceId}) selects the profile. Gating lives inside
        // withLayoutWindow, so these register plain like the tab-layout ops.
        register(type: "agentSpace.downloads.list") { context in
            return AgentSpaceRouter.handleDownloadsList(context: context)
        }
        register(type: "agentSpace.downloads.get") { context in
            return AgentSpaceRouter.handleDownloadsGet(context: context)
        }
        register(type: "agentSpace.downloads.pause") { context in
            return AgentSpaceRouter.handleDownloadsPause(context: context)
        }
        register(type: "agentSpace.downloads.resume") { context in
            return AgentSpaceRouter.handleDownloadsResume(context: context)
        }
        register(type: "agentSpace.downloads.cancel") { context in
            return AgentSpaceRouter.handleDownloadsCancel(context: context)
        }
        register(type: "agentSpace.downloads.remove") { context in
            return AgentSpaceRouter.handleDownloadsRemove(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.pinnedTabs.list") { context in
            return AgentSpaceRouter.handlePinnedTabsList(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.pinnedTabs.add") { context in
            return AgentSpaceRouter.handlePinnedTabsAdd(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.pinnedTabs.update") { context in
            return AgentSpaceRouter.handlePinnedTabsUpdate(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.pinnedTabs.remove") { context in
            return AgentSpaceRouter.handlePinnedTabsRemove(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.list") { context in
            return AgentSpaceRouter.handleBookmarksList(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.add") { context in
            return AgentSpaceRouter.handleBookmarksAdd(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.addFolder") { context in
            return AgentSpaceRouter.handleBookmarksAddFolder(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.update") { context in
            return AgentSpaceRouter.handleBookmarksUpdate(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.move") { context in
            return AgentSpaceRouter.handleBookmarksMove(context: context)
        }
        registerUserSpaceManaged(type: "agentSpace.bookmarks.remove") { context in
            return AgentSpaceRouter.handleBookmarksRemove(context: context)
        }

        // Credential surface (AgentSpaceRouter+Credentials.swift): an agent can
        // check provider readiness and, after an explicit user approval, fetch a
        // credential or TOTP. User data, so gated by the "Agent permissions"
        // switch and, inside the handlers, by the Bitwarden enable toggle; each
        // secret-returning call replies asynchronously after the approval
        // prompt and provider lookup resolve.
        registerUserSpaceManaged(type: "credentials.status") { context in
            return AgentSpaceRouter.handleCredentialsStatus(context: context)
        }
        registerUserSpaceManaged(type: "credentials.get") { context in
            return AgentSpaceRouter.handleCredentialsGet(context: context)
        }
        registerUserSpaceManaged(type: "credentials.getTotp") { context in
            return AgentSpaceRouter.handleCredentialsGetTotp(context: context)
        }
        registerUserSpaceManaged(type: "credentials.autofill") { context in
            return AgentSpaceRouter.handleCredentialsAutofill(context: context)
        }

        register(type: "farringdon.organizeDidFinish") { _ in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .farringdonOrganizeDidFinish, object: nil)
            }
            return #"{"ok":true}"#
        }
    }

    // MARK: - Chunked messages

    /// One `bridge.chunk`: piece `seq` of `total` for message `id`, carrying
    /// a base64 slice of the original payload's UTF-8 bytes.
    private struct ChunkPayload: Decodable {
        let id: String
        let seq: Int
        let total: Int
        let type: String
        let data: String
    }

    private struct PendingChunks {
        var type: String
        var parts: [Data?]
        var touched: Date
    }

    /// Bounds on a reassembly: 64 pieces of at most 1 MiB is far above any
    /// article, and a sender that never finishes is swept after a minute.
    private static let maxChunks = 64
    private static let maxChunkBytes = 1024 * 1024
    private static let chunkIdleTimeout: TimeInterval = 60

    private var pendingChunks: [String: PendingChunks] = [:]

    private func handleChunk(_ context: ExtensionMessageContext) -> String? {
        guard let data = context.payload.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(ChunkPayload.self, from: data),
              chunk.total >= 1, chunk.total <= Self.maxChunks,
              chunk.seq >= 0, chunk.seq < chunk.total,
              chunk.data.utf8.count <= Self.maxChunkBytes,
              let bytes = Data(base64Encoded: chunk.data) else {
            return #"{"error":"invalid"}"#
        }
        let now = Date()
        pendingChunks = pendingChunks.filter {
            now.timeIntervalSince($0.value.touched) < Self.chunkIdleTimeout
        }
        var pending = pendingChunks[chunk.id]
            ?? PendingChunks(type: chunk.type,
                             parts: Array(repeating: nil, count: chunk.total),
                             touched: now)
        guard pending.type == chunk.type, pending.parts.count == chunk.total else {
            pendingChunks.removeValue(forKey: chunk.id)
            return #"{"error":"invalid"}"#
        }
        pending.parts[chunk.seq] = bytes
        pending.touched = now
        if pending.parts.contains(where: { $0 == nil }) {
            pendingChunks[chunk.id] = pending
            return #"{"ok":true}"#
        }
        pendingChunks.removeValue(forKey: chunk.id)
        var joined = Data()
        for part in pending.parts { joined.append(part ?? Data()) }
        guard let payload = String(data: joined, encoding: .utf8) else {
            return #"{"error":"invalid"}"#
        }
        // Dispatched under the last chunk's request id, so the handler's
        // reply — sync here, or async through ExtensionMessaging — answers
        // the sender's final send.
        return handle(type: chunk.type, payload: payload,
                      requestId: context.requestId, senderId: context.senderId,
                      agentName: context.agentName,
                      driverPrincipalId: context.driverPrincipalId,
                      directChannelId: context.directChannelId,
                      isCompanion: context.isCompanion)
    }
}
