// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import Foundation
import PhiDataCore
import PostHog
import SwiftUI

/// One monotonic timeline per request. Collect on the UI thread and format
/// after the critical path, so logging does not inflate preparation time.
/// Logs are emitted only in Canary builds. No URLs, Space names, or profile
/// identifiers are recorded.
// Bridge completion blocks are Sendable but return on the UI thread, as
// required by their existing session/window callers. This trace stays there.
final class SpaceSwitchTiming: @unchecked Sendable {
    // NIGHTLY_BUILD is also defined by the ordinary Debug configuration.
    private static let loggingEnabled = Bundle.main.bundleIdentifier == "com.phibrowser.canary.Mac"

    struct Step {
        let name: String
        let milliseconds: Double
    }

    let id = String(UUID().uuidString.prefix(8))
    let operation: String
    var sidebar = "unknown"
    var target = "unknown"
    var preparation = "unknown"
    var presentationFinished = false
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private(set) var steps: [Step] = []
    private var flushedCount = 0
    private var flushScheduled = false

    init(operation: String, event: NSEvent? = NSApp.currentEvent) {
        assert(Thread.isMainThread)
        self.operation = operation
        guard Self.loggingEnabled else { return }
        if let event, [.leftMouseDown, .leftMouseUp, .keyDown, .scrollWheel].contains(event.type) {
            // Event timestamps and systemUptime share the boot-time clock.
            // Keep input dispatch delay separate from request processing.
            let input: String
            switch event.type {
            case .leftMouseDown: input = "mouse_down"
            case .leftMouseUp: input = "mouse_up"
            case .keyDown: input = "key_down"
            default: input = "scroll"
            }
            steps.append(Step(name: "input.\(input)",
                              milliseconds: (event.timestamp - startedAt) * 1000))
        }
        mark("request.begin")
    }

    func mark(_ name: String) {
        assert(Thread.isMainThread)
        guard Self.loggingEnabled else { return }
        steps.append(Step(name: name,
                          milliseconds: (ProcessInfo.processInfo.systemUptime - startedAt) * 1000))
    }

    /// Records a step that happened at `mediaTime`, a `CACurrentMediaTime` value.
    func mark(_ name: String, atMediaTime mediaTime: CFTimeInterval) {
        assert(Thread.isMainThread)
        guard Self.loggingEnabled else { return }
        let age = CACurrentMediaTime() - mediaTime
        steps.append(Step(name: name,
                          milliseconds: (ProcessInfo.processInfo.systemUptime - age - startedAt) * 1000))
    }

    private func summary() -> String {
        func elapsed(_ start: String, _ end: String) -> String {
            guard let first = steps.first(where: { $0.name == start }),
                  let last = steps.first(where: { $0.name == end }) else { return "n/a" }
            return String(format: "%.3fms", last.milliseconds - first.milliseconds)
        }
        let input = steps.first?.name ?? "request.begin"
        return "input_to_submit=\(input.hasPrefix("input.") ? elapsed(input, "animation.transaction_submitted") : "n/a") "
            + "request_to_submit=\(elapsed("request.begin", "animation.transaction_submitted")) "
            + "sidebar_prepare=\(elapsed("sidebar.prepare.begin", "sidebar.prepare.end")) "
            + "profile_load=\(elapsed("profile.load.begin", "profile.load.ready")) "
            + "browser_create=\(elapsed("browser.create.begin", "browser.create.end"))"
    }

    func flush() {
        assert(Thread.isMainThread)
        guard Self.loggingEnabled, !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [self] in
            flushScheduled = false
            guard flushedCount < steps.count else { return }
            let lines = (flushedCount..<steps.count).map { index in
                let step = steps[index]
                let delta = index > 0 ? step.milliseconds - steps[index - 1].milliseconds : 0
                return String(format: "%@ t=%.3fms delta=%.3fms", step.name, step.milliseconds, delta)
            }
            flushedCount = steps.count
            AppLogInfo("[SpaceSwitchTiming] id=\(id) operation=\(operation) sidebar=\(sidebar) target=\(target) preparation=\(preparation) \(summary()) | \(lines.joined(separator: " | "))")
        }
    }
}

/// One close of a shell window by the user (its close button, ⇧⌘W): the id
/// and start time its `[WindowClose]` log lines share.
struct ShellCloseTrace {
    let id = String(UUID().uuidString.prefix(8))
    private let startedAt = ProcessInfo.processInfo.systemUptime

    func log(_ message: @autoclosure () -> String) {
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        AppLogInfo(String(format: "[WindowClose] %@ +%.0fms ", id, elapsed) + message())
    }
}

/// App-scoped owner of the Space list and per-window-group active-space
/// selection.
///
/// Each Space is backed at runtime by one `SpaceSessionWindowController` *per
/// slot*. A slot (`SpaceWindowSlot`) is a user-perceived browser window — its
/// own active Space, its own set of dedicated Chromium NSWindows (one per
/// Space ever surfaced from this slot), its own swap animation. Multiple
/// slots can coexist, each independently showing the same or different
/// Spaces.
///
/// `SpaceManager` itself owns only strictly-global state:
///   1. the persisted list of Spaces (`spaces`)
///   2. the registry of live slots (`slots`, `keySlot`)
///   3. Space mutation API (create/rename/recolor/changeIcon/delete/reorder)
///   4. per-Space theme overrides (applied across every slot)
///   5. account / login binding
///
/// Per-window state (active Space, visible window, swap state) lives on
/// `SpaceWindowSlot`. Callers that have a window context (sidebar pip taps,
/// `windowWillClose`) talk to the slot directly; only truly global concerns
/// (the Spaces list, mutations, themes) go through the singleton.
final class SpaceManager: ObservableObject {
    static let shared = SpaceManager()

    /// Chooses the profile that owns a newly materialized default Space.
    /// Signed-in access preserves the established `Default` binding. Guest
    /// access has no account profile of its own, so it must wait for Chromium
    /// to report the profile of the window that will use the Space.
    static func profileIdForDefaultSpaceCreation(
        isGuest: Bool,
        isGuestAccountPromotionInProgress: Bool,
        isBoundToDefaultAccount: Bool,
        observedNormalWindowProfileId: String?
    ) -> String? {
        guard isGuest else { return LocalStore.defaultProfileId }
        guard !isGuestAccountPromotionInProgress,
              isBoundToDefaultAccount,
              let observedNormalWindowProfileId,
              !observedNormalWindowProfileId.isEmpty else {
            return nil
        }
        return observedNormalWindowProfileId
    }

    /// spaceId prefix shared by every Incognito Space. Their ids are minted
    /// at creation (`createIncognitoSpace`) and never persisted — each Space
    /// is a detached `Space` appended in `handleSpacesUpdate`, so store
    /// mutations keyed by such an id are no-ops. The prefix also matches the
    /// pre-multi-Space sentinel id ("space.incognito"), keeping legacy
    /// persisted references (URL rules, restore snapshots) classified as
    /// incognito.
    static let incognitoSpaceIdPrefix = "space.incognito"

    /// Whether `spaceId` names an Incognito Space (live or already gone).
    static func isIncognitoSpaceId(_ spaceId: String) -> Bool {
        spaceId.hasPrefix(incognitoSpaceIdPrefix)
    }

    /// The synthetic wire profileId Chromium reports for Incognito Space
    /// windows (see PhiChromiumBridgeHeader's ChromiumBrowserTypeIncognitoSpace
    /// note — the Spaces' shared OTR profile has no on-disk identity of its
    /// own). Binding every Incognito Space to it keeps
    /// `spaceId(boundTo:preferring:)` a pass-through on the spawn path.
    static let incognitoProfileId = "PhiIncognitoSpace"
    /// Default icon of an Incognito Space (the ninja emoji, in the IconPicker
    /// emoji storage scheme). The user can change it like any Space's icon;
    /// the choice lives on the runtime descriptor and dies with the Space.
    static let incognitoSpaceDefaultIcon = "emoji:1F977"

    /// Runtime record of one live Incognito Space. All descriptors share the
    /// single Chromium OTR profile (`incognitoProfileId`); the Space itself
    /// exists only while this record does — nothing about it is persisted.
    private struct IncognitoSpaceDescriptor {
        let spaceId: String
        /// 1-based display number, the lowest free at creation time. Stable
        /// for the Space's lifetime so siblings don't get renamed when
        /// another Incognito Space closes.
        let ordinal: Int
        var iconName: String
        /// Position in the strip captured by `reorder`; nil = after every
        /// other Space, in ordinal order.
        var sortIndex: Int?
    }

    /// Live Incognito Spaces, in creation order. Appended by
    /// `createIncognitoSpace`, removed by `closeIncognitoSpace` and
    /// `reapIncognitoSpaceIfWindowless` (a window-driven teardown that took
    /// the Space's last window with it).
    private var incognitoSpaces: [IncognitoSpaceDescriptor] = []

    /// Native-only spares: one incognito tree and one unbound agent tree.
    /// They have no NSWindow, task, published Space or Browser.
    private(set) var prewarmedIncognitoContent: MainSplitViewController?
    private(set) var prewarmedAgentContent: MainSplitViewController?
    private var claimedSpaceContent: [String: (content: MainSplitViewController, profileId: String)] = [:]
    private var spacePrewarmWorkItem: DispatchWorkItem?
    /// The operation reserved for the prewarmed agent tree's Space, and for
    /// each claimed tree by its Space ID (open point 46 of the core's M5 plan:
    /// the core plans a creation's ID from the operation alone). In memory
    /// only: a relaunch finds no reservation, and an unused one leaves nothing
    /// in the core.
    private var prewarmedAgentReservation: DataCoreSpaceReservation?
    private var claimedSpaceReservations: [String: DataCoreSpaceReservation] = [:]
    /// The deletions of the bound account's Spaces that the core left open.
    private var coreSpaceDeletions = DataCoreSpaceDeletions()
    /// The Space that holds the default role in the core's last delivered
    /// strip (`DataCoreSpaceUpdate.defaultSpace`), nil before the first one;
    /// the first available Space instead while the holder's Profile is
    /// unavailable (`DataCoreSpaceFallback`, Q6).
    private var coreDefaultSpaceRole: String?
    /// Each Space's theme as the core keeps it, from the last delivery, with
    /// a theme write's value until its answer (docs/phi-data-core.md, "The
    /// Space themes"). Empty before the first delivery: the global theme.
    private var coreSpaceThemes: [String: DataCoreSpaceTheme] = [:]
    /// The bound account's Space creations in flight.
    private var coreSpaceCreations = DataCoreSpaceCreations()
    /// The Spaces whose creation the core did not take, for a caller that
    /// waits for the creation before it writes into the Space
    /// (`createSpaceReadyForContent`).
    private var withdrawnCoreSpaceCreations: Set<String> = []
    /// The synced settings of the mounted store (docs/phi-data-core.md, "The
    /// synced settings"); made at the first bind (`coreSettingsMirror`).
    private var coreSettings: DataCoreSettingsMirror?
    private var settingsCancellable: AnyCancellable?
    /// The Spaces of the last delivered strip whose Profile is unavailable
    /// (docs/phi-data-core.md, "Profiles", R4): `handleSpacesUpdate` leaves
    /// them out of `spaces`, as it leaves out hidden Spaces.
    private var coreUnavailableSpaceIds: Set<String> = []
    /// The Profile availability of the bound store for the pickers
    /// (`ProfileManager.showCoreAvailability`).
    private var profileAvailabilityCancellable: AnyCancellable?
    /// The read model's revisions (Spaces, Profiles) at which the app last
    /// created a Space because no available Space was left (Q6), and that
    /// Space: at most one such creation per pair of revisions and while it is
    /// shown (`createCoreFallbackSpaceIfNeeded`).
    private var coreFallbackDecisionKey: String?
    private var coreFallbackSpaceId: String?

    func scheduleSpacePrewarm() {
        guard spacePrewarmWorkItem == nil, !isTerminating, acceptsStoreAction() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.spacePrewarmWorkItem = nil
            guard !self.isTerminating, self.acceptsStoreAction() else { return }
            if self.isSessionRestoreInFlight {
                self.scheduleSpacePrewarm()
                return
            }
            guard let account = self.boundAccount,
                  let bridge = ChromiumLauncher.sharedInstance().bridge,
                  bridge.responds(to: #selector(PhiChromiumBridgeProtocol.reserveWindowId)) else { return }
            guard self.prewarmedIncognitoContent == nil
                    || (self.prewarmedAgentContent == nil && self.canPrewarmAgentContent) else { return }
            let reserved = Int(bridge.reserveWindowId())
            guard reserved > 0 else { return }
            let size = self.keySlot?.shell?.window.contentView?.bounds.size
                ?? NSSize(width: 1000, height: 700)
            if self.prewarmedIncognitoContent == nil {
                MainActor.assumeIsolated {
                    self.prewarmIncognitoContent(windowId: reserved, localStore: account.localStorage, size: size)
                }
                // Only the parent profile; no OTR Browser/window exists yet.
                bridge.ensureIncognitoSpaceProfileLoaded { success in
                    if !success { AppLogWarn("[SpaceManager] Incognito prewarm profile load failed") }
                }
            } else {
                MainActor.assumeIsolated {
                    self.prewarmAgentContent(windowId: reserved, localStore: account.localStorage,
                        size: size)
                }
            }
            // One tree per turn rather than a burst that blocks startup.
            self.scheduleSpacePrewarm()
        }
        spacePrewarmWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    @MainActor
    private func makePrewarmedContent(windowId: Int, localStore: LocalStore,
                                     profileId: String, incognito: Bool, size: NSSize,
                                     spaceId: String? = nil) -> MainSplitViewController {
        let state = BrowserState(windowId: windowId, localStore: localStore,
            profileId: profileId,
            spaceId: spaceId ?? (incognito ? "\(Self.incognitoSpaceIdPrefix).\(UUID().uuidString)" : UUID().uuidString),
            isIncognito: incognito, isIncognitoSpace: incognito, isAgentSpace: !incognito)
        let content = MainSplitViewController(state: state, hosted: true)
        content.loadViewIfNeeded()
        content.view.frame = NSRect(origin: .zero, size: size)
        content.view.layoutSubtreeIfNeeded()
        let page = content.sidebarPage
        page.view.frame = NSRect(x: 0, y: 0,
            width: MainSplitViewController.leftItemMinWidth, height: size.height)
        page.prepareSpaceSwitchBand()
        if !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            let floating = content.floatingSidebarPage
            floating.view.frame = page.view.frame
            floating.prepareSpaceSwitchBand()
        }
        return content
    }

    @MainActor
    func prewarmIncognitoContent(windowId: Int, localStore: LocalStore, size: NSSize) {
        guard prewarmedIncognitoContent == nil, windowId > 0,
              !isTerminating, acceptsStoreAction(),
              boundAccount?.localStorage === localStore else { return }
        prewarmedIncognitoContent = makePrewarmedContent(windowId: windowId, localStore: localStore,
            profileId: Self.incognitoProfileId, incognito: true, size: size)
    }

    /// Whether an agent tree can be prewarmed now: on this branch its Space ID
    /// is planned by the core, which needs the mount (docs/phi-data-core.md,
    /// "The Spaces family").
    var canPrewarmAgentContent: Bool {
        guard let model = boundAccount?.dataCore.readModel else { return false }
        return !model.isEnded && DataCoreSpaceWriter.plansSpacesBeforeContent
    }

    @MainActor
    func prewarmAgentContent(windowId: Int, localStore: LocalStore, size: NSSize) {
        guard prewarmedAgentContent == nil, windowId > 0,
              !isTerminating, acceptsStoreAction(), boundAccount?.localStorage === localStore else { return }
        // The tree is keyed by the ID that the core will give its Space under
        // a reserved operation; without a mount there is no agent tree.
        guard let model = boundAccount?.dataCore.readModel, !model.isEnded,
              let reservation = DataCoreSpaceWriter.reserveCreation(session: model.session) else { return }
        prewarmedAgentReservation = reservation
        prewarmedAgentContent = makePrewarmedContent(windowId: windowId, localStore: localStore,
            profileId: "", incognito: false, size: size, spaceId: reservation.spaceId)
    }

    /// Records the requested profile without binding or accessing it yet.
    /// The task and its Space are published before adoption binds the tree.
    @MainActor
    func claimPrewarmedAgentContent(profileId: String) -> String? {
        guard acceptsStoreAction(), !profileId.isEmpty,
              PhiPreferences.AgentSpaces.isProfileAgentSpaceAllowed(profileId),
              let content = prewarmedAgentContent else { return nil }
        prewarmedAgentContent = nil
        claimedSpaceContent[content.state.spaceId] = (content, profileId)
        claimedSpaceReservations[content.state.spaceId] = prewarmedAgentReservation
        prewarmedAgentReservation = nil
        scheduleSpacePrewarm()
        return content.state.spaceId
    }

    func discardClaimedSpaceContent(spaceId: String) {
        claimedSpaceContent.removeValue(forKey: spaceId)
        claimedSpaceReservations.removeValue(forKey: spaceId)
    }

    @MainActor
    @discardableResult
    private func adoptPrewarmedContent(spaceId: String, in slot: SpaceWindowSlot,
                                       browserType: ChromiumBrowserType) -> SpaceSessionWindowController? {
        guard let claimed = claimedSpaceContent.removeValue(forKey: spaceId),
              let account = boundAccount, acceptsStoreAction(),
              claimed.content.state.localStore === account.localStorage,
              let space = spaces.first(where: { $0.spaceId == spaceId }),
              space.profileId == claimed.profileId,
              (browserType == .agentSpace ? claimed.content.state.isAgentSpace && space.isAnyAgentSpace
                  : claimed.content.state.isIncognitoSpace) else { return nil }
        let timing = slot.timingForSpaceSwitch(spaceId: spaceId)
        timing?.mark("spare.validation.end")
        let content = claimed.content
        if browserType == .agentSpace {
            guard content.state.bindPrewarmedAgentProfile(space.profileId) else { return nil }
        }
        timing?.mark("spare.shell.begin")
        slot.ensureShell(initialFrame: nil)
        guard let shell = slot.shell else { return nil }
        timing?.mark("spare.shell.end")
        let session = SpaceSessionWindowController(window: shell.window,
            windowId: content.state.windowId, browserType: browserType,
            profileId: content.state.profileId, spaceId: spaceId, account: account,
            slot: slot, browserState: content.state, dormant: true, prewarmedContent: content)
        timing?.mark("spare.session_create.end")
        session.warmUpDormantTree()
        timing?.mark("spare.tree_bind.end")
        return session
    }

    @MainActor
    func adoptPrewarmedIncognitoContent(spaceId: String, in slot: SpaceWindowSlot) {
        guard Self.isIncognitoSpaceId(spaceId) else { return }
        adoptPrewarmedContent(spaceId: spaceId, in: slot, browserType: .incognitoSpace)
    }

    @MainActor
    func adoptPrewarmedAgentContent(spaceId: String, in slot: SpaceWindowSlot) -> SpaceSessionWindowController? {
        guard let profileId = spaces.first(where: { $0.spaceId == spaceId })?.profileId,
              PhiPreferences.AgentSpaces.isProfileAgentSpaceAllowed(profileId) else {
            discardClaimedSpaceContent(spaceId: spaceId)
            return nil
        }
        return adoptPrewarmedContent(spaceId: spaceId, in: slot, browserType: .agentSpace)
    }

    func discardSpacePrewarm() {
        spacePrewarmWorkItem?.cancel()
        spacePrewarmWorkItem = nil
        prewarmedIncognitoContent = nil
        prewarmedAgentContent = nil
        claimedSpaceContent.removeAll()
        prewarmedAgentReservation = nil
        claimedSpaceReservations.removeAll()
    }

    /// Builds the detached `Space` for one live Incognito Space,
    /// backed by the shared Chromium off-the-record profile (in-memory only;
    /// destroyed when the last Incognito Space window closes or the app
    /// quits). Detached from SwiftData by construction (never inserted into
    /// a model context), so nothing about it persists through the store.
    /// Rebuilt on every spaces emission. A single Incognito Space is plainly
    /// "Incognito"; siblings are told apart by their ordinal ("Incognito 1",
    /// "Incognito 2", …).
    private func makeIncognitoSpace(descriptor: IncognitoSpaceDescriptor, sortOrder: Int) -> Space {
        let name: String
        if incognitoSpaces.count > 1 {
            name = String(
                format: NSLocalizedString("spaces.builtIn.incognito.numberedName", value: "Incognito %d", comment: "Incognito Space name when several are open; %d is its number"),
                descriptor.ordinal
            )
        } else {
            name = NSLocalizedString("spaces.builtIn.incognito.singleSpaceName", value: "Incognito", comment: "Built-in Incognito Space name when only one is open")
        }
        return Space(
            spaceId: descriptor.spaceId,
            profileId: Self.incognitoProfileId,
            name: name,
            colorHex: "#5F6368",
            iconName: descriptor.iconName,
            sortOrder: sortOrder,
            storeIdentifier: storeIdentifier
        )
    }

    /// Stable target id for URL rules that route into Incognito. Rules
    /// persist across launches while Incognito Spaces don't, so rules carry
    /// this generic id (the bare prefix — also the pre-multi-Space sentinel,
    /// which revives legacy incognito rules) instead of a runtime Space id;
    /// `routeAskedURL` resolves it to a live Incognito Space, created on
    /// demand.
    static let incognitoRuleTargetId = incognitoSpaceIdPrefix

    /// Stable target id for URL rules that open in an ephemeral Kiosk window.
    /// Storage owns the wire value; the Space layer exposes it beside the
    /// Incognito target because rule editors and routing payloads live here.
    static let kioskRuleTargetId = LocalStore.kioskURLRuleTargetId

    /// Whether a persisted URL rule with this target should route: user-Space
    /// targets, the generic Incognito target, and the Kiosk target do; any
    /// other id under the incognito prefix is a stale runtime Space id and
    /// stays inert.
    static func isRoutableRuleTarget(_ spaceId: String) -> Bool {
        if spaceId == kioskRuleTargetId { return true }
        return !isIncognitoSpaceId(spaceId) || spaceId == incognitoRuleTargetId
    }

    /// Detached stand-in for the generic Incognito rule target, shown as ONE
    /// "Incognito" entry — regardless of how many Incognito Spaces are live —
    /// by the rules editor's target picker and the ask-rule Space chooser.
    /// Never inserted into a model context and never part of `spaces`.
    func incognitoRuleTargetSpace() -> Space {
        Space(
            spaceId: Self.incognitoRuleTargetId,
            profileId: Self.incognitoProfileId,
            name: NSLocalizedString("spaces.builtIn.incognito.routingTargetName", value: "Incognito", comment: "Built-in Incognito target name used by URL routing"),
            colorHex: "#5F6368",
            iconName: Self.incognitoSpaceDefaultIcon,
            sortOrder: spaces.count,
            storeIdentifier: storeIdentifier
        )
    }

    /// Detached stand-in for the Kiosk URL-rule target. Like the generic
    /// Incognito target, this exists only to reuse the rules editor's existing
    /// Space-shaped picker model and is never inserted into SwiftData.
    func kioskRuleTargetSpace() -> Space {
        Space(
            spaceId: Self.kioskRuleTargetId,
            profileId: "",
            name: NSLocalizedString(
                "sidebar.urlRulesEditor.target.kioskOption",
                value: "Kiosk",
                comment: "URL rules editor - Destination that opens matching URLs in a Kiosk window"
            ),
            colorHex: "#5F6368",
            iconName: "macwindow",
            sortOrder: spaces.count + 1,
            storeIdentifier: storeIdentifier
        )
    }

    /// Every Space in switcher order — user Spaces first, then the live
    /// Incognito Spaces, then the agent group (see `handleSpacesUpdate`).
    /// This order IS the ⌃-number binding: position N carries
    /// `PHI_SELECT_SPACE_(N-1)` in the Spaces menu, the switcher menus, and
    /// the strip's hover cards alike.
    ///
    /// `spaceListDidChange` is posted whenever that order changes so the
    /// surfaces that cache a POSITION → Space mapping (the menu-bar Spaces
    /// menu, whose key equivalents fire while the menu is closed) can rebuild
    /// it. Agent Spaces come and go without the user touching any of those
    /// surfaces, so nothing else would tell them to.
    @Published private(set) var spaces: [Space] = [] {
        didSet {
            for slot in slots {
                slot.scheduleDormantReconcile()
            }
            // Keep menu order comparison independent of mutable presentation fields.
            let newIds = spaces.map(\.spaceId)
            let orderChanged = Self.spaceOrderDidChange(from: publishedSpaceIds,
                                                        to: newIds)
            publishedSpaceIds = newIds
            guard orderChanged else { return }
            NotificationCenter.default.post(name: .spaceListDidChange, object: self)
        }
    }

    /// Value snapshot of `spaces.map(\.spaceId)` taken by the didSet at each
    /// assignment, so the next assignment's order comparison never reads a
    /// persisted property on models whose container may since be gone.
    private var publishedSpaceIds: [String] = []

    /// Hide retiring pips without invalidating the Space or its live sidebar
    /// while the slot's normal switch animation still uses them.
    @Published private(set) var pendingDeletionSpaceIds: Set<String> = []

    /// Whether a `spaces` write invalidates every cached POSITION → Space
    /// mapping. Deliberately order-sensitive rather than set-sensitive: the
    /// agent group re-partitions (`handleSpacesUpdate`) and a reorder commit
    /// both move Spaces between positions while the set of ids is unchanged,
    /// and those are precisely the cases that used to leave the Spaces menu's
    /// ⌃-number items pointing at the previous occupant of each slot.
    ///
    /// Pure and static so the rule is pinned by table.
    static func spaceOrderDidChange(from oldIds: [String], to newIds: [String]) -> Bool {
        oldIds != newIds
    }

    /// Persisted user Spaces — the ones the Spaces settings pane manages.
    /// Excludes runtime-only Incognito Spaces and ephemeral agent Spaces;
    /// the General pane's Theme section locks when this holds more than
    /// one Space.
    var userSpaces: [Space] {
        spaces.filter { !Self.isIncognitoSpaceId($0.spaceId) && !$0.isAgentSpace }
    }

    /// The first-run store is empty until its default Space has been seeded.
    var hasStoredSpacesForAnalytics: Bool { !lastStoreSpaces.isEmpty }

    /// Count ordinary Spaces across windows. On the data core's integration
    /// branch the core's read model lists only the Spaces the account shows,
    /// so no sync-hidden set is left out here (the legacy engine's
    /// `PhiSpaceSyncState` is not built).
    var userSpaceCountForAnalytics: Int {
        Self.userSpaceCountForAnalytics(in: spaces)
    }

    static func userSpaceCountForAnalytics(in spaces: [Space], hidden: Set<String> = []) -> Int {
        spaces.filter {
            !isIncognitoSpaceId($0.spaceId) && !$0.isAnyAgentSpace && !hidden.contains($0.spaceId)
        }.count
    }

    /// One-shot guard for `migrateLegacyFollowGlobalPinsIfNeeded`.
    private var hasMigratedLegacyThemePins = false

    /// Spaces created when "Follow Global" existed have no pinned theme.
    /// Now that every Space owns its theme, pin those to the current
    /// global theme (their exact rendered look) once per launch, so their
    /// color no longer shifts when the default Space's theme changes.
    /// Agent Spaces are skipped — ephemeral and orphan-swept at launch.
    private func migrateLegacyFollowGlobalPinsIfNeeded(storeSpaces: [Space]) {
        guard !hasMigratedLegacyThemePins, !storeSpaces.isEmpty,
              let account = boundAccount else { return }
        hasMigratedLegacyThemePins = true
        // The core's Spaces without a pinned theme (the default Space of the
        // first rows, among others) are pinned to the global theme, as with
        // the legacy store; agent Spaces are skipped.
        _ = account
        let agentSpaces = Set(storeSpaces.filter(\.isAgentSpace).map(\.spaceId))
        let globalThemeId = MainActor.assumeIsolated { ThemeManager.shared.currentTheme.id }
        // Each Space's value after its pin (a palette is kept, as with the
        // legacy store, which wrote only the pin here) and the colour that it
        // then renders with.
        var pins: [(pin: DataCoreLaunchPin, optimistic: DataCoreSpaceTheme)] = []
        for spaceId in DataCoreSpaceRows.unpinned(storeSpaces.map(\.spaceId), themes: coreSpaceThemes,
                                                  skips: { agentSpaces.contains($0) }) {
            let previous = coreSpaceThemes[spaceId]
            let optimistic = (previous ?? .none).pinning(globalThemeId, keepingPalette: true)
            coreSpaceThemes[spaceId] = optimistic
            let hex = MainActor.assumeIsolated {
                resolvedTheme(forSpaceId: spaceId)
                    .color(for: .windowOverlayBackground, appearance: ThemeManager.shared.currentAppearance)
                    .hexRGBString
            }
            coreSpaceThemes[spaceId] = previous
            pins.append((DataCoreLaunchPin(space: spaceId, resolvedColorHex: hex), optimistic))
        }
        sendLaunchPins(pins, themeId: globalThemeId)
    }

    /// Sends the launch's pins in one task, one Space after another
    /// (`DataCoreSpaceWriter.pinThemes`): writes of several Spaces sent at
    /// once make each other stale. Each pin is one write that keeps the
    /// Space's palette, so a pin that is not taken costs nothing: the next
    /// launch pins the Space again.
    private func sendLaunchPins(_ pins: [(pin: DataCoreLaunchPin, optimistic: DataCoreSpaceTheme)],
                                themeId: String) {
        MainActor.assumeIsolated {
            guard !pins.isEmpty, let writer = coreSpaceWriter() else { return }
            for entry in pins {
                coreSpaceThemes[entry.pin.space] = entry.optimistic
                themeDidChange(entry.pin.space)
            }
            let creations = coreSpaceCreations
            Task { @MainActor [weak self] in
                let unsettled = await writer.pinThemes(pins.map(\.pin), themeId: themeId, creations: creations)
                guard !unsettled.isEmpty else { return }
                AppLogWarn("[SpaceManager] launch pin of the global theme not settled for Spaces \(unsettled)")
                self?.republishCoreSpaces()
            }
        }
    }

    /// Whether an AUTOMATIC switch (deletion retreat, slot reconciliation,
    /// new-slot seeding, tab-driven hand-off) may land on this Space. Agent
    /// Spaces are ephemeral task workspaces and an Incognito Space is a
    /// deliberate destination — both are surfaced only by an explicit user
    /// switch, never picked as a fallback.
    fileprivate func isAutomaticSwitchTarget(_ space: Space) -> Bool {
        !Self.isIncognitoSpaceId(space.spaceId) && !space.isAgentSpace
    }

    /// Raw store emission backing `spaces`, without the synthetic Incognito
    /// Spaces. Kept so `refreshIncognitoSpacePresence()` can recompute when
    /// an Incognito Space is created or closed without waiting for the next
    /// SwiftData write.
    private var lastStoreSpaces: [Space] = []

    /// Live slots, one per user-perceived browser window. A slot is created
    /// when a new Chromium window can't be matched to an existing slot's
    /// pending spawn intent, and destroyed when its last controller closes.
    private(set) var slots: [SpaceWindowSlot] = []

    /// True once any slot has registered a Chromium window this session.
    /// Distinguishes "the user closed the last window mid-session" — where a
    /// Dock-click reopen must respawn the persisted Space
    /// (`reopenOnPersistedSpaceIfWindowless`) — from a launch that hasn't
    /// surfaced a window yet. A hidden login-item start is one: its first
    /// Dock click stays with Chromium's reopen so its session restore can run
    /// (`PhiAttemptSessionRestore`). A silent launch is the other, and its
    /// first click is this side's (`isInSilentLaunch`).
    fileprivate(set) var hasEverHostedSlotWindow = false

    /// Whether the process is still in its silent launch (chromium ADR 0019):
    /// it was started with no startup window to show Phi Chat (by the app's
    /// shim, or by Sentinel), so Chromium skipped the cold start, and no slot
    /// window has been hosted since. Its first
    /// Dock click or external link restores in the cold start's place. The
    /// first hosted window, however it arrives, ends the state; the Phi Chat
    /// and Kiosk windows live in no slot and leave it alone. A framework
    /// without the query reads as not silent.
    private var isInSilentLaunch: Bool {
        Self.isInSilentLaunch(
            chromiumReportsSilentLaunch: ChromiumLauncher.sharedInstance().bridge?
                .isSilentLaunch?() ?? false,
            hasEverHostedSlotWindow: hasEverHostedSlotWindow)
    }

    /// The rule behind the property above. Pure and static so it is pinned by
    /// table.
    static func isInSilentLaunch(chromiumReportsSilentLaunch: Bool,
                                 hasEverHostedSlotWindow: Bool) -> Bool {
        chromiumReportsSilentLaunch && !hasEverHostedSlotWindow
    }

    /// Bumped whenever any slot's window map changes (`registerWindow`,
    /// `unregisterWindow`, `evictWindow`). Which slot hosts an agent Space's
    /// window decides which window's switchers offer that Space
    /// (`SpaceWindowSlot.presents`), and a strip observes only its OWN slot
    /// and this manager — so another slot's map change has to reach it
    /// through here. The value is never read; the publish is the signal.
    /// The menu-bar Spaces menu is AppKit, not an observer: it caches a
    /// position → Space mapping per rebuild, and that mapping is now per
    /// window, so the same change also posts `spaceListDidChange`.
    @Published private(set) var slotWindowsVersion = 0

    fileprivate func noteSlotWindowsDidChange() {
        slotWindowsVersion &+= 1
        NotificationCenter.default.post(name: .spaceListDidChange, object: self)
    }

    /// The slot whose window map holds `spaceId`'s window, or whose spawn of
    /// it is still in flight — nil when no slot does. An agent Space's window
    /// lives in exactly one slot (the one its task spawned into), so for an
    /// agent Space this names the window that presents it.
    func slotHostingWindow(for spaceId: String) -> SpaceWindowSlot? {
        userSlots.first { $0.hostsWindow(for: spaceId) }
    }

    /// Where a switch to an agent Space lands, asked from one slot.
    enum AgentSpaceSwitchRoute: Equatable {
        /// This slot presents the Space: it hosts the window (or is spawning
        /// it), or no slot does — a persistent agent Space between tasks
        /// spawns into whichever slot activates it.
        case local
        /// Another slot hosts the window: surface the Space there. The window
        /// never moves between slots.
        case surfaceInHost
        /// Another slot is still spawning the window: nothing to surface yet,
        /// and spawning a second window here would double the Space.
        case dropWhileSpawning
    }

    /// The agent operates one window, and only that window shows its Space:
    /// this is the rule behind both what a slot's switchers offer
    /// (`SpaceWindowSlot.presents` — offered iff `.local`) and what a switch
    /// resolved against the wrong slot does. Pure and static so the table is
    /// pinned by `AgentSpaceSwitchRouteTests`.
    static func agentSpaceSwitchRoute(
        hostsWindowHere: Bool,
        anotherSlotHostsWindow: Bool,
        anotherSlotIsSpawning: Bool
    ) -> AgentSpaceSwitchRoute {
        if hostsWindowHere { return .local }
        if anotherSlotHostsWindow { return .surfaceInHost }
        if anotherSlotIsSpawning { return .dropWhileSpawning }
        return .local
    }

    /// The slot whose window was most recently key. Used as the default
    /// destination for Chromium-initiated windows (Cmd+N from the menu bar)
    /// and for any caller that historically asked the singleton "what's
    /// active" without a window context.
    weak var keySlot: SpaceWindowSlot?
    // Keep private hosts in the lifecycle registry. Only a user window
    // can receive an unrelated navigation, Space activation or new tab.
    private var userSlots: [SpaceWindowSlot] { slots.filter { !$0.isAthenaSidebarHidden } }

    /// Spawn intent recorded synchronously by `SpaceWindowSlot.activate`
    /// immediately *before* it calls `bridge.createBrowser`. Chromium's
    /// `BrowserList::OnBrowserAdded` observer fires `mainBrowserWindowCreated`
    /// **synchronously inside** `createBrowser`, so by the time
    /// `claimPendingSpawn` runs the slot hasn't had a chance to record the
    /// windowId-keyed intent yet. This singleton hint covers that race:
    /// the coordinator picks it up when the windowId-keyed lookup misses.
    /// Cleared by the slot after `createBrowser` returns; also consumed by
    /// `claimPendingSpawn` on the first hit. Exactly one spawn can be in
    /// flight at a time (Swift main-thread serial), so a singular slot is
    /// safe — concurrent spawns aren't possible.
    var currentSpawn: SpawnContext?

    struct SpawnContext {
        weak var slot: SpaceWindowSlot?
        let spaceId: String
        let inheritedFrame: NSRect?
    }

    private weak var boundAccount: Account?
    @Published private(set) var storeIdentifier: UUID?
    private var storeBindingGeneration = UUID()
    private var isStoreBindingSuspended = false

    /// A delayed action belongs to the store that produced its presentation.
    /// Nil is reserved for immediate callers without a retained presentation.
    func acceptsStoreAction(from expectedStoreIdentifier: UUID? = nil) -> Bool {
        guard !isStoreBindingSuspended, let store = boundAccount?.localStorage else { return false }
        return MainActor.assumeIsolated {
            !store.isClosedForAccountDirectoryRemoval
                && (expectedStoreIdentifier == nil || expectedStoreIdentifier == store.identifier)
        }
    }

    @objc private func handleStoreWillClose(_ notification: Notification) {
        guard let store = notification.object as? LocalStore,
              store === boundAccount?.localStorage else { return }
        suspendStoreBinding()
    }

    private func suspendStoreBinding() {
        if !Thread.isMainThread {
            DispatchQueue.main.sync { self.suspendStoreBinding() }
            return
        }
        isStoreBindingSuspended = true
        if let account = boundAccount {
            MainActor.assumeIsolated {
                BrowserWindowControllersManager.shared.revokeOmniboxContexts(reason: "context_changed", account: account)
            }
        }
        discardSpacePrewarm()
        storeBindingGeneration = UUID()
        spacesCancellable?.cancel()
        spacesCancellable = nil
        rulesCancellable?.cancel()
        rulesCancellable = nil
        settingsCancellable?.cancel()
        settingsCancellable = nil
        profileAvailabilityCancellable?.cancel()
        profileAvailabilityCancellable = nil
        // Detached presentation remains readable while migration awaits import.
        // Slots and live Chromium windows must survive this transition.
    }

    /// First normal Chromium profile observed this app session. Chromium can
    /// report a dangling window before browser access is granted, so retain
    /// the value independently of account binding for a later Guest entry.
    private var observedNormalWindowProfileId: String?
    private var cancellables = Set<AnyCancellable>()
    private var spacesCancellable: AnyCancellable?
    private var rulesCancellable: AnyCancellable?

    /// Most recent snapshot from `urlRulesPublisher`. Acts as a typed cache so
    /// `pushRoutingTableToChromium` doesn't hit the SwiftData main context on
    /// every slot lifecycle event (and lets `rules(forSpaceId:)` answer from
    /// memory). Updated only on the main thread via the publisher sink.
    private var cachedURLRules: [SpaceRoutingRule] = []

    /// Signals replacement of cachedURLRules (spec §5.8 item 3, 8b-4 fix round 1). A counter is required
    /// because SwiftData mutates existing model instances: publishing the array can notify objectWillChange
    /// while value-based consumers still compare it equal. Incrementing covers both field edits and
    /// whole-table replacement.
    ///
    /// Write only at the three cache replacement sites: publisher sink, reloadURLRulesFromStore(), and
    /// unbind(). applyRuleEdits and all §6.6 writes finish with reload and inherit the increment. The editor
    /// consumes this signal and reads allRules for field refresh. Views must not directly subscribe to
    /// LocalStore.urlRulesPublisher(), crossing the store boundary and encountering model deduplication.
    @Published private(set) var urlRulesRevision: Int = 0

    /// Resolves a local `spaceId` to its account-level Space sync uuid, nil
    /// when that Space has no account identity yet. The reserved Incognito
    /// target answers with the account-level constant, so this file needs no
    /// knowledge of it (design §7.2). Injected by
    /// `PhiChromiumCoordinator` (R-M3-4a-35) so the state layer keeps its zero
    /// dependency on `Sources/Sync/Keys`. Re-resolves on EVERY payload build —
    /// never cache it (R-M3-4a-46): mappings are minted lazily inside a sync
    /// round (`SpaceSyncMappingManager.ensureMapped`, `:93-97`), and a snapshot
    /// taken at assembly time would keep rules falling back to the local
    /// spaceId long after their Space got an account identity.
    var ruleTieBreakKeyResolver: (String) -> String? = { _ in nil }

    /// R-M3-4a-22's key. Never empty, and a total order at any instant on any
    /// device. Two of the three branches are the resolver's ("incognito-space"
    /// for the reserved Incognito target, the target Space's account sync uuid
    /// otherwise — "default-space" arriving via the constant branch in
    /// `SpaceSyncMappingManager.syncUuid(forSpaceId:)`); the third is the
    /// fallback here: the LOCAL spaceId, which is also what an unassembled
    /// resolver yields before the coordinator injects one.
    func ruleTieBreakKey(forTargetSpaceId spaceId: String) -> String {
        ruleTieBreakKeyResolver(spaceId) ?? spaceId
    }

    /// True once the initial URL-rule snapshot from `urlRulesPublisher` has
    /// arrived (even if empty). External URL opens are held on this in
    /// `AppController.scheduleForwardOpenURLsToChromium`: forwarding earlier
    /// on a cold launch would resolve the URL against a routing table pushed
    /// without the persisted rules and silently bypass Space URL routing.
    @Published private(set) var hasLoadedURLRules = false

    /// Loaded once per bind from `AccountUserDefaults.slotsRestoreSnapshot`.
    /// Each entry describes one user-perceived slot at the moment of the
    /// previous session's last `registerWindow`: the spaceId per Chromium
    /// windowId and which Space was visible. `claimRestoredWindow` consults
    /// these to reattach Chromium-restored windows to their original Space
    /// instead of the persisted-active Space (which all restored windows
    /// would otherwise inherit and collapse into one Space's tab list).
    ///
    /// All windowIds in here are PREVIOUS-session ids. They are matched
    /// against the `restoredFromWindowId` Chromium reports for each
    /// session-restored window — never against current-run windowIds, which
    /// are allocated fresh every launch from a counter shared with tab ids
    /// and only coincide with the persisted ones by accident.
    ///
    /// The one exception is an entry adopted mid-run for a slot no saved
    /// entry spoke for (`slotAdoptionPlan`): its map holds CURRENT-run ids.
    /// Those never enter `restoreIndexByWindowId`, so no claim can match
    /// them; the entry exists so the close-time retention has an index to
    /// record its group under, and its ids become ordinary previous-session
    /// ids once the persisted record is read back next launch.
    private struct SlotRestoreEntry {
        let activeSpaceId: String?
        /// True on the one entry a reopen lands on — the window group that was
        /// still on screen when the record froze, i.e. the last one closed.
        /// Its `activeSpaceId` is the only Space a reopen replays; every other
        /// window in the record parks (`classifyRestoreWindows`). False on
        /// every entry of a record written before this field existed, which
        /// falls back to entry 0.
        let isLandingEntry: Bool
        /// True on an entry written for a window group that was ALREADY closed
        /// when the record froze — no live slot spoke for it, only its parked
        /// windows and what it had on screen when it closed
        /// (`PlannedSnapshotEntry.Source.parkedOnly`). False on an entry a live
        /// slot wrote: a window group that was still on screen.
        ///
        /// The distinction exists at write time and used to stop there. A cold
        /// start reads only this record, so without it every retained group
        /// looks like a window that was open at quit.
        ///
        /// False on every entry of a record written before this field existed,
        /// which reads such an entry as live. That polarity is the safe one:
        /// an entry mistaken for live is restored eagerly — today's behaviour
        /// — while one mistaken for closed would never come back at all.
        let isParkedOnlyEntry: Bool
        /// Previous-session Chromium windowId → spaceId for every window
        /// the slot owned.
        let windowMap: [Int: String]
        // The four fields below are the geometry half, and the only mutable
        // ones: every landed snapshot write puts back on the entry exactly what
        // it measured off the live slot speaking for it, so the record in
        // memory describes this run's layout rather than the one the launch
        // read off disk (`persistSlotsSnapshot`). The fields above stay frozen
        // — `windowMap` holds the previous-session ids the claim maps are keyed
        // by, and `isLandingEntry` describes the session a cold start replays,
        // which is a different question from where a mid-run reopen lands
        // (`landingRestoreIndex`).
        /// True when the slot's visible window was in native macOS fullscreen
        /// at snapshot time. Restored windows always come back as normal
        /// windows (Chromium forces kNormal so macOS doesn't spawn a separate
        /// fullscreen Space per restored window); when this is set the live
        /// slot re-enters fullscreen on its active window once restore settles,
        /// so the slot reopens fullscreen as ONE Space instead of orphaning
        /// blank Spaces. See `SpaceWindowSlot.applyPendingRestoreFullScreen`.
        var wasFullScreen: Bool
        /// Where the slot's window sat on screen at snapshot time, already
        /// clamped to the screens attached NOW (`loadRestoreSnapshot`) — the
        /// display it was saved on may be gone by the time it is read back.
        ///
        /// Always a WINDOWED rect: a slot in fullscreen records the geometry it
        /// will have once it leaves fullscreen, never the screen-sized one (see
        /// `SpaceWindowSlot.snapshotFrame`).
        ///
        /// Nil for a snapshot written before this field existed, and for one
        /// whose recorded rect no longer parses. That means "this slot has no
        /// remembered geometry", so a consumer either places the slot its own
        /// way or does nothing — never drops the entry. Every other restore
        /// path here works without a frame, and none is gated on one.
        ///
        /// Read by three: the reopen loading window, which is placed here and
        /// then forces the restored window onto the same rect
        /// (`showReopenLoadingWindows`, `slotForRestoreIndex`); the geometry a
        /// slot minted for this entry starts out remembering, which is what its
        /// spawned window inherits (`seedRememberedGeometry`); and the rect
        /// restore's stand-in window is placed on
        /// (`restoredWindowPlacementFrame`). All three take the second option
        /// on nil: no remembered position, no loading window, and the slot
        /// reopens exactly as it does today.
        var frame: NSRect?
        /// How wide the slot's sidebar was, so a reopen can draw a band where
        /// it will come back. `0` means collapsed — which is also how
        /// `.comfortable` records itself, since it keeps the sidebar collapsed
        /// permanently — and nil means a snapshot written before this existed.
        /// The two are NOT the same to the one consumer: a collapsed sidebar
        /// draws nothing because there is nothing there, and an absent value
        /// draws nothing because guessing a width would put the boundary
        /// somewhere the restored window's sidebar does not end
        /// (`ReopenLoadingWindow.sidebarBandWidth`).
        var sidebarWidth: CGFloat?
        /// Where the slot's window had its leading traffic light, as a distance
        /// from the top-left of its frame. Recorded so the loading window can
        /// place its own on the answer this Chromium and this macOS actually
        /// gave, instead of on a constant copied out of the fork. Nil for a
        /// snapshot written before this existed; the copy is then the fallback
        /// (`ReopenLoadingWindow.trafficLightOrigin(remembered:)`).
        var trafficLightOrigin: NSPoint?
    }
    private var restoreEntries: [SlotRestoreEntry] = []
    /// Previous-session windowId → index into `restoreEntries`. Entries are
    /// consumed by `claimRestoredWindow` on their first (and only possible)
    /// claim — Chromium replays each saved window at most once.
    private var restoreIndexByWindowId: [Int: Int] = [:]
    /// Index into `restoreEntries` → live slot created (or reused) for that
    /// entry during this launch. Lets multiple windows from the same saved
    /// slot reattach to the same `SpaceWindowSlot`.
    private var restoredSlotsByIndex: [Int: SpaceWindowSlot] = [:]
    /// Previous-session windowId → spaceId for every window the last armed
    /// (lazy) reopen parked as a ghost instead of replaying. Written by
    /// `armLazyRestoreForReopen` in the same tick as the snapshot load (an
    /// unarmed run keeps it empty, and `persistSlotsSnapshot` then writes
    /// exactly what it always wrote). It is what lets the persisted snapshot
    /// keep naming a parked window's Space (`persistedWindowMap`): the
    /// ghost's Space stays on the strip while its window exists only in the
    /// session file, and this map is the one record tying the two together.
    /// Entries retire one at a time through `consumeParkedGhost` — a
    /// materialization claims the window, an invalidation (Space deleted,
    /// slot closed) drops it on both sides — and wholesale twice: when a
    /// snapshot loads (a new reopen's classification supersedes the last
    /// one's) and when the account unbinds (`unbind`, with the rest of the
    /// family this belongs to; the records describe a session this side can
    /// no longer reach).
    private var parkedGhostSpaceIdsByWindowId: [Int: String] = [:]
    /// This process is the first launch after a user-data import, read and
    /// cleared from `chromiumSessionPredatesImportKey` in `init`. The cold
    /// start's park receipts then retire every parked window no Space maps
    /// to (`dropUnmappedGhosts`) instead of keeping it as an unreachable
    /// ghost.
    private var coldStartFollowsUserDataImport = false
    /// Index into `restoreEntries` → the windows a live slot last had recorded
    /// against that entry, ghosts excluded. Refreshed by every snapshot write
    /// that lands while a slot still speaks for the entry, and read once the
    /// slot is gone: closing a window group must not take the group out of the
    /// record, and by the time `removeSlot` runs the slot can no longer
    /// describe what it closed — its last window left it before it left the
    /// registry, draining the map. The record's own last word about the group
    /// is therefore the only description of it that still exists.
    ///
    /// Presence is also what separates the two ways an entry ends up with no
    /// live slot. A group that was on screen THIS run and closed has one, and
    /// its entry is kept; a group that was already closed when the snapshot was
    /// written has none, and still needs a parked ghost to be written at all —
    /// which is what stops a group the user closed in an earlier run from being
    /// resurrected on every launch forever.
    ///
    /// Cleared with the rest of the restore family: a fresh snapshot re-derives
    /// the indices these are keyed by, and an unbound account's records describe
    /// a session this side can no longer reach.
    private var liveWindowMapsByRestoreIndex: [Int: [Int: String]] = [:]
    /// Index into `restoreEntries` → the Space that entry's slot was showing
    /// the last time it was written as a live slot. The landing Space half of
    /// `liveWindowMapsByRestoreIndex`, recorded at the same moment and for the
    /// same reason: once the group closes, the slot is gone and this is the
    /// only record of where the user actually was in it. Written back out on
    /// the entry so the group comes back on the Space it was left on, instead
    /// of wherever a promote rule would put it.
    private var liveActiveSpaceIdsByRestoreIndex: [Int: String] = [:]
    /// Index into `restoreEntries` → the entry the last LANDED snapshot write
    /// marked as the one a reopen comes back on. The in-memory twin of the
    /// `isLandingEntry` key that write put on disk, and the third member of the
    /// family above: what the record would say if it were re-read right now.
    ///
    /// The loaded `isLandingEntry` flags cannot answer that question mid-run.
    /// They describe the session this launch READ, and only an armed reopen
    /// re-reads the record — so with session restore off they stay pinned to
    /// the previous session for the whole run, including entries later writes
    /// stopped putting on disk at all (a group closed in an earlier run, which
    /// nothing live and nothing parked speaks for any more). A reopen following
    /// them spawned its window where that stale entry said, which is where the
    /// group sat when the app started rather than where the user left it.
    ///
    /// Cleared with the rest of the restore family, which is also what makes
    /// the index safe to subscript with — it and the entries it indexes never
    /// outlive each other.
    ///
    /// The clear is half of why an ARMED reopen still reads its freshly loaded
    /// markers rather than this. The other half is the persist gate: the only
    /// write between that reload and the spawn is the one
    /// `endSessionRestoreTransaction` makes, and a reopen that reaches the
    /// spawn has no live slot for it, so the plan comes back empty and the
    /// write refuses itself (`plannedSnapshotEntries`, `slotsSnapshotWriteLands`)
    /// before it can record anything here.
    ///
    /// One shape escapes that argument, and is called out rather than papered
    /// over: a settle reporting `restoredAnyWindow == false` spawns even when a
    /// window did turn up from somewhere else (`reopenSettleOutcome`, whose own
    /// documentation says so). That write finds a live slot, lands, and records
    /// an index here, so the spawn is placed from the entry that write named
    /// instead of from the loaded marker. The difference is geometry only — the
    /// plan is `.plainSpawn` unless the lazy reopen armed AND produced no
    /// window, so nothing about entry ownership moves — and placing the window
    /// on the group that is actually on screen is the better of the two
    /// answers. It has not been exercised on hardware.
    private var landingRestoreIndex: Int?
    /// Index into `restoreEntries` → the loading window standing in for that
    /// slot. `slotForRestoreIndex` lends each one to the slot that claims its
    /// entry, so the slot can drop it behind its restored window and close it
    /// early; the reference stays here as well, because this map is what
    /// guarantees every window of the run is eventually closed — a claimed slot
    /// can leave `restoredSlotsByIndex` (`removeSlot`) before the hand-off is
    /// over, and a window nothing holds but a discarded slot would stay on
    /// screen for good.
    private var reopenLoadingWindowsByRestoreIndex: [Int: ReopenLoadingWindow] = [:]
    /// True from the moment a reopen places its first loading window until the
    /// hand-off is completely over — loading windows closed and forced
    /// placements dropped. Those two do not end together (see
    /// `ReopenLoadingHandoff`), so this covers the whole span rather than
    /// either one. When the feature is off it is never set, which is what
    /// reduces both teardown entry points here to a single flag test.
    private var reopenLoadingRunActive = false
    /// Decides when this reopen's loading windows may be destroyed. Nil outside
    /// a run.
    private var reopenLoadingHandoff: ReopenLoadingHandoff?
    /// The one armed callback asking `reopenLoadingHandoff` to decide again.
    /// Replaced, never accumulated — the tracker always names a single next
    /// deadline.
    private var reopenLoadingHandoffWait: DispatchWorkItem?
    /// Restored windows do not always arrive with their previous-session
    /// windowId: Chromium's multi-profile startup opens one *fresh* window per
    /// last-open profile (`restoredFromWindowId == 0`), which the windowId key
    /// below cannot match. For a short grace period after a snapshot loads,
    /// `claimRestoredWindow` may reattach such a window to its remembered macOS
    /// window (slot) by matching the window's profile instead — keeping Spaces
    /// that shared one macOS window grouped as native tabs. The deadline stops
    /// a genuinely new window opened later in the session (Cmd+N) from being
    /// absorbed into a stale, never-claimed snapshot slot.
    private var restoreReattachDeadline: Date?
    private static let restoreReattachGracePeriod: TimeInterval = 60
    /// Reserved `restoredFromWindowId` for the window Chromium's session restore
    /// creates when a profile's saved session held nothing restorable
    /// (`phi::kRestoreFallbackWindowId` — the two must stay in sync). Phi
    /// produces such sessions routinely: a window whose last tab closes stays
    /// alive on a placeholder page, and a window saved with an empty tab list is
    /// dropped when the session is read back, so reopening one macOS window that
    /// hosted two Spaces can mean one profile with an empty session and one with
    /// a real one.
    ///
    /// The window re-creates no saved window, so it is never a snapshot key —
    /// but it is still this restore's stand-in for the slot being reopened, so
    /// it claims a snapshot entry by profile. It is the one shape that may do so
    /// outside the launch grace period, because the id says what the window IS;
    /// no ambient "a restore is running" state is consulted, which would be
    /// unsafe (a Cmd+N during a restore is handled by the window-level path once
    /// the first restored window takes key, so a misclaimed — hence concealed —
    /// window would look like the command did nothing).
    private static let restoreFallbackWindowId = -1

    /// True from the moment a windowless session restore is requested until
    /// Chromium reports every profile's restore has settled — a started replay
    /// settles once its windows and tabs exist, a skipped or refused profile
    /// settles immediately (see `beginWindowlessSessionRestore`). Gates the
    /// plain-window fallback, absorbs repeat Dock reopens, and defers
    /// windowless new-window commands, so none of them can race the restore —
    /// neither its per-profile session commit nor the replay itself. Read by
    /// `AppController`.
    ///
    /// It also freezes cross-launch snapshot persistence for its whole span
    /// (`mayPersistSlotsSnapshot`), which is the largest thing hanging off it:
    /// a replay in progress is a half-restored group, and the reopen writes
    /// once from the completion below instead. So a completion that never
    /// arrived would not merely wedge the three gates above — it would stop
    /// this session persisting its layout at all. The transitions are logged
    /// for exactly that reason.
    private(set) var isSessionRestoreInFlight = false

    /// When the restore above went in flight, for the absorbed-reopen line in
    /// `reopenOnPersistedSpaceIfWindowless`. The elapsed time is the one
    /// number that separates a reopen absorbed by an ordinary ~2s replay from
    /// one absorbed by a replay the watchdog is about to give up on, without
    /// the reader having to find the transition line and subtract.
    ///
    /// Uptime rather than wall clock, so it stays comparable with the deadline
    /// it is read against: `armSessionRestoreWatchdog` fires off
    /// `asyncAfter`, which does not count time the machine spends asleep. A
    /// wall clock could report minutes in flight while the watchdog sat
    /// seconds in, which is precisely the misreading this line exists to
    /// prevent.
    ///
    /// Written only where the flag is set and read only while it is true, so
    /// it is never cleared — the same trade `lastReopenArmedLazyRestore`
    /// makes, and for the same reason: a second write point is the drift.
    private var sessionRestoreInFlightSince: DispatchTime?

    /// Whether the most recent reopen armed the eager filter — that is,
    /// whether it parked any of its saved windows as ghosts instead of
    /// replaying them. Written on every reopen from the one place that
    /// decides it (`armLazyRestoreForReopen`, true and false alike) and never
    /// cleared, which is why it is named for the LAST reopen rather than a
    /// current one: what makes it mean "this reopen" is that its only reader
    /// pairs it with `isSessionRestoreInFlight`, and that pairing is a rule
    /// on the table (`reopenDropsActivations`) rather than an assumption.
    /// Clearing it instead would buy a shorter-lived flag at the cost of a
    /// second and third write point — the transaction end and the watchdog —
    /// which is precisely the drift the single write point avoids.
    ///
    /// A latch rather than a live read of the switch: the switch is allowed
    /// to be flipped mid-run, and both directions have to leave the reopen
    /// already under way alone. A reopen that parked ghosts keeps the
    /// behavior it armed for even if the switch goes off underneath it, and a
    /// reopen that armed nothing must not acquire that behavior because the
    /// switch came on halfway through — with the switch off, a reopen is
    /// byte-for-byte what it was before the feature existed.
    private(set) var lastReopenArmedLazyRestore = false

    /// One queued "reopen these tabs after the profile change lands" intent
    /// per Space, recorded by `changeProfile` before it closes the Space's
    /// windows. `handleSpacesUpdate` fires the respawn once the persisted
    /// write round-trips (the spawn path must read the NEW profileId from
    /// `spaces`); the spawn path then consumes the URLs in place of the
    /// default new-tab page — and only when the spawned profile matches the
    /// intent, so a premature manual re-activation that still spawns on the
    /// old profile leaves the intent queued instead of replaying tabs into
    /// a stale window.
    private struct PendingProfileChangeReopen {
        /// The Space's new profileId — both the respawn and consume key.
        let profileId: String
        let urls: [String]
        /// Slot to re-activate the Space in once the write lands; nil when
        /// the Space wasn't active in any slot (the URLs then replay on the
        /// next manual activation).
        weak var respawnSlot: SpaceWindowSlot?
    }
    private var pendingProfileChangeReopens: [String: PendingProfileChangeReopen] = [:]

    /// Tabs of the live window a materialized ghost replaced during a profile
    /// change. Chromium closes that window without a Recently Closed entry,
    /// so the change has to reopen them.
    private struct DisplacedTabs {
        /// Slot whose window for the Space is the materialized one.
        let slot: SpaceWindowSlot
        let urls: [String]
    }

    init(observeAccountChanges: Bool = true) {
        NotificationCenter.default.addObserver(self, selector: #selector(handleStoreWillClose),
                                               name: LocalStore.willCloseNotification, object: nil)
        guard observeAccountChanges else { return }
        coldStartFollowsUserDataImport = Self.consumeChromiumSessionPredatesImport()

        // The first rows of the data core need the native Profile list, which
        // exists only after Chromium has started.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleProfileListChangedForDataCore),
            name: ProfileManager.listDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleLoginCompleted),
            name: .loginCompleted,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAccountChanged),
            name: .mainAccountChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBrowserAccessStateDidChange),
            name: .browserAccessStateDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // Bind eagerly only when browser access has a local-data owner. Guest
        // uses the stable default account; signed-in access uses the published
        // identity. The login-required state must not expose either store.
        refreshAccountBindingForBrowserAccess()
    }

    // Initializer solely for makeForTesting(boundTo:): assign boundAccount without registering or binding
    // anything.
    private init(testAccount: Account?) {
        boundAccount = testAccount
    }

    // MARK: - Public — read

    /// The persisted "last-active Space" used as the initial Space when a
    /// new slot is created. Reflects the most recent `slot.activate` call
    /// in any slot, or the value carried over from a previous session.
    var persistedActiveSpaceId: String? {
        boundAccount?.userDefaults
            .string(forKey: AccountUserDefaults.DefaultsKey.activeSpaceId.rawValue)
    }

    /// Convenience for code paths that historically asked the singleton
    /// without a window context. Returns the key slot's active Space when
    /// one exists, falling back to the persisted default.
    var activeSpaceId: String? {
        keySlot?.activeSpaceId ?? persistedActiveSpaceId
    }

    /// The Space currently holding the "default" role: the landing target
    /// for retreats and windows opened without a Space context, the
    /// app-chrome theme anchor, and the pre-selected import target. The
    /// role starts on the well-known `default-space` row and, when its
    /// holder is deleted, is handed to the first remaining user Space
    /// (strip order) by `deleteSpace`, persisted per account so the
    /// hand-off survives relaunches. Falls back to the well-known id when
    /// no store is bound yet (early launch, kiosk) — the pre-hand-off
    /// behavior.
    var currentDefaultSpaceId: String {
        // The role is the core's (docs/phi-data-core.md, "The Spaces family"):
        // the holder that the last delivered strip names. The persisted
        // pointer and its account mirror (C1) are not read on this branch;
        // only the legacy engine, which is not started, writes them.
        let persisted = coreDefaultSpaceRole
        let known = userSpaces
        guard !known.isEmpty else { return persisted ?? LocalStore.defaultSpaceId }
        if let persisted, known.contains(where: { $0.spaceId == persisted }) {
            return persisted
        }
        if known.contains(where: { $0.spaceId == LocalStore.defaultSpaceId }) {
            return LocalStore.defaultSpaceId
        }
        // The recorded holder is gone (e.g. a restored backup, or a register
        // naming a Space this device has not paired) — the first user Space
        // in ACCOUNT order takes the role until the next hand-off persists.
        //
        // `sortOrder` IS that account order: the core's strip order (the
        // legacy engine projected the account ranks onto it, tying on
        // `space_uuid`), and `reorderSpaces` numbers the result uniquely. So the
        // list order already answers "first by (rank, space_uuid)" for every
        // Space the account ordering has reached, with no sync lookup here —
        // which matters, because this property is nonisolated and has 40+
        // readers, while the syncUuid table is main-actor state.
        // The tie-break below only decides rows that order has NOT reached
        // yet, and it prefers the synced `createdDate` over the store's
        // device-local `profileId` tie-break so two devices still agree; the
        // local id is the last resort.
        return known.min { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            if lhs.createdDate != rhs.createdDate { return lhs.createdDate < rhs.createdDate }
            return lhs.spaceId < rhs.spaceId
        }?.spaceId ?? LocalStore.defaultSpaceId
    }

    /// Whether the UI may offer Delete for this Space. Everything is
    /// deletable except an Incognito Space (closed, not deleted) and the
    /// last remaining user Space — "last" is global, across profiles.
    /// Agent Spaces are always deletable: they are ephemeral and never
    /// count toward (or against) the user-Space minimum.
    func canDeleteSpace(spaceId: String) -> Bool {
        if Self.isIncognitoSpaceId(spaceId) { return false }
        guard let space = spaces.first(where: { $0.spaceId == spaceId }) else { return false }
        if space.isAgentSpace { return true }
        return userSpaces.count > 1
    }

    /// Whether any Space in the bound account's store is bound to this
    /// profile — the authoritative check behind every profile-delete
    /// affordance. Reads the store directly instead of `spaces`: the
    /// published cache is legitimately empty or stale around account
    /// transitions (`unbind` clears it; bind reseeds, then subscribes
    /// asynchronously) and across the write→publish gap after Space
    /// mutations, and a stale "not in use" answer would offer deleting a
    /// profile whose Spaces exist — stranding them on a nonexistent
    /// profile. With no account bound the answer is "in use": a transition
    /// window should disable profile deletion, not arm it. The core's strip
    /// holds no Space that another device deleted, so every row counts.
    func isProfileInUse(_ profileId: String) -> Bool {
        guard let account = boundAccount else { return true }
        return MainActor.assumeIsolated {
            // Not loaded yet: in use, as with no account bound.
            guard let rows = self.storeSpacesIfLoaded(of: account) else { return true }
            return rows.contains { $0.profileId == profileId }
        }
    }

    /// Currently-active Space of the key slot, derived from `activeSpaceId`.
    var activeSpace: Space? {
        guard let id = activeSpaceId else { return nil }
        return spaces.first { $0.spaceId == id }
    }

    // MARK: - Public — slot lifecycle

    /// Creates a new slot. Caller is responsible for handing the slot to a
    /// `SpaceSessionWindowController` that will register itself. If
    /// `initialSpaceId` is nil, the slot starts on the persisted default
    /// (or the first known Space).
    /// `callerFile`/`callerLine` default to the CALL SITE: a slot that never
    /// goes on to host a window is a leak that outlives its mint (see
    /// `reclaimsMintedSlot`), and until this line existed a mint left no trace
    /// at all — several call sites reach `createSlot` through a fallback chain
    /// that logs nothing, so a log bundle could not say which one produced the
    /// leftover. Two bare magic literals rather than one interpolated string:
    /// interpolation is an ordinary expression, so `"\(#fileID):\(#line)"`
    /// would freeze this declaration's own position instead of the caller's
    /// (tried: it printed this file).
    @discardableResult
    func createSlot(initialSpaceId: String?,
                    callerFile: StaticString = #fileID,
                    callerLine: UInt = #line) -> SpaceWindowSlot {
        let fallback = persistedActiveSpaceId
            ?? (spaces.first(where: isAutomaticSwitchTarget) ?? spaces.first)?.spaceId
        let resolved = initialSpaceId ?? fallback
        let slot = SpaceWindowSlot(manager: self, initialSpaceId: resolved)
        slots.append(slot)
        if keySlot == nil {
            keySlot = slot
        }
        AppLogInfo("[SpaceManager] slot minted on \(resolved ?? "nil") by \(callerFile):\(callerLine) — slots=\(slots.count)")
        return slot
    }

    /// Drops a slot from the registry. Reached three ways: the slot itself when
    /// its last controller closes (see `SpaceWindowSlot.unregisterWindow`),
    /// `BrowserWindowControllersManager.removeEmptyDanglingSlots`, and
    /// `reclaimMintedSlot` below when a mint's window never arrived.
    func removeSlot(_ slot: SpaceWindowSlot, shellClose: ShellCloseTrace? = nil) {
        // Resolved before the reattach binding below is dropped — it is the
        // binding that scopes the park set to this slot's entries.
        let parkedGhosts = parkedGhostEntries(for: slot)
        slots.removeAll { $0 === slot }
        slot.closeShellIfPresent(hidingFirstFor: shellClose)
        // Paired with the mint line in `createSlot`: the two together are what
        // let a log bundle tell "the registry drained" from "one slot stayed
        // behind", which is the whole of the windowless-reopen predicate.
        AppLogInfo("[SpaceManager] slot removed: \(slot.diagnosticSummary) — slots=\(slots.count)")
        if keySlot === slot {
            keySlot = slots.last
        }
        // Drop any restore-snapshot reattach binding pointing at this slot.
        // `restoredSlotsByIndex` holds a STRONG reference, consulted only during
        // the launch grace period; without this a slot the user closes
        // mid-session would be retained here (and never deinit) until the next
        // account bind clears the map.
        restoredSlotsByIndex = restoredSlotsByIndex.filter { $0.value !== slot }
        slotsByWindowCloseId = slotsByWindowCloseId.filter { $0.value !== slot }
        // Rewrite the restore snapshot now that the slot is gone. Nothing else
        // on the close path does — `unregisterWindow` only flushes a debounced
        // frame write, before it drains anything, and the cascade and the
        // deferred fullscreen reconcile both skip themselves mid-cascade — so
        // this is where the record learns the group is no longer on screen.
        //
        // Learns, not forgets: the group keeps its entry, rebuilt from what the
        // record last said about it (`liveWindowMapsByRestoreIndex`), because
        // closing a window group is not the same operation as deleting its
        // Spaces and only the second may take a group out of the record. What
        // this write does drop is the group's claim on being ON SCREEN — the
        // entry stops being a live slot and becomes one nothing live speaks
        // for.
        // When this was the LAST slot the write is a no-op: `persistSlotsSnapshot`
        // never overwrites a saved snapshot with an empty one, which is exactly
        // what freezes the final layout for a reopen.
        //
        // A removed slot also takes its parked ghost entries out of the record —
        // the decided Space-close semantics for a slot that goes away, its
        // ghosts going with it rather than resurfacing somewhere the user never
        // put them. They are named here and withheld from the write rather than
        // falling out of it: with ghosts belonging to the SAVED entry, the entry
        // this slot reattached to outlives the slot, and would otherwise be
        // written on its own (which is exactly what has to happen for every
        // other way a binding ends — see `plannedSnapshotEntries`).
        //
        // The chromium half is then ASKED for only if that write LANDED: the
        // parked windows leave the store and the session file together with the
        // record naming them, or they stay on both sides. Every reason a write
        // is refused (quit, a reopen still replaying, another slot draining,
        // nothing live left to write) is therefore a reason the ghosts stay
        // parked, with no second copy of that list on this side to fall out of
        // step — the copy that used to be here held one and a half of the four.
        //
        // Asked for, not guaranteed: `dropParkedGhosts` retires the Mac records
        // and then reports the chromium side best-effort, and its three refusals
        // (no bridge or too old, the profile failing to load, chromium holding no
        // such record) are logged and accepted. That residue predates this pairing
        // and is unchanged by it — what this gate closes is the Mac-side half,
        // where a refused write used to leave the record naming windows the store
        // had already dropped.
        //
        // A ghost the slot's window close took along (ADR 0013) keeps its
        // chromium record: Undo Close of that Window materializes it from
        // there. Only this side's record goes.
        if persistSlotsSnapshot(retiringGhostWindowIds: Set(parkedGhosts.keys)) {
            dropParkedGhosts(parkedGhosts, reason: "removeSlot",
                             keepingChromiumRecordsOf: slot.windowCloseGhostWindowIds)
        }
    }

    /// Whether a slot minted for a window that never arrived has to be dropped
    /// from the registry.
    ///
    /// Several call sites mint a slot AHEAD of the window that will host it —
    /// `changeProfile`'s ghost pre-hook, `spawnPersistedSpaceWindow`, the
    /// windowless Incognito menu spawn, and three in the scripting service (its
    /// two routing fallbacks and its plain window spawn).
    /// Every one of them can end without a window: a materialization the
    /// framework refuses, an `activate` the reopen gate drops, a profile that
    /// fails to load, a `createBrowser` that returns nil. A slot left behind by
    /// one of those never hosts a window and stays in the registry for the
    /// rest of the run. That used to disable the windowless Dock reopen
    /// outright — `isWindowlessWithHostedSlots` gated on `slots.isEmpty`, so
    /// every later reopen fell back to Chromium's own handler and landed on the
    /// wrong Space until the app was restarted. The predicate now asks whether
    /// any slot HOLDS a window (ticket 38), so a shell no longer latches it;
    /// reclaiming is what keeps the registry honest anyway — a leftover slot
    /// can still be handed out as `keySlot`, and it prints in the descriptors
    /// of every windowless-reopen refusal.
    ///
    /// All three inputs rule out a distinct way of being wrong:
    ///
    ///   * `mintedForThisAttempt` — those same call sites usually resolve an
    ///     EXISTING user slot, and dropping that
    ///     one on a failure would take a slot full of the user's windows out of
    ///     the registry.
    ///   * `hostsWindow` — a reported failure does not imply no window: the
    ///     spawn path reports one when the user switched Space mid-spawn, with
    ///     the spawned window registered and merely left hidden.
    ///   * `awaitsSpawnedWindow` — nor does it imply none is coming: a
    ///     `createBrowser` whose registration callback did not run
    ///     synchronously reports failure while the windowId-keyed claim still
    ///     routes the arriving window into this slot.
    ///
    /// Pure and static so the rule is pinned by table.
    static func reclaimsMintedSlot(mintedForThisAttempt: Bool,
                                   hostsWindow: Bool,
                                   awaitsSpawnedWindow: Bool) -> Bool {
        mintedForThisAttempt && !hostsWindow && !awaitsSpawnedWindow
    }

    /// Drops `slot` when this attempt minted it and no window ever reached it —
    /// the paired half of every mint whose window may not arrive. See
    /// `reclaimsMintedSlot` for what each input rules out.
    ///
    /// Safe on a slot that never registered a window, which is the only kind it
    /// acts on: `removeSlot`'s park set is scoped by a reattach binding such a
    /// slot never had (so nothing is dropped from the ghost record), and its
    /// snapshot write plans the same entries as before (a slot with an empty
    /// window map is not an entry) — down to refusing the write outright when
    /// this was the last slot, leaving the frozen layout as it is.
    ///
    /// Returns whether the slot was actually dropped, so a caller that has more
    /// of its own action to undo can hang it off this answer rather than off
    /// "the activation reported failure" — the two are NOT the same, and a
    /// failure reported over a live window is exactly where they part.
    @discardableResult
    func reclaimMintedSlot(_ slot: SpaceWindowSlot, mintedForThisAttempt: Bool) -> Bool {
        guard Self.reclaimsMintedSlot(
            mintedForThisAttempt: mintedForThisAttempt,
            hostsWindow: !slot.windowsBySpaceId.isEmpty,
            awaitsSpawnedWindow: slot.isAwaitingSpawnedWindow
        ) else { return false }
        AppLogInfo("[SpaceManager] reclaiming the slot minted for \(slot.activeSpaceId ?? "nil") — no window arrived")
        removeSlot(slot)
        return true
    }

    /// Reports a settled window-group close to Chromium, which holds every
    /// window close pending until it hears one — see `windowGroupCloseDidSettle`
    /// in `PhiChromiumBridgeHeader.h` for the contract.
    ///
    /// Silent while any slot is still draining its Space windows: reporting
    /// mid-cascade is exactly the per-window decision the deferral exists to
    /// avoid, and it would leave only the group's last Space restorable. Nothing
    /// is lost by staying silent — the draining slot's last window reports for
    /// everyone as it goes.
    func reportWindowGroupCloseSettled() {
        guard !slots.contains(where: { $0.isTearingDown }) else { return }
        ChromiumLauncher.sharedInstance().bridge?.windowGroupCloseDidSettle()
    }

    /// Re-asserts every slot's one-visible-window invariant after an app
    /// Handles a Dock-icon reopen when no browser window survives (the user
    /// closed the last window and the app kept running). Spawns the persisted
    /// last-active Space through the normal spawn path — which requests the
    /// Space's OWN profile via `createBrowser(withWindowType:profileId:)` —
    /// and returns true. Returns false when the reopen should stay with
    /// Chromium's handler: a browser window still exists (Chromium focuses
    /// it), or no slot window has been hosted yet this session outside a
    /// silent launch (Chromium's session restore owns the hidden-login-item
    /// first click). A silent launch's first click is handled here; with the
    /// restore switch on it restores by the cold-start rule
    /// (`reopenLandingMode`).
    ///
    /// Why Chromium must not create this window itself: its reopen seeds the
    /// window from Chromium's last-used-profile pref
    /// (`GetStartupProfilePathMac`), a value the window-close cascade
    /// pollutes — closing the visible window promotes the slot's hidden
    /// sibling Space windows to key one by one, and each promotion rewrites
    /// the pref (`ProfileManager::OnBrowserActivated`; its
    /// `closing_all_browsers_` suppression covers only full quit, not the
    /// per-window cascade). The coordinator's profile-consistency rule
    /// (`spaceId(boundTo:preferring:)`) then re-resolves the persisted Space
    /// to one bound to that polluted profile, so the reopen lands on the
    /// wrong (typically default) Space instead of the one the user closed.
    func reopenOnPersistedSpaceIfWindowless() -> Bool {
        guard isWindowlessWithHostedSlots else {
            // The refusal is otherwise completely silent, so the only trace it
            // leaves in a log bundle is the ABSENCE of the lines below — and an
            // absent line cannot be told apart from a build that never had
            // them, or from a reopen that never reached the app at all. Stated
            // positively instead: it appears when this path was skipped, and
            // four of its five readings ARE the predicate's inputs — the
            // second one is `slotsHoldingWindows`, not `slots` — so the same
            // line says which one refused. `slots` is kept beside it as the
            // raw registry count, the only reading that says whether anything
            // was left over at all (which is how the shell leak was found);
            // since ticket 38 a leftover that holds nothing refuses nothing.
            // A live non-shadow window is the ordinary case; zero of those
            // with a slot still HOLDING one means either that the two
            // registries disagree — a close leaves both in the same turn
            // (`windowWillClose` drops the slot's entry, then the manager's)
            // — or that a spawn the slot is owed never arrived, which the
            // descriptors below name as `awaitingSpawn`.
            //
            // Reports the predicate's outcome and nothing beyond it: what a
            // refusal costs is the caller's, not this function's. The Dock
            // reopen falls back to Chromium's handler (the wrong-Space landing
            // this whole function exists to avoid), while `createAgentSpace`
            // just fails its spawn and says so itself — reading either of them
            // into this line would put a Dock-reopen fault in the bundle every
            // time an agent Space was requested with no window open.
            //
            // The slot descriptors are what turn "slots=1 with no window" from
            // a symptom into an address: they name the Space each leftover slot
            // sits on, the windows it still claims, whether a teardown is still
            // draining it, and whether a spawn is still owed one.
            //
            // Appended for that shape alone — no live window, yet slots left
            // behind. This refusal is otherwise the ORDINARY outcome
            // (`applicationShouldHandleReopen` asks on every Dock click, the
            // ones with windows open included), so descriptors on every refusal
            // would dump the whole registry into the bundle on every Dock click
            // and bury the one reading that means something.
            let liveWindows = liveNonShadowWindowCount
            let heldSlots = slotOccupancy.filter(Self.slotHoldsOrAwaitsWindow).count
            let leftovers = liveWindows == 0 && !slots.isEmpty
                ? "; " + slots.map(\.diagnosticSummary).joined(separator: ", ")
                : ""
            AppLogInfo("[SpaceManager] windowless reopen declined, the persisted-Space reopen did not run: hasEverHostedSlotWindow=\(hasEverHostedSlotWindow), slotsHoldingWindows=\(heldSlots), slots=\(slots.count), liveNonShadowWindows=\(liveWindows), inSilentLaunch=\(isInSilentLaunch)\(leftovers)")
            return false
        }
        // Switch on: replay the whole closed window group (each Space with its
        // tabs, the active one visible, fullscreen preserved), mirroring a cold
        // start. Switch off keeps the plain single-window spawn.
        if SessionRestorePreference.isEnabled {
            // A restore from a rapid earlier Dock click is already running; its
            // windows will arrive, so don't start a second one.
            if isSessionRestoreInFlight {
                // Answering "handled" and doing nothing is the whole of this
                // branch, so the line below is the only trace the reopen
                // leaves. Without it a reopen absorbed here reads in a log
                // bundle exactly like one that never reached the app — and
                // while a replay hangs, that is every reopen for the whole
                // `sessionRestoreWatchdogDeadline`, a stretch in which the
                // Dock looks broken to the user. The elapsed time tells the
                // two apart on sight and pairs this line with the watchdog's
                // `never settled` one: a fraction of a second in is a double
                // click on an ordinary replay, most of the way to the deadline
                // is the replay itself being the problem.
                let inFlightFor = sessionRestoreInFlightSince.map {
                    String(format: " for %.1fs",
                           Double(DispatchTime.now().uptimeNanoseconds
                                  - $0.uptimeNanoseconds) / 1_000_000_000)
                } ?? ""
                AppLogInfo("[SpaceManager] windowless reopen absorbed: a session restore has been in flight\(inFlightFor); its windows are the ones that will arrive")
                return true
            }
            return beginWindowlessSessionRestore()
        }
        return spawnPersistedSpaceWindow()
    }

    /// A Dock click that found only shells already off screen for their
    /// close; answered once the last of them is gone.
    private var hasReopenDeferredDuringHiddenClose = false

    /// Holds a Dock reopen back while every browser window left belongs to a
    /// shell hidden ahead of its teardown (`isShellHiddenForClose`). Those
    /// slots still hold windows, so the windowless reopen would refuse and
    /// Chromium's handler would open a window of its own.
    func deferReopenDuringHiddenClose() -> Bool {
        guard slots.contains(where: { $0.isShellHiddenForClose }),
              !slots.contains(where: {
                  !$0.isShellHiddenForClose
                      && (!$0.windowsBySpaceId.isEmpty || $0.hasSpawnInFlight)
              }),
              !liveNonShadowWindows.contains(where: {
                  $0.slot?.isShellHiddenForClose != true
              }) else { return false }
        hasReopenDeferredDuringHiddenClose = true
        AppLogInfo("[SpaceManager] reopen deferred: the windows left are shells hidden for their close")
        return true
    }

    /// Reopen a regular Phi window whose tab is currently lent to Athena.
    /// Closing that shell is a presentation change while the loan is live, so
    /// the browser window remains registered and the borrowed WebContents
    /// remains owned by Chromium. The Dock reopen is the explicit way to show
    /// the shell again.
    @MainActor
    @discardableResult
    func revealBorrowedSidebarWindowOnBrowserReopen() -> Bool {
        for slot in slots where slot.hasAthenaLentTab && !slot.isTearingDown {
            if slot.revealBorrowedWindowOnReopen() { return true }
        }
        return false
    }

    func answerReopenDeferredDuringHiddenClose() {
        guard hasReopenDeferredDuringHiddenClose,
              !slots.contains(where: { $0.isShellHiddenForClose }) else { return }
        hasReopenDeferredDuringHiddenClose = false
        // A turn later: the window whose close ended the wait is still in the
        // window registry here.
        DispatchQueue.main.async { [weak self] in
            _ = self?.reopenOnPersistedSpaceIfWindowless()
        }
    }

    /// True when the app has no browser window but has hosted a slot window this
    /// session, or is still in its silent launch — the state a Dock reopen or
    /// an external-link open handles.
    /// Non-slot windows don't count as "windowless": a standalone Incognito
    /// window is focused by Chromium's own reopen, and shadow windows are
    /// invisible background hosts either way.
    private var isWindowlessWithHostedSlots: Bool {
        Self.isWindowlessWithHostedSlots(
            hasEverHostedSlotWindow: hasEverHostedSlotWindow,
            slots: slotOccupancy,
            liveNonShadowWindowCount: liveNonShadowWindowCount,
            isInSilentLaunch: isInSilentLaunch)
    }

    /// Whether one slot is holding — or is still owed — a window: the per-slot
    /// half of the rule below, and the test a leftover shell must fail.
    ///
    /// 🔴 `awaitsSpawnedWindow` is why this is not `hostsWindow` alone. A slot
    /// Chromium has been asked for a window for hosts nothing until that
    /// window registers, and reading that as windowless would let a Dock click
    /// landing in the gap spawn a SECOND window for it — a louder fault than
    /// the latch this rule exists to undo. Fed by
    /// `SpaceWindowSlot.hasSpawnInFlight`, which spans the whole gap;
    /// `isAwaitingSpawnedWindow` covers only its tail.
    ///
    /// A slot draining its windows shut (`isTearingDown`) is deliberately NOT
    /// a third input: the cascade removes the slot from the registry in the
    /// same synchronous turn its map empties (`unregisterWindow`), so while
    /// that flag is set the slot still holds windows and answers true here on
    /// `hostsWindow` alone. Reading the flag would only matter if it could
    /// outlive them — and that is precisely the shape that would re-latch this
    /// gate, which is what this rule exists to prevent.
    private static func slotHoldsOrAwaitsWindow(
        _ slot: (hostsWindow: Bool, awaitsSpawnedWindow: Bool)
    ) -> Bool {
        slot.hostsWindow || slot.awaitsSpawnedWindow
    }

    /// The rule behind the property above. Pure and static so it is pinned by
    /// table.
    ///
    /// The second input counted SLOTS until ticket 38 (`slots.isEmpty`). Every
    /// call site that mints a slot ahead of the window meant to host it can
    /// end without one — `reclaimsMintedSlot` names them, and the Spaces strip
    /// of a shadow window was a further one that minted with no failure to
    /// pair against — and a single shell left behind by any of them made this
    /// predicate false for the rest of the run: every later Dock reopen
    /// bypassed the windowless path and fell back to Chromium's own handler,
    /// which lands on the wrong Space. Only a restart cleared it. Asking
    /// whether any slot still HOLDS — or is owed — a window costs the same and
    /// cannot be latched that way, whoever mints the next shell.
    ///
    /// `hasEverHostedSlotWindow` leaves the hidden-login-item first click to
    /// Chromium's session restore, and `liveNonShadowWindowCount` is what
    /// "windowless" means for the windows that live outside slots. The fourth
    /// input, `isInSilentLaunch`, takes the silent launch's first wake from
    /// Chromium: it skipped that launch's cold start, and its reopen restores
    /// nothing once the Phi Chat window exists (chromium ADR 0019).
    static func isWindowlessWithHostedSlots(
        hasEverHostedSlotWindow: Bool,
        slots: [(hostsWindow: Bool, awaitsSpawnedWindow: Bool)],
        liveNonShadowWindowCount: Int,
        isInSilentLaunch: Bool
    ) -> Bool {
        (hasEverHostedSlotWindow || isInSilentLaunch)
            && !slots.contains(where: slotHoldsOrAwaitsWindow)
            && liveNonShadowWindowCount == 0
    }

    /// The second input of `isWindowlessWithHostedSlots`, read off the live
    /// registry. One expression, not two, for the reason the third input gives
    /// below: the refusal line reports this input too, and a second spelling
    /// of it would drift from the predicate.
    private var slotOccupancy: [(hostsWindow: Bool, awaitsSpawnedWindow: Bool)] {
        userSlots.map { (hostsWindow: !$0.windowsBySpaceId.isEmpty,
                     awaitsSpawnedWindow: $0.hasSpawnInFlight) }
    }

    /// The third input of `isWindowlessWithHostedSlots`, counted rather than
    /// merely tested so the log line that reports a refusal can name it. One
    /// expression, not two: a second spelling of the same rule would drift
    /// from the predicate, and the drifted line would misattribute the refusal
    /// — the one thing that line exists to say.
    private var liveNonShadowWindowCount: Int { liveNonShadowWindows.count }

    private var liveNonShadowWindows: [BrowserWindowController] {
        BrowserWindowControllersManager.shared.getAllWindows()
            .filter {
                $0.slot?.isAthenaSidebarHidden != true
                    && $0.browserType != .shadow
                    && $0.browserType != .kiosk
                    && $0.browserType != .kioskIncognito
            }
    }

    /// Opens a single plain window on the persisted last-active Space — the
    /// windowless-reopen behavior when session restore is off, and the fallback
    /// when a restore turns up nothing. Returns false (declining the reopen)
    /// when no Space resolves, so Chromium's own handler runs.
    ///
    /// `restoreProducedNoWindow` is the settled reopen's anomaly quadrant (see
    /// `reopenSettleOutcome`), and the only one where this window may claim a
    /// saved entry instead of standing alone — see `reopenFallbackWindowPlan`.
    /// Every other caller leaves it false and gets exactly today's plain spawn.
    ///
    /// `onSettled` runs once, a turn after the window registers or its spawn
    /// fails, or after `sessionRestoreWatchdogDeadline` when neither is
    /// reported; its argument names which. It never runs when this returns
    /// false.
    @discardableResult
    private func spawnPersistedSpaceWindow(
        restoreProducedNoWindow: Bool = false,
        onSettled: ((_ outcome: String) -> Void)? = nil
    ) -> Bool {
        // Same resolution shape as `handleSpacesUpdate`'s fallback: the
        // persisted id when it names a live, automatically-switchable Space,
        // else the first such Space. `activate` refuses unknown spaceIds, so
        // an unvalidated stale id would silently spawn nothing.
        let resolved: String? = {
            if let persisted = persistedActiveSpaceId,
               let model = spaces.first(where: { $0.spaceId == persisted }),
               isAutomaticSwitchTarget(model) {
                return persisted
            }
            return (spaces.first(where: isAutomaticSwitchTarget) ?? spaces.first)?.spaceId
        }()
        guard let spaceId = resolved else { return false }
        // Same landing rule as the classifier (`classifyRestoreWindows`) — the
        // marked entry, else entry 0 for a record written before the marker —
        // with what the last landed write named ahead of both.
        //
        // Which of the two answers this is depends on how the reopen got here,
        // and all three ways are live. The UNARMED reopen (session restore off)
        // comes straight here without reloading, so its markers still describe
        // the previous session and the recorded index is the current answer.
        // The two ARMED ways in — nothing restorable, and the settle that owes
        // the user a window — have just reloaded the record, which clears the
        // recorded index, so they read the markers exactly as they always did.
        // See `landingRestoreIndex` for why the reload cannot be undone by a
        // write in between, and for the one shape where it can.
        let landingIndex = Self.reopenLandingEntryIndex(
            recordedByLastWrite: landingRestoreIndex,
            markedEntryIndex: restoreEntries.firstIndex(where: \.isLandingEntry),
            entryCount: restoreEntries.count)
        // Names the entry as well as the Space, because WHICH entry this leg
        // reads is half of where the window lands: the geometry it spawns on
        // comes from that entry alone, and the marker loaded at launch and the
        // one the last write recorded can name different ones
        // (`reopenLandingEntryIndex`). Without the index a round that came back
        // on the right rect cannot be told from one that read the wrong entry
        // and happened to agree — which is the whole difference this line has
        // to make legible. Pairs with `seeded from the saved entry`, which
        // reports the rect that entry handed over.
        AppLogInfo("[SpaceManager] windowless reopen — spawning persisted Space \(spaceId) from entry \(landingIndex.map(String.init) ?? "none")")
        let plan = Self.reopenFallbackWindowPlan(
            reopenArmedLazyRestore: lastReopenArmedLazyRestore,
            restoreProducedNoWindow: restoreProducedNoWindow,
            landingIndex: landingIndex,
            restoreEntryCount: restoreEntries.count,
            landingEntryActiveSpaceId: landingIndex
                .map { restoreEntries[$0].activeSpaceId } ?? nil,
            spawnSpaceId: spaceId,
            spawnSpaceIsAutomaticSwitchTarget: spaces
                .first(where: { $0.spaceId == spaceId })
                .map(isAutomaticSwitchTarget) ?? false,
            spawnSpaceSurfacedByAnotherSlot: slots.contains {
                $0.windowController(for: spaceId) != nil
            })
        let claimedIndex: Int?
        let slot: SpaceWindowSlot
        switch plan {
        case .claimLandingEntry(let index):
            // The same claim the cold-start repair makes for an entry whose
            // saved window never arrived (`performColdStartRepair`), and the
            // same primitive: `slotForRestoreIndex` binds the entry to this
            // slot, which is what lets the entry's parked siblings materialize
            // into it on a later Space switch instead of spawning empty
            // (REQUIREMENTS R5).
            AppLogInfo("[SpaceManager] windowless reopen — the restore produced no window; claiming saved entry \(index) for the spawn on Space \(spaceId)")
            claimedIndex = index
            slot = slotForRestoreIndex(index, fallbackSpaceId: spaceId)
        case .plainSpawn:
            claimedIndex = nil
            slot = createSlot(initialSpaceId: spaceId)
            // The claim leg inherits the entry's geometry through
            // `slotForRestoreIndex`. A plain spawn takes over no entry, so it
            // seeds from the landing entry directly: the group that was last on
            // screen is where the one window this reopen owes the user belongs,
            // whichever Space it ends up landing on. A record with no entry to
            // land on seeds nothing, and the spawn is placed exactly as it is
            // today.
            if let landingIndex {
                slot.seedRememberedGeometry(frame: restoreEntries[landingIndex].frame)
            }
        }
        // `activate` promises neither callback exactly once: a transition
        // replaced mid-spawn reports nothing, a dormant repeat reports both.
        // Hence the guard, and the deadline for "nothing". A turn later, so
        // the caller never runs inside the spawn.
        //
        // Not animated when someone waits: a fresh slot has nothing to slide
        // from either way, and without a transition the cold path settles
        // once the spawn has also seeded its first tab rather than inside
        // the window's registration. The caller then queues behind that
        // tab's arrival in `BrowserState`; ahead of it, an `activate` of this
        // Space reads the window as empty and seeds a second New Tab. That
        // also leaves the deadline nearly nothing to cover, so it can be as
        // long as the restore's own: one that fired mid-spawn would run the
        // caller into the very collision it waits to avoid.
        var settled = false
        let settleOnce = { (outcome: String) in
            guard !settled, let onSettled else { return }
            settled = true
            DispatchQueue.main.async { onSettled(outcome) }
        }
        if onSettled != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionRestoreWatchdogDeadline) {
                settleOnce("not reported within \(Self.sessionRestoreWatchdogDeadline)s")
            }
        }
        slot.activate(
            spaceId: spaceId,
            animated: onSettled == nil,
            onActivationFailed: { [weak self] in
                defer { settleOnce("failed") }
                guard let self else { return }
                // Order is load-bearing, and this is the same order
                // `performColdStartRepair` unwinds its own claim in. The
                // binding dropped here is what scopes `parkedGhostEntries(for:)`
                // to the claimed entry, and `removeSlot` resolves that set as
                // its FIRST step and can go on to destroy every ghost in it.
                // Unbind first and the set is empty, so that path is
                // structurally out of reach; unbind after and the only thing
                // standing between a failed spawn and the user's saved sibling
                // Spaces is the persist gate's refusal to write an empty
                // snapshot. Identity-checked for the same reason it is there: a
                // window that claimed this entry in the gap owns the binding
                // now.
                if let claimedIndex,
                   self.restoredSlotsByIndex[claimedIndex] === slot {
                    self.restoredSlotsByIndex.removeValue(forKey: claimedIndex)
                }
                // Paired per `reclaimMintedSlot`, and pointedly here: a mint
                // stranded on THIS path disables the very guard that routed the
                // reopen into it.
                _ = self.reclaimMintedSlot(slot, mintedForThisAttempt: true)
            },
            onSwapSettled: { settleOnce("registered") })
        return true
    }

    /// Whether the fallback window a settled reopen owes the user may take
    /// over the saved entry it stands for, or has to stand alone as it always
    /// did.
    ///
    /// Standing alone is what leaves the entry's parked siblings unreachable:
    /// they are scoped to the entry (`parkedGhostEntries`), so a slot that
    /// claimed nothing materializes nothing, and switching to one of those
    /// Spaces opens an empty window while the saved one stays in the session
    /// file. Claiming is the cold-start repair's answer to the same shape, and
    /// this is that answer's third call site rather than a second rule.
    ///
    /// The armed-reopen input is read explicitly rather than inferred from
    /// `restoreProducedNoWindow`: `reopenSettleOutcome` does not consult the
    /// latch, so "no window arrived" alone would also cover an UNARMED reopen
    /// — the switch off, an older framework, a record with nothing to gate —
    /// and REQUIREMENTS D10 keeps that leg exactly as it is today. An
    /// invariant nobody wrote down is not what that promise may rest on.
    ///
    /// The three guards below the latch mirror `performColdStartRepair`'s
    /// screening, one for one. The Space equality is the load-bearing one
    /// here: claiming an entry that describes a different window group would
    /// hand this window that group's ghosts (ticket 26's (entry, Space)
    /// ownership). The last one — another slot already surfacing the Space —
    /// is constant-true on this leg, since the branch is only reached while no
    /// slot holds a window at all (`isWindowlessWithHostedSlots`) and a slot
    /// with no window surfaces no Space; it is kept because it costs nothing
    /// and is the shape the cold-start leg screens with, and it must NOT be
    /// read as this leg's safety: that comes from no slot holding a window,
    /// plus the Space equality. Pure and static so the rule is pinned by
    /// table.
    enum ReopenFallbackWindowPlan: Equatable {
        /// Take over the saved entry at this index — its parked siblings
        /// become materializable into the spawned window's slot.
        case claimLandingEntry(index: Int)
        /// Stand alone, exactly as this spawn always has.
        case plainSpawn
    }

    static func reopenFallbackWindowPlan(
        reopenArmedLazyRestore: Bool,
        restoreProducedNoWindow: Bool,
        landingIndex: Int?,
        restoreEntryCount: Int,
        landingEntryActiveSpaceId: String?,
        spawnSpaceId: String,
        spawnSpaceIsAutomaticSwitchTarget: Bool,
        spawnSpaceSurfacedByAnotherSlot: Bool
    ) -> ReopenFallbackWindowPlan {
        guard reopenArmedLazyRestore, restoreProducedNoWindow,
              let landingIndex, landingIndex >= 0,
              landingIndex < restoreEntryCount,
              let landingEntryActiveSpaceId,
              landingEntryActiveSpaceId == spawnSpaceId,
              spawnSpaceIsAutomaticSwitchTarget,
              !spawnSpaceSurfacedByAnotherSlot
        else { return .plainSpawn }
        return .claimLandingEntry(index: landingIndex)
    }

    /// What a windowless reopen does once every profile's restore has settled.
    enum ReopenSettleOutcome: Equatable {
        /// Open a plain window on the persisted Space.
        ///
        /// `restoreProducedNoWindow` separates the two ways of arriving here:
        /// the ordinary "nothing was restorable", and the fault below — a
        /// restore that reported a replay and still put no window on screen,
        /// the one worth a loud line in the log bundle. Carried rather than
        /// re-derived at the call site so a test pins which quadrant is the
        /// anomaly, the way `SessionRestoreWatchdogOutcome` carries
        /// `writesSnapshot`.
        case spawnPersistedSpaceWindow(restoreProducedNoWindow: Bool)
        /// Re-point the slots whose active Space did not come back.
        case repairSlotsWithAbsentActiveSpace
    }

    /// Whether the settled reopen produced a usable layout, or owes the user a
    /// window.
    ///
    /// `restoredAnyWindow` is not that answer. Its contract (bridge header,
    /// verbatim) is "whether any profile started a replay, not whether a
    /// window appeared", and the two diverge the moment every window of the
    /// session parks: chromium's eager filter is a reverse whitelist, so an
    /// eager set naming ids the session file no longer holds matches nothing
    /// and parks EVERY window rather than none. That run takes the
    /// all-parked early return, reports success, and hands this side a settled
    /// restore with no window in it.
    ///
    /// Deciding on `restoredAnyWindow` alone sent that case to
    /// `repairSlotsWithAbsentActiveSpace`, which walks `slots` — none of them
    /// holding a window, so it did nothing, and nothing had changed by the next
    /// Dock click either:
    /// same snapshot, same stale eager set, same zero windows. The user's tabs
    /// were never lost, but only a restart brought a window back.
    ///
    /// So the second input asks whether a window actually ARRIVED, and asks it
    /// with the very guard that routed the reopen here
    /// (`isWindowlessWithHostedSlots`) rather than a second predicate that
    /// could drift from it. Sound to read at this point precisely because of
    /// the completion's contract: no restored window can appear after it runs.
    ///
    /// `restoredAnyWindow == false` keeps spawning either way. That half
    /// predates this rule and is left exactly as it was — a window that turned
    /// up from somewhere else in the gap is not a reason to withhold the one
    /// the reopen owes the user. Pure and static so the rule is pinned by
    /// table.
    static func reopenSettleOutcome(restoredAnyWindow: Bool,
                                    isStillWindowless: Bool) -> ReopenSettleOutcome {
        guard restoredAnyWindow else {
            return .spawnPersistedSpaceWindow(restoreProducedNoWindow: false)
        }
        return isStillWindowless
            ? .spawnPersistedSpaceWindow(restoreProducedNoWindow: true)
            : .repairSlotsWithAbsentActiveSpace
    }

    /// Re-arms the persisted slot snapshot and asks Chromium to restore every
    /// last-active profile's session, mirroring a cold start. Marks a restore
    /// in flight until Chromium reports every profile's restore has settled
    /// (windows and tabs created, or skipped/refused); if nothing was
    /// restorable it falls back to a plain window. Returns true (handled).
    @discardableResult
    private func beginWindowlessSessionRestore() -> Bool {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            // No bridge to drive the restore; still open something.
            let spawned = spawnPersistedSpaceWindow()
            releaseOpensWaitingForRestore(exit: "no bridge")
            return spawned
        }
        // Re-arm the snapshot with the `restoredFromWindowId == 0` reattach
        // fallback disarmed — see `loadRestoreSnapshot(armReattachDeadline:)` for
        // why a mid-session re-arm must not arm it.
        loadRestoreSnapshot(armReattachDeadline: false)
        // Immediately — before Chromium is asked for anything, and before the
        // main thread disappears into the replay for the next second and a
        // half. It is not free: building and ordering in the windows measured
        // 40-50ms on a six-Space reopen, which pushes the first restored window
        // out by the same amount (the replay itself was unchanged). That is one
        // of the two prices of the feature, and part of the reason it is a
        // switch — the other is what the loading window costs while it is up,
        // see `ReopenLoadingWindow.featureEnabledKey`.
        showReopenLoadingWindows()
        isSessionRestoreInFlight = true
        sessionRestoreInFlightSince = DispatchTime.now()
        // Both transitions are logged because snapshot persistence is frozen
        // between them: a completion that never arrives leaves an app that
        // looks entirely normal and silently never records its layout again,
        // and this pair is the only way to see that from a log bundle.
        AppLogInfo("[SpaceManager] windowless reopen — session restore in flight (snapshot writes deferred)")
        armSessionRestoreWatchdog()
        // Name the last-active Space's profile so Chromium replays it first:
        // its window is the one revealed the moment its own snapshot lands
        // (`frontRestoredWindowOnSnapshotApplied`), so it must not queue
        // behind sibling profiles' synchronous replays. Order only — every
        // profile still restores immediately; nil (unknown Space/profile)
        // keeps the stored order.
        let preferredProfileId = persistedActiveSpaceId
            .flatMap { boundProfileId(forSpaceId: $0) }
        // The lazy switch decides how much of the group comes back NOW:
        // armed, only the classifier's eager set replays and the rest park
        // as ghosts — recorded this tick, after `loadRestoreSnapshot` above
        // cleared the previous reopen's records. nil keeps the legacy full
        // replay: switch off, an older framework, or a classification that
        // would park nothing anyway.
        requestChromiumSessionRestore(
            bridge,
            preferredProfileId: preferredProfileId,
            restorePlan: armLazyRestoreForReopen(bridge)
        ) { [weak self] restoredAnyWindow, parkedGhostReceipt in
            DispatchQueue.main.async {
                guard let self else { return }
                // First, and ahead of the snapshot write below: what this
                // reopen predicted it parked is a guess made before Chromium
                // was asked for anything, and the receipt is what Chromium
                // actually holds. Nil only on the legacy paths, which park
                // nothing and so leave the (empty) records alone.
                if let parkedGhostReceipt {
                    self.applyParkedGhostReceipt(parkedGhostReceipt)
                }
                // Every profile's restore has settled: started replays have
                // finished creating their windows and tabs, skipped or refused
                // profiles settled immediately. Both races the flag guards
                // against are over — the session-commit race, and the old
                // attempted-to-settled gap in which a second Dock click
                // re-began a restore that could only be refused (every profile
                // still mid-replay), reported restoredAny=false, and spawned a
                // stray plain window, while a windowless Cmd+N slipped past
                // `AppController`'s drop gate into the same replay.
                // Still clear here rather than on window arrival: a restore can
                // produce a window that claims no snapshot entry at all (an
                // emptied session's stand-in window claims by profile, and no
                // entry need match its profile), so clearing on arrival could
                // wedge the flag on. This completion is guaranteed to run
                // (every per-profile terminal — settled, skipped, refused, or
                // failed — signals the Chromium barrier), so the flag can
                // never get stuck.
                // Ahead of the two branches below, so an ordinary reopen has
                // persisted before either can run. The branches only fire when
                // the reopen did not produce a usable layout, and each writes
                // again on its own — a second write in a case that is already
                // the unusual one, which is the cheaper trade than holding the
                // transaction open across a spawn.
                self.endSessionRestoreTransaction(restoredAnyWindow: restoredAnyWindow)
                switch Self.reopenSettleOutcome(
                    restoredAnyWindow: restoredAnyWindow,
                    isStillWindowless: self.isWindowlessWithHostedSlots
                ) {
                case .spawnPersistedSpaceWindow(let restoreProducedNoWindow):
                    // Nothing restorable, or nothing that made it to screen:
                    // open a plain window. The quadrant is carried into the
                    // spawn because it decides one more thing there — whether
                    // that window may claim the saved entry it stands for
                    // (`reopenFallbackWindowPlan`).
                    // Raised before the call, so a settle reported from
                    // inside it cannot be overwritten afterwards.
                    self.isAwaitingRestoreFallbackWindow = true
                    let spawned = self.spawnPersistedSpaceWindow(
                        restoreProducedNoWindow: restoreProducedNoWindow,
                        onSettled: { [weak self] outcome in
                            self?.isAwaitingRestoreFallbackWindow = false
                            self?.releaseOpensWaitingForRestore(exit: "fallback window \(outcome)")
                        })
                    if !spawned {
                        self.isAwaitingRestoreFallbackWindow = false
                    }
                    if restoreProducedNoWindow {
                        // Loud, and the only trace this leaves: the restore
                        // succeeded on chromium's terms while not one window
                        // reached this side. Without the spawn above the Dock
                        // click did nothing at all, and so did every later one.
                        // Reported AFTER the attempt because the spawn can
                        // decline (no Space resolves) — a bundle that read the
                        // intent as the result would send its reader down the
                        // wrong branch of the triage this line exists for.
                        AppLogError("[SpaceManager] windowless reopen — the restore reported a replay but no window arrived; plain-window spawn \(spawned ? "requested" : "DECLINED, no Space resolved")")
                    }
                case .repairSlotsWithAbsentActiveSpace:
                    self.repairSlotsWithAbsentActiveSpace()
                }
                // Every window this reopen was going to produce now exists, so
                // the forced placement has nothing left to place and must stop
                // applying before a later spawn wants to position its own
                // window. The loading windows are a separate question, and a
                // slower one: they sit under the restored windows, so they are
                // torn down on whatever conservative deadline
                // `ReopenLoadingHandoff` names rather than here. Guaranteed to
                // run (every per-profile terminal signals the Chromium barrier,
                // see above).
                self.endReopenLoadingPlacements()
                self.recordReopenLoadingHandoff(.restoreSettled)
                // Last: a held open must find the repaired slots above, and
                // must not be pulled onto a loading window's forced frame. A
                // fallback window lands a turn later at the earliest, and an
                // open run before it activates that Space again and is refused
                // as a repeat spawn, so its opens wait for it instead.
                if !self.isAwaitingRestoreFallbackWindow {
                    self.releaseOpensWaitingForRestore(exit: "restore settled")
                }
            }
        }
        return true
    }

    /// What Chromium reports it ACTUALLY parked once a reopen settles — the
    /// answer this side replaces its own prediction with.
    ///
    /// The prediction (`armLazyRestoreForReopen`) is written before Chromium
    /// is asked for anything and is never checked afterwards, so every reason
    /// the slot snapshot and the session file can disagree ends as a park
    /// record naming a window Chromium does not hold. That record is what
    /// tells a Space switch to materialize, and the failure surfaces to the
    /// user as "the saved window is gone".
    struct ChromiumParkedGhostReceipt {
        /// Profile directory basename → previous-session window ids parked
        /// for it. The whole ghost registry, not just what this reopen
        /// diverted: a profile this reopen never replayed still carries the
        /// windows an earlier reopen parked for it.
        let windowIdsByProfileId: [String: [Int]]
        /// Chromium armed a non-empty eager set and matched none of it: the
        /// ids named windows the session file no longer holds, so its
        /// reverse whitelist parked every window and handed back none.
        let eagerFilterMatchedNothing: Bool

        var windowIds: Set<Int> { Set(windowIdsByProfileId.values.joined()) }
    }

    /// Sends the reopen's restore request over the bridge. A non-nil
    /// `eagerWindowIds` asks for the lazy-restore eager filter — only those
    /// previous-session windows rebuild now, the rest park as ghosts — and is
    /// honored only when the loaded Phi Framework knows the receipt selector.
    /// An older framework falls back to the legacy full-restore selector,
    /// every window rebuilding and nothing parking, which is the safe side of
    /// a framework/client version skew (the caller-side mirror of the
    /// coordinator's legacy mainBrowserWindowCreated entry points). nil always
    /// takes the legacy selector.
    ///
    /// The receipt is nil on both legacy paths, and it means "no answer", not
    /// "nothing parked": nothing was asked to park either way, so the caller
    /// leaves its records alone.
    private func requestChromiumSessionRestore(
        _ bridge: PhiChromiumBridgeProtocol,
        preferredProfileId: String?,
        restorePlan: ArmedRestorePlan?,
        completion: @escaping (Bool, ChromiumParkedGhostReceipt?) -> Void
    ) {
        let receiptSelector = #selector(PhiChromiumBridgeProtocol
            .restorePreviousSession(withPreferredProfile:eagerWindowIds:parkedCompletion:))
        let planSelector = #selector(PhiChromiumBridgeProtocol
            .restorePreviousSession(withPreferredProfile:restorePlan:parkedCompletion:))
        if let restorePlan {
            let parkedCompletion = { (restoredAnyWindow: Bool,
                                      parked: [String: [NSNumber]],
                                      matchedNothing: Bool) in
                completion(restoredAnyWindow, ChromiumParkedGhostReceipt(
                    windowIdsByProfileId: parked.mapValues { $0.map(\.intValue) },
                    eagerFilterMatchedNothing: matchedNothing))
            }
            if bridge.responds(to: planSelector) {
                bridge.restorePreviousSession(
                    withPreferredProfile: preferredProfileId,
                    restorePlan: restorePlan.wireDictionary,
                    parkedCompletion: parkedCompletion
                )
                return
            }
            if bridge.responds(to: receiptSelector) {
                // A framework that reports a receipt but predates the plan:
                // arm with the eager set alone. The closed groups park as
                // they always did on that framework — nothing regresses,
                // cmd+shift+t just cannot bring them back there either.
                AppLogWarn("[SpaceManager] restore-plan selector unavailable (older framework) — closed groups park as before")
                bridge.restorePreviousSession(
                    withPreferredProfile: preferredProfileId,
                    eagerWindowIds: restorePlan.eagerWindowIds,
                    parkedCompletion: parkedCompletion
                )
                return
            }
            // Not silent: an eager set was asked for and cannot be honored.
            // Parking without a receipt is what this ticket removed, so the
            // fallback is a full restore rather than a predicted park set.
            AppLogWarn("[SpaceManager] park-receipt selector unavailable (older framework) — restoring everything")
        }
        bridge.restorePreviousSession(
            withPreferredProfile: preferredProfileId,
            completion: { completion($0, nil) }
        )
    }

    /// Replaces the reopen's PREDICTED park set with what Chromium reports it
    /// actually parked. Not a merge: the prediction has no authority at all
    /// once the receipt is in, and every way the two can disagree is a way
    /// the prediction was wrong.
    ///
    /// `windowId → spaceId` is the one thing the receipt cannot carry — only
    /// the slot snapshot knows it — so each reported window is mapped back
    /// through the prediction and, failing that, the snapshot's own window
    /// maps. A window neither can place is a real parked window with no Space
    /// to reach it from; it is reported and left where it is, because it
    /// still lives in the session file and the next unfiltered restore hands
    /// it back as an ordinary window, while dropping it would destroy those
    /// tabs for good. The exceptions are windows nothing can ever claim
    /// (`dropUnmappedGhosts`): those of a profile no Space is bound to, and,
    /// on the cold start right after a user-data import
    /// (`retiringImportSupersededGhosts`), every one — the user chose to
    /// replace that session with the backup's Spaces.
    ///
    /// Must run BEFORE `endSessionRestoreTransaction`: that is the write
    /// which folds the park records into the persisted snapshot, and it has
    /// to fold the receipt rather than the prediction.
    private func applyParkedGhostReceipt(_ receipt: ChromiumParkedGhostReceipt,
                                         retiringImportSupersededGhosts: Bool = false) {
        let snapshotSpaceIdsByWindowId = restoreEntries
            .reduce(into: [Int: String]()) { merged, entry in
                // First wins on a (corrupt) duplicate, the same rule
                // `classifyRestoreWindows` applies across slots.
                merged.merge(entry.windowMap) { first, _ in first }
            }
        let reconciliation = Self.reconcileGhostReceipt(
            receiptWindowIds: receipt.windowIds,
            predicted: parkedGhostSpaceIdsByWindowId,
            snapshotSpaceIdsByWindowId: snapshotSpaceIdsByWindowId)
        // Retired through the ordinary path so the unclaimed restore index
        // leaves with the park entry, exactly as a materialization or an
        // invalidation retires them.
        for windowId in reconciliation.unparked {
            consumeParkedGhost(windowId: windowId)
        }
        parkedGhostSpaceIdsByWindowId = reconciliation.parkedGhostSpaceIdsByWindowId
        AppLogInfo("[SpaceManager] ghost receipt: chromium parked \(receipt.windowIds.count) window(s) across \(receipt.windowIdsByProfileId.count) profile(s); \(parkedGhostSpaceIdsByWindowId.count) recorded")
        if !reconciliation.unparked.isEmpty {
            // The divergence that used to reach the user as "the saved
            // window is gone": predicted parked, never actually parked.
            AppLogWarn("[SpaceManager] ghost receipt: dropped \(reconciliation.unparked.count) predicted ghost(s) chromium never parked \(reconciliation.unparked)")
        }
        var retired = dropUnmappedGhosts(
            reconciliation.unmapped, windowIdsByProfileId: receipt.windowIdsByProfileId,
            reason: "ghost receipt"
        ) { profileId in
            hasNoSpace(boundTo: profileId) ? "profile \(profileId), which no Space uses" : nil
        }
        // An empty record maps nothing, so every parked window would read as
        // unmapped; only a loaded snapshot can say a window has no Space.
        if retiringImportSupersededGhosts, !restoreEntries.isEmpty {
            let remaining = reconciliation.unmapped.filter { !retired.contains($0) }
            retired.formUnion(dropUnmappedGhosts(
                remaining, windowIdsByProfileId: receipt.windowIdsByProfileId,
                reason: "ghost receipt after user-data import"
            ) { profileId in
                "profile \(profileId), saved before the import"
            })
        }
        let unmapped = reconciliation.unmapped.filter { !retired.contains($0) }
        if !unmapped.isEmpty {
            AppLogError("[SpaceManager] ghost receipt: chromium parked \(unmapped.count) window(s) no Space maps to \(unmapped) — unreachable until the next full restore brings them back")
        }
        if receipt.eagerFilterMatchedNothing {
            AppLogError("[SpaceManager] ghost receipt: the eager set matched no saved window — every window parked and none came back")
        }
    }

    /// What a reopen's receipt does to the recorded park set. Pure and static
    /// so the rule is pinned by table (`LazySpaceRestoreWiringTests`).
    struct GhostReceiptReconciliation: Equatable {
        /// The record that REPLACES the prediction: every window Chromium
        /// reports parked that this side can still map to a Space.
        let parkedGhostSpaceIdsByWindowId: [Int: String]
        /// Predicted parked and absent from the receipt — Chromium never
        /// parked them (the window was not in the session file, its profile
        /// never replayed, the arming was refused). Retiring them is what
        /// keeps a Space switch from being routed to a materialization that
        /// can only fail. Ascending.
        let unparked: [Int]
        /// Reported parked, but no Space maps to them. Ascending.
        let unmapped: [Int]
    }

    static func reconcileGhostReceipt(
        receiptWindowIds: Set<Int>,
        predicted: [Int: String],
        snapshotSpaceIdsByWindowId: [Int: String]
    ) -> GhostReceiptReconciliation {
        var parked: [Int: String] = [:]
        var unmapped: [Int] = []
        for windowId in receiptWindowIds {
            if let spaceId = predicted[windowId]
                ?? snapshotSpaceIdsByWindowId[windowId] {
                parked[windowId] = spaceId
            } else {
                unmapped.append(windowId)
            }
        }
        return GhostReceiptReconciliation(
            parkedGhostSpaceIdsByWindowId: parked,
            unparked: predicted.keys.filter { !receiptWindowIds.contains($0) }.sorted(),
            unmapped: unmapped.sorted())
    }

    /// Ends the reopen's restore transaction: the live layout is trustworthy
    /// again, and the one snapshot write the whole transaction was deferring
    /// lands now.
    ///
    /// The two halves are one method rather than two adjacent statements
    /// because splitting them is silent and total: clear the flag without
    /// writing and the reopen never persists at all — for the life of the
    /// process, since nothing else rewrites the record until the next layout
    /// change — while writing before the clear is a write that refuses itself
    /// (`mayPersistSlotsSnapshot`). Neither shows up in a test. Keeping them
    /// inseparable is the guard.
    ///
    /// Called once, from the completion that reports every profile settled.
    /// A reopen that never settles never calls it, and the last complete
    /// snapshot stands — which is the point of deferring in the first place.
    private func endSessionRestoreTransaction(restoredAnyWindow: Bool) {
        sessionRestoreWatchdog?.cancel()
        sessionRestoreWatchdog = nil
        isSessionRestoreInFlight = false
        AppLogInfo("[SpaceManager] windowless reopen — restore settled (restoredAnyWindow=\(restoredAnyWindow)); writing the slot snapshot")
        persistSlotsSnapshot()
        for slot in slots {
            slot.scheduleDormantReconcile()
        }
    }

    /// Arms the deadline that bounds the freeze. Re-arming replaces any
    /// previous one, so a reopen that somehow begins twice ends up with a
    /// single pending deadline rather than two.
    private func armSessionRestoreWatchdog() {
        sessionRestoreWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sessionRestoreWatchdog = nil
            let outcome = Self.sessionRestoreWatchdogOutcome(
                isSessionRestoreInFlight: self.isSessionRestoreInFlight)
            guard outcome.releasesFreeze else { return }
            // Loud on purpose: reaching this means the restore never reported
            // every profile settled, which is a Chromium-side fault this side
            // cannot see any other way.
            AppLogError("[SpaceManager] windowless reopen never settled within \(Self.sessionRestoreWatchdogDeadline)s — releasing the snapshot freeze without writing")
            self.isSessionRestoreInFlight = false
            self.releaseOpensWaitingForRestore(exit: "watchdog")
        }
        sessionRestoreWatchdog = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.sessionRestoreWatchdogDeadline, execute: work)
    }

    /// Puts a loading window on screen for every saved slot that qualifies,
    /// each on its own remembered frame. Called at the top of a windowless
    /// reopen's restore, before any Chromium work is requested.
    ///
    /// The frames come from the snapshot already clamped to the screens
    /// attached now (`loadRestoreSnapshot`), and the slot each entry reopens
    /// into is forced onto the same rect in `slotForRestoreIndex` — that
    /// pairing, not a prediction, is what makes the hand-off jump-free.
    private func showReopenLoadingWindows() {
        // The switch decides before anything is read or built — in particular
        // before the restore-preference read, which is a round trip into
        // Chromium — so a run with it off does no work here at all. It is also
        // passed into `shouldShow`, so the whole rule stays in the one place
        // that is testable rather than living half here and half there.
        let featureEnabled = ReopenLoadingWindow.isFeatureEnabled
        guard featureEnabled else { return }
        // A rapid second reopen re-enters with fresh entries and fresh indices;
        // nothing from the previous pass may outlive them.
        finishReopenLoadingRun()
        let sessionRestoreEnabled = SessionRestorePreference.isEnabled
        let isWindowlessReopen = isWindowlessWithHostedSlots
        for index in restoreEntries.indices {
            let entry = restoreEntries[index]
            guard ReopenLoadingWindow.shouldShow(
                featureEnabled: featureEnabled,
                sessionRestoreEnabled: sessionRestoreEnabled,
                isWindowlessReopen: isWindowlessReopen,
                snapshotFrame: entry.frame,
                slotWasFullScreen: entry.wasFullScreen
            ), let frame = entry.frame else { continue }
            // Everything the window is drawn from comes from the entry, which
            // read it off the window this one stands in for. The tint is the
            // exception and cannot be stored: it has to be resolved now, or a
            // theme changed while the app had no windows would be a stale
            // colour on the rect. Resolved only when there will be a band —
            // for a Space with a pinned theme it is a defaults read and a whole
            // `Theme` copy, on the one path this feature is measured on.
            let bandWidth = ReopenLoadingWindow.sidebarBandWidth(
                remembered: entry.sidebarWidth, inWindowOfWidth: frame.width)
            let window = ReopenLoadingWindow(
                frame: frame,
                sidebarWidth: entry.sidebarWidth,
                sidebarTint: bandWidth == nil
                    ? nil : sidebarTint(forSpaceId: entry.activeSpaceId),
                trafficLightOrigin: entry.trafficLightOrigin)
            // Regardless: the reopen runs during app activation, and waiting to
            // be frontmost the ordinary way would give up the head start this
            // window exists for.
            window.orderFrontRegardless()
            reopenLoadingWindowsByRestoreIndex[index] = window
            // What the snapshot supplied, not what the window did with it:
            // "the field was never recorded" and "it was recorded as zero" are
            // different states and a log bundle has to tell them apart. The
            // lights say `none` where this OS draws none at all, which is not
            // the same as falling back to the copied constant.
            let bandNote = entry.sidebarWidth
                .map { "\($0)->\(bandWidth.map(String.init(describing:)) ?? "none")" }
                ?? "unrecorded"
            let lightsNote = ReopenLoadingWindow
                .trafficLightOrigin(remembered: entry.trafficLightOrigin)
                .map { _ in entry.trafficLightOrigin == nil ? "copied" : "remembered" } ?? "none"
            // The one of the three that reports what the WINDOW did rather than
            // what the snapshot supplied, because unlike the band and the
            // lights the indicator has no snapshot input to report. The rate is
            // in the line because it is the only number here that costs
            // anything, so it is what a log bundle would need to show.
            let dotsNote = window.activityDots == nil
                ? "none" : "\(ReopenLoadingWindow.activityStepsPerSecond)/s"
            AppLogInfo("[SpaceManager] reopen: loading window shown at \(NSStringFromRect(frame)) band=\(bandNote) lights=\(lightsNote) dots=\(dotsNote)")
        }
        guard !reopenLoadingWindowsByRestoreIndex.isEmpty else { return }
        reopenLoadingRunActive = true
        let now = Date()
        let handoff = ReopenLoadingHandoff(startedAt: now)
        reopenLoadingHandoff = handoff
        applyReopenLoadingHandoff(handoff.reconsider(at: now))
    }

    /// Feeds the hand-off tracker a fact and acts on its answer.
    private func recordReopenLoadingHandoff(_ fact: ReopenLoadingHandoff.Fact) {
        guard let handoff = reopenLoadingHandoff else { return }
        applyReopenLoadingHandoff(handoff.record(fact, at: Date()))
    }

    private func applyReopenLoadingHandoff(_ outcome: ReopenLoadingHandoff.Outcome) {
        switch outcome {
        case .alreadyTornDown:
            break
        case .tearDown:
            finishReopenLoadingRun()
        case .wait(let seconds):
            let work = DispatchWorkItem { [weak self] in
                guard let self, let handoff = self.reopenLoadingHandoff else { return }
                self.applyReopenLoadingHandoff(handoff.reconsider(at: Date()))
            }
            reopenLoadingHandoffWait?.cancel()
            reopenLoadingHandoffWait = work
            // Late is harmless by construction: the loading window is under the
            // restored window by now, so the restore saturating the main thread
            // and pushing this out only delays something already invisible.
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    /// A restored window the user will actually see has registered into one of
    /// this reopen's slots. Reported by the slot rather than looked up, because
    /// only the slot knows whether the window it just took is the visible one
    /// or a concealed sibling.
    fileprivate func noteReopenLoadingHandoffWindowRegistered() {
        guard let handoff = reopenLoadingHandoff else { return }
        let outcome = handoff.record(.restoredWindowRegistered, at: Date())
        // This runs inside Chromium's synchronous window-created callback,
        // where the convention in this file is to defer anything that closes
        // windows or rewrites slot state by a turn (see
        // `pendingCloseOnReplacementBySpaceId`). Only the backstop can answer
        // `.tearDown` to a registration — a window arriving more than
        // `ReopenLoadingHandoff.backstop` after the loading windows went up —
        // and that is precisely the answer that must not run re-entrantly: it
        // would drop every slot's forced placement while the burst is still
        // delivering windows onto it.
        if case .tearDown = outcome {
            DispatchQueue.main.async { [weak self] in self?.finishReopenLoadingRun() }
            return
        }
        applyReopenLoadingHandoff(outcome)
    }

    /// Stops the slots forcing this reopen's remembered frame on windows that
    /// register from here on. Runs when the restore settles — every window this
    /// reopen promised anything about now exists — and deliberately NOT with
    /// the loading window teardown, which outlives it (see
    /// `ReopenLoadingHandoff`). Holding the override past the restore would
    /// drag a later, unrelated spawn onto the reopen rect.
    private func endReopenLoadingPlacements() {
        guard reopenLoadingRunActive else { return }
        for slot in slots {
            slot.endReopenPlacementOverride()
        }
    }

    /// Ends this reopen's loading-window hand-off: closes every loading window
    /// still up, here and on the slots, and drops any forced placement still in
    /// force. Idempotent, and a single flag test when the feature is off.
    private func finishReopenLoadingRun() {
        guard reopenLoadingRunActive else { return }
        reopenLoadingRunActive = false
        reopenLoadingHandoffWait?.cancel()
        reopenLoadingHandoffWait = nil
        reopenLoadingHandoff = nil
        for window in reopenLoadingWindowsByRestoreIndex.values {
            window.close()
        }
        reopenLoadingWindowsByRestoreIndex.removeAll()
        for slot in slots {
            slot.endReopenLoadingHandover()
        }
        AppLogInfo("[SpaceManager] reopen: loading window hand-off finished")
    }

    /// Makes every still-registered slot show the Space it says it is showing,
    /// once a reopen restore has settled.
    ///
    /// A slot is seeded with the Space its snapshot entry had visible, but that
    /// Space's window does not always come back: a window saved with an empty
    /// tab list is dropped when the session is read back, so a slot whose
    /// visible Space was left on a placeholder page restores its OTHER Spaces
    /// only. The slot then reports a Space that owns no window — its indicator,
    /// name and tint name one Space while the tabs on screen belong to another
    /// — and `reconcileRestoreVisibility` bails on every pass (it has no active
    /// window to front), so the restored windows stay concealed until the reveal
    /// ladder's blind catch-all surfaces all of them at once, seconds later.
    ///
    /// Per slot that owns windows but none for its active Space:
    ///   * the active Space can still be surfaced here → spawn its window
    ///     through the slot's own `activate`, so it registers back into THIS
    ///     slot (never a second one) and the windows already there stay hidden
    ///     siblings. This is what Chromium's own fallback window does for a
    ///     profile whose session held nothing restorable (see
    ///     `restoreFallbackWindowId`); doing it here too means the same user
    ///     gesture no longer gives two different results depending on whether
    ///     that profile happened to hold another restorable window.
    ///   * otherwise (the Space was deleted, or is an Incognito / agent Space
    ///     and never an automatic destination) → switch the slot to a Space
    ///     that did come back, taking the first present one in snapshot order.
    ///
    /// Driven by the restore-settled signal rather than the visibility
    /// reconcile's timed ladder: that ladder arms on every Dock reopen whether
    /// or not a restore runs, keeps ticking on slots already dropped from the
    /// registry, and its early ticks fire while a sibling profile's window is
    /// still legitimately in flight — repairing on one of those would freeze a
    /// transient into a permanent misplacement. Idempotent: a slot whose active
    /// Space owns a window is left alone, so this is a no-op whenever the
    /// fallback window above already brought that Space back.
    private func repairSlotsWithAbsentActiveSpace() {
        // The Spaces an automatic switch may land on: still in the store, and
        // neither Incognito nor agent-owned (both are deliberate destinations
        // only — see `isAutomaticSwitchTarget`). Screens the Space being brought
        // back AND the stand-in: the snapshot filters Incognito Spaces out of
        // its window map but not agent ones, so an agent Space can come back
        // with the rest of the slot.
        let switchTargetIds = Set(
            spaces.filter { isAutomaticSwitchTarget($0) }.map(\.spaceId)
        )
        for slot in slots {
            let presentSpaceIds = slot.spaceIdsWithWindow
            guard !slot.isTearingDown,
                  let activeId = slot.activeSpaceId,
                  !presentSpaceIds.isEmpty,
                  !presentSpaceIds.contains(activeId) else { continue }
            // Spawning the absent Space also needs its window to be owned by no
            // OTHER slot — a Space maps 1:1 to a Chromium window, so a second
            // window for it would put the same Space on screen twice.
            let ownedElsewhere = slots.contains {
                $0 !== slot && $0.windowController(for: activeId) != nil
            }
            let target: String
            if switchTargetIds.contains(activeId), !ownedElsewhere {
                AppLogInfo("[SpaceManager] restore settled: no window for slot's active Space \(activeId) — spawning it")
                target = activeId
            } else if let present = Self.firstPresentSpaceInSnapshotOrder(
                windowMaps: restoreEntries.map(\.windowMap),
                presentSpaceIds: presentSpaceIds.intersection(switchTargetIds)
            ) {
                // Snapshot order rather than the store-wide fallback the other
                // "the active Space went away" paths resolve to
                // (`handleSpacesUpdate`, `spawnPersistedSpaceWindow`): the
                // stand-in has to be a Space whose window is in THIS slot, and
                // the same one every time this state arises.
                AppLogInfo("[SpaceManager] restore settled: slot's active Space \(activeId) cannot be surfaced — showing restored Space \(present) instead")
                target = present
            } else {
                AppLogWarn("[SpaceManager] restore settled: slot's active Space \(activeId) cannot be surfaced and the snapshot names none of its restored Spaces — left as is")
                continue
            }
            slot.activate(spaceId: target, animated: false)
        }
    }

    /// If the app is windowless with a restorable history and the switch is on,
    /// begins a session restore so a subsequently-forwarded external link lands
    /// in the restored active window instead of a bare new one. A no-op when
    /// not eligible or a restore is already in flight; the caller then queues
    /// its URLs to forward once a window exists, unless nothing is bringing
    /// one (`mayForwardExternalOpenWithoutWindow`).
    func beginSessionRestoreForExternalOpenIfEligible() {
        guard isWindowlessWithHostedSlots, SessionRestorePreference.isEnabled,
              !isSessionRestoreInFlight else { return }
        beginWindowlessSessionRestore()
    }

    /// What the gate in front of a windowless open the user aimed at a Space
    /// does with that open (chromium ADR 0020).
    enum WindowlessOpenGate: Equatable {
        /// Run the open at once.
        case runNow
        /// Hold the open until the restore in flight settles.
        case waitForRestore
        /// Start the restore a Dock click starts, and hold the open until it
        /// settles.
        case beginRestoreAndWait
    }

    /// The rule behind `runAfterWindowlessRestore`. Pure and static so it is
    /// pinned by table (`WindowlessOpenRestoreGateTests`).
    ///
    /// A restore in flight holds the open even once a restored window exists:
    /// the target Space's window can arrive after the first one, and acting
    /// early opens a second window for that Space, while an armed lazy restore
    /// drops Space switches until it settles. Windowless is read off the
    /// slots, not off "about to mint a slot": with a leftover shell slot an
    /// entry never reaches its mint.
    static func windowlessOpenGate(isSessionRestoreInFlight: Bool,
                                   isWindowlessWithHostedSlots: Bool,
                                   isRestoreSwitchOn: Bool) -> WindowlessOpenGate {
        if isSessionRestoreInFlight { return .waitForRestore }
        return isWindowlessWithHostedSlots && isRestoreSwitchOn
            ? .beginRestoreAndWait : .runNow
    }

    /// Opens `runAfterWindowlessRestore` holds until the restore ends.
    private var opensWaitingForRestore: [() -> Void] = []

    /// True from a settle that spawned a fallback window until that window
    /// lands. Opens keep waiting meanwhile, as while the restore is in flight.
    private var isAwaitingRestoreFallbackWindow = false

    /// Runs `open`, an open the user aimed at a Space, once no windowless
    /// session restore is pending: at once when there is nothing to restore,
    /// otherwise after the restore in flight or after the one this starts,
    /// which is the restore a Dock click starts. `entry` names the caller in
    /// the log.
    ///
    /// A held open runs past this gate, so it never starts a second restore:
    /// released by the watchdog while still windowless, it takes its ordinary
    /// path (an existing slot, or a new one).
    func runAfterWindowlessRestore(entry: String, _ open: @escaping () -> Void) {
        switch Self.windowlessOpenGate(
            isSessionRestoreInFlight: isSessionRestoreInFlight
                || isAwaitingRestoreFallbackWindow,
            isWindowlessWithHostedSlots: isWindowlessWithHostedSlots,
            isRestoreSwitchOn: SessionRestorePreference.isEnabled) {
        case .runNow:
            open()
        case .waitForRestore:
            opensWaitingForRestore.append(open)
            AppLogInfo("[SpaceManager] \(entry) waits for the session restore in flight")
        case .beginRestoreAndWait:
            // Queued first: with no bridge the restore releases the queue
            // before it returns.
            opensWaitingForRestore.append(open)
            AppLogInfo("[SpaceManager] \(entry) while windowless — starting a session restore and waiting for it")
            beginWindowlessSessionRestore()
        }
    }

    /// Runs every open `runAfterWindowlessRestore` holds. Called from each way
    /// a windowless restore ends: it settles (or, when the settle spawned a
    /// fallback window, that window lands), its watchdog gives up, or there
    /// is no bridge to run it. A way that does not call it leaves its opens
    /// waiting for good. `exit` names the way in the log.
    private func releaseOpensWaitingForRestore(exit: String) {
        guard !opensWaitingForRestore.isEmpty else { return }
        let opens = opensWaitingForRestore
        // Cleared first, so an open is never run twice.
        opensWaitingForRestore.removeAll()
        AppLogInfo("[SpaceManager] releasing \(opens.count) open(s) that waited for the session restore (\(exit))")
        opens.forEach { $0() }
    }

    /// True when an external open has no window to wait for: the app is
    /// windowless and nothing is bringing a window back — no session restore
    /// in flight, no slot owed a spawned window — and it is neither quitting
    /// nor in a Guest-to-account transition. Forwarding the open is then what
    /// creates its window, so `AppController` forwards one that arrived with
    /// browser access at once instead of running out its retries. Until a
    /// process first hosts a slot window this reads true only in a silent
    /// launch (`isInSilentLaunch`): cold launch still waits for Chromium's
    /// startup window, while a silent launch has none coming, so with the
    /// restore switch off its link forwards at once.
    ///
    /// Logs its inputs when false, so a log bundle says why an open waited.
    var mayForwardExternalOpenWithoutWindow: Bool {
        let windowless = isWindowlessWithHostedSlots
        // The promotion flag lies inside the interaction block in the login
        // flow; it stays as a backstop for any path that sets it alone.
        let guestTransition = BrowserWindowControllersManager.shared
            .isGuestTransitionInteractionBlocked
            || ApplicationState.shared.isGuestAccountPromotionInProgress
        let mayForward = Self.mayForwardExternalOpenWithoutWindow(
            isWindowlessWithHostedSlots: windowless,
            isSessionRestoreInFlight: isSessionRestoreInFlight,
            isTerminating: isTerminating,
            isGuestTransitionInProgress: guestTransition)
        if !mayForward {
            AppLogDebug("[SpaceManager] external open waits for a window: windowless=\(windowless), hasEverHostedSlotWindow=\(hasEverHostedSlotWindow), inSilentLaunch=\(isInSilentLaunch), restoreInFlight=\(isSessionRestoreInFlight), terminating=\(isTerminating), guestTransition=\(guestTransition)")
        }
        return mayForward
    }

    /// The rule behind the property above. Pure and static so it is pinned by
    /// table.
    ///
    /// `isTerminating`: a window Chromium created for the open mid-quit could
    /// be saved into the session the next launch restores. The open is held
    /// as it was before the fix, and is usually dropped when the process exits
    /// before the retries run out. `isGuestTransitionInProgress`: the
    /// transition rebinds windows against its migration receipt, and a window
    /// built for the open meanwhile would carry Guest identifiers the receipt
    /// does not know. The open is deferred as it was before the fix: it lands
    /// in the window the transition reopens, or goes out on the retry timeout
    /// if the transition outlasts it.
    static func mayForwardExternalOpenWithoutWindow(
        isWindowlessWithHostedSlots: Bool,
        isSessionRestoreInFlight: Bool,
        isTerminating: Bool,
        isGuestTransitionInProgress: Bool
    ) -> Bool {
        isWindowlessWithHostedSlots && !isSessionRestoreInFlight && !isTerminating
            && !isGuestTransitionInProgress
    }

    /// Walks every slot looking for one that recorded a pending spawn
    /// intent for `windowId`. Returns the (slot, spaceId) pair on the first
    /// match; the slot consumes the intent as a side effect.
    ///
    /// Used by `PhiChromiumCoordinator.mainBrowserWindowCreated` to attach
    /// an arriving Chromium window to the slot that requested it — even if
    /// the user clicked away to a different Space between request and
    /// async callback.
    func claimPendingSpawn(forWindowId windowId: Int) -> (slot: SpaceWindowSlot, spaceId: String)? {
        for slot in slots {
            if let spaceId = slot.consumePendingSpawnSpaceId(forWindowId: windowId) {
                return (slot, spaceId)
            }
        }
        // Sync-callback fallback: the slot couldn't have recorded the
        // windowId-keyed intent yet because `mainBrowserWindowCreated`
        // fires inside `bridge.createBrowser` (see `currentSpawn` doc).
        if let ctx = currentSpawn, let slot = ctx.slot {
            // Stash the sidebar metadata against this windowId so
            // `slot.registerWindow` (which runs inside the controller init,
            // also inside `createBrowser`) finds it.
            slot.absorbCurrentSpawn(ctx: ctx, windowId: windowId)
            currentSpawn = nil
            return (slot, ctx.spaceId)
        }
        return nil
    }

    /// Looks a session-restored window up against the snapshot saved the
    /// last time this account had any window registered.
    /// `restoredFromWindowId` is the PREVIOUS session's windowId for the
    /// arriving window, reported by Chromium's session restore through the
    /// restore-aware `mainBrowserWindowCreated` variant (see
    /// `phi::ScopedRestoredFromWindowId` on the Chromium side). The
    /// current-run windowId is useless as a key here: it's allocated fresh
    /// every launch from a counter shared with tab ids, so it only matches
    /// the persisted snapshot by accident.
    ///
    /// When the previous-session windowId is present it is the exact key.
    /// When it is absent (`0`) — Chromium's multi-profile startup opens one
    /// *fresh* window per last-open profile, so those restored windows carry
    /// no previous id — the window is still reattached to its remembered macOS
    /// window (slot) by matching `profileId` against the saved snapshot, for a
    /// short grace period after launch (`restoreReattachDeadline`). This is
    /// what keeps Spaces that lived in one macOS window grouped as native tabs
    /// instead of each spawning a separate window. Outside the grace period a
    /// zero id never claims, so Cmd+N and other later Chromium-initiated
    /// windows can't be misclaimed by stale snapshot entries.
    ///
    /// `restoreFallbackWindowId` is the third shape: restore's own stand-in
    /// window for a profile whose session held nothing restorable. It also
    /// claims by profile, but needs no grace period — the id itself says the
    /// window is a restore product, which a user-opened window can never claim
    /// to be. Without it a reopened slot whose visible Space was emptied comes
    /// back split: this window mints its own slot, and the sibling profile's
    /// window seeds a second slot on a Space that never arrives.
    ///
    /// On a hit, returns the slot the previous session paired this window
    /// with — reusing the in-memory slot we already minted for a sibling
    /// window from the same saved slot, or creating a fresh one on first
    /// hit — together with the spaceId the window originally belonged to.
    /// The snapshot entry is consumed on claim: Chromium replays each saved
    /// window at most once, so any later lookup with the same id would be a
    /// stale match by definition.
    ///
    /// Used by `PhiChromiumCoordinator.mainBrowserWindowCreated` as the
    /// second-chance fallback after `claimPendingSpawn` misses: covers the
    /// cold-launch session-restore path where Chromium replays each saved
    /// window as a separate `mainBrowserWindowCreated` callback with no
    /// pending spawn intent. Without this hook every restored window
    /// would fall through to `keySlot.activeSpaceId` and collapse all
    /// tabs into that one Space.
    /// `arrivingWindowId` is the CURRENT-RUN id of the window being looked up,
    /// and it is write-only here: it keys the placement queue below and nothing
    /// else. Every other id in this body — `restoreIndexByWindowId`,
    /// `entry.windowMap`, `claimIndex`, the ranking tuple — is a
    /// PREVIOUS-session id from a numerically overlapping namespace, so letting
    /// this one reach any of them would silently claim by the wrong window.
    ///
    /// It is not consumed when no controller is built for the arrival (the
    /// coordinator's `canUseBrowser` gate): the entry then sits in the map for
    /// the slot's lifetime, keyed by a per-run id nothing else can present.
    func claimRestoredWindow(forRestoredFromWindowId restoredFromWindowId: Int,
                             profileId: String,
                             arrivingWindowId: Int) -> RestoredWindowClaim? {
        // Primary: exact previous-session windowId match. Positive ids only —
        // a SessionID is always positive, so both `0` and the reserved
        // `restoreFallbackWindowId` name a window that re-created no saved
        // window and must never be looked up as one.
        if restoredFromWindowId > 0,
           let index = restoreIndexByWindowId[restoredFromWindowId],
           index < restoreEntries.count,
           let spaceId = restoreEntries[index].windowMap[restoredFromWindowId] {
            restoreIndexByWindowId.removeValue(forKey: restoredFromWindowId)
            let entryActiveSpaceId = restoreEntries[index].activeSpaceId
            return RestoredWindowClaim(
                slot: slotForRestoreIndex(index, fallbackSpaceId: spaceId),
                spaceId: spaceId,
                matchedBy: .previousSessionWindowId,
                entryActiveSpaceId: entryActiveSpaceId)
        }
        // Fallback: reattach by PROFILE instead of by id. Open to the two window
        // shapes that carry no usable previous-session id:
        //
        //   * `restoreFallbackWindowId` — restore's own stand-in window for a
        //     profile whose session held nothing restorable. Self-identifying,
        //     so no grace period is consulted: a mid-session reopen leaves the
        //     deadline deliberately disarmed, and this window still has to find
        //     its slot.
        //   * `0` within the launch grace period — Chromium's multi-profile
        //     startup opens one fresh window per last-open profile.
        //
        // A NON-zero id that misses the primary lookup is a window genuinely not
        // in the snapshot (e.g. opened while the live count was below the
        // session peak, so the monotonic persist guard never recorded it). It
        // must NOT be reattached by profile to some stale closed slot — that
        // would surface it as a closed Space (and force fullscreen). Returning
        // nil lets the coordinator mint a fresh slot on the resolved Space.
        // With the restore switch off there are no restored windows to
        // reattach: the only zero-id window a cold launch produces is its
        // plain NTP window, and profile-matching it against a stale snapshot
        // entry would land it on the previous session's Space and inherit
        // that entry's fullscreen marker. Checked here rather than when the
        // snapshot loads: `bind(to:)` runs before Chromium is up, where the
        // preference read falls back to its enabled default.
        let claimsByProfile: Bool = {
            if restoredFromWindowId == Self.restoreFallbackWindowId { return true }
            guard restoredFromWindowId == 0,
                  let deadline = restoreReattachDeadline else { return false }
            return Date() < deadline
        }()
        guard claimsByProfile,
              SessionRestorePreference.isEnabled,
              !profileId.isEmpty else { return nil }
        // Which of the profile's unclaimed snapshot windows this one takes over
        // decides both the Space the user gets back and whose fullscreen marker
        // the slot inherits — and a profile can own several (two of its Spaces
        // surfaced from one slot, or Spaces sitting in different slots). Rank:
        // the window whose Space was the visible one in its own entry, then an
        // entry that holds the persisted last-active Space, then **snapshot
        // order** — saved slot order, then previous-session window id. A total
        // order, so the pick never depends on dictionary iteration order.
        //
        // Snapshot order is the project's single deterministic ordering over
        // snapshot windows: anything else that has to pick among a saved slot's
        // windows uses this one rather than inventing a near-synonym.
        let persistedActive = persistedActiveSpaceId
        // Windows this reopen parked are not candidates — see
        // `fallbackClaimIndex`.
        let claimIndex = Self.fallbackClaimIndex(
            restoreIndexByWindowId, parkedGhosts: parkedGhostSpaceIdsByWindowId)
        var candidates: [(key: (Int, Int, Int, Int),
                          index: Int, windowId: Int, spaceId: String)] = []
        for index in restoreEntries.indices {
            let entry = restoreEntries[index]
            let holdsPersistedActive = persistedActive.map {
                entry.windowMap.values.contains($0)
            } ?? false
            for (windowId, spaceId) in entry.windowMap {
                guard claimIndex[windowId] == index,
                      boundProfileId(forSpaceId: spaceId) == profileId else { continue }
                candidates.append((key: (spaceId == entry.activeSpaceId ? 0 : 1,
                                         holdsPersistedActive ? 0 : 1,
                                         index,
                                         windowId),
                                   index: index,
                                   windowId: windowId,
                                   spaceId: spaceId))
            }
        }
        guard let pick = candidates.min(by: { $0.key < $1.key }) else { return nil }
        restoreIndexByWindowId.removeValue(forKey: pick.windowId)
        let entryActiveSpaceId = restoreEntries[pick.index].activeSpaceId
        let slot = slotForRestoreIndex(pick.index, fallbackSpaceId: pick.spaceId)
        // Place restore's stand-in window on the group it just claimed. Queued
        // into the same per-window map a spawn uses, so placement stays one
        // route with one consumer (`registerWindow`, which runs later in this
        // same synchronous window-created callback — after the controller's own
        // ctor has re-applied Chromium's rect, and before the
        // post-construction `Show()`, which sets no bounds). Which arrivals
        // qualify is `restoredWindowPlacementFrame`'s rule, not this line's.
        //
        // Not a promise that every window in this slot ends up here: a slot
        // holding several Spaces enrolls them in one native tab group, and
        // `syncSlotTabGroup`'s `addTabbedWindow` makes the joiner adopt the
        // anchor's frame. A stand-in and a replayed sibling in one slot
        // therefore end up sharing whichever of the two registered as anchor —
        // which is the same single-frame-per-slot rule every other path here
        // already lives under.
        if let frame = Self.restoredWindowPlacementFrame(
            restoredFromWindowId: restoredFromWindowId,
            entryFrame: restoreEntries[pick.index].frame) {
            slot.queueRestorePlacementFrame(frame, forArrivingWindowId: arrivingWindowId)
        }
        return RestoredWindowClaim(
            slot: slot,
            spaceId: pick.spaceId,
            matchedBy: .profile,
            entryActiveSpaceId: entryActiveSpaceId)
    }

    /// The rect an arriving window that claimed a saved entry must be placed
    /// on, or nil to leave it exactly where Chromium put it.
    ///
    /// Only ONE arrival shape needs this, and the narrowness is the whole rule.
    /// Session restore hands a profile whose session held nothing restorable a
    /// **stand-in** window, announced as `restoreFallbackWindowId`. It is
    /// neither spawned by this side (so no `SpawnContext` ever queues its
    /// frame) nor replayed from a saved window (so it carries no session
    /// bounds): it is built by `Browser::Create` with no bounds at all and
    /// takes whatever the profile's `browser.window_placement` pref happens to
    /// hold — which, after a run with several window groups on one profile, is
    /// some other group's rect entirely. Measured: a cold start whose only
    /// group was a zero-tab placeholder put its stand-in on a decoy placement
    /// while the record said otherwise.
    ///
    /// The other two shapes that reach the claim must NOT be placed:
    ///
    ///   * `> 0` — a window Chromium genuinely replayed. Its bounds ARE the
    ///     saved ones and forcing the entry rect would fight them. This is the
    ///     control the reopen's acceptance run pins.
    ///   * `0` within the launch grace period — Chromium's multi-profile
    ///     startup windows share that value with every OTHER window opened in
    ///     the first minute of a launch that misses the spawn claim (Cmd+N,
    ///     `windows.create`, a target=_blank new window). Nothing at this seam
    ///     tells them apart, so widening here would teleport a window the user
    ///     just opened by hand onto a stale group rect.
    ///
    /// Pure and static so the rule is pinned by table: it is the kind of guard
    /// a later reader widens for symmetry, and both directions are wrong.
    static func restoredWindowPlacementFrame(restoredFromWindowId: Int,
                                             entryFrame: NSRect?) -> NSRect? {
        guard restoredFromWindowId == Self.restoreFallbackWindowId else { return nil }
        return entryFrame
    }

    /// What a session-restored window matched in the saved snapshot: the slot
    /// and Space it claimed, plus which of the two lookups made the match and
    /// the snapshot entry's OWN visible Space.
    ///
    /// The last two carry no behavior — they exist so the coordinator can put
    /// the whole attribution on one line. A window that lands on the wrong
    /// Space can fail in two places that look identical from the outside: the
    /// claim picked the wrong entry, or the entry's `activeSpaceId` was
    /// already wrong when the snapshot was written. Reporting the claimed
    /// Space next to the entry's own is what separates them.
    struct RestoredWindowClaim {
        let slot: SpaceWindowSlot
        let spaceId: String
        let matchedBy: Match
        let entryActiveSpaceId: String?

        /// Which lookup in `claimRestoredWindow` produced the match. The raw
        /// value names the key that was matched on, so the log site owns the
        /// sentence it goes into.
        enum Match: String {
            case previousSessionWindowId = "previous-session windowId"
            case profile = "profile"
        }
    }

    /// The claim index the by-profile fallback ranks over: the snapshot
    /// windows still unclaimed, minus the ones this reopen parked.
    ///
    /// Consuming a parked window's entry costs the user that Space twice
    /// over. The entry is what `persistSlotsSnapshot` writes the ghost back
    /// from (its `unclaimedWindowIds` filter), so the one record mapping the
    /// parked window to its Space leaves at the next persist and the saved
    /// window is gone for good. And the claiming window registers ON the
    /// ghost's own Space in the ghost's own slot, so `activate` finds a live
    /// window there and returns before it ever reaches the ghost row: an
    /// empty stand-in shadows the parked session for the rest of the run,
    /// with no materialization and nothing to say so.
    ///
    /// Narrowed here rather than by dropping parked ids from the restore
    /// index when they are parked, because that index is what the persist
    /// above reads. A materialization needs nothing from it: it retires both
    /// records itself (`consumeParkedGhost`) before asking the bridge, and
    /// its window arrives through the pending-spawn claim rather than through
    /// any lookup here. Pure and static so the rule is pinned by table
    /// (`LazySpaceRestoreWiringTests`).
    static func fallbackClaimIndex(_ restoreIndexByWindowId: [Int: Int],
                                   parkedGhosts: [Int: String]) -> [Int: Int] {
        restoreIndexByWindowId.filter { parkedGhosts[$0.key] == nil }
    }

    /// Resolves (and reuses for later siblings) the live slot for a saved
    /// snapshot entry, initialized to the originally-visible Space so the
    /// slot's `registerWindow` picks the right controller as visible when that
    /// Space's window arrives.
    private func slotForRestoreIndex(_ index: Int, fallbackSpaceId: String) -> SpaceWindowSlot {
        if let existing = restoredSlotsByIndex[index] {
            return existing
        }
        let initial = restoreEntries[index].activeSpaceId ?? fallbackSpaceId
        let slot = createSlot(initialSpaceId: initial)
        if restoreEntries[index].wasFullScreen {
            slot.markPendingRestoreFullScreen()
        }
        // What the record remembers about how this group LOOKED, handed over
        // before anything can ask the slot to spawn. A slot minted here has no
        // window of its own to inherit from, so without this every window this
        // side SPAWNS for the entry — the windowless reopen's claiming
        // fallback, the cold-start repair — lands on Chromium's own
        // `browser.window_placement` instead of where the user left the group.
        // A window Chromium REPLAYS keeps its replayed bounds: it queues no
        // spawn frame. The one exception is restore's own stand-in window,
        // which is placed from this same record by `claimRestoredWindow` — see
        // `restoredWindowPlacementFrame` for why that one arrival needs it and
        // the other two shapes must not have it.
        slot.seedRememberedGeometry(frame: restoreEntries[index].frame)
        // Lend the slot the loading window standing in for it, and the frame it
        // sits on: the slot has to come back ON that frame, and it is the slot
        // that gets to see the restored window this loading window has to drop
        // behind. Driven by the window's existence rather than by re-deciding
        // eligibility, so the loading window and the forced placement are one
        // decision — no loading window, no override, and the slot takes
        // Chromium's replayed bounds exactly as it does today.
        if let window = reopenLoadingWindowsByRestoreIndex[index],
           let frame = restoreEntries[index].frame {
            slot.adoptReopenLoadingWindow(window, placedAt: frame)
        }
        restoredSlotsByIndex[index] = slot
        return slot
    }

    /// The first of `presentSpaceIds` in **snapshot order** — saved slot order,
    /// then previous-session window id — or nil when the snapshot names none of
    /// them. `windowMaps` holds each snapshot entry's previous-session windowId
    /// → spaceId map, in saved order.
    ///
    /// Snapshot order is the one ordering the project defines over snapshot
    /// windows: `claimRestoredWindow` sorts by it too, below its own two
    /// priority levels, so its ranking key spells the same rule out rather than
    /// calling this — the two answer different questions (rank all of a
    /// profile's candidates vs. take the first Space present in one slot).
    /// Independent of dictionary iteration order either way, so the pick is
    /// reproducible instead of whatever a hash walk happens to yield first.
    static func firstPresentSpaceInSnapshotOrder(
        windowMaps: [[Int: String]],
        presentSpaceIds: Set<String>
    ) -> String? {
        for windowMap in windowMaps {
            for windowId in windowMap.keys.sorted() {
                if let spaceId = windowMap[windowId],
                   presentSpaceIds.contains(spaceId) {
                    return spaceId
                }
            }
        }
        return nil
    }

    /// What a lazy reopen does with each window of the restore snapshot.
    struct RestoreWindowClassification: Equatable {
        /// Previous-session window ids the reopen replays immediately.
        ///
        /// Exhaustive only over windows the snapshot names. Chromium's replay
        /// filter parks exactly the NORMAL saved windows missing from this
        /// set and restores every other kind eagerly on its own — so a
        /// popup or app window (never in a snapshot) is safe, while a normal
        /// saved window absent from the snapshot would have no protection
        /// here. Keeping ghost entries in the persisted snapshot
        /// (`persistedWindowMap`) is what keeps that absence from arising.
        let eagerWindowIds: Set<Int>
        /// Previous-session windowId → spaceId for every window the reopen
        /// parks in the session file instead. The value is the Space a later
        /// activation materializes the window from — and what
        /// `persistSlotsSnapshot` writes back into the slot's windowMap so
        /// that mapping survives the persist cycle that follows the reopen.
        let ghostSpaceIdsByWindowId: [Int: String]
        /// Previous-session windowIds of the record's closed groups — every
        /// window of a parked-only entry (a window group the user closed by
        /// hand). Chromium retires these at the replay seam instead of
        /// parking them: not rebuilt, their session records dropped, and
        /// their "Reopen Closed Window" undo entries left alone so cmd+
        /// shift+t is what brings a closed group back (REQUIREMENTS R3).
        /// They are deliberately NOT in `ghostSpaceIdsByWindowId`: nothing
        /// on screen can materialize them, so predicting them as parked
        /// would only pin records the receipt is about to retire.
        let closedGroupWindowIds: Set<Int>
    }

    /// Splits the restore snapshot's windows into the set a lazy reopen
    /// replays now (eager) and the set it parks behind their Spaces (ghosts).
    ///
    /// A reopen brings back ONE window: the landing entry's active Space —
    /// the Space the user was on in the window group that closed last. Every
    /// other window in the record parks, whether it is a sibling Space of that
    /// same group or belongs to another group entirely, and comes back when
    /// its Space is activated. The rules:
    ///
    ///   * The landing entry is the one the snapshot marks (`isLandingEntry`),
    ///     or entry 0 when nothing is marked — a record written before the
    ///     marker existed still has its live slots first, so entry 0 is that
    ///     record's landing group.
    ///   * In the landing entry, the window whose Space is the entry's
    ///     `activeSpaceId` replays. Exactly that one: if the landing Space
    ///     owns no window in the record, NOTHING is promoted in its place and
    ///     the reopen replays no window at all — the Space comes back as an
    ///     empty slot with its placeholder, which is what the user left. (An
    ///     earlier rule promoted the entry's first surviving Space instead, so
    ///     a Dock reopen always produced at least one window per entry. That
    ///     is what made closing one window give several back.)
    ///   * Every other window whose Space is alive parks.
    ///   * A window whose Space is not in the store replays — deleted and
    ///     not-yet-delivered look the same here, which is exactly why absence
    ///     must widen the eager set rather than park anything: a wrong ghost
    ///     strands a window nothing can navigate to. Callers owe this the
    ///     CONVERGED store; a partial first delivery only costs replay time.
    ///     This is the one rule that can put a second window on screen, and it
    ///     stays that way on purpose — losing a window is worse than showing
    ///     an extra one. In practice the record cannot name a deleted Space:
    ///     `plannedSnapshotEntries` filters every window map through the same
    ///     `liveSpaceIds` before writing.
    ///   * Windows on Incognito Spaces (by id shape) and agent Spaces (by
    ///     `agentSpaceIds`) join neither set: neither kind exists in the
    ///     saved session, so eager would name a window the replay cannot
    ///     find, and ghost would mint an entry no materialization can ever
    ///     satisfy. An agent Space already orphan-swept from the store is
    ///     indistinguishable from a deleted one and falls back to eager,
    ///     which is the harmless direction — no saved window matches it.
    ///
    /// Which entries of the record may land a window — the one thing that
    /// differs between the two replays sharing the rules above.
    ///
    /// Those rules are written for a Dock reopen, where exactly one window
    /// comes back. A cold start restores what was on screen when the app
    /// quit, which is as many groups as the user had open — each still eager
    /// only on its OWN active Space, i.e. the same rule applied once per
    /// group instead of once per replay.
    ///
    /// A mode rather than a change to the rule: reopen must keep landing
    /// exactly one window, and turning the landing entry into a list would
    /// put both behaviours in one code path where a cold-start edit could
    /// quietly widen a reopen.
    enum RestoreLandingMode: Equatable {
        /// Dock reopen (R1). Only the marked landing entry lands.
        case landingOnly
        /// Cold start (R2), and the first wake after a silent launch, which
        /// stands in for one (`reopenLandingMode`). Every entry that was
        /// still on screen when the record froze lands on its own active
        /// Space. An entry the record marks as a closed group
        /// (`isParkedOnlyEntry` on the slot tuple) lands nothing, which is
        /// what keeps a closed group from coming back as a window. A missing
        /// marker is treated as on-screen — the fail-eager direction the
        /// marker itself is written in.
        case everyOnScreenEntry
    }

    /// The mode a windowless reopen classifies in. The first wake after a
    /// silent launch stands in for the cold start Chromium skipped (chromium
    /// ADR 0019), so it brings back every group on screen at quit rather than
    /// the one closed last. Pure and static so the choice is pinned by table.
    static func reopenLandingMode(isInSilentLaunch: Bool) -> RestoreLandingMode {
        isInSilentLaunch ? .everyOnScreenEntry : .landingOnly
    }

    /// Splits the restore snapshot's windows into the set a replay rebuilds
    /// now (eager) and the set it parks behind their Spaces (ghosts), by the
    /// rules documented above, with `mode` deciding which entries may land.
    ///
    /// Pure and static so the rules can be pinned down by table
    /// (`RestoreWindowClassificationTests`); the reopen wiring feeds it the
    /// decoded snapshot and the live store.
    static func classifyRestoreWindows(
        slots: [(activeSpaceId: String?, windowMap: [Int: String],
                 isLandingEntry: Bool, isParkedOnlyEntry: Bool)],
        liveSpaceIds: Set<String>,
        agentSpaceIds: Set<String>,
        mode: RestoreLandingMode = .landingOnly
    ) -> RestoreWindowClassification {
        // First marked wins, so a corrupt record naming several landing
        // entries still resolves to one; entry 0 is the pre-marker fallback.
        let landingIndex = slots.firstIndex(where: \.isLandingEntry)
            ?? (slots.isEmpty ? nil : 0)
        var eagerWindowIds: Set<Int> = []
        var ghostSpaceIdsByWindowId: [Int: String] = [:]
        var closedGroupWindowIds: Set<Int> = []
        for (index, slot) in slots.enumerated() {
            let eligible = slot.windowMap.filter { entry in
                !isIncognitoSpaceId(entry.value) && !agentSpaceIds.contains(entry.value)
            }
            // The one line the mode decides: which entries have a Space to
            // land on. Everything below it is the same for both modes. The
            // landing rule outranks the closed-group marker on purpose: a
            // record whose landing entry is somehow also marked closed still
            // lands its one window (R1's "the reopen brings one back" beats
            // retiring it), and in practice the writer never marks the
            // landing entry — the freeze that protects it runs first.
            let landingSpaceId: String? = {
                switch mode {
                case .landingOnly:
                    return index == landingIndex ? slot.activeSpaceId : nil
                case .everyOnScreenEntry:
                    return slot.isParkedOnlyEntry ? nil : slot.activeSpaceId
                }
            }()
            for (windowId, spaceId) in eligible {
                if spaceId == landingSpaceId {
                    eagerWindowIds.insert(windowId)
                } else if !liveSpaceIds.contains(spaceId) {
                    // Fail-eager, unchanged: deleted and not-yet-delivered
                    // look the same here, and losing a window is worse than
                    // showing an extra one.
                    eagerWindowIds.insert(windowId)
                } else if slot.isParkedOnlyEntry {
                    closedGroupWindowIds.insert(windowId)
                } else {
                    ghostSpaceIdsByWindowId[windowId] = spaceId
                }
            }
        }
        // A (corrupt) record naming one id in two entries could put it in
        // several sets. The sets are a partition to every consumer; eager is
        // the safe side of it, and between the other two the ghost (parked,
        // still reachable by activating its Space) is safer than the
        // closed-group retirement, so the order is eager > ghost > closed.
        let ghosts = ghostSpaceIdsByWindowId.filter {
            !eagerWindowIds.contains($0.key)
        }
        return RestoreWindowClassification(
            eagerWindowIds: eagerWindowIds,
            ghostSpaceIdsByWindowId: ghosts,
            closedGroupWindowIds: closedGroupWindowIds
                .subtracting(eagerWindowIds)
                .subtracting(ghosts.keys)
        )
    }

    /// Mac-side switch for the lazy Space reopen (standard defaults, on by
    /// default; an explicit `false` keeps the full-restore fallback leg).
    /// Gates whether the next windowless reopen computes and sends
    /// an eager set — and, through the latch that reopen leaves behind
    /// (`lastReopenArmedLazyRestore`), whether that reopen's replay also drops
    /// activations while it runs (`reopenDropsActivations`). Those are the
    /// two things it decides, and both are decided per reopen at its start.
    ///
    /// What it does NOT gate: a ghost already parked stays materializable,
    /// droppable, persisted and pinned for its whole life regardless, so
    /// flipping the switch off mid-run cannot strand records that already
    /// exist.
    static let lazySpaceRestoreEnabledKey = "PhiLazySpaceRestoreEnabled"
    static var isLazySpaceRestoreEnabled: Bool {
        if UserDefaults.standard.object(forKey: lazySpaceRestoreEnabledKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: lazySpaceRestoreEnabledKey)
    }

    /// Whether the loaded framework knows the whole lazy-restore selector
    /// family. Probed as a family, not per call: arming with a framework
    /// that cannot materialize would strand every parked window, and one
    /// that cannot drop would leak session records on every invalidation —
    /// so an older framework simply keeps full restores (the caller-side
    /// mirror of the coordinator's legacy-entry-point tolerance).
    ///
    /// `materializeGhostWindow` is probed under its outcome-reporting label:
    /// a framework that still answers a bare BOOL counts as older here, which
    /// is what keeps its yes-or-no from being read as an outcome. The restore
    /// itself is probed under its receipt-reporting label for the same
    /// reason, and for one more: arming a framework that cannot say what it
    /// parked leaves this side holding a prediction that nothing ever checks,
    /// which is the defect the receipt exists to remove — an older framework
    /// keeps full restores instead.
    private static func bridgeSupportsLazyRestore(
        _ bridge: PhiChromiumBridgeProtocol
    ) -> Bool {
        bridge.responds(to: #selector(PhiChromiumBridgeProtocol
            .restorePreviousSession(withPreferredProfile:eagerWindowIds:parkedCompletion:)))
            && bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                .materializeGhostWindow(_:profileId:outcomeCompletion:)))
            && bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                .dropGhostWindow(_:profileId:completion:)))
    }

    /// The eager set a reopen sends over the bridge, or nil to keep the
    /// legacy full restore. nil only when this side cannot speak for the
    /// session file at all: the switch is off, the framework predates the
    /// selector family, the record has no entry (nothing to gate a replay
    /// with), or the record names no window in either set (every window on
    /// an Incognito or agent Space) — the fail-eager side, mirroring the
    /// cold-start gate's same refusal.
    ///
    /// A classification that parked nothing still arms. The eager set is not
    /// only a whitelist to the replay — it is the one gate on the replay's
    /// SCALE: the session file can hold records the snapshot has lost (an
    /// erased entry's windows, groups closed in earlier cycles), and an
    /// unarmed reopen replays every one of them, minting a window apiece.
    /// Armed, the windows outside the eager set park instead, and the reopen
    /// brings back only the last-closed group (REQUIREMENTS R1) — which is
    /// why "parks nothing" must not be a reason to drop the gate.
    /// Sorted ascending so the wire order is deterministic. Pure and static
    /// so the gate is pinned by table (`LazySpaceRestoreWiringTests`).
    /// The wire shape of an armed reopen: the eager set, plus the closed-
    /// group set the replay seam retires to the undo stack. Sent as the
    /// restore-plan dictionary when the framework understands it; an older
    /// framework gets `eagerWindowIds` alone and parks the closed groups
    /// exactly as before.
    struct ArmedRestorePlan: Equatable {
        let eagerWindowIds: [NSNumber]
        let closedGroupWindowIds: [NSNumber]

        /// The wire encoding both plan channels send — the reopen selector's
        /// `restorePlan:` argument and the cold-start pull's answer. One
        /// place, pinned by table, so the two channels cannot drift apart on
        /// key names Chromium parses by string.
        var wireDictionary: [String: [NSNumber]] {
            ["eager": eagerWindowIds, "closedGroup": closedGroupWindowIds]
        }
    }

    static func armedRestorePlan(
        featureEnabled: Bool,
        bridgeSupportsLazyRestore: Bool,
        hasSnapshotEntries: Bool,
        classification: RestoreWindowClassification
    ) -> ArmedRestorePlan? {
        guard featureEnabled, bridgeSupportsLazyRestore, hasSnapshotEntries,
              !(classification.eagerWindowIds.isEmpty
                  && classification.ghostSpaceIdsByWindowId.isEmpty
                  && classification.closedGroupWindowIds.isEmpty)
        else { return nil }
        return ArmedRestorePlan(
            eagerWindowIds:
                classification.eagerWindowIds.sorted().map { NSNumber(value: $0) },
            closedGroupWindowIds:
                classification.closedGroupWindowIds.sorted().map { NSNumber(value: $0) })
    }

    static func armedEagerWindowIds(
        featureEnabled: Bool,
        bridgeSupportsLazyRestore: Bool,
        hasSnapshotEntries: Bool,
        classification: RestoreWindowClassification
    ) -> [NSNumber]? {
        armedRestorePlan(
            featureEnabled: featureEnabled,
            bridgeSupportsLazyRestore: bridgeSupportsLazyRestore,
            hasSnapshotEntries: hasSnapshotEntries,
            classification: classification)?.eagerWindowIds
    }

    /// Whether an activation arriving right now must be dropped instead of
    /// switching, spawning or materializing: only while an ARMED reopen is
    /// still replaying. Such a replay is rebuilding part of the group while
    /// the rest sits parked in the session file, and every activation shape
    /// collides with that — a switch and a spawn race the replay and its
    /// per-profile session commit, and a materialization asks Chromium to
    /// rebuild from a session file the replay is still reading. The restore's
    /// own follow-ups run after the flag clears, and a dropped store
    /// reconcile re-runs on the next store emission, so nothing is lost.
    ///
    /// `AppController`'s windowless-command drop gate closes the first of
    /// those races for New Window / New Tab, and it does so for EVERY reopen,
    /// not just an armed one. That asymmetry is deliberate, not an oversight
    /// to harmonize away: that gate shipped before this feature, so leaving
    /// it alone is what "the switch off means today's behavior" requires,
    /// while this one is new and therefore has to be earned by arming.
    ///
    /// An unarmed reopen parks nothing, so its replay is the one this app has
    /// always run and activations keep meeting it exactly as they always did.
    /// That is what makes the switch a real rollback: off (or an older
    /// framework, or a record with nothing to gate) is today's
    /// behavior, here as everywhere else. Pure and static so the gate is
    /// pinned by table.
    static func reopenDropsActivations(isSessionRestoreInFlight: Bool,
                                       isLazyReopenArmed: Bool) -> Bool {
        isSessionRestoreInFlight && isLazyReopenArmed
    }

    /// Classifies this reopen's snapshot and, when the reopen should be
    /// lazy, records the park set and returns the eager set for the bridge;
    /// nil keeps the legacy full restore. Must run AFTER `loadRestoreSnapshot`
    /// in the same tick: loading clears `parkedGhostSpaceIdsByWindowId`, and
    /// the write below is what arms this reopen's ghosts.
    private func armLazyRestoreForReopen(
        _ bridge: PhiChromiumBridgeProtocol
    ) -> ArmedRestorePlan? {
        // Read before any window of this reopen can register and end the
        // silent launch.
        let mode = Self.reopenLandingMode(isInSilentLaunch: isInSilentLaunch)
        let classification = classifyLoadedRestoreSnapshot(mode: mode)
        let featureEnabled = Self.isLazySpaceRestoreEnabled
        let bridgeSupports = Self.bridgeSupportsLazyRestore(bridge)
        let hasSnapshotEntries = !restoreEntries.isEmpty
        let armed = Self.armedRestorePlan(
            featureEnabled: featureEnabled,
            bridgeSupportsLazyRestore: bridgeSupports,
            hasSnapshotEntries: hasSnapshotEntries,
            classification: classification
        )
        if featureEnabled, bridgeSupports, hasSnapshotEntries, armed == nil {
            // By the gate's rule table this is the one way an able side ends
            // up unarmed: a record whose every window is on an Incognito or
            // agent Space. This side cannot speak for the session file then,
            // and the full restore is the fail-eager answer — the reopen twin
            // of the cold-start gate's warn.
            AppLogWarn("[SpaceManager] lazy reopen gate: \(restoreEntries.count) entry(ies) named no window — keeping the full restore")
        }
        // The single write point for the latch, on both answers: what the
        // reopen sends over the bridge and what it tells `activate` for the
        // rest of its replay are decided here, together, and cannot drift.
        lastReopenArmedLazyRestore = armed != nil
        guard let plan = armed else { return nil }
        // The prediction covers the in-window ghosts only. The closed-group
        // windows are asked to RETIRE, not to park: predicting them would
        // pin records the receipt is about to shed, and nothing on screen
        // could materialize them anyway. Until the receipt replaces this
        // guess, persistence is frozen by the restore-in-flight gate, so the
        // narrower prediction cannot leak into a persisted snapshot.
        parkedGhostSpaceIdsByWindowId = classification.ghostSpaceIdsByWindowId
        // Logged like the restore transitions: the park set decides what the
        // reopen deliberately does NOT bring back, which a log bundle must
        // be able to answer.
        AppLogInfo("[SpaceManager] lazy reopen armed (\(mode)): \(plan.eagerWindowIds.count) eager, \(parkedGhostSpaceIdsByWindowId.count) parked, \(plan.closedGroupWindowIds.count) closed-group")
        return plan
    }

    /// Classifies the loaded snapshot against the live Space store, in `mode`.
    ///
    /// The two replays that need this — a Dock reopen and a cold start —
    /// differ only in that mode. Everything else they hand the classifier is
    /// the same, and it is the kind of sameness that drifts apart if written
    /// twice: R2's liveness check and R5's agent exclusion both read the live
    /// store (converged by now on a mid-session reopen; a gap only widens the
    /// eager set, which is the fail-eager direction), and agent Spaces are
    /// known two ways — the persisted model signature, and the live task
    /// registry, because a PERSISTENT agent Space mid-task looks regular by
    /// signature.
    private func classifyLoadedRestoreSnapshot(
        mode: RestoreLandingMode
    ) -> RestoreWindowClassification {
        let agentSpaceIds = Set(spaces.filter { space in
            space.isAgentSpace == true || MainActor.assumeIsolated {
                AgentSpaceManager.shared.isAgentSpace(space.spaceId)
            }
        }.map(\.spaceId))
        return Self.classifyRestoreWindows(
            slots: restoreEntries.map {
                (activeSpaceId: $0.activeSpaceId,
                 windowMap: $0.windowMap,
                 isLandingEntry: $0.isLandingEntry,
                 isParkedOnlyEntry: $0.isParkedOnlyEntry)
            },
            liveSpaceIds: Set(spaces.map(\.spaceId)),
            agentSpaceIds: agentSpaceIds,
            mode: mode)
    }

    /// Answers Chromium's cold-start pull: the eager window id set for a
    /// replay this side did not start, or nil to keep the full replay.
    ///
    /// The same classifier the Dock reopen uses, in `.everyOnScreenEntry`
    /// mode: a cold start brings back the window groups that were on screen
    /// when the app quit, each eager only on its own active Space, and brings
    /// back nothing for the groups the user had already closed.
    ///
    /// Whether a cold start or a reopen is asking is now decided on the
    /// Chromium side, by the replay's initiator (only a startup-initiated
    /// replay pulls; a reopen never does — see SessionRestore::
    /// PHI_STARTUP_INITIATED). So this only ever answers a genuine cold start
    /// and does not itself have to tell a cold start from a reopen. In
    /// particular there is no "have I hosted a window yet" guard here: it used
    /// to deny the second profile of a multi-profile cold start, because the
    /// first profile's window had already flipped that flag by the time the
    /// second profile's replay asked.
    ///
    /// Three ways to answer nil, all of them landing on today's full replay:
    ///   * the feature switch is off;
    ///   * the record is empty (no account bound yet, first launch, snapshot
    ///     cleared) — there is nothing to gate, and an empty ARRAY would mean
    ///     the opposite: park every window and hand back none;
    ///   * the classification named no eager window at all, which would park
    ///     the whole session for the same reason. A record whose every entry
    ///     is already-closed can produce that, and eager is the safe side.
    ///
    /// Deliberately records NO predicted park set, unlike the reopen
    /// (`armLazyRestoreForReopen`). Chromium reports what it actually parked
    /// through `coldStartParkedGhostWindows:` from inside the very replay
    /// this answer feeds, so there is no window in which a prediction could
    /// be consulted — and not having one is what makes the per-profile
    /// receipts safe to apply as they arrive: nothing can be retired for
    /// being absent from a receipt that is still growing.
    func coldStartEagerWindowIds() -> [NSNumber]? {
        // The array-shaped legacy pull, kept for an older framework. It must
        // answer consistently with `coldStartRestorePlan()` — same gate, same
        // classification, the closed-group half simply dropped (an older
        // framework parks those windows, exactly as before).
        coldStartClassifiedAnswer()?.eagerWindowIds
    }

    /// The plan-shaped cold-start answer (delegate `coldStartRestorePlan`):
    /// the same gate and classification as the legacy pull, with the
    /// closed-group set alongside so the replay seam can retire those
    /// windows to the undo stack instead of parking them.
    func coldStartRestorePlan() -> [String: [NSNumber]]? {
        coldStartClassifiedAnswer()?.wireDictionary
    }

    /// The profiles that own at least one eager window of THIS cold start, in
    /// snapshot order with the landing group's owner first — or nil for "no
    /// answer", which keeps the replay order Chromium already has.
    ///
    /// Chromium replays the stored profile list in order, and only the profile
    /// at its head is replayed synchronously, on the path whose upstream
    /// startup fallback opens a plain new-tab-page window when the replay
    /// hands nothing back. That stored order records which profile opened the
    /// FIRST window last run, which is not the profile whose Space the user
    /// was last looking at — so a head whose every saved window is parked took
    /// that fallback window while a sibling profile restored the real one:
    /// two windows for one saved group.
    ///
    /// The answer comes from the same gate, the same classification and the
    /// same tick as `coldStartRestorePlan()`, so a profile named here is one
    /// this cold start is about to hand a window back for. That is the whole
    /// correctness argument: the head is chosen by construction, not guessed
    /// from what was last active.
    ///
    /// A LIST rather than one name, because the landing group's profile may
    /// not be among the profiles Chromium replays at all (an ephemeral profile
    /// never enters that list); Chromium then takes the next owner instead of
    /// dropping the reorder.
    ///
    /// Read-only and idempotent like the pulls above, and nil on every path
    /// they answer nil on — switch off, a reopen in flight, an empty record,
    /// nothing eager — plus one of its own: no eager window resolves to a
    /// bound profile.
    ///
    /// Two sources for one answer. The pull that matters arrives before the
    /// account binds and is answered from the snapshot on disk
    /// (`earlyColdStartPreferredProfiles`); a pull with an account already
    /// bound, which is Guest binding synchronously in `init`, is answered from
    /// the same gate and classification as `coldStartRestorePlan()`.
    func coldStartPreferredProfiles() -> [String]? {
        if boundAccount == nil {
            // Chromium pulls this from `main.m`'s `launchChromiumWithArgc:`,
            // ahead of `NSApplicationMain` and so ahead of any account bind.
            // With no store to resolve owners from, the answer is read off the
            // last bound account's snapshot on disk, which carries each Space's
            // owner (`snapshotSpaceProfileIdsKey`).
            let userID = Self.dailyBrowserDefaults?.string(
                forKey: Self.lastBoundAccountUserIDKey)
            let snapshot = userID.flatMap {
                AccountUserDefaults.storedObject(
                    forKey: .slotsRestoreSnapshot, ofAccountWithUserID: $0)
                    as? [[String: Any]]
            } ?? []
            guard let preferred = Self.earlyColdStartPreferredProfiles(
                snapshot: snapshot,
                isLazySpaceRestoreEnabled: Self.isLazySpaceRestoreEnabled) else {
                AppLogInfo("[SpaceManager] cold start head: no on-screen owner in the last bound account's snapshot (lazy=\(Self.isLazySpaceRestoreEnabled), account=\(userID ?? "none"), entries=\(snapshot.count); pulled before the account bound) — keeping the stored replay order")
                return nil
            }
            AppLogInfo("[SpaceManager] cold start head: \(preferred.joined(separator: ", ")) own this launch's eager windows (from the last bound account's snapshot; pulled before the account bound)")
            return preferred
        }
        let plan = coldStartClassifiedAnswer()
        let preferred = plan.map { armed in
            Self.coldStartPreferredProfileOrder(
                entries: restoreEntries.map {
                    (isLandingEntry: $0.isLandingEntry, windowMap: $0.windowMap)
                },
                eagerWindowIds: Set(armed.eagerWindowIds.map(\.intValue)),
                profileIdForSpaceId: { boundProfileId(forSpaceId: $0) })
        } ?? []
        guard !preferred.isEmpty else {
            // Answering nil looks exactly like the reorder not working, so
            // every exit is named by its own value here rather than collapsed
            // into one "no answer".
            AppLogInfo("[SpaceManager] cold start head: no eager owner (lazy=\(Self.isLazySpaceRestoreEnabled), restoreInFlight=\(isSessionRestoreInFlight), entries=\(restoreEntries.count), eager=\(plan?.eagerWindowIds.count ?? -1), account=\(boundAccount != nil)) — keeping the stored replay order")
            return nil
        }
        AppLogInfo("[SpaceManager] cold start head: \(preferred.joined(separator: ", ")) own this launch's eager windows")
        return preferred
    }

    /// Snapshot entry key: the profile each Space of the entry's windowMap was
    /// bound to when the entry was written (`encodedSpaceProfileIds`). Read by
    /// the cold-start pull that lands before any account binds
    /// (`earlyColdStartPreferredProfiles`), which has no Space store to
    /// resolve owners from. Lives INSIDE the entry, next to the windowMap it
    /// describes: a build that does not know the field drops it on a full
    /// rewrite, so the pull answers nil, while an amend
    /// (`amendPersistedSnapshotActiveSpaceId`) rewrites only `activeSpaceId`
    /// and leaves a map that still resolves the promoted sibling.
    static let snapshotSpaceProfileIdsKey = "spaceProfileIds"

    // Guest snapshots still load and save under their own launch directory.
    // Only the daily browser can follow or change the shared restore pointers.
    private static var dailyBrowserDefaults: UserDefaults? {
        ApplicationState.launchRole.dailyBrowserDefaults()
    }

    /// App-domain pointer to the account bound last (`bind(to:)`), so that
    /// pull can find the snapshot on disk before the account itself exists.
    /// Cleared on sign-out (`unbind`). Only a userID: the answer stays in the
    /// account's own snapshot, so there is no second copy that can go stale.
    static let lastBoundAccountUserIDKey = "PhiLastBoundAccountUserID"

    /// App-domain flag set by the user-data import after it replaces the
    /// `Phi` directory and before it relaunches. It lives here rather than in
    /// the account's defaults because the import swaps that directory, while
    /// Chromium's profile directories — and the session files the next cold
    /// start replays — stay as the importing process leaves them at quit.
    static let chromiumSessionPredatesImportKey = "PhiChromiumSessionPredatesUserDataImport"

    /// Marks the next launch as the first after a user-data import.
    static func markChromiumSessionPredatesImport() {
        dailyBrowserDefaults?.set(true, forKey: chromiumSessionPredatesImportKey)
    }

    /// Reads and clears the import flag, so exactly one launch acts on it.
    private static func consumeChromiumSessionPredatesImport() -> Bool {
        guard let defaults = dailyBrowserDefaults,
              defaults.bool(forKey: chromiumSessionPredatesImportKey) else { return false }
        defaults.removeObject(forKey: chromiumSessionPredatesImportKey)
        AppLogInfo("[SpaceManager] first launch after a user-data import — this cold start retires parked windows no imported Space maps to")
        return true
    }

    /// The owner map a snapshot entry stores under
    /// `snapshotSpaceProfileIdsKey`. Agent Spaces are left out: the launch
    /// that reads this excludes them from the eager set, so their owner would
    /// be a profile that hands nothing back. A Space with no bound profile is
    /// left out too, and the reader then names nothing for it. Pure and static
    /// so the rule is pinned by table (`LazySpaceRestoreWiringTests`).
    static func encodedSpaceProfileIds(
        windowMap: [Int: String],
        agentSpaceIds: Set<String>,
        profileIdForSpaceId: (String) -> String?
    ) -> [String: String] {
        var owners: [String: String] = [:]
        for spaceId in Set(windowMap.values) where !agentSpaceIds.contains(spaceId) {
            if let profileId = profileIdForSpaceId(spaceId), !profileId.isEmpty {
                owners[spaceId] = profileId
            }
        }
        return owners
    }

    /// What the pull that lands before the account binds answers, from the
    /// snapshot exactly as it stands on disk: the owner of each on-screen
    /// group's active Space, landing entry first, then snapshot order,
    /// deduplicated. Nil keeps the replay order Chromium already has.
    ///
    /// The same landing rule the classifier applies to a cold start
    /// (`RestoreLandingMode.everyOnScreenEntry`): a closed group lands
    /// nothing, and an entry whose active Space owns no window promotes
    /// nothing in its place. Only the active Space's owner is named, because
    /// only its window is eager; a parked sibling's owner is exactly the
    /// profile that must not lead. An entry without the owner map, written by
    /// a build that did not know it, names nothing.
    ///
    /// The switch gates it because with lazy Space restore off nothing parks,
    /// so no profile can hand a replay back empty and no reorder is owed.
    /// Pure and static so the rule is pinned by table
    /// (`LazySpaceRestoreWiringTests`).
    static func earlyColdStartPreferredProfiles(
        snapshot dicts: [[String: Any]],
        isLazySpaceRestoreEnabled: Bool
    ) -> [String]? {
        guard isLazySpaceRestoreEnabled else { return nil }
        let isLanding = dicts.map { ($0["isLandingEntry"] as? Bool) ?? false }
        let ordered = dicts.indices.sorted { lhs, rhs in
            if isLanding[lhs] != isLanding[rhs] { return isLanding[lhs] }
            return lhs < rhs
        }
        var preferred: [String] = []
        var seen: Set<String> = []
        for index in ordered {
            let dict = dicts[index]
            guard !decodedIsParkedOnlyEntry(dict["isParkedOnlyEntry"]),
                  let activeSpaceId = dict["activeSpaceId"] as? String,
                  decodedWindowMap(dict["windowMap"]).values.contains(activeSpaceId),
                  let owners = dict[snapshotSpaceProfileIdsKey] as? [String: String],
                  let profileId = owners[activeSpaceId], !profileId.isEmpty,
                  seen.insert(profileId).inserted else { continue }
            preferred.append(profileId)
        }
        return preferred.isEmpty ? nil : preferred
    }

    /// The pure half of `coldStartPreferredProfiles()`: which profiles own the
    /// eager windows, in the order Chromium should try them.
    ///
    /// The landing entry first — that is the group the user was last looking
    /// at, and its owner is the head this exists to install — then the other
    /// entries in snapshot order, this project's one deterministic ordering of
    /// the record; inside an entry, by ascending window id. Deduplicated: two
    /// entries can be bound to the same profile, and a repeated name would
    /// only have Chromium look the same profile up twice.
    ///
    /// Pure and static so the rule is pinned by table
    /// (`LazySpaceRestoreWiringTests`).
    static func coldStartPreferredProfileOrder(
        entries: [(isLandingEntry: Bool, windowMap: [Int: String])],
        eagerWindowIds: Set<Int>,
        profileIdForSpaceId: (String) -> String?
    ) -> [String] {
        let ordered = entries.indices.sorted { lhs, rhs in
            if entries[lhs].isLandingEntry != entries[rhs].isLandingEntry {
                return entries[lhs].isLandingEntry
            }
            return lhs < rhs
        }
        var preferred: [String] = []
        var seen: Set<String> = []
        for index in ordered {
            for windowId in entries[index].windowMap.keys.sorted()
            where eagerWindowIds.contains(windowId) {
                guard let spaceId = entries[index].windowMap[windowId],
                      let profileId = profileIdForSpaceId(spaceId),
                      !profileId.isEmpty,
                      seen.insert(profileId).inserted else { continue }
                preferred.append(profileId)
            }
        }
        return preferred
    }

    private func coldStartClassifiedAnswer() -> ArmedRestorePlan? {
        guard Self.isLazySpaceRestoreEnabled else { return nil }
        // Defence in depth behind the Chromium-side initiator check: a reopen
        // this side is still replaying must never be answered by the cold-start
        // gate. Chromium already withholds the pull from any reopen, so this
        // guard only ever holds when the two disagree; keeping it costs nothing
        // and preserves the old refusal for that case.
        guard !isSessionRestoreInFlight else { return nil }
        guard !restoreEntries.isEmpty else { return nil }
        let classification = classifyLoadedRestoreSnapshot(
            mode: .everyOnScreenEntry)
        let closedGroupWindowIds = classification.closedGroupWindowIds
            .sorted().map { NSNumber(value: $0) }
        if classification.eagerWindowIds.isEmpty {
            // Naming no eager window has two very different causes, and the
            // right answer differs by cause. Every entry already closed is
            // R2a — the user quit with nothing on screen — and the empty
            // eager array is the correct answer there: nothing lands and
            // restore stands in one new window, while the closed groups
            // retire to the undo stack. Any other cause (a record that names
            // only Incognito or agent Spaces, say) means this side cannot
            // speak for the file, and nil restores everything, which is the
            // fail-eager side.
            guard restoreEntries.allSatisfy(\.isParkedOnlyEntry) else {
                AppLogWarn("[SpaceManager] cold start gate: \(restoreEntries.count) entry(ies) named no eager window and not every group is closed — restoring everything")
                return nil
            }
            AppLogInfo("[SpaceManager] cold start gate: every one of \(restoreEntries.count) entry(ies) was already closed — parking the whole session")
            return ArmedRestorePlan(eagerWindowIds: [],
                                    closedGroupWindowIds: closedGroupWindowIds)
        }
        AppLogInfo("[SpaceManager] cold start gate: \(classification.eagerWindowIds.count) eager, \(classification.ghostSpaceIdsByWindowId.count) to park, \(classification.closedGroupWindowIds.count) closed-group across \(restoreEntries.count) entry(ies)")
        return ArmedRestorePlan(
            eagerWindowIds:
                classification.eagerWindowIds.sorted().map { NSNumber(value: $0) },
            closedGroupWindowIds: closedGroupWindowIds)
    }

    /// Applies one of the cold start's per-profile park receipts. The receipt
    /// channel is the reopen's, unchanged — see `applyParkedGhostReceipt` for
    /// why the receipt outranks any guess — and it is safe to apply the
    /// partial ones a cold start delivers because this side made no guess:
    /// with nothing predicted, nothing can be retired for being absent from a
    /// receipt that later profiles are still adding to.
    func applyColdStartParkedGhostReceipt(windowIdsByProfileId: [String: [Int]]) {
        let recordedBefore = parkedGhostSpaceIdsByWindowId
        applyParkedGhostReceipt(ChromiumParkedGhostReceipt(
            windowIdsByProfileId: windowIdsByProfileId,
            // A cold start never arms through ArmForReopen, so the stale-set
            // tally this reports is never about it.
            eagerFilterMatchedNothing: false),
            retiringImportSupersededGhosts: coldStartFollowsUserDataImport)
        if Self.coldStartReceiptWritesSnapshot(
            recordedBefore: recordedBefore,
            recordedAfter: parkedGhostSpaceIdsByWindowId) {
            persistSlotsSnapshot()
        }
    }

    /// Whether a cold-start park receipt must be followed by a snapshot write:
    /// whenever it changed what is recorded as parked.
    ///
    /// A write folds in only the parked windows already recorded
    /// (`plannedSnapshotEntries`), and a cold start records none before the
    /// owning profile's receipt. The head profile's eager window registers,
    /// and writes, before any later profile's receipt arrives — that order is
    /// what the replay head is for — so every window a later profile parks is
    /// missing from that write. A reopen writes once every profile has settled
    /// (`endSessionRestoreTransaction`); a cold start has no such point, and a
    /// run that happened to write nothing else before quitting left those
    /// Spaces out of the record for good: the next cold start could not place
    /// their windows, so they parked where no Space reaches them.
    ///
    /// The write lands inside the reporting profile's replay, before its own
    /// windows are built. An entry of that profile it records as parked-only
    /// is rewritten live when those windows register, later in the same
    /// replay. One whose window never comes back stays parked-only until the
    /// cold-start repair's window registers (`performColdStartRepair`), and
    /// for good when no repair lands, so the next launch treats that group as
    /// closed. That is the record any later write in the run produced
    /// already; without this write, a run that wrote nothing else left the
    /// entry out entirely and its windows came back loose. Pure and static so
    /// the rule is pinned by table (`LazySpaceRestoreWiringTests`).
    static func coldStartReceiptWritesSnapshot(recordedBefore: [Int: String],
                                               recordedAfter: [Int: String]) -> Bool {
        recordedBefore != recordedAfter
    }

    /// One launch's cold-start replay receipts, retained until the snapshot
    /// reloads: reporting profile → previous-session window ids its replay
    /// matched from the eager set. A receipt names everything its profile's
    /// session file still holds for the eager set, so retaining it is what
    /// lets an adjudication deferred on an unresolved Space→profile binding
    /// re-run later without asking Chromium anything again.
    private var coldStartReplayedWindowIdsByProfileId: [String: Set<Int>] = [:]
    /// Every previous-session window id any cold-start receipt has named so
    /// far, parked or replayed. The drift double-guard: an id seen anywhere
    /// is a window some profile still holds, so the repair must never spawn
    /// beside it.
    private var coldStartReceiptWindowIds: Set<Int> = []
    /// Saved-entry indices this launch has already repaired (spawn
    /// requested). One repair per entry per launch, ever — R6's "window
    /// count must not grow" is enforced here, not downstream.
    private var coldStartRepairedEntryIndices: Set<Int> = []
    /// Saved-entry indices whose adjudication hit an unresolved
    /// Space→profile binding (store not fully delivered yet).
    /// Re-adjudicated on the next store emission; never judged "not mine"
    /// on a missing binding.
    private var pendingColdStartRepairEntryIndices: Set<Int> = []

    /// What the cold-start repair should do with one saved entry, given the
    /// receipts so far. Pure and static so the three-way rule — repair /
    /// pending / none — is pinned by table (`LazySpaceRestoreWiringTests`).
    ///
    /// `.pending` is the load-bearing third state: receipts arrive well
    /// inside the cold start's first second, before the SwiftData store's
    /// first full delivery, and a nil binding read then means "not known
    /// yet", not "not this profile". Collapsing it into `.none` would judge
    /// the entry once, wrongly — and the one-shot receipt would never
    /// re-ask.
    enum ColdStartRepairDecision: Equatable {
        case repair
        case pending
        case none
    }

    static func coldStartRepairDecision(
        activeSpaceId: String?,
        activeSpaceEligible: Bool,
        entryWindowMap: [Int: String],
        isParkedOnlyEntry: Bool,
        isClaimed: Bool,
        isRepaired: Bool,
        boundProfileId: String?,
        replayedWindowIdsByProfileId: [String: Set<Int>],
        receiptWindowIds: Set<Int>
    ) -> ColdStartRepairDecision {
        guard !isParkedOnlyEntry, !isClaimed, !isRepaired,
              let activeSpaceId, activeSpaceEligible else { return .none }
        // The ids the classifier named eager for this entry: its windows on
        // its active Space. None ⇒ nothing was eager ⇒ nothing to repair
        // (the entry's windows all park, by design).
        let eagerIds = Set(
            entryWindowMap.filter { $0.value == activeSpaceId }.keys)
        guard !eagerIds.isEmpty else { return .none }
        guard let profileId = boundProfileId else { return .pending }
        guard let replayed = replayedWindowIdsByProfileId[profileId] else {
            // The binding is known and that profile has not reported yet;
            // its own receipt settles this entry when it does. Distinct from
            // `.pending`, which waits on the binding, not the receipt.
            return .none
        }
        guard replayed.isDisjoint(with: eagerIds) else { return .none }
        guard receiptWindowIds.isDisjoint(with: eagerIds) else { return .none }
        return .repair
    }

    /// Applies the replay-half receipt (delegate
    /// `coldStartParkedGhostWindows:replayedForProfile:replayedWindowIds:`):
    /// the parked half exactly as the plain receipt, then the repair
    /// adjudication the replay half makes possible — the reporting profile's
    /// replay scanned its whole session file before sending this, so an
    /// eager id of one of its entries that it did not replay names a window
    /// no launch will ever get back on its own (REQUIREMENTS R2 violation,
    /// the placeholder-at-quit shape).
    func applyColdStartReplayReceipt(windowIdsByProfileId: [String: [Int]],
                                     reportingProfileId: String,
                                     replayedWindowIds: [Int]) {
        coldStartReplayedWindowIdsByProfileId[reportingProfileId, default: []]
            .formUnion(replayedWindowIds)
        coldStartReceiptWindowIds.formUnion(replayedWindowIds)
        for windowIds in windowIdsByProfileId.values {
            coldStartReceiptWindowIds.formUnion(windowIds)
        }
        applyColdStartParkedGhostReceipt(
            windowIdsByProfileId: windowIdsByProfileId)
        settleColdStartRepairs()
    }

    /// Re-runs adjudications parked on an unresolved binding. Called from
    /// `handleSpacesUpdate` — the store delivery is the very signal the
    /// deferral waited for.
    fileprivate func settlePendingColdStartRepairsIfNeeded() {
        guard !pendingColdStartRepairEntryIndices.isEmpty else { return }
        settleColdStartRepairs()
    }

    /// Adjudicates every saved entry against the receipts so far; spawns
    /// the repairs, records the deferrals. Idempotent: claimed, repaired
    /// and settled entries answer `.none` and drop out.
    private func settleColdStartRepairs() {
        guard !coldStartReplayedWindowIdsByProfileId.isEmpty else { return }
        let agentSpaceIds = Set(spaces.filter { space in
            space.isAgentSpace == true || MainActor.assumeIsolated {
                AgentSpaceManager.shared.isAgentSpace(space.spaceId)
            }
        }.map(\.spaceId))
        var stillPending: Set<Int> = []
        for index in restoreEntries.indices {
            let entry = restoreEntries[index]
            let eligible = entry.activeSpaceId.map { active in
                !Self.isIncognitoSpaceId(active)
                    && !agentSpaceIds.contains(active)
            } ?? false
            let decision = Self.coldStartRepairDecision(
                activeSpaceId: entry.activeSpaceId,
                activeSpaceEligible: eligible,
                entryWindowMap: entry.windowMap,
                isParkedOnlyEntry: entry.isParkedOnlyEntry,
                isClaimed: restoredSlotsByIndex[index] != nil,
                isRepaired: coldStartRepairedEntryIndices.contains(index),
                boundProfileId: entry.activeSpaceId.flatMap {
                    boundProfileId(forSpaceId: $0)
                },
                replayedWindowIdsByProfileId:
                    coldStartReplayedWindowIdsByProfileId,
                receiptWindowIds: coldStartReceiptWindowIds)
            switch decision {
            case .none:
                continue
            case .pending:
                stillPending.insert(index)
            case .repair:
                performColdStartRepair(entryIndex: index)
            }
        }
        if !stillPending.isEmpty,
           stillPending != pendingColdStartRepairEntryIndices {
            AppLogInfo("[SpaceManager] cold start repair: \(stillPending.count) entry(ies) pending an unresolved Space→profile binding — re-adjudicating on the next store delivery")
        }
        pendingColdStartRepairEntryIndices = stillPending
    }

    /// Spawns the missing entry back per REQUIREMENTS D8: one NTP window on
    /// the entry's active Space, claiming the entry so its parked siblings
    /// materialize on a Space switch exactly as if the window had been
    /// replayed (R5). Screening mirrors `repairSlotsWithAbsentActiveSpace`:
    /// only an automatically-switchable Space spawns, and never one whose
    /// window another slot already owns.
    private func performColdStartRepair(entryIndex: Int) {
        guard let activeId = restoreEntries[entryIndex].activeSpaceId else {
            return
        }
        coldStartRepairedEntryIndices.insert(entryIndex)
        // Resolve through the store as well as the live cache, the same way
        // `boundProfileId(forSpaceId:)` does. On a cold launch the `spaces`
        // publisher delivers a partial list first, and the repair latch above
        // is already spent by the time this runs — so a Space the store holds
        // but the publisher has not delivered yet would be refused for good,
        // with no retry. That is the shape this file already got wrong once,
        // in the ghost materialization; this is the second site.
        var resolvedSpace = spaces.first(where: { $0.spaceId == activeId })
        if resolvedSpace == nil, let account = boundAccount {
            resolvedSpace = MainActor.assumeIsolated {
                self.storeSpaces(of: account)
                    .first(where: { $0.spaceId == activeId })
            }
        }
        // Two refusals, two strings. They used to share one, which made the
        // transient one ("not delivered yet") indistinguishable from the
        // terminal one ("this Space type never spawns") in the log — so no
        // recorded run could ever be attributed to either.
        guard let model = resolvedSpace else {
            AppLogWarn("[SpaceManager] cold start repair: entry \(entryIndex)'s active Space \(activeId) is in neither the delivered Space list (\(spaces.count) delivered) nor the store — left unrepaired")
            return
        }
        guard isAutomaticSwitchTarget(model) else {
            AppLogWarn("[SpaceManager] cold start repair: entry \(entryIndex)'s active Space \(activeId) is not an automatic switch target — left unrepaired")
            return
        }
        guard !slots.contains(where: {
            $0.windowController(for: activeId) != nil
        }) else {
            AppLogWarn("[SpaceManager] cold start repair: another window already surfaces Space \(activeId) — left unrepaired")
            return
        }
        AppLogInfo("[SpaceManager] cold start repair: no saved window arrived for entry \(entryIndex)'s active Space \(activeId) — spawning it")
        let slot = slotForRestoreIndex(entryIndex, fallbackSpaceId: activeId)
        slot.activate(
            spaceId: activeId, animated: false,
            onActivationFailed: { [weak self, weak slot] in
                guard let self, let slot else { return }
                AppLogError("[SpaceManager] cold start repair: the spawn for Space \(activeId) failed — reclaiming the minted slot")
                // Unbind only our own mint: a stand-in window claiming by
                // profile may have attached to this entry between the spawn
                // request and this failure, and its binding must survive.
                //
                // Order is load-bearing: this unbind must stay ABOVE the
                // reclaim below. The binding is what scopes
                // `parkedGhostEntries(for:)` — `removeSlot`'s first step — to
                // this entry's parked siblings, so reclaiming first hands
                // them to the destroy path at the end of that same call.
                // Nothing type-checks this either way round;
                // `spawnPersistedSpaceWindow`'s own failure path carries the
                // full reasoning and unwinds in this same order.
                if self.restoredSlotsByIndex[entryIndex] === slot {
                    self.restoredSlotsByIndex.removeValue(forKey: entryIndex)
                }
                _ = self.reclaimMintedSlot(slot, mintedForThisAttempt: true)
            })
    }

    /// The parked ghost window an activation of `spaceId` materializes, or
    /// nil when none is parked. Lowest id on a corrupt duplicate (two parked
    /// ids naming one Space) so the pick is deterministic rather than a hash
    /// walk — the same ordering rule every other snapshot pick uses. Pure
    /// and static so the rule is pinned by table.
    static func parkedGhostWindowId(in parkedGhosts: [Int: String],
                                    forSpaceId spaceId: String) -> Int? {
        parkedGhosts.filter { $0.value == spaceId }.keys.min()
    }

    /// The parked ghost a Space-wide operation should materialize, or nil.
    /// Read by `changeProfile` only: re-profiling retires the Space's ghost
    /// no matter which entry parked it, so the lookup is deliberately
    /// unscoped. Activations must NOT use this — they go through the
    /// entry-scoped overload below, or a ghost surfaces in a window group
    /// the user never put it in (ticket 26).
    func parkedGhostWindowId(forSpaceId spaceId: String) -> Int? {
        Self.parkedGhostWindowId(in: parkedGhostSpaceIdsByWindowId,
                                 forSpaceId: spaceId)
    }

    /// The parked window an activation of `spaceId` FROM `slot` should
    /// materialize, or nil. Scoped to the saved entry the slot reattached
    /// to (`parkedGhostEntries`, the same ownership rule the snapshot
    /// writer applies): a ghost belongs to the (entry, Space) combination
    /// it was parked from, so only the slot that inherited that entry may
    /// claim it. A slot that claimed no entry — Cmd+N, a spawn, a
    /// materialization — owns no ghosts and spawns fresh. Read by
    /// `SpaceWindowSlot.activate` (the F4 ghost row), and by `openWindow` to
    /// tell a materialized ghost from a fresh window.
    func parkedGhostWindowId(forSpaceId spaceId: String,
                             in slot: SpaceWindowSlot) -> Int? {
        Self.parkedGhostWindowId(in: parkedGhostEntries(for: slot),
                                 forSpaceId: spaceId)
    }

    /// The two records `consumeParkedGhost` retires, kept together so a
    /// materialization Chromium refuses only for now can put them back
    /// exactly as it found them (`reinstateParkedGhost`).
    struct ParkedGhostRecord {
        let windowId: Int
        let spaceId: String
        /// nil when the window held no unclaimed restore index — putting the
        /// record back must then leave it out rather than invent one.
        let restoreIndex: Int?
    }

    /// Retires the ghost bookkeeping for one parked window, handing back what
    /// it removed. Both records go together: the park entry is what routes an
    /// activation to materialization, and the unclaimed restore index is what
    /// folds the entry into the persisted snapshot — whether the window just
    /// materialized (it is live now; the live map speaks for it) or its
    /// record turned out stale (nothing can ever satisfy it), keeping either
    /// half would hand the next persist or reopen a window that no longer
    /// exists to park.
    ///
    /// nil when nothing was parked under `windowId`.
    @discardableResult
    fileprivate func consumeParkedGhost(windowId: Int) -> ParkedGhostRecord? {
        guard let spaceId = parkedGhostSpaceIdsByWindowId.removeValue(forKey: windowId) else {
            restoreIndexByWindowId.removeValue(forKey: windowId)
            return nil
        }
        return ParkedGhostRecord(
            windowId: windowId,
            spaceId: spaceId,
            restoreIndex: restoreIndexByWindowId.removeValue(forKey: windowId))
    }

    /// Retires the parked-ghost bookkeeping for a window Chromium has just
    /// rebuilt on its own: the tab-restore stack in full ("Reopen Closed
    /// Window"), or the parked window itself, to put a closed tab back into it.
    /// Returns whether `windowId` was parked.
    ///
    /// The mirror image of the prune Chromium arms when a replay hands a saved
    /// window back: there the undo entry goes because the window came back as
    /// a restored one, here the parked record goes because the window came
    /// back through the undo entry. Keeping this half would hand the user the
    /// same window group twice — once from the stack now, once more when they
    /// switch to the Space whose record still says its window is parked
    /// (REQUIREMENTS R4, D12).
    ///
    /// Unconditional by design: the two sides key on the same window id, and
    /// Chromium has already dropped its half by the time this runs. For a
    /// window nothing parked it is a no-op — and that is the ordinary case,
    /// since most closed windows were never parked at all.
    ///
    /// Discarded, not migrated: the restored entry rebuilds the whole group,
    /// so the record has nothing left to describe. When R3b lands (the saved
    /// siblings hang back on the window they were saved with) this has to
    /// become a migration onto the rebuilt window instead of a drop.
    @discardableResult
    func retireRebuiltParkedGhost(windowId: Int) -> Bool {
        guard let record = consumeParkedGhost(windowId: windowId) else { return false }
        AppLogInfo("[SpaceManager] Chromium rebuilt window \(windowId) — retired its parked ghost (Space \(record.spaceId))")
        return true
    }

    /// Whether a window claimed from the snapshot is one of a session restore's
    /// replay. A window still parked here outside of a restore was rebuilt to
    /// put a closed tab back into it: the user is about to look at it, so it
    /// must not be concealed with the replayed siblings.
    static func isSessionReplay(restoreInFlight: Bool, wasParked: Bool) -> Bool {
        restoreInFlight || !wasParked
    }

    /// Windows Chromium is rebuilding with tabs this side has yet to be sent.
    /// It delivers them before the rebuild's call stack unwinds.
    private(set) var windowIdsAwaitingRestoredTabs: Set<Int> = []

    func awaitRestoredTabs(windowId: Int, spaceId: String) {
        windowIdsAwaitingRestoredTabs.insert(windowId)
        AppLogInfo("[SpaceManager] window \(windowId) of Space \(spaceId) awaits its restored tabs")
        DispatchQueue.main.async { self.windowIdsAwaitingRestoredTabs.remove(windowId) }
    }

    /// Puts a consumed record back, for the one caller that consumes before
    /// it knows the answer: `materializeParkedGhost` has to retire the
    /// bookkeeping BEFORE the bridge call (a window arriving inside that call
    /// persists a snapshot, which must not fold the park entry in next to the
    /// live window), and a refusal that leaves the ghost parked has to undo
    /// that. Nothing else may run in between — a refused materialization
    /// creates no window and touches nothing on the Chromium side — so the
    /// pair is a plain save-and-restore rather than a merge.
    fileprivate func reinstateParkedGhost(_ record: ParkedGhostRecord) {
        parkedGhostSpaceIdsByWindowId[record.windowId] = record.spaceId
        if let restoreIndex = record.restoreIndex {
            restoreIndexByWindowId[record.windowId] = restoreIndex
        }
    }

    /// Retires parked ghosts (windowId → spaceId) everywhere they are
    /// recorded: the Mac bookkeeping now, and the chromium store + session
    /// file once each ghost's profile is loaded. This is the wiring half of
    /// Space-close semantics for a window that exists only in the session
    /// file — its Space was deleted, or the window group it was saved with
    /// went away — and without the chromium half the next unfiltered
    /// restore would replay the window as a loose one.
    ///
    /// Profiles are resolved synchronously, before the caller mutates the
    /// store (a deleted Space's row is gone by the time the async load
    /// completes). A drop the chromium side refuses (record already gone,
    /// profile never loaded this run) is logged and accepted: the Mac
    /// records are gone either way, and the residue self-heals at the next
    /// cold start's unfiltered replay.
    ///
    /// `keepingChromiumRecordsOf` names ghosts whose chromium record stays:
    /// only their Mac record is retired.
    fileprivate func dropParkedGhosts(_ ghosts: [Int: String], reason: String,
                                      keepingChromiumRecordsOf kept: Set<Int> = []) {
        guard !ghosts.isEmpty else { return }
        // Absence from this map IS the "no profile resolves" case below.
        let profileIdsByWindowId: [Int: String] = ghosts.compactMapValues {
            boundProfileId(forSpaceId: $0)
        }
        for windowId in ghosts.keys {
            consumeParkedGhost(windowId: windowId)
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                  .dropGhostWindow(_:profileId:completion:))) else {
            AppLogWarn("[SpaceManager] \(reason): bridge unavailable or too old — \(ghosts.count) ghost record(s) dropped Mac-side only")
            return
        }
        for (windowId, spaceId) in ghosts.sorted(by: { $0.key < $1.key }) {
            if kept.contains(windowId) {
                AppLogInfo("[SpaceManager] \(reason): ghost \(windowId) (Space \(spaceId)) kept in chromium for Undo Close of its Window")
                continue
            }
            guard let profileId = profileIdsByWindowId[windowId],
                  !profileId.isEmpty else {
                AppLogWarn("[SpaceManager] \(reason): no profile resolves for ghost \(windowId) (Space \(spaceId)) — dropped Mac-side only")
                continue
            }
            dropChromiumGhostRecord(windowId: windowId, profileId: profileId,
                                    owner: "Space \(spaceId)", reason: reason, bridge: bridge)
        }
    }

    /// The chromium half of retiring one parked ghost: its store entry and
    /// its window in the profile's session file, once the profile is loaded.
    /// `owner` only names the ghost in the log lines.
    private func dropChromiumGhostRecord(windowId: Int, profileId: String, owner: String,
                                         reason: String, bridge: PhiChromiumBridgeProtocol) {
        bridge.ensureProfileLoaded(profileId) { success in
            guard success else {
                AppLogWarn("[SpaceManager] \(reason): profile \(profileId) failed to load — ghost \(windowId) dropped Mac-side only")
                return
            }
            bridge.dropGhostWindow(Int32(windowId), profileId: profileId) { ok in
                if ok {
                    AppLogInfo("[SpaceManager] \(reason): dropped ghost window \(windowId) (\(owner))")
                } else {
                    AppLogWarn("[SpaceManager] \(reason): chromium held no ghost \(windowId) (\(owner)) — record was stale")
                }
            }
        }
    }

    /// Retires parked windows among the ghosts a receipt reports that no
    /// Space maps to, for the profiles `owner` names (nil skips a profile;
    /// the string only names the ghost in the log lines). Two cases qualify,
    /// both windows nothing can ever claim:
    ///
    ///   * A profile no Space is bound to. Such a window is one the
    ///     coordinator discarded when it was live
    ///     (`discardWindowOnProfileWithoutSpace`): its close never left the
    ///     session file, so each launch would park it again, and a full
    ///     restore would replay it only to have it discarded again.
    ///   * Any profile, on the cold start right after a user-data import
    ///     (`coldStartFollowsUserDataImport`). The import replaces only the
    ///     `Phi` directory, so the session files still hold the windows of
    ///     the process that ran it while the snapshot comes from the backup;
    ///     a window the backup's snapshot cannot place belongs to no imported
    ///     Space.
    ///
    /// Returns the window ids it retired.
    private func dropUnmappedGhosts(
        _ unmapped: [Int], windowIdsByProfileId: [String: [Int]], reason: String,
        owner: (_ profileId: String) -> String?
    ) -> Set<Int> {
        guard !unmapped.isEmpty,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                  .dropGhostWindow(_:profileId:completion:))) else { return [] }
        let unmappedIds = Set(unmapped)
        var dropped: Set<Int> = []
        for (profileId, windowIds) in windowIdsByProfileId.sorted(by: { $0.key < $1.key }) {
            guard let owner = owner(profileId) else { continue }
            for windowId in windowIds.sorted() where unmappedIds.contains(windowId) {
                dropChromiumGhostRecord(windowId: windowId, profileId: profileId,
                                        owner: owner, reason: reason, bridge: bridge)
                dropped.insert(windowId)
            }
        }
        return dropped
    }

    /// Where the coordinator's fallback mint may land, as a pure rule:
    /// `resolved` stands unless it names a Space whose window is parked —
    /// minting a fresh window there would stand beside the parked one as a
    /// doubled Space, and the live window would then shadow the ghost for
    /// good — in which case the first clear automatic-switch target of the
    /// window's profile (strip order; any profile when unconstrained) takes
    /// its place. With no clear alternative the resolution stands: the
    /// doubled record is the lesser evil next to presenting the window as
    /// another profile's Space. Pure and static so the steering is pinned by
    /// table (`LazySpaceRestoreWiringTests`).
    static func steeredFallbackMintSpaceId(
        resolved: String,
        ghostSpaceIds: Set<String>,
        candidates: [(spaceId: String, profileId: String, isSwitchTarget: Bool)],
        profileId: String
    ) -> String {
        guard ghostSpaceIds.contains(resolved) else { return resolved }
        let alternative = candidates.first { candidate in
            candidate.isSwitchTarget
                && !ghostSpaceIds.contains(candidate.spaceId)
                && (profileId.isEmpty || candidate.profileId == profileId)
        }
        return alternative?.spaceId ?? resolved
    }

    /// `spaceId(boundTo:preferring:)` for the coordinator's fallback mint —
    /// the one resolution that CREATES a window for the Space it answers,
    /// which must therefore steer off ghost Spaces (see
    /// `steeredFallbackMintSpaceId`). Every other resolution path is free to
    /// answer one: an activation materializes it, and the tab-restore mint
    /// is protected at the source (parked ids never enter the undo stack).
    func fallbackMintSpaceId(boundTo profileId: String,
                             preferring preferred: String) -> String {
        let resolved = spaceId(boundTo: profileId, preferring: preferred)
        let ghostSpaceIds = Set(parkedGhostSpaceIdsByWindowId.values)
        let steered = Self.steeredFallbackMintSpaceId(
            resolved: resolved,
            ghostSpaceIds: ghostSpaceIds,
            candidates: spaces.map {
                (spaceId: $0.spaceId, profileId: $0.profileId,
                 isSwitchTarget: isAutomaticSwitchTarget($0))
            },
            profileId: profileId
        )
        if steered != resolved {
            AppLogInfo("[SpaceManager] fallback mint steered off ghost Space \(resolved) to \(steered)")
        } else if ghostSpaceIds.contains(steered) {
            // Un-steered onto a ghost Space, i.e. no clear alternative
            // existed. The branch with a user-visible consequence, and the
            // only trace of it: the new window doubles the Space, so
            // switching there finds it instead of the parked window, whose
            // tabs stay off screen until the next cold start replays them.
            AppLogWarn("[SpaceManager] fallback mint kept ghost Space \(steered) for profile \"\(profileId)\" — no clear alternative; that Space's parked window will not materialize this run")
        }
        return steered
    }

    /// How a failed materialization left the parked record — the one thing
    /// about a failure worth telling apart, because it decides what switching
    /// to the Space again will do.
    enum GhostMaterializeFailure: CaseIterable {
        /// Nothing is lost, only delayed: the Space's profile did not
        /// resolve, it failed to load, or Chromium refused for now (its
        /// profile is not loaded there either, or a reopen replay of it is
        /// still in flight). The parked window is still real on both sides
        /// and the next switch retries it.
        case recordKept
        /// Chromium held no such ghost, so the record was stale and has been
        /// dropped. Nothing can materialize now; the next switch opens the
        /// Space as a fresh window.
        case recordDropped
    }

    /// What Chromium's answer means for the record: nil when the window was
    /// rebuilt, otherwise the failure whose consequence gets logged. Only
    /// "no such ghost" retires the record — a refusal that leaves the ghost parked
    /// must not, because the session file still describes that window and a
    /// Space without its record opens a fresh window beside it. An outcome
    /// this build does not know keeps the record for the same reason. Pure
    /// and static so the rule is pinned by table
    /// (`LazySpaceRestoreWiringTests`).
    static func materializeFailure(
        for outcome: PhiGhostMaterializeOutcome
    ) -> GhostMaterializeFailure? {
        switch outcome {
        case .materialized:
            return nil
        case .noSuchGhost:
            return .recordDropped
        case .refusedForNow:
            return .recordKept
        @unknown default:
            return .recordKept
        }
    }

    /// What a failed materialization left behind, in the words its log line
    /// reports it in. The two outcomes get different text because they
    /// promise opposite things — reading "switching again retries it" after
    /// the record was dropped describes an action that will silently open an
    /// empty Space instead of the user's tabs. Pure and static so the choice
    /// is pinned by table, the way the other outcome rules here are.
    ///
    /// D7 used to put this on screen as an NSAlert keyed off
    /// `spaces.spaceSwitch.reopenWindowFailed` / `.savedWindowGone`. Since the
    /// 2026-08-12 ruling it is a log line only: both states are defensive, a
    /// healthy system reaches neither, and the modal charged every user a
    /// dialog for a failure they could not act on. What the alert carried and
    /// this must keep carrying is the distinction — the two cases may not
    /// collapse into one string.
    enum GhostMaterializeFailureLog {
        static func consequence(for outcome: GhostMaterializeFailure) -> String {
            switch outcome {
            case .recordKept:
                return "parked window kept, no window opened — switching to this Space again retries it"
            case .recordDropped:
                return "parked record dropped, no window opened — switching to this Space again opens a new, empty window"
            }
        }
    }

    /// The profileId a Space is bound to, or nil if unknown. Reads the live
    /// `spaces` cache, falling back to a direct main-context fetch on the
    /// cold-launch path where the async publisher hasn't delivered yet (same
    /// assumption as `spaceId(boundTo:preferring:)`).
    ///
    /// The one resolution both halves of the ghost lifecycle use — the drop
    /// and the materialization. They used to each have their own, and the
    /// materialization's read the cache only: before the store converged it
    /// refused a perfectly good record with "no bound profile" while the drop
    /// path resolved the same Space fine.
    fileprivate func boundProfileId(forSpaceId spaceId: String) -> String? {
        if let cached = spaces.first(where: { $0.spaceId == spaceId })?.profileId {
            return cached
        }
        guard let account = boundAccount else { return nil }
        return MainActor.assumeIsolated {
            self.storeSpaces(of: account).first(where: { $0.spaceId == spaceId })?.profileId
        }
    }

    /// Resolves the Chromium identity owned by a URL Rule's user-Space target.
    /// The store fallback inside `boundProfileId` keeps cold external opens
    /// correct before the asynchronous Space publisher has converged.
    @MainActor
    func profileId(forURLRuleTargetSpaceId spaceId: String) -> String? {
        guard !Self.isIncognitoSpaceId(spaceId),
              spaceId != Self.kioskRuleTargetId else {
            AppLogDebug(
                "[ExternalKioskRouting] profile lookup rejected reserved "
                    + "targetSpace=\(spaceId)"
            )
            return nil
        }
        let foundInCache = spaces.contains(where: { $0.spaceId == spaceId })
        let profileId = boundProfileId(forSpaceId: spaceId)
        AppLogDebug(
            "[ExternalKioskRouting] profile lookup targetSpace=\(spaceId) "
                + "source=\(foundInCache ? "cache" : "store") "
                + "profile=\(profileId ?? "none")"
        )
        return profileId
    }

    /// Captures the concrete Chromium profile that a fresh Guest default
    /// Space must belong to. The coordinator calls this only for normal
    /// windows; Incognito and Agent profiles must never become its owner.
    func observeNormalWindowProfileForDefaultSpace(_ profileId: String) {
        guard !profileId.isEmpty,
              observedNormalWindowProfileId == nil else { return }
        observedNormalWindowProfileId = profileId
        guard ApplicationState.shared.isGuest,
              spacesCancellable != nil else { return }
        ensureDefaultSpaceForCurrentAccountIfReady()
    }

    /// The Spaces a Chromium-initiated window is attributed against.
    ///
    /// `spaces` is fed by an async publisher chain (`bind`'s Task →
    /// SwiftData publisher → main queue) and the first Chromium windows
    /// of a launch reliably arrive before it delivers — checking the
    /// cache alone would no-op exactly on the cold-launch path the
    /// profile-consistency rule exists for. Fall back to a direct
    /// main-context fetch; every caller is on the main thread (Chromium's
    /// window-created callback), the same assumption `applyResolvedTheme`
    /// makes.
    private func spacesKnownForWindowAttribution() -> [Space] {
        if !spaces.isEmpty { return spaces }
        guard let account = boundAccount else { return [] }
        // The bound store's Spaces (the data core's read model on this branch).
        return MainActor.assumeIsolated {
            self.storeSpaces(of: account)
        }
    }

    /// Whether a normal window on `profileId` has no Space it could be
    /// presented as: the account's Spaces are known, and none of them is
    /// bound to that profile.
    ///
    /// Chromium opens such a window on its own — a profile's settings page
    /// when that profile has no browser, a session replay of an earlier one,
    /// the startup fallback for a last-active profile — and presenting it as
    /// whichever Space happens to be preferred would show that profile's
    /// logins and pinned tabs under another profile's Space. The coordinator
    /// discards the window instead (`discardWindowOnProfileWithoutSpace`).
    ///
    /// False while no user Space is known: before the account binds, and on
    /// a first launch or a Guest session whose default Space is created from
    /// this very window's profile (`observeNormalWindowProfileForDefaultSpace`).
    func hasNoSpace(boundTo profileId: String) -> Bool {
        Self.isProfileWithoutSpace(
            profileId: profileId,
            knownSpaces: spacesKnownForWindowAttribution().map {
                (profileId: $0.profileId,
                 isUserSpace: !Self.isIncognitoSpaceId($0.spaceId) && !$0.isAgentSpace)
            })
    }

    /// The pure half of `hasNoSpace(boundTo:)`. Any Space bound to the
    /// profile keeps its window, an agent or Incognito Space included: only
    /// the case `spaceId(boundTo:preferring:)` cannot resolve is discarded.
    /// Pure and static so the rule is pinned by table.
    static func isProfileWithoutSpace(
        profileId: String,
        knownSpaces: [(profileId: String, isUserSpace: Bool)]
    ) -> Bool {
        guard !profileId.isEmpty,
              knownSpaces.contains(where: \.isUserSpace) else { return false }
        return !knownSpaces.contains { $0.profileId == profileId }
    }

    /// Opens the persisted last-active Space when discarding a window on a
    /// profile no Space uses left the app with no browser window and none on
    /// its way. That window can be the only one a launch opens (Chromium's
    /// last-active profile list naming just that profile), and the Dock
    /// reopen cannot recover from it: with no slot window ever hosted it
    /// stays with Chromium's handler, which opens the same profile again.
    ///
    /// Called a moment after the discard rather than at once, so a launch's
    /// other profiles have replayed their windows before this reads the app
    /// as windowless.
    func openPersistedSpaceIfDiscardLeftNoWindow() {
        let liveWindows = liveNonShadowWindowCount
        let heldSlots = slotOccupancy.filter(Self.slotHoldsOrAwaitsWindow).count
        guard !isSessionRestoreInFlight, liveWindows == 0, heldSlots == 0 else {
            AppLogInfo("[SpaceManager] discarding a window on a profile no Space uses left other windows in place: liveNonShadowWindows=\(liveWindows), slotsHoldingWindows=\(heldSlots), restoreInFlight=\(isSessionRestoreInFlight)")
            return
        }
        let spawned = spawnPersistedSpaceWindow()
        AppLogInfo("[SpaceManager] no window left after discarding one on a profile no Space uses; persisted Space \(spawned ? "spawn requested" : "did not resolve")")
    }

    /// Resolves the Space a normal window whose Chromium profile is
    /// `profileId` may be tagged with. A window must only be presented as a
    /// Space bound to its own profile: pinned tabs (and bookmarks) are
    /// loaded from the controller's profileId, so a mismatched pair
    /// displays another profile's pinned tabs inside the Space.
    ///
    /// Returns `preferred` when that Space is bound to `profileId`.
    /// Otherwise picks the active Space of the first slot (keySlot first)
    /// whose active Space is bound to `profileId` — the user's most
    /// relevant on-screen context for that profile — then the first Space
    /// in strip order bound to `profileId`. Falls back to `preferred`
    /// unchanged when `profileId` is empty or no known Space is bound to
    /// it; there is nothing more consistent to offer.
    ///
    /// Used by `PhiChromiumCoordinator.mainBrowserWindowCreated` on every
    /// resolution path. The spawn path requests the Space's own profile so
    /// this is a pass-through there; it corrects the Chromium-initiated
    /// paths (Cmd+N while the key slot shows another profile's Space,
    /// session-restore claim misses, first-restored-window reuse reporting
    /// restoredFromWindowId == 0).
    func spaceId(boundTo profileId: String, preferring preferred: String) -> String {
        guard !profileId.isEmpty else { return preferred }
        let known = spacesKnownForWindowAttribution()
        func boundProfileId(of spaceId: String?) -> String? {
            guard let spaceId else { return nil }
            return known.first(where: { $0.spaceId == spaceId })?.profileId
        }
        if boundProfileId(of: preferred) == profileId {
            return preferred
        }
        var orderedSlots: [SpaceWindowSlot] = []
        if let keySlot, !keySlot.isAthenaSidebarHidden { orderedSlots.append(keySlot) }
        orderedSlots.append(contentsOf: userSlots.filter { $0 !== keySlot })
        let slotMatch = orderedSlots
            .compactMap { $0.activeSpaceId }
            .first(where: { boundProfileId(of: $0) == profileId })
        guard let resolved = slotMatch
                ?? known.first(where: { $0.profileId == profileId })?.spaceId else {
            AppLogWarn("[SpaceManager] No Space bound to profile \(profileId); keeping Space \(preferred)")
            return preferred
        }
        AppLogWarn("[SpaceManager] Space \(preferred) is not bound to profile \(profileId); re-resolved to \(resolved)")
        return resolved
    }

    private func ensureDefaultSpaceForCurrentAccountIfReady() {
        guard let account = boundAccount,
              AccountController.shared.localDataAccount === account,
              let profileId = Self.profileIdForDefaultSpaceCreation(
                  isGuest: ApplicationState.shared.isGuest,
                  isGuestAccountPromotionInProgress: ApplicationState
                      .shared.isGuestAccountPromotionInProgress,
                  isBoundToDefaultAccount:
                      account === AccountController.defaultAccount,
                  observedNormalWindowProfileId:
                      observedNormalWindowProfileId
              ) else { return }
        // The default Space is part of the core's first rows.
        _ = (account, profileId)
        ensureDataCoreFirstRowsIfReady()
    }

    @objc private func handleProfileListChangedForDataCore() {
        ensureDataCoreFirstRowsIfReady()
    }

    /// Gives an empty account its first rows in the data core
    /// (docs/phi-data-core.md). It needs what the legacy default-Space
    /// bootstrap needs and the complete native Profile list as well, so it
    /// also runs when that list changes. The core accepts the rows only for a
    /// store without rows, so a repeated call changes nothing.
    private func ensureDataCoreFirstRowsIfReady() {
        guard let account = boundAccount,
              AccountController.shared.localDataAccount === account,
              let owner = Self.profileIdForDefaultSpaceCreation(
                  isGuest: ApplicationState.shared.isGuest,
                  isGuestAccountPromotionInProgress: ApplicationState
                      .shared.isGuestAccountPromotionInProgress,
                  isBoundToDefaultAccount:
                      account === AccountController.defaultAccount,
                  observedNormalWindowProfileId:
                      observedNormalWindowProfileId
              ),
              let rows = Self.dataCoreFirstRows(owner: owner) else { return }
        account.dataCore.ensureFirstRows(rows)
    }

    /// The first rows of an empty store whose default Space belongs to the
    /// native Profile `owner`, from the device as it is now; nil while the
    /// Profile list or the settings cannot be read completely. A sign-in from
    /// Guest Mode gives them to the account before it is bound.
    static func dataCoreFirstRows(owner: String) -> DataCoreFirstRows? {
        guard let profiles = ProfileManager.readProfiles(),
              let preferences = DataCoreSettings.capture() else { return nil }
        return DataCoreFirstRows(
            owner: owner,
            // Each with its device-only mark, as every list the core is given.
            profiles: profiles.map(DataCoreChromiumProfiles.native),
            rootTitle: NSLocalizedString("localData.bookmarks.rootFolderTitle",
                                         value: "Bookmarks",
                                         comment: "Default root bookmarks folder title"),
            preferences: preferences
        )
    }

    /// The Space a tab-restored window ("Reopen Closed Window") should come
    /// back on, or nil when the Space Chromium reported is unusable and the
    /// caller should fall back to its normal placement.
    ///
    /// `restoredSpaceId` is stamped into the restore entry when the window
    /// closes and travels with it, so unlike the session-restore snapshot it
    /// stays valid across a relaunch. It can still go stale: the Space may have
    /// been deleted since, or — for an Incognito Space — reaped along with its
    /// last window. Agent Spaces are excluded for the same reason automatic
    /// switches skip them.
    ///
    /// The result is re-bound to `profileId` so the window is never presented
    /// as a Space belonging to another profile (which would surface that
    /// profile's pinned tabs), matching every other resolution path.
    func restoredSpaceTarget(_ restoredSpaceId: String?, profileId: String) -> String? {
        guard let restoredSpaceId, !restoredSpaceId.isEmpty else { return nil }
        let known = spacesKnownForWindowAttribution()
        guard let model = known.first(where: { $0.spaceId == restoredSpaceId }),
              isAutomaticSwitchTarget(model) else { return nil }
        // Validate what we are about to RETURN, not just what was asked for:
        // `spaceId(boundTo:)` re-resolves to another Space of `profileId` when
        // the stamped one no longer belongs to it (the user changed the Space's
        // profile after the window closed), and that replacement is picked in
        // strip order — it could land on an Agent Space, which no automatic
        // placement may use. Decline instead, and let the caller fall back.
        let resolved = spaceId(boundTo: profileId, preferring: model.spaceId)
        guard let resolvedModel = known.first(where: { $0.spaceId == resolved }),
              isAutomaticSwitchTarget(resolvedModel) else { return nil }
        return resolved
    }

    /// The Window each window close Undo Close is bringing back puts its
    /// members into, from the first member's arrival until Chromium reports
    /// the set settled (`windowCloseSetDidSettle`). Dropped with the slot too.
    private var slotsByWindowCloseId: [String: SpaceWindowSlot] = [:]

    /// The slot a tab-restored window ("Reopen Closed Window") on `spaceId`
    /// goes into: always a new one, except that every member of one Window
    /// that closed as a whole (`windowCloseId`, ADR 0013) goes into the slot
    /// its first arriving member minted.
    func slotForTabRestoredWindow(spaceId: String, windowCloseId: String?) -> SpaceWindowSlot {
        guard let windowCloseId else { return createSlot(initialSpaceId: spaceId) }
        if let slot = slotsByWindowCloseId[windowCloseId] {
            return slot
        }
        let slot = createSlot(initialSpaceId: spaceId)
        slotsByWindowCloseId[windowCloseId] = slot
        return slot
    }

    func windowCloseSetDidSettle(_ windowCloseId: String) {
        slotsByWindowCloseId.removeValue(forKey: windowCloseId)
    }

    /// Whether a member of a window close (ADR 0013) that Undo Close brought
    /// back has no Space to go back into: the Space stamped on it was deleted
    /// since, was moved to another Profile since (its tabs belong to the
    /// member's Profile, and `restoredSpaceTarget` would re-resolve them to
    /// another Space of it), or is an Agent Space. Such a member is closed on
    /// arrival, recording nothing, and its Space stays empty in the restored
    /// Window; its tabs are never moved into another Space.
    func discardsWindowCloseMember(restoredSpaceId: String?, profileId: String,
                                   windowCloseId: String?) -> Bool {
        guard windowCloseId != nil, let restoredSpaceId, !restoredSpaceId.isEmpty else { return false }
        // An empty profileId keeps the stamped Space, as in `spaceId(boundTo:preferring:)`.
        if !profileId.isEmpty,
           let space = spacesKnownForWindowAttribution().first(where: { $0.spaceId == restoredSpaceId }),
           space.profileId != profileId {
            return true
        }
        return restoredSpaceTarget(restoredSpaceId, profileId: profileId) == nil
    }

    /// Closes, through Chromium, a window that gets no slot. With
    /// `recordsNothing` the window is first marked so its close puts nothing
    /// on the recently-closed list; a framework that predates the mark
    /// records it as before. Returns false when there is no bridge to close
    /// it with.
    @discardableResult
    static func closeDiscardedWindow(windowId: Int64, recordsNothing: Bool,
                                     bridge: PhiChromiumBridgeProtocol?) -> Bool {
        guard let bridge else { return false }
        if recordsNothing {
            markWindowRecordsNothingOnClose(windowId: windowId, bridge: bridge)
        }
        bridge.executeCommand(Int32(CommandWrapper.IDC_CLOSE_WINDOW.rawValue), windowId: windowId)
        return true
    }

    /// Marks a window whose Space is gone (deleted, or moved to another
    /// profile) so that Chromium keeps no record of its close: nothing goes
    /// on the recently-closed list, and the session file drops the window
    /// instead of holding it as a closed window group. Without the mark the
    /// next cold start would still load the window's profile for a window
    /// no Space can show. Call before the window closes; a framework that
    /// predates the mark records the close as before.
    static func markWindowRecordsNothingOnClose(windowId: Int64, bridge: PhiChromiumBridgeProtocol?) {
        guard let bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.markWindowRecordsNothing(onClose:)))
        else { return }
        bridge.markWindowRecordsNothing(onClose: windowId)
    }

    /// Before a window-driven close of a whole Window cascades, tells
    /// Chromium which of its windows close together, which one it was
    /// presenting, and which of its Space instances are still parked
    /// (`parkedGhosts`, from `windowCloseGhosts(for:)`), so Undo Close can
    /// bring all of them back (ADR 0013). An empty `windowCloseId` takes the
    /// record back — the windows a vetoed cascade left open, whose later
    /// closes are closes of their own. Skipped against a framework that
    /// predates it: its entries then restore one at a time, the old behavior.
    ///
    /// Returns the parked ghosts Chromium now keeps for the Undo Close: none
    /// against a framework that takes no ghosts with the record.
    @discardableResult
    static func sendWindowCloseRecord(_ windowCloseId: String, windowIds: [Int],
                                      frontWindowId: Int?,
                                      parkedGhosts: [[String: Any]] = [],
                                      bridge: PhiChromiumBridgeProtocol?) -> [[String: Any]] {
        guard let bridge, !windowIds.isEmpty else { return [] }
        let ids = windowIds.map { NSNumber(value: $0) }
        if bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setWindowCloseId(_:forWindowIds:frontWindowId:parkedGhosts:))) {
            bridge.setWindowCloseId(windowCloseId, forWindowIds: ids,
                                    frontWindowId: Int64(frontWindowId ?? 0),
                                    parkedGhosts: parkedGhosts)
            return parkedGhosts
        }
        if bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setWindowCloseId(_:forWindowIds:frontWindowId:))) {
            bridge.setWindowCloseId(windowCloseId, forWindowIds: ids,
                                    frontWindowId: Int64(frontWindowId ?? 0))
        }
        return []
    }

    /// The Space instances `slot` still has parked as lazy-restore ghosts, in
    /// the shape `sendWindowCloseRecord` hands Chromium. A ghost whose Space
    /// no longer resolves to a Profile is left out: Chromium could not find
    /// its record.
    func windowCloseGhosts(for slot: SpaceWindowSlot) -> [[String: Any]] {
        parkedGhostEntries(for: slot).sorted { $0.key < $1.key }.compactMap { windowId, spaceId in
            guard let profileId = boundProfileId(forSpaceId: spaceId), !profileId.isEmpty else { return nil }
            return ["windowId": windowId, "spaceId": spaceId, "profileId": profileId]
        }
    }

    /// Set once app termination begins (see `markTerminating`) and cleared if
    /// that quit is called off (`clearTerminating`). Quit tears the
    /// slots down window-by-window, and every teardown step that reaches
    /// `persistSlotsSnapshot` would otherwise rewrite the snapshot with the
    /// dismantled (eventually empty) layout — wiping the healthy grouping the
    /// next launch needs to reattach restored windows. Freeze persistence here.
    private(set) var isTerminating = false

    /// Called when quit begins, from `AppController`'s handler for
    /// `PhiWillTryToTerminateApplicationNotification` — posted by
    /// phi_app_controller_mac.mm's -tryToTerminateApplication once the quit is
    /// past the confirm sheet and the in-progress-downloads prompt, BEFORE
    /// chrome::CloseAllBrowsers(), the only quit signal that fires ahead of the
    /// window teardown (the AppKit applicationWillTerminate hook runs after it).
    /// Once set, `persistSlotsSnapshot` no-ops, freezing the snapshot at the last
    /// healthy layout for the rest of the process's life — unless a page's
    /// beforeunload prompt calls the quit off, which `clearTerminating` answers.
    func markTerminating() {
        // Land a debounced frame write before the freeze, or quitting within a
        // second of the last drag persists the position the window had BEFORE
        // that drag — the freeze below makes every later write a no-op.
        // A quit landing inside a reopen's replay refuses this flush like any
        // other write (`mayPersistSlotsSnapshot`), losing that one pending
        // frame change rather than stamping a half-restored group as the
        // layout to come back to. That trade is deliberate.
        flushPendingSlotsSnapshotPersist()
        isTerminating = true
        discardSpacePrewarm()
    }

    /// Called when the quit that `markTerminating` froze the snapshot for is
    /// called off, from `AppController`'s handler for
    /// `PhiDidCancelTerminateApplicationNotification` — posted when a
    /// beforeunload prompt answered "stay" cancels the quit. That cancel lands
    /// before any window has closed (Chromium asks every window's handlers
    /// before it closes the first), so the frozen layout is still the live one
    /// and persistence simply resumes. Writes nothing: a frame change refused
    /// during the freeze is still pending (`pendingSlotsSnapshotPersistWorkItem`)
    /// and lands with the next write of any kind.
    func clearTerminating() {
        isTerminating = false
        scheduleSpacePrewarm()
    }

    /// Whether the live slot layout may be written over the saved snapshot at
    /// all right now. Each answer of `false` names a state in which the layout
    /// this side can see is a transient, not the group the next launch should
    /// reattach into — so the last complete one has to stand.
    ///
    /// * `isTerminating` — quit dismantles the slots window by window; see the
    ///   property for what a write during that costs.
    /// * `isSessionRestoreInFlight` — a windowless reopen replays its windows
    ///   one at a time, so every write before the replay settles describes a
    ///   half-restored group. The reopen writes once itself, from the
    ///   completion that reports every profile settled. Covers that reopen
    ///   ONLY: a cold launch replays the same way but has no settle signal on
    ///   this side, so it still writes once per restored window, plus once per
    ///   park receipt that changes what is recorded as parked
    ///   (`coldStartReceiptWritesSnapshot`). Gating that
    ///   on a wall clock instead would fire the batch write whether or not the
    ///   restore aborted — buying the write count by giving up the guarantee
    ///   that matters more.
    /// * `isAnySlotTearingDown` — a slot mid-cascade has a half-drained window
    ///   map, so a write from ANY trigger (AppKit's fullscreen teardown
    ///   notifications, tab-bar churn, a sibling's key change) persists a
    ///   partial group — dropping already-closed windows and the fullscreen
    ///   marker from the very snapshot the next reopen restores, which splits
    ///   the group into separate slots. The teardown's own endpoints persist
    ///   the settled state after clearing the cascade flag: `removeSlot`
    ///   shrinks the snapshot once the cascade drains, and
    ///   `recoverFromVetoedCascade` rewrites it after a veto.
    ///
    /// Pure and static so the three can be pinned down by table: they are what
    /// stands between a transient layout and the snapshot a reopen trusts, and
    /// inline they were untestable. The fourth refusal — never replacing a
    /// saved snapshot with an empty one — deliberately stays at the call site:
    /// it can only be answered from the built array, and answering here is
    /// precisely what avoids building it. `amendPersistedSnapshotActiveSpaceId`
    /// does not come through here either; it patches one field of an existing
    /// entry rather than rewriting the record, and says why.
    static func mayPersistSlotsSnapshot(
        isTerminating: Bool,
        isSessionRestoreInFlight: Bool,
        isAnySlotTearingDown: Bool
    ) -> Bool {
        !isTerminating && !isSessionRestoreInFlight && !isAnySlotTearingDown
    }

    /// Whether a write actually reaches the record: the three gates above,
    /// plus the fourth refusal — a record with nothing live in it — which only
    /// the built record can answer and therefore arrives as a parameter.
    ///
    /// `persistSlotsSnapshot` returns this, and `removeSlot` pairs its
    /// chromium-side ghost drop to it: a parked window leaves the store and
    /// the session file exactly when it left the snapshot, so the two halves
    /// of "snapshot entry ⇔ chromium record" cannot drift. The drop guard used
    /// to be its own hand-written copy of this list and held one and a half of
    /// the four — a slot closing while a sibling drained its windows emptied
    /// the store while the write meant to shrink the record was refused, and a
    /// beforeunload prompt nobody answers keeps a cascade running for as long
    /// as the user ignores it.
    ///
    /// The gate above is consulted twice on purpose, but not asked twice: the
    /// three values are computed ONCE and handed to both, so the cheap
    /// pre-build bail (which saves the whole rebuild) and this — the answer
    /// the drop side pairs to — cannot disagree about the same write.
    ///
    /// What is deliberately NOT in here: the write also returns false with no
    /// account bound to write to. Naming that alongside these would suggest it
    /// is a decision about the layout, which it is not; it is the absence of a
    /// destination. It refuses in the safe direction all the same — no
    /// account, no write, no drop — and it is the ONE refusal not on this
    /// table, so a reader looking for the complete list has to read the
    /// function.
    static func slotsSnapshotWriteLands(
        isTerminating: Bool,
        isSessionRestoreInFlight: Bool,
        isAnySlotTearingDown: Bool,
        hasLiveSlotEntry: Bool
    ) -> Bool {
        mayPersistSlotsSnapshot(
            isTerminating: isTerminating,
            isSessionRestoreInFlight: isSessionRestoreInFlight,
            isAnySlotTearingDown: isAnySlotTearingDown
        ) && hasLiveSlotEntry
    }

    /// What the watchdog below does when its deadline finds the reopen's
    /// restore transaction still open.
    struct SessionRestoreWatchdogOutcome: Equatable {
        /// Stop refusing snapshot writes.
        let releasesFreeze: Bool
        /// Whether the watchdog itself writes the snapshot. Always false, and
        /// separated out so it is pinned by a test rather than by a comment.
        let writesSnapshot: Bool
    }

    /// The watchdog releases the freeze and **writes nothing**.
    ///
    /// Writing here is the tempting mistake: the transaction is over, so why
    /// not persist? Because at this point the layout is whatever a hung
    /// restore left behind — writing it stamps exactly the half-restored group
    /// the freeze exists to keep out, reintroducing the defect this whole
    /// mechanism fixed, just later and rarer. Releasing is enough: the next
    /// ordinary layout change writes what the user actually has by then, and
    /// until it comes the last complete snapshot stands, which is correct.
    static func sessionRestoreWatchdogOutcome(
        isSessionRestoreInFlight: Bool
    ) -> SessionRestoreWatchdogOutcome {
        SessionRestoreWatchdogOutcome(
            releasesFreeze: isSessionRestoreInFlight, writesSnapshot: false)
    }

    /// Bounds how long `isSessionRestoreInFlight` may hold snapshot writes.
    ///
    /// The flag is cleared from one place: the completion that reports every
    /// profile settled. That completion is argued to be unmissable — every
    /// per-profile terminal, including failure, signals the Chromium barrier.
    /// A profile that **hangs** rather than terminating signals nothing, and
    /// then the flag is set for the life of the process: the app looks
    /// entirely normal while silently never recording its layout again, so
    /// every window the user moves afterwards is lost at the next launch.
    ///
    /// This is deliberately not a second completion path competing with the
    /// barrier — it never writes and never spawns anything. It is a timeout on
    /// a flag that gates all persistence, which is the kind of single point
    /// worth a bound even when the argument for its terminality is good.
    ///
    /// 30s against a measured restore of roughly two seconds: long enough that
    /// a merely slow machine never reaches it, short enough that the user has
    /// not yet done much rearranging to lose.
    private static let sessionRestoreWatchdogDeadline: TimeInterval = 30

    /// Cancelled by `endSessionRestoreTransaction`, so the ordinary path never
    /// reaches the deadline.
    private var sessionRestoreWatchdog: DispatchWorkItem?

    /// The windowMap `persistSlotsSnapshot` writes for one snapshot entry: the
    /// live controller map, plus every parked ghost of that entry still
    /// waiting — not yet claimed by a materialized window, its Space still in
    /// the store. A ghost's Space stays on the strip while its window exists
    /// only in the session file, and this entry is the one record mapping the
    /// two to each other; writing the live map alone (what the writer always
    /// did) would strand the window one persist cycle after the reopen that
    /// parked it.
    ///
    /// Called for both entry kinds `plannedSnapshotEntries` produces: a live
    /// slot passes its controller map, and an entry nothing live speaks for
    /// passes an EMPTY live map, which reduces this to "the ghosts of that
    /// entry that are still parked" — the same retirement rules, no second
    /// copy of them.
    ///
    /// Each ghost entry also leaves on its own the moment it stops describing
    /// a parked window, with nobody erasing it: materializing consumes the
    /// unclaimed id, deleting the Space removes it from the store, and either
    /// way the entry fails this filter at the next write. A live window wins
    /// an id collision outright — current-run ids and parked previous-session
    /// ids never legitimately collide (the id generator is monotonic across
    /// runs), so the parked value is the stale one.
    ///
    /// With nothing parked the answer is the live map unchanged, which is
    /// what keeps today's snapshot byte-identical while nothing arms the
    /// lazy reopen. Pure and static so the rule is pinned by table
    /// (`SlotSnapshotGhostPreservationTests`).
    static func persistedWindowMap(
        liveWindowMap: [Int: String],
        parkedGhosts: [Int: String],
        unclaimedWindowIds: Set<Int>,
        liveSpaceIds: Set<String>
    ) -> [Int: String] {
        let stillParked = parkedGhosts.filter { ghost in
            unclaimedWindowIds.contains(ghost.key) && liveSpaceIds.contains(ghost.value)
        }
        return liveWindowMap.merging(stillParked) { live, _ in live }
    }

    /// Which saved entry a parked ghost rides with: the recorded park set, cut
    /// down to the windows of that entry's own map. This is the whole of "a
    /// ghost never migrates" — an entry folds in the ghosts it was classified
    /// from and no others, so a Space cannot surface in a window group the
    /// user never put it in.
    ///
    /// Keyed by the SAVED entry rather than by the live slot that reattached
    /// to it, because the slot dies first and the record has to outlive it:
    /// closing the window group drops the binding while the freeze deliberately
    /// keeps the entries, and an eager window whose id went stale never
    /// establishes one at all. Ownership by slot made both of those erase
    /// ghosts Chromium still held. `restoreEntries` is also what Chromium's own
    /// ghost store is keyed by (previous-session window ids), so the two sides
    /// now retire on the same terms instead of on two hand-kept lists.
    static func entryParkedGhosts(
        recorded: [Int: String],
        entryWindowMap: [Int: String]
    ) -> [Int: String] {
        recorded.filter { entryWindowMap[$0.key] != nil }
    }

    /// One entry of the record `persistSlotsSnapshot` writes, at the layer
    /// that decides which windows belong to which entry.
    struct PlannedSnapshotEntry: Equatable {
        /// Where the entry's remaining fields come from.
        enum Source: Equatable {
            /// Position in the live slot array the planner was given — the
            /// slot supplies the landing Space, fullscreen marker, frame,
            /// sidebar width and traffic-light origin.
            case liveSlot(Int)
            /// Index into the saved entries: a window group with parked
            /// windows and no live slot speaking for it. The saved entry
            /// supplies the same fields, minus the landing Space — nothing is
            /// on screen to land on.
            case parkedOnly(Int)
        }
        let source: Source
        let windowMap: [Int: String]
    }

    /// The window maps one snapshot write records, in write order — or an
    /// empty plan when the write must be refused.
    ///
    /// Live slots come first, in registry order, each folding in the parked
    /// ghosts of its OWN saved entry (`entryParkedGhosts`, then
    /// `persistedWindowMap` to retire the ones that stopped describing a
    /// parked window). Saved entries no live slot speaks for follow, in saved
    /// order, carrying what they still have parked AND the windows their group
    /// had on screen when it closed (`closedGroupWindowMaps`): that is what
    /// keeps a closed group in the record until something actually retires it,
    /// instead of the next unrelated write erasing it while Chromium still
    /// holds its windows.
    ///
    /// Closing a window group and deleting a Space are different operations,
    /// and only the second may take a group out of the record. Closing is
    /// therefore not a retirement rule here at all; deleting is, and it acts
    /// through `liveSpaceIds` — the deleted Space leaves the store, every
    /// window naming it drops out of the map below, and an entry left naming
    /// nothing is not written. Before this, a group that closed while another
    /// slot stayed open was filtered out whole (no live slot, and nothing
    /// parked either), so the freeze below went on to freeze a record that had
    /// already lost it.
    ///
    /// A plan with no live entry is empty, refusing the write outright. That is
    /// the existing "never overwrite a saved snapshot with an empty one"
    /// backstop, and it is why parked-only entries may never stand a write up
    /// on their own: closing the last window group has to FREEZE the record
    /// written while that group was whole, not replace it with one naming only
    /// the leftovers — the group would come back missing every window that was
    /// on screen.
    ///
    /// Pure and static so the whole layer is pinned by table
    /// (`SlotSnapshotEntryPlanTests`); the merge rule underneath it keeps its
    /// own (`SlotSnapshotGhostPreservationTests`).
    static func plannedSnapshotEntries(
        liveSlots: [(restoreIndex: Int?, windowMap: [Int: String])],
        restoreEntryWindowMaps: [[Int: String]],
        parkedGhosts: [Int: String],
        closedGroupWindowMaps: [Int: [Int: String]],
        unclaimedWindowIds: Set<Int>,
        liveSpaceIds: Set<String>
    ) -> [PlannedSnapshotEntry] {
        var planned: [PlannedSnapshotEntry] = []
        var spokenForEntries: Set<Int> = []
        for (position, slot) in liveSlots.enumerated() {
            // A slot with nothing writable (every window on an Incognito
            // Space) is not an entry — and it does not speak for its saved
            // entry either, so what that entry has parked falls through to the
            // pass below rather than leaving the record with it.
            guard !slot.windowMap.isEmpty else { continue }
            var windowMap = slot.windowMap
            if let index = slot.restoreIndex,
               restoreEntryWindowMaps.indices.contains(index) {
                spokenForEntries.insert(index)
                let ghosts = entryParkedGhosts(
                    recorded: parkedGhosts,
                    entryWindowMap: restoreEntryWindowMaps[index])
                // Guarded on the fast path: nothing is parked on an unarmed run
                // (switch off, older framework, cold start), and skipping the
                // merge keeps that write byte-identical to the pre-lazy one by
                // construction.
                if !ghosts.isEmpty {
                    windowMap = persistedWindowMap(
                        liveWindowMap: slot.windowMap,
                        parkedGhosts: ghosts,
                        unclaimedWindowIds: unclaimedWindowIds,
                        liveSpaceIds: liveSpaceIds)
                }
            }
            planned.append(PlannedSnapshotEntry(
                source: .liveSlot(position), windowMap: windowMap))
        }
        guard !planned.isEmpty else { return [] }
        for index in restoreEntryWindowMaps.indices
        where !spokenForEntries.contains(index) {
            let ghosts = entryParkedGhosts(
                recorded: parkedGhosts,
                entryWindowMap: restoreEntryWindowMaps[index])
            // What the group had on screen when it closed, minus the Spaces
            // that have since been deleted. Empty for a group that was never
            // live this run, which then still needs a parked ghost to be
            // written — the entry cannot be stood up by a record of a close
            // that never happened here.
            let closed = (closedGroupWindowMaps[index] ?? [:])
                .filter { liveSpaceIds.contains($0.value) }
            guard !ghosts.isEmpty || !closed.isEmpty else { continue }
            let windowMap = persistedWindowMap(
                liveWindowMap: closed,
                parkedGhosts: ghosts,
                unclaimedWindowIds: unclaimedWindowIds,
                liveSpaceIds: liveSpaceIds)
            // An entry whose every ghost has been claimed or had its Space
            // deleted describes nothing; writing it would keep resurrecting an
            // empty group.
            guard !windowMap.isEmpty else { continue }
            planned.append(PlannedSnapshotEntry(
                source: .parkedOnly(index), windowMap: windowMap))
        }
        return planned
    }

    /// Which planned entry a reopen lands on — the one whose `isLandingEntry`
    /// is written, and therefore the only entry whose active Space a reopen
    /// replays (`classifyRestoreWindows`).
    ///
    /// The key slot's entry, because that is the window group the user is in:
    /// when groups are closed one at a time the last one standing is the key
    /// one, so "the group closed last" and "the group the user was in" are the
    /// same entry. They only come apart when the app goes to zero windows
    /// without an intervening write (a quit, whose teardown refuses the
    /// persist), and there the key slot is the better answer of the two
    /// anyway.
    ///
    /// Falls back to the first entry when there is no key slot, or when the
    /// key slot contributed no entry (every window on an Incognito Space).
    /// Live slots are planned first, so the first entry is always a live slot
    /// — never a group that is already closed.
    ///
    /// Pure and static so the rule is pinned by table.
    static func landingEntryPosition(planned: [PlannedSnapshotEntry],
                                     keyLiveSlotPosition: Int?) -> Int? {
        guard !planned.isEmpty else { return nil }
        if let keyLiveSlotPosition,
           let match = planned.firstIndex(where: { $0.source == .liveSlot(keyLiveSlotPosition) }) {
            return match
        }
        return 0
    }

    /// Which SAVED ENTRY the landing position above names, or nil when this
    /// write recorded nothing a reopen can come back on.
    ///
    /// The position indexes the plan; a reopen needs the entry behind it,
    /// because the entry is where the geometry it spawns on lives. The two are
    /// different numbers as soon as the record holds an entry the plan does not
    /// write (a group closed in an earlier run) — and different in the opposite
    /// direction for a slot this write is adopting, whose entry did not exist
    /// when the plan was made. `adoptedIndexByPosition` is that write's own
    /// adoption plan, applied moments earlier, which is why this runs after it.
    ///
    /// A parked-only position maps to the entry it already names. Live slots
    /// are planned first and the fallback is position 0, so
    /// `landingEntryPosition` never returns one today; mapping it costs a line
    /// and leaves no shape unhandled.
    ///
    /// Pure and static so the rule is pinned by table.
    static func landingRestoreEntryIndex(
        planned: [PlannedSnapshotEntry],
        landingPosition: Int?,
        liveSlotRestoreIndices: [Int?],
        adoptedIndexByPosition: [Int: Int]
    ) -> Int? {
        guard let landingPosition,
              planned.indices.contains(landingPosition) else { return nil }
        switch planned[landingPosition].source {
        case .liveSlot(let slotPosition):
            guard liveSlotRestoreIndices.indices.contains(slotPosition)
            else { return nil }
            return liveSlotRestoreIndices[slotPosition]
                ?? adoptedIndexByPosition[slotPosition]
        case .parkedOnly(let index):
            return index
        }
    }

    /// Which saved entry a windowless reopen spawns from: what the last landed
    /// write named, else the marker the record was loaded with, else the first
    /// entry for a record written before the marker existed.
    ///
    /// The order is the whole rule. An ARMED reopen reloads the record first,
    /// which clears the recorded index, so it reads the marker exactly as it
    /// always has. An unarmed one — session restore off — never reloads, and
    /// its markers still describe the previous session; following them put the
    /// spawned window on the rect the group had at LAUNCH, and typically on an
    /// entry this run's writes had already stopped putting on disk.
    ///
    /// The range check is for a recorded index that outlived the entries it
    /// indexes. The two are cleared together, so that cannot happen; it is here
    /// because the caller subscripts with the answer, and a stale index must
    /// degrade to the marker rather than trap. The marker needs no such check —
    /// it is a `firstIndex` into the very array `entryCount` counts. Pure and
    /// static so the rule is pinned by table.
    static func reopenLandingEntryIndex(recordedByLastWrite: Int?,
                                        markedEntryIndex: Int?,
                                        entryCount: Int) -> Int? {
        guard entryCount > 0 else { return nil }
        if let recordedByLastWrite, (0..<entryCount).contains(recordedByLastWrite) {
            return recordedByLastWrite
        }
        return markedEntryIndex ?? 0
    }

    /// The Space a slot must be RESTORED onto, given the Space it is showing
    /// right now.
    ///
    /// An ephemeral Space cannot be one: an Incognito Space's session dies
    /// with its windows, and an agent Space is orphan-swept at the next
    /// launch, so a slot restored onto either would surface a Space that no
    /// longer exists. It retreats to the slot's own last regular Space
    /// instead — `lastRegularSpaceId`, the anchor `deleteSpace` already
    /// retreats to, whose own documentation says the retreat must land the
    /// user "on the Space they came from, not the global default".
    ///
    /// This write point used to be the one place that ignored that rule and
    /// wrote the global default. The cost was not theoretical: merely OPENING
    /// an Incognito Space in a slot rewrote the slot's landing Space to
    /// `default-space` on the spot, and the next reopen landed there with the
    /// user's real Space restored-but-hidden behind it as a sibling window.
    ///
    /// A nil `lastRegularSpaceId` means the slot never surfaced a regular
    /// Space at all, and the global default really is the only answer left.
    /// A nil `activeSpaceId` means the slot records no landing Space, exactly
    /// as before.
    ///
    /// `agentSpaceIds` is the model-signature set, matching what this write
    /// point has always asked (the live task registry is deliberately not
    /// consulted here, so the recorded value cannot depend on whether a task
    /// happens to be running at persist time).
    ///
    /// Pure and static so the rule is pinned by table.
    static func persistableLandingSpaceId(activeSpaceId: String?,
                                          lastRegularSpaceId: String?,
                                          agentSpaceIds: Set<String>) -> String? {
        guard let active = activeSpaceId else { return nil }
        guard isIncognitoSpaceId(active) || agentSpaceIds.contains(active) else {
            return active
        }
        return lastRegularSpaceId ?? LocalStore.defaultSpaceId
    }

    /// Writes the geometry half of one snapshot entry: the fullscreen marker
    /// and the three fields the reopen loading window is drawn from. One
    /// encoder for both entry kinds — a live slot measures these off its
    /// window, an entry nothing live speaks for passes through what it was
    /// saved with — because the reader cannot tell the two apart and would
    /// break on the first key one of them stopped writing.
    ///
    /// Each is written only when known, so a slot that has never had a window
    /// adds nothing and a normal entry stays small.
    ///
    /// * `frame` — where the slot sits on screen, so a reopen has a position
    ///   on hand before Chromium reports the restored window's bounds. Stored
    ///   as the AppKit rect string (plist-native, and `NSRectFromString` is
    ///   the matching reader).
    /// * `trafficLightOrigin` and `sidebarWidth` — read off the live window
    ///   rather than derived on the other side: the traffic-light origin
    ///   belongs to the Chromium fork's own frame view, so measuring it at
    ///   persist time is what keeps this side from having to track that file,
    ///   and the sidebar width has to be PER SLOT. The app already keeps one
    ///   of those (`AccountUserDefaults.lastKnownSidebarWidth`, written by
    ///   `MainSplitViewController.updateSidebarWidth`), and it is not a
    ///   substitute for two reasons: it is one number for the whole account
    ///   rather than one per slot, and it deliberately refuses to record `0`,
    ///   which is exactly the value that means "collapsed" and therefore
    ///   "draw no band". It stays where it is, for the floating sidebar panel
    ///   that reads it.
    ///
    /// Finiteness is checked HERE as well as on read: this dictionary goes
    /// into one plist with everything else the account stores, and
    /// `PropertyListSerialization` refuses a non-finite double for the whole
    /// file — which `AccountUserDefaults.persistLocked` logs and swallows,
    /// leaving the bad value in memory to fail every later write of every
    /// other key too.
    private static func encodeSnapshotGeometry(
        isFullScreen: Bool,
        frame: NSRect?,
        sidebarWidth: CGFloat?,
        trafficLightOrigin: NSPoint?,
        into dict: inout [String: Any]
    ) {
        if isFullScreen {
            dict["isFullScreen"] = true
        }
        if let frame {
            dict["frame"] = NSStringFromRect(frame)
        }
        if let sidebarWidth, sidebarWidth.isFinite {
            dict["sidebarWidth"] = Double(sidebarWidth)
        }
        if let trafficLightOrigin {
            dict["trafficLightOrigin"] = NSStringFromPoint(trafficLightOrigin)
        }
    }

    /// Index of the saved snapshot entry `slot` reattached to, or nil for a
    /// slot that claimed none (Cmd+N, a spawn, a materialization).
    private func restoreIndex(of slot: SpaceWindowSlot) -> Int? {
        restoredSlotsByIndex.first(where: { $0.value === slot })?.key
    }

    /// The parked ghosts recorded against the saved entry `slot` reattached
    /// to. Read by `removeSlot`, which retires them from both sides when the
    /// write that takes them out of the record lands. Empty whenever nothing
    /// is recorded, which is every run whose reopen did not arm the lazy
    /// filter (switch off, older framework, an empty record) — and every cold
    /// start, which never arms.
    private func parkedGhostEntries(for slot: SpaceWindowSlot) -> [Int: String] {
        guard !parkedGhostSpaceIdsByWindowId.isEmpty else { return [:] }
        guard let index = restoreIndex(of: slot),
              restoreEntries.indices.contains(index) else { return [:] }
        return Self.entryParkedGhosts(
            recorded: parkedGhostSpaceIdsByWindowId,
            entryWindowMap: restoreEntries[index].windowMap)
    }

    /// Which live slots a landed snapshot write adopts into the saved-entry
    /// system, and the entry index each one takes: slots holding windows no
    /// saved entry speaks for (Cmd+N, a spawn, a fallback mint), in registry
    /// order, appended after the entries that already exist.
    ///
    /// Adoption is what lets a minted group outlive its close. The record's
    /// close-time retention — `liveWindowMapsByRestoreIndex`, and the
    /// planner's parked-only pass reading it — is keyed by saved-entry
    /// index, so a slot without one fell out of the record on the write that
    /// followed its close; the reopen then found nothing to park, kept the
    /// unfiltered full replay, and the closed group came back beside the one
    /// window a reopen owes (the ticket-21/22 blow-up).
    ///
    /// Only positions with a non-empty writable window map adopt: the same
    /// bar a live slot must clear to be planned at all, which keeps a slot
    /// minted ahead of a window that never arrived from occupying an entry.
    ///
    /// Pure and static so the rule is pinned by table
    /// (`LazySpaceRestoreWiringTests`); `persistSlotsSnapshot` applies it on
    /// the one write path there is.
    static func slotAdoptionPlan(
        savedEntryCount: Int,
        liveSlots: [(restoreIndex: Int?, windowMap: [Int: String])]
    ) -> [(position: Int, newIndex: Int)] {
        var nextIndex = savedEntryCount
        var plan: [(position: Int, newIndex: Int)] = []
        for (position, slot) in liveSlots.enumerated()
        where slot.restoreIndex == nil && !slot.windowMap.isEmpty {
            plan.append((position: position, newIndex: nextIndex))
            nextIndex += 1
        }
        return plan
    }

    /// Writes the current slot/window/Space layout to
    /// `AccountUserDefaults.slotsRestoreSnapshot`. Called from
    /// `SpaceWindowSlot.registerWindow` (and a few live-state mutations) so the
    /// persisted snapshot reflects the most recent healthy layout — sufficient
    /// to reattach Chromium-restored windows next launch. Refused while the
    /// layout is a transient (`mayPersistSlotsSnapshot`) and never overwrites a
    /// non-empty snapshot with an empty one, so neither quit teardown nor a
    /// half-finished reopen can drain it before the next launch reads it.
    ///
    /// Returns whether the write actually reached the record
    /// (`slotsSnapshotWriteLands`). `removeSlot` is the one caller that needs
    /// the answer: it retires the removed slot's parked ghosts from the
    /// chromium store only when the write that took them out of the record
    /// landed.
    ///
    /// - Parameter retiringGhostWindowIds: parked windows the caller is about
    ///   to retire, conditional on this write landing. Left out of the record
    ///   here so the two halves move together — out of both sides, or neither.
    @discardableResult
    fileprivate func persistSlotsSnapshot(
        retiringGhostWindowIds: Set<Int> = []
    ) -> Bool {
        // Asked before anything is built: a refusal here saves the whole array
        // rebuild over every slot's window map, and the states it refuses in
        // are exactly the ones whose triggers fire once per window.
        let isAnySlotTearingDown = slots.contains(where: { $0.isTearingDown })
        guard Self.mayPersistSlotsSnapshot(
            isTerminating: isTerminating,
            isSessionRestoreInFlight: isSessionRestoreInFlight,
            isAnySlotTearingDown: isAnySlotTearingDown
        ) else { return false }
        guard let userDefaults = boundAccount?.userDefaults else { return false }
        // Incognito Spaces are excluded from the snapshot wholesale: their
        // sessions intentionally die with their windows, so restoring one
        // would surface an empty Space (and its runtime-only spaceId would
        // point restore at a Space that no longer exists by then).
        let liveSlots: [(restoreIndex: Int?, windowMap: [Int: String])] =
            slots.map { slot in
                (restoreIndex: restoreIndex(of: slot),
                 windowMap: slot.snapshotWindowMap()
                     .filter { !SpaceManager.isIncognitoSpaceId($0.value) })
            }
        // Which windows each entry records, and which entries there are at
        // all. Still-parked ghosts ride along with the entry they were saved
        // with, so the record mapping each parked window back to its Space
        // survives this write even when nothing live speaks for that entry
        // any more.
        let planned = Self.plannedSnapshotEntries(
            liveSlots: liveSlots,
            restoreEntryWindowMaps: restoreEntries.map(\.windowMap),
            parkedGhosts: parkedGhostSpaceIdsByWindowId.filter {
                !retiringGhostWindowIds.contains($0.key)
            },
            closedGroupWindowMaps: liveWindowMapsByRestoreIndex,
            unclaimedWindowIds: Set(restoreIndexByWindowId.keys),
            liveSpaceIds: Set(spaces.map(\.spaceId))
        )
        // Backstop: never overwrite a saved snapshot with an empty one. A
        // transient "no live slots" moment (teardown, or all windows closed
        // while the app stays alive) must not erase the layout the next launch
        // restores into — which is also why parked-only entries cannot stand
        // this write up on their own (`plannedSnapshotEntries`).
        guard Self.slotsSnapshotWriteLands(
            isTerminating: isTerminating,
            isSessionRestoreInFlight: isSessionRestoreInFlight,
            isAnySlotTearingDown: isAnySlotTearingDown,
            hasLiveSlotEntry: !planned.isEmpty
        ) else { return false }
        // Read once for the whole write, by model signature only — see
        // `persistableLandingSpaceId`.
        let agentSpaceIds = Set(
            spaces.filter { $0.isAgentSpace == true }.map(\.spaceId))
        // Which entry a reopen lands on. Decided here rather than in the
        // planner because it is a property of the CURRENT screen — the slot
        // the user is in — not of how the entries were composed.
        let landingPosition = Self.landingEntryPosition(
            planned: planned,
            keyLiveSlotPosition: keySlot.flatMap { key in
                slots.firstIndex(where: { $0 === key })
            })
        var dicts: [[String: Any]] = []
        var parkedOnlyCount = 0
        for (entryPosition, entry) in planned.enumerated() {
            var dict: [String: Any] = [:]
            // Plist keys must be strings; convert the windowId map.
            dict["windowMap"] = Self.encodedWindowMap(entry.windowMap)
            // Each Space's owner, for the cold-start pull that reads this
            // record before any account binds (`snapshotSpaceProfileIdsKey`).
            dict[Self.snapshotSpaceProfileIdsKey] = Self.encodedSpaceProfileIds(
                windowMap: entry.windowMap,
                agentSpaceIds: agentSpaceIds,
                profileIdForSpaceId: { boundProfileId(forSpaceId: $0) })
            if entryPosition == landingPosition {
                dict["isLandingEntry"] = true
            }
            switch entry.source {
            case .liveSlot(let position):
                // Positions index `liveSlots`, which is `slots` mapped one for
                // one — the plan names live entries by where they sit in the
                // registry.
                let slot = slots[position]
                // An ephemeral Space retreats to this slot's own last regular
                // Space, not the global default (`persistableLandingSpaceId`).
                if let landing = Self.persistableLandingSpaceId(
                    activeSpaceId: slot.activeSpaceId,
                    lastRegularSpaceId: slot.lastRegularSpaceId,
                    agentSpaceIds: agentSpaceIds) {
                    dict["activeSpaceId"] = landing
                }
                // Measured once and used twice — written to disk here, put
                // back on the saved entry just below. Each of these refreshes
                // its own cache off the live window, so two reads could
                // legitimately disagree, and the whole point of the second use
                // is that the two records say the same thing about this group.
                let isFullScreen = slot.snapshotIsFullScreen()
                let frame = slot.snapshotFrame()
                let sidebarWidth = slot.snapshotSidebarWidth()
                let trafficLightOrigin = slot.snapshotTrafficLightOrigin()
                Self.encodeSnapshotGeometry(
                    isFullScreen: isFullScreen,
                    frame: frame,
                    sidebarWidth: sidebarWidth,
                    trafficLightOrigin: trafficLightOrigin,
                    into: &dict)
                // Until this, a saved entry kept the geometry the LAUNCH read
                // off disk for the whole run: the write went to the file and
                // the in-memory entry was only ever appended to. Nothing else
                // refreshed it — `loadRestoreSnapshot` is the only other writer
                // and it runs at bind and on an armed reopen alone — so a
                // reopen reading an entry (`spawnPersistedSpaceWindow`,
                // `slotForRestoreIndex`) placed its window where the group sat
                // when the app started, not where the user left it.
                //
                // A straight assignment rather than a merge: the slot's caches
                // never regress to nil once set (`snapshotFrame` and its two
                // neighbours only ever write them), so the entry ends up
                // holding exactly what this write put on disk.
                //
                // Only for a slot that already has an entry. A slot this write
                // is ADOPTING has none to write back to yet, and the adoption
                // below builds its entry from the same four accessors on the
                // same slot in this same turn — a second read, but of caches
                // nothing between here and there can move.
                if let index = liveSlots[position].restoreIndex,
                   restoreEntries.indices.contains(index) {
                    restoreEntries[index].wasFullScreen = isFullScreen
                    restoreEntries[index].frame = frame
                    restoreEntries[index].sidebarWidth = sidebarWidth
                    restoreEntries[index].trafficLightOrigin = trafficLightOrigin
                }
            case .parkedOnly(let index):
                // A saved entry nothing live speaks for carries the same
                // fields, passed through from the entry these windows were
                // saved with, so the group comes back where and how it was.
                //
                // The landing Space is one of them. It used to be left out
                // deliberately — nothing is on screen to land on, and the
                // classifier's old "no landing window ⇒ promote the first
                // surviving Space" rule picked one at the next reopen. That
                // reasoning held while a parked-only entry was nothing but
                // ghosts; it does not hold for a group the user closed, which
                // has a perfectly good landing point: the Space it was left
                // on. Without it, the group came back wherever the promote
                // rule happened to point.
                //
                // Prefer what the slot was showing when it was last written
                // live THIS run; fall back to what the record already said for
                // a group that has not been on screen since it was saved.
                //
                // The frame is the one the snapshot LOAD clamped to the screens
                // attached then (`loadRestoreSnapshot`), not the raw saved rect.
                // That is the same value a live slot would persist — a restored
                // window comes back on the clamped rect and records it — so the
                // two entry kinds agree; the cost is that a group parked while
                // its display was unplugged forgets the geometry it had on it.
                let saved = restoreEntries[index]
                parkedOnlyCount += 1
                // The one thing this entry kind knows that the record did not
                // carry: nothing was on screen for it when this was written.
                // Written only here, so an entry without the key reads as live
                // (`decodedIsParkedOnlyEntry`).
                dict["isParkedOnlyEntry"] = true
                // Only a Space that still exists, for the same reason the
                // window map is filtered through `liveSpaceIds`: landing a
                // group on a deleted Space strands it.
                if let active = liveActiveSpaceIdsByRestoreIndex[index]
                    ?? saved.activeSpaceId,
                   spaces.contains(where: { $0.spaceId == active }) {
                    dict["activeSpaceId"] = active
                }
                Self.encodeSnapshotGeometry(
                    isFullScreen: saved.wasFullScreen,
                    frame: saved.frame,
                    sidebarWidth: saved.sidebarWidth,
                    trafficLightOrigin: saved.trafficLightOrigin,
                    into: &dict)
            }
            dicts.append(dict)
        }
        // Adopt live slots no saved entry speaks for (Cmd+N, a spawn, a
        // fallback mint) into the saved-entry system, so the retention below
        // has an index to record their groups under and a closed one survives
        // as a parked-only entry exactly like a restored slot's. Plan
        // positions index `liveSlots`, which is `slots` mapped one for one —
        // the same alignment the retention loop below stands on. Appended at
        // the end, so every existing index keeps meaning what it meant — and
        // kept OUT of `restoreIndexByWindowId` on purpose: these are
        // current-run windows, not unclaimed saved ones, and the claim and
        // ghost-retirement paths keyed by that map must never see them.
        var adoptedIndexByPosition: [Int: Int] = [:]
        for adoption in Self.slotAdoptionPlan(
            savedEntryCount: restoreEntries.count, liveSlots: liveSlots) {
            let slot = slots[adoption.position]
            restoreEntries.append(SlotRestoreEntry(
                activeSpaceId: Self.persistableLandingSpaceId(
                    activeSpaceId: slot.activeSpaceId,
                    lastRegularSpaceId: slot.lastRegularSpaceId,
                    agentSpaceIds: agentSpaceIds),
                isLandingEntry: false,
                isParkedOnlyEntry: false,
                windowMap: liveSlots[adoption.position].windowMap,
                wasFullScreen: slot.snapshotIsFullScreen(),
                frame: slot.snapshotFrame(),
                sidebarWidth: slot.snapshotSidebarWidth(),
                trafficLightOrigin: slot.snapshotTrafficLightOrigin()))
            restoredSlotsByIndex[adoption.newIndex] = slot
            adoptedIndexByPosition[adoption.position] = adoption.newIndex
            // Logged like the restore transitions: from here on the record
            // remembers this group across its close, which a log bundle must
            // be able to date.
            AppLogInfo("[SpaceManager] adopted a minted slot into the restore record as entry \(adoption.newIndex)")
        }
        // The landing marker's in-memory twin, recorded after adoption so a
        // slot this very write took into the record resolves to its new entry
        // rather than to nothing. See `landingRestoreIndex` for why the loaded
        // `isLandingEntry` flags cannot answer this question mid-run.
        landingRestoreIndex = Self.landingRestoreEntryIndex(
            planned: planned,
            landingPosition: landingPosition,
            liveSlotRestoreIndices: liveSlots.map(\.restoreIndex),
            adoptedIndexByPosition: adoptedIndexByPosition)
        // What this write says about each saved entry a live slot still speaks
        // for, kept so the entry can outlive the slot (`removeSlot` finds the
        // slot already drained — see `liveWindowMapsByRestoreIndex`). Ghosts
        // are left out: they retire on their own terms, and a retired one must
        // not come back through here.
        for (position, slot) in liveSlots.enumerated() where !slot.windowMap.isEmpty {
            guard let index = slot.restoreIndex ?? adoptedIndexByPosition[position],
                  restoreEntries.indices.contains(index) else { continue }
            liveWindowMapsByRestoreIndex[index] = slot.windowMap
            // The landing half of the same record. Read back by the
            // `.parkedOnly` branch above once this slot is gone — and put
            // through the same ephemeral retreat, or a group closed while an
            // Incognito Space was up would be remembered as landing on one.
            if let landing = Self.persistableLandingSpaceId(
                activeSpaceId: slots[position].activeSpaceId,
                lastRegularSpaceId: slots[position].lastRegularSpaceId,
                agentSpaceIds: agentSpaceIds) {
                liveActiveSpaceIdsByRestoreIndex[index] = landing
            }
        }
        // This write supersedes any debounced one. Dropped only here, past
        // every guard above: a refused write must leave the timer armed so the
        // frame change that armed it still reaches disk once the slot settles.
        pendingSlotsSnapshotPersistWorkItem?.cancel()
        pendingSlotsSnapshotPersistWorkItem = nil
        // The one place the cross-launch record is rewritten, and a synchronous
        // whole-file write. Logged so how often it happens — a reopen must
        // reach it once, not once per restored window — is answerable from a
        // log bundle rather than only from a plist diff. Entries nothing live
        // speaks for are counted apart: they are the record's memory of a
        // window group with no window on screen, and a log bundle has to be
        // able to tell one from a live slot. Nothing is parked on an unarmed
        // run, so that run's line reads exactly as it always did.
        AppLogInfo(
            "[SpaceManager] slot snapshot persisted: \(dicts.count - parkedOnlyCount) slot(s)"
                + (parkedOnlyCount > 0 ? ", \(parkedOnlyCount) parked-only entry(ies)" : ""))
        userDefaults.set(dicts, forKey: AccountUserDefaults.DefaultsKey.slotsRestoreSnapshot.rawValue)
        return true
    }

    /// Trailing-edge debounce for `persistSlotsSnapshot`, used by the ONE
    /// trigger that fires continuously: the visible window moving or resizing
    /// (`SpaceWindowSlot.observeFrameChanges`). Every other trigger is a
    /// discrete layout event and still writes synchronously.
    ///
    /// A drag emits `didMove` at screen refresh rate, and each write rewrites
    /// the whole slot array, so the write has to wait for the gesture to stop:
    /// one write per drag instead of one per pixel. Long enough that no
    /// realistic drag or resize splits into two writes; short enough that the
    /// user cannot both finish a drag and be gone before it lands — and the two
    /// ways out (closing the window, quitting) flush it explicitly anyway.
    private static let slotsSnapshotPersistDebounce: TimeInterval = 1.0

    /// Non-nil while a frame change is still unwritten — not merely while a
    /// timer is armed. `persistSlotsSnapshot` drops it only for a write that
    /// actually lands, so a timer that fires into a refusal (any reason
    /// `mayPersistSlotsSnapshot` gives) leaves it set and the next flush picks
    /// the change up instead of losing it.
    private var pendingSlotsSnapshotPersistWorkItem: DispatchWorkItem?

    /// Requests a snapshot write once the current burst of frame changes stops.
    /// Re-arming cancels the previous timer, so a continuous drag writes once,
    /// `slotsSnapshotPersistDebounce` after the user lets go.
    fileprivate func scheduleSlotsSnapshotPersist() {
        pendingSlotsSnapshotPersistWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            // Deliberately does not clear the handle first: see its doc above.
            self?.persistSlotsSnapshot()
        }
        pendingSlotsSnapshotPersistWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.slotsSnapshotPersistDebounce, execute: workItem)
    }

    /// Writes a debounced snapshot immediately, if one is pending. Called from
    /// the two points past which the debounce can no longer fire usefully: a
    /// window leaving its slot (`SpaceWindowSlot.unregisterWindow`, while the
    /// map is still whole) and the start of quit (`markTerminating`). A no-op
    /// when nothing is pending, so neither point changes the write frequency of
    /// a session where the user never moved a window.
    ///
    /// Deliberately does not drop the pending item itself — `persistSlotsSnapshot`
    /// does that only for a write that actually lands. A flush arriving while
    /// the write is refused (see `mayPersistSlotsSnapshot`) therefore leaves
    /// the change on record for the next write of any kind to pick up, instead
    /// of swallowing it. The fired timer itself is spent either way; what
    /// survives a refusal is the handle saying something is still unwritten.
    fileprivate func flushPendingSlotsSnapshotPersist() {
        guard pendingSlotsSnapshotPersistWorkItem != nil else { return }
        persistSlotsSnapshot()
    }

    /// Rewrites the persisted snapshot entry containing `windowId` to carry
    /// `spaceId` as its active Space, touching nothing else. Used by the
    /// window-driven cascade to undo a close-driven key promotion that
    /// persisted a sibling as the entry's active Space (a fullscreen tab
    /// group promotes synchronously with the closing window's teardown,
    /// before any close signal reaches this side, so no key guard can
    /// suppress it). A full `persistSlotsSnapshot()` cannot repair this: the
    /// closing window has already left the slot's window map, so a full
    /// rewrite would drop its entry from the very snapshot a reopen
    /// restores from.
    fileprivate func amendPersistedSnapshotActiveSpaceId(windowId: Int, to spaceId: String) {
        guard !isTerminating, let userDefaults = boundAccount?.userDefaults else { return }
        let key = AccountUserDefaults.DefaultsKey.slotsRestoreSnapshot.rawValue
        guard var dicts = userDefaults.object(forKey: key) as? [[String: Any]] else { return }
        for index in dicts.indices {
            guard let map = dicts[index]["windowMap"] as? [String: String],
                  map[String(windowId)] != nil else { continue }
            dicts[index]["activeSpaceId"] = spaceId
            userDefaults.set(dicts, forKey: key)
            // Permanent instrumentation. The two guards above stay silent on
            // purpose (teardown is noisy and neither is what this pair is here
            // to tell apart); these two lines cover the outcomes that decide
            // where the next reopen lands.
            AppLogInfo("[SpaceManager] amended the snapshot entry's active Space: "
                + "windowId=\(windowId) → \(spaceId)")
            return
        }
        // The real failure: the caller wanted the promotion undone on disk and
        // no entry claims this window, so the promoted Space stays in the
        // record and the next reopen restores onto it.
        AppLogWarn("[SpaceManager] snapshot amend found no entry for windowId=\(windowId) "
            + "— the promotion stays on disk")
    }

    private func loadRestoreSnapshot(armReattachDeadline: Bool = true) {
        restoreEntries.removeAll()
        restoreIndexByWindowId.removeAll()
        restoredSlotsByIndex.removeAll()
        parkedGhostSpaceIdsByWindowId.removeAll()
        liveWindowMapsByRestoreIndex.removeAll()
        liveActiveSpaceIdsByRestoreIndex.removeAll()
        landingRestoreIndex = nil
        restoreReattachDeadline = nil
        coldStartReplayedWindowIdsByProfileId.removeAll()
        coldStartReceiptWindowIds.removeAll()
        coldStartRepairedEntryIndices.removeAll()
        pendingColdStartRepairEntryIndices.removeAll()
        guard let raw = boundAccount?.userDefaults.object(
            forKey: AccountUserDefaults.DefaultsKey.slotsRestoreSnapshot.rawValue
        ) as? [[String: Any]] else { return }
        // Clamp against the layout in front of the user NOW, not the one the
        // frames were recorded against — the display a slot was saved on may be
        // gone. Read once for the whole snapshot.
        let screens = Self.currentScreenGeometries()
        for dict in raw {
            let windowMap = Self.decodedWindowMap(dict["windowMap"])
            guard !windowMap.isEmpty else { continue }
            let entry = SlotRestoreEntry(
                activeSpaceId: dict["activeSpaceId"] as? String,
                isLandingEntry: (dict["isLandingEntry"] as? Bool) ?? false,
                isParkedOnlyEntry:
                    Self.decodedIsParkedOnlyEntry(dict["isParkedOnlyEntry"]),
                windowMap: windowMap,
                wasFullScreen: (dict["isFullScreen"] as? Bool) ?? false,
                frame: Self.decodedSlotFrame(dict["frame"]).map {
                    Self.clampedSlotFrame($0, toScreens: screens)
                },
                sidebarWidth: Self.decodedSidebarWidth(dict["sidebarWidth"]),
                trafficLightOrigin:
                    Self.decodedTrafficLightOrigin(dict["trafficLightOrigin"])
            )
            let index = restoreEntries.count
            restoreEntries.append(entry)
            for windowId in windowMap.keys {
                restoreIndexByWindowId[windowId] = index
            }
        }
        // Arm the profile-match fallback only when there is something to
        // reattach, and only briefly — long enough for the cold-launch restore
        // burst to land, short enough that later user-opened windows aren't
        // absorbed (see `claimRestoredWindow`). A mid-session re-arm passes
        // `armReattachDeadline: false`: those restored windows carry their real
        // ids, and arming the fallback would let a concurrent Cmd+N misclaim a
        // stale slot. The one exception needs no deadline — restore's own
        // stand-in window announces itself with `restoreFallbackWindowId` and
        // claims by profile regardless.
        if armReattachDeadline && !restoreEntries.isEmpty {
            restoreReattachDeadline = Date().addingTimeInterval(Self.restoreReattachGracePeriod)
        }
    }

    /// One attached display, reduced to the two rects a frame clamp needs.
    /// Exists so the clamp itself can be a pure function over plain values —
    /// `NSScreen` cannot be constructed in a test, and the clamp is the piece
    /// worth pinning down by table.
    struct ScreenGeometry {
        /// Full display bounds, in AppKit's bottom-left-origin global space.
        let frame: NSRect
        /// The part of `frame` a window may occupy — menu bar and Dock removed.
        let visibleFrame: NSRect
    }

    /// The displays attached right now, in `NSScreen.screens` order, so index 0
    /// is the one the clamp falls back to when a frame belongs to none of them.
    fileprivate static func currentScreenGeometries() -> [ScreenGeometry] {
        NSScreen.screens.map { ScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    /// The plist form of a snapshot entry's windowMap — plist keys must be
    /// strings. `decodedWindowMap` is the matching reader; the pair is what
    /// a ghost entry's survival across launches rides on, so the round trip
    /// is pinned by test rather than by two inline expressions agreeing.
    static func encodedWindowMap(_ windowMap: [Int: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: windowMap.map { (String($0.key), $0.value) })
    }

    /// Whether a snapshot entry describes a window group that was already
    /// closed when the record was written
    /// (`SlotRestoreEntry.isParkedOnlyEntry`).
    ///
    /// Absent — every record written before the key existed — and anything
    /// that is not a boolean both decode to false, i.e. "this group was on
    /// screen". That direction is deliberate and load-bearing: an entry read
    /// as live is restored eagerly, exactly as it is today, whereas defaulting
    /// the other way would read every pre-existing record as closed and bring
    /// back no window at all on the first launch after the upgrade.
    static func decodedIsParkedOnlyEntry(_ raw: Any?) -> Bool {
        (raw as? Bool) ?? false
    }

    /// The windowMap stored in a snapshot entry. Tolerant the way the other
    /// decoders here are: a missing or differently-typed value decodes to
    /// empty, and a key that no longer parses as a window id drops that pair
    /// while the readable rest survives.
    ///
    /// "Parses as a window id" means the range a window id can actually have:
    /// a positive `SessionID`, narrowed to 32 bits by the bridge calls a
    /// parked window reaches. A snapshot is user-writable state on disk, and
    /// a key outside that range would otherwise ride all the way to a
    /// trapping `Int32` conversion and crash the first Space switch or Space
    /// deletion that touched it — the one shape this decoder's tolerance is
    /// supposed to absorb.
    static func decodedWindowMap(_ raw: Any?) -> [Int: String] {
        guard let rawMap = raw as? [String: String] else { return [:] }
        return rawMap.reduce(into: [:]) { partial, pair in
            if let id = Int32(pair.key), id > 0 { partial[Int(id)] = pair.value }
        }
    }

    /// The slot frame stored in a snapshot entry, or nil when the entry has
    /// none. Nil covers both graceful-degradation cases together: an entry
    /// written before the field existed (no value) and one whose value no
    /// longer parses — `NSRectFromString` answers an unreadable string with a
    /// zero rect, which is not a frame any window ever had.
    static func decodedSlotFrame(_ raw: Any?) -> NSRect? {
        guard let string = raw as? String else { return nil }
        let rect = NSRectFromString(string)
        return rect.isEmpty ? nil : rect
    }

    /// The sidebar width stored in a snapshot entry, or nil when the entry has
    /// none.
    ///
    /// Unlike the frame, zero is a value and not an absence: it is how a
    /// collapsed sidebar is recorded. Only the states no window ever had are
    /// refused — a negative width, and the non-finite values a corrupt plist
    /// can hand back.
    ///
    /// Through `NSNumber` because that is what a plist hands back whatever the
    /// value was written as. `as? Double` would in fact also work on that —
    /// measured — but not on an integer boxed straight into an `Any`, which is
    /// what the tests hand it, and the difference is not worth a reader having
    /// to know.
    static func decodedSidebarWidth(_ raw: Any?) -> CGFloat? {
        guard let width = (raw as? NSNumber)?.doubleValue,
              width.isFinite, width >= 0 else { return nil }
        return CGFloat(width)
    }

    /// The traffic-light origin stored in a snapshot entry, or nil when the
    /// entry has none.
    ///
    /// Filtered harder than "did it parse", because `NSPointFromString` does
    /// not fail: it answers a partly-read string with a partly-filled point
    /// (`"{13, junk}"` becomes `{13, 0}`) and an out-of-range one with an
    /// infinity, and both would be used verbatim to move the lights — measured,
    /// `{inf, 0}` puts the close button at x = 1.7e13, and `{13, 0}` puts the
    /// three of them 13.5pt above where the restored window's are, which is the
    /// hand-off jump this all exists to remove. So: finite, non-negative, and
    /// inside the corner of a titlebar. The zero point is refused by the same
    /// bound, and it is also what a wholly unreadable string decodes to.
    static func decodedTrafficLightOrigin(_ raw: Any?) -> NSPoint? {
        guard let string = raw as? String else { return nil }
        let point = NSPointFromString(string)
        guard point.x.isFinite, point.y.isFinite,
              point.x > 0, point.y > 0,
              point.x <= Self.maxPlausibleTrafficLightInset,
              point.y <= Self.maxPlausibleTrafficLightInset else { return nil }
        return point
    }

    /// How far from a window's top-left corner its leading traffic light can
    /// credibly be. Generous — the measured value is 13 — because this is a
    /// nonsense filter, not a specification: it only has to reject the values
    /// `NSPointFromString` invents, and a real titlebar is nowhere near this
    /// tall.
    private static let maxPlausibleTrafficLightInset: CGFloat = 200

    /// `frame` corrected for the screens listed in `screens`, or `frame`
    /// unchanged when it is still usable as-is.
    ///
    /// Deliberately far weaker than AppKit's own constraint, which pulls a
    /// frame fully inside `visibleFrame`: a window the user dragged halfway off
    /// an edge is exactly where they put it and must stay there. Only the
    /// states the user cannot get out of are corrected — a frame too large for
    /// its display, or one with nothing left on any work area to grab, which is
    /// what a saved frame becomes when its display is unplugged or shrinks.
    ///
    /// Total by construction: every input yields a frame, so a caller placing a
    /// window never has to handle "the clamp declined".
    static func clampedSlotFrame(_ frame: NSRect, toScreens screens: [ScreenGeometry]) -> NSRect {
        guard !screens.isEmpty else { return frame }
        // A frame that exactly covers a display is a fullscreen frame; macOS
        // resizes those itself across a layout change. Checked on the frame
        // rather than a styleMask because this runs where no window exists yet.
        guard !screens.contains(where: { $0.frame.equalTo(frame) }) else { return frame }
        // The display this frame belongs to: whichever it covers most. Ties —
        // including the all-zero tie a frame off every display produces — keep
        // the first, so a homeless frame deterministically lands on the primary.
        let host = screens.max {
            let lhs = NSIntersectionRect(frame, $0.frame)
            let rhs = NSIntersectionRect(frame, $1.frame)
            return lhs.width * lhs.height < rhs.width * rhs.height
        } ?? screens[0]
        let workArea = host.visibleFrame
        var clamped = frame
        clamped.size.width = min(clamped.width, workArea.width)
        clamped.size.height = min(clamped.height, workArea.height)
        if clamped.maxY > workArea.maxY {
            clamped.origin.y = workArea.maxY - clamped.height
        }
        if !NSIntersectsRect(clamped, workArea) {
            clamped.origin.x = workArea.minX
            clamped.origin.y = workArea.maxY - clamped.height
        }
        return clamped
    }

    /// Returns the slot that currently hosts the given Chromium windowId,
    /// or nil if no slot owns it. Linear over slots × spaces — fine at the
    /// scale of "a handful of windows × a handful of spaces".
    func slot(forWindowId windowId: Int) -> SpaceWindowSlot? {
        for slot in slots {
            if slot.contains(windowId: windowId) {
                return slot
            }
        }
        return nil
    }

    /// Called by a slot when one of its windows becomes key so the manager
    /// can route Chromium-initiated windows (Cmd+N) and global queries to
    /// the right slot.
    /// Hosted-window mode: Chromium asked for a hosted window on screen
    /// (`windowRequestedPresentation:`). Presents its Space in the slot that
    /// owns the session — the hosted equivalent of the ordered-in NSWindow
    /// that key-window adoption used to turn into a Space switch. Ignored
    /// while a session restore is replaying windows, and, unless it
    /// activates, for restored siblings the user has not surfaced yet.
    func presentHostedWindow(windowId: Int, activate: Bool = true) {
        guard let controller = BrowserWindowControllersManager.shared.controller(for: windowId)
                as? SpaceSessionWindowController,
              controller.isHosted, let slot = controller.slot else { return }
        // Restore presents its own windows; a shell still waiting for its
        // first Chromium Show has no other way to appear, so that one passes.
        guard !isSessionRestoreInFlight || slot.awaitsInitialChromiumShow else {
            AppLogInfo("[SpaceManager] presentHostedWindow(\(windowId)) dropped: session restore in flight")
            return
        }
        slot.presentRequestedSession(controller, activate: activate)
    }

    func notifySlotBecameKey(_ slot: SpaceWindowSlot) {
        guard keySlot !== slot else { return }
        keySlot = slot
        // Tie-break preference for the new key slot's windows changed —
        // re-push so the spaceId→windowId map reflects it.
        pushSpaceStateToChromium()
    }

    // MARK: - Mutations (delegated to LocalStore)

    /// Creates a new Space bound to `profileId` (immutable for the Space's
    /// lifetime). Caller is responsible for choosing the profile — UI passes
    /// the currently-active Space's profile when the user takes the default
    /// one-click "+" path, or the user's explicit choice from the picker.
    ///
    /// `afterSpaceId` places a UI-created Space immediately after its source.
    /// Other callers keep the append behavior. The caller also owns theme setup.
    @discardableResult
    func createSpace(name: String,
                     colorHex: String,
                     iconName: String,
                     profileId: String,
                     makeDefaultActive: Bool = true,
                     spaceId: String? = nil,
                     afterSpaceId: String? = nil) -> String? {
        guard acceptsStoreAction(), let account = boundAccount else { return nil }
        // The core mints the ID (docs/phi-data-core.md, "The Spaces family"):
        // planned before the command is sent, so the optimistic row below
        // shows the Space under its real ID. A prewarmed agent tree's Space
        // is created under the operation reserved for it, whose ID the tree
        // already carries; an ID without a reservation is refused.
        let reservation = spaceId.flatMap { claimedSpaceReservations.removeValue(forKey: $0) }
        if spaceId != nil, reservation == nil { return nil }
        let rootTitle = NSLocalizedString("localData.bookmarks.rootFolderTitle",
                                          value: "Bookmarks",
                                          comment: "Default root bookmarks folder title")
        let planned: String? = MainActor.assumeIsolated {
            guard let writer = coreSpaceWriter() else { return nil }
            return writer.create(profile: profileId, name: name, colorHex: colorHex, iconName: iconName,
                                 rootTitle: rootTitle, after: afterSpaceId, reservation: reservation,
                                 creations: coreSpaceCreations,
                                 optimistic: { _ in },
                                 finished: { [weak self] result in
                                     // A creation that the core refused leaves the strip as the core holds it.
                                     guard case .withdrawn(let withdrawn) = result, let self else { return }
                                     self.withdrawnCoreSpaceCreations.insert(withdrawn)
                                     guard self.boundAccount === account else { return }
                                     self.handleSpacesUpdate(self.storeSpaces(of: account))
                                 })
        }
        guard let newSpaceId = planned,
              !spaces.contains(where: { $0.spaceId == newSpaceId }) else { return nil }
        // Optimistic in-memory insert so the new Space's pill renders this
        // runloop turn instead of waiting for the background write to commit
        // and round-trip back through `spacesPublisher` (serial write queue →
        // SQLite fsync → NSManagedObjectContextDidSave → main-thread re-fetch),
        // which is what made "New Space" feel slow. The persisted row stays
        // authoritative: once its emission lands, `handleSpacesUpdate` replaces
        // the presentation fields with the stored values. Mirror the store's
        // insertion and following sort orders so reconciliation keeps every
        // pip in place, including when the new Space uses a different profile.
        let storedSpaces = spaces.filter { !Self.isIncognitoSpaceId($0.spaceId) }.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            if lhs.profileId != rhs.profileId { return lhs.profileId < rhs.profileId }
            return lhs.createdDate < rhs.createdDate
        }
        let anchorIndex = afterSpaceId.flatMap { id in storedSpaces.firstIndex { $0.spaceId == id } }
        let nextOrder = anchorIndex.map { $0 + 1 }
            ?? ((storedSpaces.map(\.sortOrder).max() ?? -1) + 1)
        if anchorIndex != nil {
            for (index, space) in storedSpaces.enumerated() {
                space.update(from: Space(
                    spaceId: space.spaceId, profileId: space.profileId,
                    name: space.name, colorHex: space.colorHex,
                    iconName: space.iconName, sortOrder: index < nextOrder ? index : index + 1,
                    createdDate: space.createdDate, updatedDate: space.updatedDate,
                    storeIdentifier: space.storeIdentifier
                ))
            }
        }
        spaces.append(Space(spaceId: newSpaceId,
                                 profileId: profileId,
                                 name: name,
                                 colorHex: colorHex,
                                 iconName: iconName,
                                 sortOrder: nextOrder,
                                 storeIdentifier: account.localStorage.identifier))
        spaces.sort { lhs, rhs in
            // Mirror `handleSpacesUpdate`'s agent-Space grouping first, so a
            // user Space created while an agent Space lives appears before the
            // agent group immediately — the same slot the reconciled emission
            // puts it in.
            if lhs.isAnyAgentSpace != rhs.isAnyAgentSpace { return !lhs.isAnyAgentSpace }
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            if lhs.profileId != rhs.profileId { return lhs.profileId < rhs.profileId }
            return lhs.createdDate < rhs.createdDate
        }
        // Theme is the caller's responsibility: the create form sets the new
        // Space's theme explicitly via `setTheme` right after this returns, so
        // createSpace stays theme-agnostic (no implicit inherit-from-active).
        // Record the new Space as the persisted default so the first window
        // that opens with no spawn/restore claim lands on it. This is cheap and
        // does NOT spawn the Space's Chromium window. Bringing the new Space to
        // the front of the *currently-focused* window — which does require that
        // spawn — is the caller's job via `activateInFocusedWindow`, so a create
        // made with no window open still seeds the pointer without paying the
        // spawn cost. Agent Spaces pass `makeDefaultActive: false`: they are
        // background workspaces and must not steal the next window's landing
        // Space.
        if makeDefaultActive {
            persistActiveSpaceId(newSpaceId)
        }
        return newSpaceId
    }

    /// Brings `spaceId` to the front of the currently-focused window, spawning
    /// that Space's Chromium window when it has none open yet. Paired with
    /// `createSpace` — which only records the new Space as the persisted
    /// default — so a freshly created Space opens in front instead of leaving
    /// the active window sitting on the Space it was created from. Routes
    /// through `keySlot.activate`, which persists the active Space and plays the
    /// correct per-layout switch animation (vertical push-in / horizontal
    /// slide). No-op when no window is open — the persisted default then seeds
    /// the next window to launch.
    func activateInFocusedWindow(
        spaceId: String,
        animated: Bool = true,
        onActivationFailed: (() -> Void)? = nil,
        onSwapSettled: (() -> Void)? = nil
    ) {
        // `keySlot` is weak and can be nil in edge states (e.g. right after a
        // sheet held key, or mid slot-teardown); falling back to the first
        // live slot beats silently dropping the switch — the agent-handoff
        // prompt's "Switch to Agent Space" button lands here.
        guard let slot = keySlot ?? userSlots.first else {
            AppLogWarn("[SpaceManager] activateInFocusedWindow(\(spaceId)): no live slot")
            onActivationFailed?()
            return
        }
        slot.activate(
            spaceId: spaceId,
            animated: animated,
            onActivationFailed: onActivationFailed,
            onSwapSettled: onSwapSettled
        )
    }

    /// Opens a window for a user Space and answers with its windowId — the
    /// programmatic "give this Space a window" behind
    /// `agentSpace.spaces.openTab` on a windowless Space, and the one
    /// Space-opening path that works when the app has NO user window at
    /// all, the state `activateInFocusedWindow` has nothing to do in.
    /// Idempotent: a Space that already has a window answers with it (the
    /// key slot's when several show it) and is only surfaced when
    /// `activate` is set. Otherwise the window is spawned into the key slot,
    /// or into a freshly minted one when no slot exists.
    ///
    /// `activate: false` — a background task's open — never moves the
    /// user's focus: in a live slot the window is spawned hidden beside the
    /// visible one, exactly the state a restored sibling waits in, and a
    /// minted slot's window is ordered in behind the user's other windows
    /// rather than made key (`SpaceWindowSlot.orderBackSpawnedWindow`).
    /// `activate: true` is `activateInFocusedWindow` with a slot minted when
    /// there is none — the same path the AppleScript "new window" verb takes.
    /// While windowless it restores the session first
    /// (`runAfterWindowlessRestore`, chromium ADR 0020) and then lands in the
    /// restored window that shows the Space, or switches the restored key
    /// window to it. `activate: false` skips that gate: a background open is
    /// not one the user aimed at, and must not bring their windows back.
    ///
    /// `completion` fires once with the windowId, or with an error code:
    /// `unknown_space` for a Space this side does not know, `create_failed`
    /// for a spawn the slot refused or that never registered (a spawn for
    /// the Space already in flight, a profile that failed to load, an
    /// activation the slot dropped). `windowOpened` is true only for a
    /// window this call opened fresh — seeded with one New Tab and holding
    /// nothing of the user's. A window that already showed the Space, or a
    /// parked ghost this call materialized, holds the user's restored tabs
    /// and answers false.
    func openWindow(forSpaceId spaceId: String,
                    activate: Bool,
                    completion: @escaping (_ windowId: Int?, _ windowOpened: Bool,
                                           _ error: String?) -> Void) {
        guard activate else {
            openWindowPastRestoreGate(forSpaceId: spaceId, activate: false,
                                      completion: completion)
            return
        }
        runAfterWindowlessRestore(
            entry: "agent open in Space \(spaceId)"
        ) { [weak self] in
            self?.openWindowPastRestoreGate(forSpaceId: spaceId, activate: true,
                                            completion: completion)
        }
    }

    private func openWindowPastRestoreGate(
        forSpaceId spaceId: String,
        activate: Bool,
        completion: @escaping (_ windowId: Int?, _ windowOpened: Bool,
                               _ error: String?) -> Void
    ) {
        guard spaces.contains(where: { $0.spaceId == spaceId }) else {
            completion(nil, false, "unknown_space")
            return
        }
        let hosting = userSlots.filter { $0.windowsBySpaceId[spaceId] != nil }
        if let slot = hosting.first(where: { $0 === keySlot }) ?? hosting.first,
           let live = slot.windowsBySpaceId[spaceId] {
            if activate {
                slot.activate(spaceId: spaceId)
            }
            completion(live.windowId, false, nil)
            return
        }
        let existing = keySlot ?? userSlots.first
        let slot = existing ?? createSlot(initialSpaceId: spaceId)
        let minted = existing == nil
        // Only `activate` materializes a ghost; a hidden spawn always opens
        // fresh.
        let materializesGhost = activate
            && parkedGhostWindowId(forSpaceId: spaceId, in: slot) != nil
        AppLogInfo("[SpaceManager] openWindow(\(spaceId)) activate=\(activate) minted=\(minted) ghost=\(materializesGhost)")
        let finish: (SpaceSessionWindowController?) -> Void = { [weak self, weak slot] registered in
            guard let registered else {
                if minted, let self, let slot {
                    _ = self.reclaimMintedSlot(slot, mintedForThisAttempt: true)
                }
                completion(nil, false, "create_failed")
                return
            }
            completion(registered.windowId, !materializesGhost, nil)
        }
        if activate {
            slot.activate(
                spaceId: spaceId,
                onActivationFailed: { finish(nil) },
                onSwapSettled: { [weak slot] in finish(slot?.windowsBySpaceId[spaceId]) }
            )
            return
        }
        slot.spawnHiddenWindow(forSpaceId: spaceId, browserType: .normal) { [weak slot] _ in
            guard let slot, let registered = slot.windowsBySpaceId[spaceId] else {
                finish(nil)
                return
            }
            // A minted slot has nothing on screen yet: without a reveal the
            // window would exist only in the switcher. A live slot keeps it
            // hidden beside the visible Space, as a restored sibling waits.
            if minted {
                slot.orderBackSpawnedWindow(registered)
            }
            finish(registered)
        }
    }

    /// A Kiosk's `spaceId` is a placeholder, not membership in a real Space.
    /// Keeping that distinction as a pure decision makes the default-Space
    /// transfer regression testable without materializing Chromium windows.
    static func sourceAlreadyBelongsToTargetSpace(
        participatesInSpaces: Bool,
        sourceSpaceId: String,
        targetSpaceId: String
    ) -> Bool {
        participatesInSpaces && sourceSpaceId == targetSpaceId
    }

    /// Moving a Kiosk page into the already-active Space can preserve its live
    /// WebContents. When the destination first requires a Space switch, use a
    /// URL handoff after that window surfaces instead: the framework's
    /// cross-window move is fire-and-forget, while an explicit URL handoff can
    /// target the destination window after the Space switch has settled.
    static func kioskTransferRequiresURLHandoff(
        isKioskWindow: Bool,
        activeSpaceId: String?,
        targetSpaceId: String
    ) -> Bool {
        isKioskWindow && activeSpaceId != targetSpaceId
    }

    /// Web navigations participate in Space URL routing. A Kiosk handoff must
    /// use the bridge's one-shot routing exemption so the explicit destination
    /// chosen by the user is not immediately overridden by a matching rule.
    static func kioskURLHandoffNeedsRoutingBypass(_ urlString: String) -> Bool {
        guard let scheme = URL(string: urlString)?.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    /// Moves `tab` out of its current Space and into the Space identified by
    /// `targetSpaceId`, then surfaces that Space with the tab focused.
    ///
    /// Two paths, chosen by profile and Kiosk destination state:
    ///  - **Same profile, except a Kiosk switching Spaces** — a true move. The
    ///    target Space's window is spawned/surfaced in the tab's own slot, then
    ///    Chromium runs an atomic cross-window detach + insert
    ///    (`moveSelfToWindow:atIndex:`), preserving the live WebContents, its
    ///    history and tab identity. Chromium activates the inserted tab in the
    ///    target, satisfying the "focus the moved tab" contract for free —
    ///    exactly as the cross-window drag path relies on.
    ///  - **Different profile, or Kiosk switching Spaces** — a live WebContents
    ///    cannot cross a profile (BrowserContext) boundary, and a Kiosk handoff
    ///    needs an explicit URL handoff after the Space switch. Web URLs use a
    ///    one-shot routing exemption so URL rules cannot override the selected
    ///    destination; other URLs use strict exact-window creation.
    ///
    /// Either path needs the target window to exist before the tab can land in
    /// it, so the work runs inside `activate`'s `onSwapSettled` — by then the
    /// target controller is registered and on screen, whether it was an existing
    /// window (swap) or freshly spawned.
    ///
    /// The ordinary tab context menu only offers this for plain normal tabs;
    /// Kiosk supplies its single ephemeral page. Pinned / split /
    /// bookmark-backed tabs remain filtered because their per-Space persistence
    /// bindings would be stranded by a move.
    ///
    /// From a Kiosk while windowless it restores the session first
    /// (`runAfterWindowlessRestore`, chromium ADR 0020). Any other source is
    /// a window, so the app is not windowless and the move skips the gate. A
    /// Kiosk closed while the move waits fails the source check below; one
    /// still closing when the restore settles passes it, and the move acts on
    /// a tab already detached and moves nothing.
    func moveTab(_ tab: Tab, toSpaceId targetSpaceId: String) {
        guard BrowserWindowControllersManager.shared
                .getBrowserState(for: tab.windowId)?.isKioskWindow == true else {
            moveTabPastRestoreGate(tab, toSpaceId: targetSpaceId)
            return
        }
        runAfterWindowlessRestore(
            entry: "Kiosk open in Space \(targetSpaceId)"
        ) { [weak self] in
            self?.moveTabPastRestoreGate(tab, toSpaceId: targetSpaceId)
        }
    }

    private func moveTabPastRestoreGate(_ tab: Tab, toSpaceId targetSpaceId: String) {
        guard !tab.isLentToAthena,
              BrowserWindowControllersManager.shared.controller(for: tab.windowId)?.slot?.isAthenaSidebarHidden != true
        else { return }
        guard let sourceState = BrowserWindowControllersManager.shared
                .getBrowserState(for: tab.windowId) else {
            AppLogWarn("[SpaceManager] moveTab: no BrowserState for windowId \(tab.windowId)")
            return
        }
        // The OS request is bound to this window's WebContents until completion.
        guard (sourceState as? KioskBrowserState)?.isWebAuthenticationSession != true else { return }
        // A Kiosk carries the default Space id only as a BrowserState placeholder;
        // it does not belong to that Space. Keep the ordinary same-Space no-op,
        // but let Kiosk transfer into the real default Space.
        guard !Self.sourceAlreadyBelongsToTargetSpace(
            participatesInSpaces: sourceState.participatesInSpaces,
            sourceSpaceId: sourceState.spaceId,
            targetSpaceId: targetSpaceId
        ) else { return }
        guard let targetSpace = spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            AppLogWarn("[SpaceManager] moveTab: unknown target space \(targetSpaceId)")
            return
        }
        guard !sourceState.isKioskWindow || !sourceState.isIncognito else {
            AppLogWarn("[SpaceManager] moveTab: Incognito Kiosk cannot transfer into Spaces")
            return
        }

        // A live WebContents can only be detached+inserted within one profile.
        // Incognito windows expose no Spaces, so "non-incognito source with a
        // matching profileId" is the complete same-profile condition.
        let sameProfile = !sourceState.isIncognito
            && targetSpace.profileId == sourceState.profileId
        let tabGuid = tab.guid
        let url = tab.url
        let kioskRequiresURLHandoff = Self.kioskTransferRequiresURLHandoff(
            isKioskWindow: sourceState.isKioskWindow,
            activeSpaceId: activeSpaceId,
            targetSpaceId: targetSpaceId
        )
        let recreatesURL = !sameProfile || kioskRequiresURLHandoff
        let sourceWrapper = recreatesURL ? nil : tab.webContentWrapper

        // URL recreation needs a concrete destination; a live move needs the
        // source WebContents that Chromium will detach from the Kiosk/Space.
        if recreatesURL, (url ?? "").isEmpty {
            AppLogWarn("[SpaceManager] moveTab: URL recreation with empty URL — ignoring")
            return
        }
        if !recreatesURL, sourceWrapper == nil {
            AppLogWarn("[SpaceManager] moveTab: source tab lost its web contents")
            return
        }

        let slot: SpaceWindowSlot
        let mintedSlot: Bool
        if let sourceSlot = self.slot(forWindowId: tab.windowId) {
            slot = sourceSlot
            mintedSlot = false
        } else if sourceState.isKioskWindow {
            // An agent Space's window lives in one slot and never moves (see
            // the agent pre-hook in `SpaceWindowSlot.activate`): a Kiosk
            // hand-off into one has to land in that slot, or the activate
            // below is redirected there while `onSwapSettled` looks the target
            // window up in the slot this side picked.
            let agentHost = targetSpace.isAnyAgentSpace
                ? slotHostingWindow(for: targetSpaceId) : nil
            if let existing = agentHost
                ?? keySlot
                ?? userSlots.first(where: {
                    $0.windowController(for: targetSpaceId) != nil
                })
                ?? userSlots.first {
                slot = existing
                mintedSlot = false
            } else {
                slot = createSlot(initialSpaceId: targetSpaceId)
                mintedSlot = true
            }
        } else {
            AppLogWarn("[SpaceManager] moveTab: no slot owns windowId \(tab.windowId)")
            return
        }

        // `slot` is weak to avoid a retain cycle (the slot owns the swap
        // machinery that holds this closure); `tab` and `sourceWrapper` are
        // captured strongly so they outlive the swap animation / async spawn.
        slot.activate(
            spaceId: targetSpaceId,
            onActivationFailed: { [weak self, weak slot] in
                guard let self, let slot else { return }
                self.reclaimMintedSlot(
                    slot,
                    mintedForThisAttempt: mintedSlot
                )
            },
            onSwapSettled: { [weak self, weak slot] in
                // `onSwapSettled` always fires on the main thread (swap-animation
                // completion or the spawn path's `DispatchQueue.main.async`), so we
                // can synchronously assume main-actor isolation for the tab moves —
                // `Tab.close()` and the native state updates are main-actor isolated.
                MainActor.assumeIsolated {
                    guard let slot,
                          let targetState = slot.windowController(for: targetSpaceId)?.browserState else {
                        AppLogWarn("[SpaceManager] moveTab: target window unavailable after activate")
                        if let slot {
                            self?.reclaimMintedSlot(
                                slot,
                                mintedForThisAttempt: mintedSlot
                            )
                        }
                        return
                    }
                    if !recreatesURL {
                        guard let sourceWrapper else { return }
                        sourceState.recordSpaceMove([sourceState.tabSpaceMoveUndo([tab], to: targetSpaceId)],
                                                    spaceId: targetSpaceId)
                        let stripIndex = targetState.scheduleSpaceTabMove(tabGuid: tabGuid)
                        sourceWrapper.moveSplit(toWindow: targetState.windowId.int64Value,
                                                at: stripIndex)
                        if sourceState.isKioskWindow {
                            self?.captureKioskOpenedInSpace()
                        }
                    } else if kioskRequiresURLHandoff {
                        guard let url,
                              let bridge = ChromiumLauncher.sharedInstance().bridge else {
                            AppLogWarn("[SpaceManager] moveTab: target URL handoff is unavailable")
                            return
                        }
                        let targetWindowId = targetState.windowId.int64Value
                        targetState.claimNextCreatedTabForNewTabPosition()
                        if Self.kioskURLHandoffNeedsRoutingBypass(url) {
                            bridge.openTabBypassingSpaceRouting(
                                withUrl: url,
                                windowId: targetWindowId,
                                activateWindow: false
                            )
                        } else {
                            guard bridge.responds(
                                to: #selector(
                                    PhiChromiumBridgeProtocol.createNewTabStrictly(
                                        withUrl:windowId:focusAfterCreate:
                                    )
                                )
                            ), bridge.createNewTabStrictly(
                                withUrl: url,
                                windowId: targetWindowId,
                                focusAfterCreate: true
                            ) else {
                                AppLogWarn("[SpaceManager] moveTab: strict target handoff failed")
                                return
                            }
                        }
                        self?.captureKioskOpenedInSpace()
                        SpaceMoveTabUnit.tab(tab).closeSourceTabsAfterURLRecreation()
                        // Closing the last Kiosk tab can make Chromium activate
                        // another window from the Kiosk's source profile. Reassert
                        // the destination after that close cascade so the window
                        // receiving the recreated page remains frontmost.
                        DispatchQueue.main.async { [weak slot] in
                            slot?.activate(spaceId: targetSpaceId, animated: false)
                        }
                    } else if !sameProfile, sourceState.travelBackAllowed,
                              let sidebar = sourceState.carriedConversationSidebar(for: tab) {
                        Task { @MainActor in
                            do {
                                try await sourceState.moveCarriedConversation([tab], to: targetState, sidebar: sidebar)
                            } catch {
                                AppLogWarn("[SpaceManager] conversation transfer failed; source Tab retained")
                            }
                        }
                    } else {
                        let undo = sourceState.tabSpaceMoveUndo([tab], to: targetSpaceId)
                        guard targetState.openCopies(of: [tab], activeTabId: tab.guid) else { return }
                        sourceState.recordSpaceMove([undo], spaceId: targetSpaceId)
                        if sourceState.isKioskWindow {
                            self?.captureKioskOpenedInSpace()
                        }
                        SpaceMoveTabUnit.tab(tab).closeSourceTabsAfterCrossProfileMove()
                    }
                }
            }
        )
    }

    private func captureKioskOpenedInSpace() {
        PostHogSDK.shared.capture("kiosk_opened_in_space", properties: [
            "total_spaces": userSpaceCountForAnalytics,
        ])
    }

    enum SpaceMoveTabUnit {
        case tab(Tab)
        /// A whole live split, its panes in slot order (two to four).
        case split(panes: [Tab])

        var tabs: [Tab] {
            switch self {
            case .tab(let tab):
                return [tab]
            case .split(let panes):
                return panes
            }
        }

        var hasRequiredURLs: Bool {
            tabs.allSatisfy { ($0.url ?? "").isEmpty == false }
        }

        var normalTabCount: Int {
            tabs.count
        }

        var moveWrapper: (WebContentWrapper & NSObject)? {
            switch self {
            case .tab(let tab):
                return tab.webContentWrapper
            case .split(let panes):
                // Any pane's wrapper moves the whole split.
                return panes.compactMap(\.webContentWrapper).first
            }
        }

        @MainActor
        func closeSourceTabsAfterCrossProfileMove() {
            closeSourceTabsAfterURLRecreation()
        }

        @MainActor
        func closeSourceTabsAfterURLRecreation() {
            tabs.forEach { $0.close(recordingUndo: false) }
        }
    }

    func tabMoveUnits(from tabs: [Tab], sourceState: BrowserState) -> [SpaceMoveTabUnit] {
        let requestedIds = Set(tabs.map(\.guid))
        var units: [SpaceMoveTabUnit] = []
        var consumedSplitIds = Set<String>()

        for tab in sourceState.normalTabs where requestedIds.contains(tab.guid) {
            guard sourceState.tabs.contains(where: { $0.guid == tab.guid }),
                  !tab.isPinned else {
                continue
            }

            guard let splitGroup = sourceState.splitGroup(forTabId: tab.guid) else {
                units.append(.tab(tab))
                continue
            }
            guard !splitGroup.isPinned,
                  !consumedSplitIds.contains(splitGroup.id) else {
                continue
            }
            // Every pane must be a live, unpinned tab for the split to move as one.
            var panes: [Tab] = []
            for paneId in splitGroup.tabIds {
                guard let pane = sourceState.tabs.first(where: { $0.guid == paneId }),
                      !pane.isPinned else { break }
                panes.append(pane)
            }
            guard panes.count == splitGroup.paneCount else { continue }

            consumedSplitIds.insert(splitGroup.id)
            units.append(.split(panes: panes))
        }

        return units
    }

    /// Reopens a moved or cloned split's panes in `targetState` from their
    /// URLs as a split (`openURLsAsSplit`). Returns false, opening nothing,
    /// when a pane has no URL.
    @MainActor
    @discardableResult
    private static func reopenSplitPanesFromURLs(_ panes: [Tab],
                                                 in targetState: BrowserState,
                                                 logContext: String) -> Bool {
        let urls = panes.compactMap { pane in pane.url.flatMap { $0.isEmpty ? nil : $0 } }
        guard urls.count == panes.count else {
            AppLogWarn(
                "[SpaceManager] \(logContext): source split " +
                "\(panes.map(\.guid)) lost its URLs"
            )
            return false
        }
        targetState.openURLsAsSplit(urls)
        return true
    }

    /// Batch variant used by multi-selection actions. The caller filters
    /// bookmark-backed selections before entering this API; live split tabs are
    /// preserved as split units instead of being torn into separate tabs.
    /// `completion(true)` means every target-side command was issued after the
    /// target window resolved; it does not wait for Chromium's later tab events.
    @discardableResult
    func moveTabs(_ tabs: [Tab],
                  from sourceState: BrowserState,
                  toSpaceId targetSpaceId: String,
                  completion: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        let movingUnits = tabMoveUnits(from: tabs, sourceState: sourceState)
        guard !movingUnits.isEmpty else { return false }
        guard targetSpaceId != sourceState.spaceId else { return false }
        guard let targetSpace = spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            AppLogWarn("[SpaceManager] moveTabs: unknown target space \(targetSpaceId)")
            return false
        }
        guard let slot = slot(forWindowId: sourceState.windowId) else {
            AppLogWarn("[SpaceManager] moveTabs: no slot owns windowId \(sourceState.windowId)")
            return false
        }

        let sameProfile = !sourceState.isIncognito
            && targetSpace.profileId == sourceState.profileId
        if !sameProfile, movingUnits.contains(where: { !$0.hasRequiredURLs }) {
            AppLogWarn("[SpaceManager] moveTabs: cross-profile move contains an empty URL")
            return false
        }
        let moveOperations = movingUnits.compactMap { unit in
            unit.moveWrapper.map { (unit: unit, wrapper: $0) }
        }
        if sameProfile, moveOperations.count != movingUnits.count {
            AppLogWarn("[SpaceManager] moveTabs: source selection lost its web contents")
            return false
        }

        slot.activate(spaceId: targetSpaceId, onActivationFailed: {
            MainActor.assumeIsolated { completion(false) }
        }, onSwapSettled: { [weak slot] in
            MainActor.assumeIsolated {
                guard let slot,
                      let targetState = slot.windowController(for: targetSpaceId)?.browserState else {
                    AppLogWarn("[SpaceManager] moveTabs: target window unavailable after activate")
                    completion(false)
                    return
                }

                if sameProfile {
                    let (baseNormalIndex, baseStripIndex) = targetState.newTabPositionSlot
                    var normalOffset = 0
                    var stripOffset = 0
                    for operation in moveOperations {
                        let unit = operation.unit
                        switch unit {
                        case .tab(let tab):
                            targetState.scheduleNormalTabInsertion(tabGuid: tab.guid,
                                                                   at: baseNormalIndex + normalOffset)
                            operation.wrapper.moveSplit(toWindow: targetState.windowId.int64Value,
                                                        at: baseStripIndex + stripOffset)
                            normalOffset += 1
                            stripOffset += 1
                        case .split:
                            operation.wrapper.moveSplit(toWindow: targetState.windowId.int64Value,
                                                        at: baseStripIndex + stripOffset)
                            normalOffset += unit.normalTabCount
                            stripOffset += unit.normalTabCount
                        }
                    }
                    completion(true)
                } else {
                    var copiedUnits: [SpaceMoveTabUnit] = []
                    for unit in movingUnits {
                        if sourceState.travelBackAllowed,
                           let sidebar = unit.tabs.compactMap({ sourceState.carriedConversationSidebar(for: $0) }).first {
                            Task { @MainActor in
                                do {
                                    try await sourceState.moveCarriedConversation(unit.tabs, to: targetState, sidebar: sidebar)
                                } catch {
                                    AppLogWarn("[SpaceManager] conversation transfer failed; source Tabs retained")
                                }
                            }
                            continue
                        }
                        copiedUnits.append(unit)
                    }
                    let copiedTabs = copiedUnits.flatMap(\.tabs)
                    let copiedIds = Set(copiedTabs.map(\.guid))
                    let splits = sourceState.splits.filter { $0.tabIds.allSatisfy(copiedIds.contains) }
                    guard copiedTabs.isEmpty
                            || targetState.openCopies(of: copiedTabs, splits: splits,
                                                      activeTabId: copiedTabs.last?.guid) else {
                        completion(false)
                        return
                    }
                    copiedUnits.forEach { $0.closeSourceTabsAfterCrossProfileMove() }
                    completion(true)
                }
            }
        })
        return true
    }

    /// Moves the tab group `token` of `sourceState` to another Space and shows
    /// that Space. Within one profile Chromium moves the group whole; across
    /// profiles its pages reopen in the target as a new group and the source
    /// tabs close. `completion(true)` means the target-side command was issued.
    @discardableResult
    func moveTabGroup(_ token: String,
                      from sourceState: BrowserState,
                      toSpaceId targetSpaceId: String,
                      completion: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        let members = sourceState.normalTabs.filter { $0.groupToken == token }
        guard !members.isEmpty, let group = sourceState.groups[token],
              targetSpaceId != sourceState.spaceId else { return false }
        guard let targetSpace = spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            AppLogWarn("[SpaceManager] moveTabGroup: unknown target space \(targetSpaceId)")
            return false
        }
        guard let slot = slot(forWindowId: sourceState.windowId) else {
            AppLogWarn("[SpaceManager] moveTabGroup: no slot owns windowId \(sourceState.windowId)")
            return false
        }
        let sameProfile = !sourceState.isIncognito
            && targetSpace.profileId == sourceState.profileId
        if !sameProfile, members.contains(where: { ($0.url ?? "").isEmpty }) {
            AppLogWarn("[SpaceManager] moveTabGroup: cross-profile move contains an empty URL")
            return false
        }

        slot.activate(spaceId: targetSpaceId, onActivationFailed: {
            MainActor.assumeIsolated { completion(false) }
        }, onSwapSettled: { [weak slot] in
            MainActor.assumeIsolated {
                guard let slot,
                      let targetState = slot.windowController(for: targetSpaceId)?.browserState else {
                    AppLogWarn("[SpaceManager] moveTabGroup: target window unavailable after activate")
                    completion(false)
                    return
                }
                if sameProfile {
                    completion(sourceState.moveGroup(token, toSpaceWindow: targetState))
                    return
                }
                let memberIds = Set(members.map(\.guid))
                let splits = sourceState.splits.filter { $0.tabIds.allSatisfy(memberIds.contains) }
                let activeTabId = sourceState.focusingTab.map(\.guid).flatMap { memberIds.contains($0) ? $0 : nil }
                guard targetState.openCopies(of: members, group: group,
                                             splits: splits, activeTabId: activeTabId) else {
                    completion(false)
                    return
                }
                members.forEach { $0.close(recordingUndo: false) }
                completion(true)
            }
        })
        return true
    }

    /// Recreates a multi-selection in another Space without changing the
    /// source tabs. Split pairs are opened as splits in their original order;
    /// a wider split reopens as separate tabs (see `reopenSplitPanesFromURLs`).
    @discardableResult
    func cloneTabs(_ tabs: [Tab],
                   from sourceState: BrowserState,
                   toSpaceId targetSpaceId: String,
                   completion: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        let cloningUnits = tabMoveUnits(from: tabs, sourceState: sourceState)
        guard !cloningUnits.isEmpty else { return false }
        guard targetSpaceId != sourceState.spaceId else { return false }
        guard spaces.contains(where: { $0.spaceId == targetSpaceId }) else {
            AppLogWarn("[SpaceManager] cloneTabs: unknown target space \(targetSpaceId)")
            return false
        }
        guard let slot = slot(forWindowId: sourceState.windowId) else {
            AppLogWarn("[SpaceManager] cloneTabs: no slot owns windowId \(sourceState.windowId)")
            return false
        }
        guard cloningUnits.allSatisfy(\.hasRequiredURLs) else {
            AppLogWarn("[SpaceManager] cloneTabs: source selection contains an empty URL")
            return false
        }

        slot.activate(spaceId: targetSpaceId, onSwapSettled: { [weak slot] in
            MainActor.assumeIsolated {
                guard let slot,
                      let targetState = slot.windowController(for: targetSpaceId)?.browserState else {
                    AppLogWarn("[SpaceManager] cloneTabs: target window unavailable after activate")
                    completion(false)
                    return
                }

                for (offset, unit) in cloningUnits.enumerated() {
                    switch unit {
                    case .tab(let tab):
                        targetState.createTab(tab.url,
                                              focusAfterCreate: offset == cloningUnits.count - 1)
                    case .split(let panes):
                        Self.reopenSplitPanesFromURLs(panes, in: targetState, logContext: "cloneTabs")
                    }
                }
                completion(true)
            }
        })
        return true
    }

    func renameSpace(spaceId: String, to name: String, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        editCoreSpace(spaceId, name: name)
    }

    func recolorSpace(spaceId: String, colorHex: String, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        editCoreSpace(spaceId, colorHex: colorHex)
    }

    func changeIcon(spaceId: String, iconName: String, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        // An Incognito Space has no SwiftData row — its icon lives on the
        // runtime descriptor; rebuild the synthetic entry so the strip
        // updates immediately.
        if Self.isIncognitoSpaceId(spaceId) {
            guard let index = incognitoSpaces.firstIndex(where: { $0.spaceId == spaceId }) else { return }
            incognitoSpaces[index].iconName = iconName
            refreshIncognitoSpacePresence()
            return
        }
        editCoreSpace(spaceId, iconName: iconName)
    }

    /// Reports whether the persisted Space was deleted, including refusals before the cascade.
    func deleteSpace(spaceId: String, expectedStoreIdentifier: UUID? = nil, recordingUndo: Bool = true,
                     completion: ((Bool) -> Void)? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier),
              !pendingDeletionSpaceIds.contains(spaceId) else {
            completion?(false)
            return
        }
        // Incognito Spaces have no store rows to delete — "delete" for them
        // is closing the Space. No UI offers delete for them; this redirect
        // is a safety net for stray callers.
        if Self.isIncognitoSpaceId(spaceId) {
            MainActor.assumeIsolated { closeIncognitoSpace(spaceId: spaceId) }
            completion?(false)
            return
        }
        // The last user Space can't be deleted — retreat targets, new-window
        // fallbacks, and the default-role hand-off below all need at least
        // one persisted regular Space to land on. Only user Spaces are
        // guarded: agent-Space cleanup (orphan sweep, task teardown) must
        // never be blocked by the count.
        let remainingUserSpaces = userSpaces.filter { $0.spaceId != spaceId && !pendingDeletionSpaceIds.contains($0.spaceId) }
        if remainingUserSpaces.isEmpty,
           userSpaces.contains(where: { $0.spaceId == spaceId }) {
            AppLogWarn("[SpaceManager] refusing to delete the last Space")
            completion?(false)
            return
        }
        // An import currently writing into this Space must finish first, or its
        // pending bookmark snapshot would be stranded under a root whose Space
        // we just deleted. Refuse and tell the user rather than racing the write.
        guard !ImportTargetLock.shared.isImporting(into: spaceId) else {
            AppLogWarn("[SpaceManager] refusing to delete space \(spaceId): import in progress")
            let configuration = PhiAlertAppKitConfiguration(
                title: NSLocalizedString("spaces.importProgress.deleteSpaceBlocked.title", value: "Can’t delete this Space yet",
                    comment: "Title shown when deleting a Space is blocked by an in-progress import"
                ),
                message: NSLocalizedString("spaces.importProgress.deleteSpaceBlocked.message", value: "An import is still adding bookmarks to this Space. Wait for it to finish, then try again.",
                    comment: "Body shown when deleting a Space is blocked by an in-progress import"
                ),
                icon: .phiAlertIcon,
                primaryAction: PhiAlertAppKitAction(
                    NSLocalizedString("spaces.importProgress.deleteSpaceBlocked.dismissButton", value: "OK", comment: "Dismiss button"),
                    role: .primary,
                    response: .alertFirstButtonReturn
                )
            )
            MainActor.assumeIsolated {
                if let window = NSApp.keyWindow {
                    window.presentPhiAlert(configuration)
                } else {
                    _ = NSApp.runPhiAlert(configuration)
                }
            }
            completion?(false)
            return
        }
        let deletionStoreIdentifier = storeIdentifier
        let undoSnapshot = recordingUndo ? MainActor.assumeIsolated { snapshot(ofSpace: spaceId) } : nil
        pendingDeletionSpaceIds.insert(spaceId)
        closeSpaceWindows(spaceId: spaceId, recordsNothing: true) { [weak self] succeeded in
            guard let self, self.storeIdentifier == deletionStoreIdentifier else {
                completion?(false)
                return
            }
            guard succeeded, self.acceptsStoreAction(from: deletionStoreIdentifier) else {
                self.pendingDeletionSpaceIds.remove(spaceId)
                completion?(false)
                return
            }
            self.finishDeletingSpace(spaceId: spaceId, undoSnapshot: undoSnapshot, completion: completion)
        }
    }

    /// Called only after every slot has finished presenting its replacement.
    /// `completion` reports whether the cascade committed exactly once on every path.
    private func finishDeletingSpace(spaceId: String, undoSnapshot: SpaceSnapshot? = nil,
                                     completion: ((Bool) -> Void)? = nil) {
        discardClaimedSpaceContent(spaceId: spaceId)
        MainActor.assumeIsolated { SpaceUndoCenter.shared.removeEntries(spaceId: spaceId) }
        let remainingUserSpaces = userSpaces.filter {
            $0.spaceId != spaceId && !pendingDeletionSpaceIds.contains($0.spaceId)
        }
        // A parked ghost of this Space dies with it: deleting the Space is
        // the window close its parked window never got, so the record leaves
        // both sides — the Mac bookkeeping and the chromium store + session
        // file — before the row goes (the profile resolution below needs the
        // live row). Without this the next unfiltered restore would replay
        // the deleted Space's window as a loose one.
        dropParkedGhosts(
            parkedGhostSpaceIdsByWindowId.filter { $0.value == spaceId },
            reason: "deleteSpace(\(spaceId))"
        )
        // If this Space hosts a live agent task, drop the task record with the
        // Space — otherwise it lingers and a stateless CDP client keeps
        // "finding" a task whose window is gone, forcing a dedicated purge
        // round. Main thread: deletes are UI-driven (same assumption as the
        // other AgentSpaceManager hooks in this file).
        MainActor.assumeIsolated {
            AgentSpaceManager.shared.spaceWasDeleted(spaceId: spaceId)
        }
        // A queued profile-change reopen for this Space is moot once the
        // Space itself goes away.
        pendingProfileChangeReopens.removeValue(forKey: spaceId)
        // The core deletes the Space with what it owns there and hands the
        // default role on itself (docs/phi-data-core.md, "The Spaces family");
        // its Space effects find the windows already gone (the retreat above).
        // The legacy rows of the other families that the legacy cascade
        // removed (the Space's tagged bookmarks and Pins, its URL rules marked
        // deleted) go after the core's deletion, without the Space row.
        _ = remainingUserSpaces
        guard let account = boundAccount,
              let writer = MainActor.assumeIsolated({ coreSpaceWriter() }) else {
            pendingDeletionSpaceIds.remove(spaceId)
            completion?(false)
            return
        }
        let deletionStoreIdentifier = storeIdentifier
        let deletions = coreSpaceDeletions
        Task { @MainActor [weak self] in
            let result = await writer.delete(space: spaceId, deletions: deletions)
            guard let self, self.storeIdentifier == deletionStoreIdentifier else {
                completion?(false)
                return
            }
            guard result == .deleted else {
                AppLogWarn("[SpaceManager] the core kept Space \(spaceId): \(result)")
                self.pendingDeletionSpaceIds.remove(spaceId)
                self.handleSpacesUpdate(self.storeSpaces(of: account))
                completion?(false)
                return
            }
            // The core deleted the Space's Pins, bookmarks and rules with it
            // (steps B2 and P2): nothing of the Space is left in the legacy store.
            self.clearThemeRecords(forSpaceId: spaceId)
            // Publish the list without the Space before revealing pips again,
            // even if the read model has not read the deletion yet.
            self.handleSpacesUpdate(self.storeSpaces(of: account).filter { $0.spaceId != spaceId })
            self.pendingDeletionSpaceIds.remove(spaceId)
            self.reloadURLRulesFromStore()
            if let undoSnapshot { SpaceUndoCenter.shared.recordSpaceDeletion(undoSnapshot) }
            completion?(true)
        }
    }

    /// Closes every live window this Space has, across all slots — the
    /// window-teardown half of `deleteSpace`, also used on its own when a
    /// PERSISTENT agent task completes: the task's window must go, but the
    /// Space row (and its tagged rows) stays in the switcher for the user,
    /// and for a later task to re-bind to.
    /// `animated: false` (the pairing reset) retreats without the slide, so nothing waits on a
    /// Core Animation completion or its fallback timer.
    /// `retreatTargetSpaceId` (the pairing reset) forces where every slot retreats to; when it is
    /// not available the retreat fails rather than falling back to another Space.
    /// `proceed` (the pairing reset) is asked once every retreat has settled and before any window
    /// is evicted or closed; false leaves every window of the Space as it is and completes with
    /// false.
    /// `recordsNothing` (the Space is being deleted) marks each window before
    /// it closes, so Chromium keeps no record of it; see
    /// `markWindowRecordsNothingOnClose`. A Space that stays, as after an agent
    /// task or a remote hide that may be undone, closes its windows unmarked.
    func closeSpaceWindows(spaceId: String, animated: Bool = true, retreatTargetSpaceId: String? = nil,
                           recordsNothing: Bool = false,
                           proceed: (() -> Bool)? = nil,
                           completion: ((Bool) -> Void)? = nil) {
        // A sidebar host has no other Space to retreat to. Keep it alive
        // until deletion succeeds, then evict it with the other sessions.
        let closingSlots = userSlots
        let deletionStoreIdentifier = storeIdentifier
        // Visible can lag active during a cold/failed switch. Both must leave
        // before teardown is safe, including deletion during another switch.
        let retreatingSlots = closingSlots.filter {
            $0.activeSpaceId == spaceId || $0.visibleController?.spaceId == spaceId
        }
        var outstanding = Set(retreatingSlots.map(ObjectIdentifier.init))
        var retreatFailed = false
        let closeAfterRetreat: () -> Void = { [weak self] in
            guard let self, self.storeIdentifier == deletionStoreIdentifier else {
                completion?(false)
                return
            }
            guard !retreatFailed,
                  !self.userSlots.contains(where: {
                      $0.activeSpaceId == spaceId || $0.visibleController?.spaceId == spaceId
                  }) else {
                completion?(false)
                return
            }
            if let proceed, !proceed() {
                completion?(false)
                return
            }
            // Evict first so the late unregister cannot cascade the slot shut.
            // Keep all windows alive until all retreats have settled.
            for slot in self.slots {
                if let controller = slot.evictWindow(for: spaceId) {
                    slot.closeRetiredWindow(controller, recordsNothing: recordsNothing)
                }
            }
            completion?(true)
        }
        guard !retreatingSlots.isEmpty else {
            closeAfterRetreat()
            return
        }
        for slot in retreatingSlots {
            let slotID = ObjectIdentifier(slot)
            let finish: (Bool) -> Void = { succeeded in
                // Some failed/cancelled switches also settle their animation.
                guard outstanding.remove(slotID) != nil else { return }
                retreatFailed = retreatFailed || !succeeded
                if outstanding.isEmpty { closeAfterRetreat() }
            }
            let candidates = userSpaces.filter {
                $0.spaceId != spaceId && !pendingDeletionSpaceIds.contains($0.spaceId)
            }
            let preferred = Self.isIncognitoSpaceId(spaceId)
                ? currentDefaultSpaceId : (slot.lastRegularSpaceId ?? currentDefaultSpaceId)
            let resolvedTarget: Space?
            if let retreatTargetSpaceId {
                resolvedTarget = candidates.first(where: { $0.spaceId == retreatTargetSpaceId })
            } else {
                resolvedTarget = candidates.first(where: { $0.spaceId == preferred })
                    ?? candidates.first(where: { $0.spaceId == currentDefaultSpaceId })
                    ?? candidates.first
            }
            guard let target = resolvedTarget else {
                finish(false)
                continue
            }
            slot.activate(spaceId: target.spaceId,
                          animated: animated,
                          onActivationFailed: { finish(false) },
                          onSwapSettled: { finish(true) })
        }
    }

    /// Removes agent Spaces that have no live task. Agent Spaces are ephemeral
    /// (owned by `AgentSpaceManager` only for the life of a task); one that was
    /// persisted and outlived its in-memory task — typically across a relaunch —
    /// is an orphan and must not linger as a stale "Agent" pip. Matched by the
    /// agent-Space visual signature and confirmed taskless before deletion.
    @MainActor
    private func deleteOrphanedAgentSpaces(from allSpaces: [Space]) {
        for space in allSpaces {
            guard AgentSpaceManager.isAgentSpaceModel(
                    name: space.name,
                    iconName: space.iconName,
                    colorHex: space.colorHex),
                  !AgentSpaceManager.shared.isAgentSpace(space.spaceId) else { continue }
            AppLogInfo("[SpaceManager] sweeping orphaned agent Space \(space.spaceId)")
            deleteSpace(spaceId: space.spaceId)
        }
    }

    /// Re-binds a Space to a different profile. A controller bakes its
    /// profileId at init, so re-binding requires replacing the Space's
    /// windows. The open tabs are captured first; background windows (other
    /// slots) are retired immediately, while the slot the Space is visible
    /// in keeps its window on screen until the persisted write round-trips
    /// through the spaces publisher — `handleSpacesUpdate` then replaces
    /// that window in place via `respawnWindow(forSpaceId:)`, which spawns
    /// on the new profile (the spawn path re-reads the Space's profileId
    /// from `spaces`) and reopens the captured tabs. The user never leaves
    /// the Space. Tagged rows and URL rules stay with the Space.
    func changeProfile(spaceId: String, toProfileId newProfileId: String, expectedStoreIdentifier: UUID? = nil) {
        changeProfile(spaceId: spaceId, toProfileId: newProfileId,
                      expectedStoreIdentifier: expectedStoreIdentifier, displaced: nil)
    }

    private func changeProfile(spaceId: String, toProfileId newProfileId: String,
                               expectedStoreIdentifier: UUID?, displaced: DisplacedTabs?) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        guard let respawnSlot = prepareProfileChange(spaceId: spaceId, toProfileId: newProfileId,
                                                     showAlerts: true, displaced: displaced) else { return }
        // The windows of other slots close only once the core took the
        // rebind; a refusal, an answer that is not taken and a mount that
        // closed meanwhile leave the Space and its windows on the old Profile
        // and drop the pending respawn (docs/phi-data-core.md, "Refused
        // writes"). The tabs that a materialized parked window displaced have
        // no window then, so they reopen in that window.
        let storeAtRequest = storeIdentifier
        rebindCoreSpace(spaceId, toProfileId: newProfileId) { [weak self] taken in
            guard let self, self.storeIdentifier == storeAtRequest else { return }
            if taken {
                self.finishProfileChange(spaceId: spaceId, respawnSlot: respawnSlot)
            } else {
                self.pendingProfileChangeReopens.removeValue(forKey: spaceId)
                if let displaced { self.reopenDisplacedTabs(displaced, spaceId: spaceId) }
            }
        }
    }

    /// Everything `changeProfile` does BEFORE the store write. Shared verbatim
    /// with `applyRemoteRebind` so a remote rebind cannot drift from the local
    /// one. Returns nil when a guard refused the change; the inner optional is
    /// the respawn slot, which is legitimately nil when the Space was not
    /// active in any slot.
    ///
    /// `showAlerts` tells the two callers apart: the local change (true)
    /// continues once a parked window is rebuilt, the remote one waits for its
    /// next round. It also decides how a refusal is reported. The import-lock
    /// guard raises a user-facing synchronous `runPhiAlert` —
    /// correct for a rebind the user just asked for, wrong for one that arrived
    /// over the wire: it would pop a modal for an action the user never took,
    /// and the alert blocks the main thread INSIDE the engine's `@MainActor`
    /// hop until it is dismissed, stalling the shared round queue and settings
    /// sync with it. The remote path refuses silently instead and the entity is
    /// retried next round, exactly like §9.2's import-lock tombstone path.
    ///
    /// `displaced` carries the tabs an earlier materialization of this change
    /// replaced. They join the captured tabs; when a guard refuses the change
    /// or the next parked window cannot be rebuilt, they reopen in the
    /// materialized window instead. After an account switch nothing reopens.
    private func prepareProfileChange(spaceId: String,
                                      toProfileId newProfileId: String,
                                      showAlerts: Bool,
                                      displaced: DisplacedTabs? = nil) -> SpaceWindowSlot?? {
        var unclaimed = displaced
        let reopenUnclaimed = {
            guard let tabs = unclaimed else { return }
            unclaimed = nil
            self.reopenDisplacedTabs(tabs, spaceId: spaceId)
        }
        defer { reopenUnclaimed() }
        guard spaceId != LocalStore.defaultSpaceId else {
            AppLogWarn("[SpaceManager] refusing to change the default space's profile")
            return nil
        }
        // An agent Space is bound to the profile its task runs against;
        // re-profiling replaces its windows and would break the running agent.
        // Refuse regardless of ownership — even after the user takes control.
        // Matched by signature (ephemeral) OR by live task: a PERSISTENT agent
        // Space looks like a regular Space, but while a task drives it the
        // same window-replacement hazard applies. Once its task ends it can be
        // re-profiled like any Space.
        let hostsLiveAgentTask = MainActor.assumeIsolated {
            AgentSpaceManager.shared.isAgentSpace(spaceId)
        }
        if hostsLiveAgentTask
            || spaces.first(where: { $0.spaceId == spaceId })?.isAgentSpace == true {
            AppLogWarn("[SpaceManager] refusing to change profile of agent Space \(spaceId)")
            return nil
        }
        // An import currently writing into this Space must finish first:
        // re-profiling re-stamps the Space's bookmark rows, so the deferred
        // import snapshot would be stranded under the old (profileId, spaceId)
        // and silently dropped by the persist backstop. Refuse and tell the user.
        guard !ImportTargetLock.shared.isImporting(into: spaceId) else {
            AppLogWarn("[SpaceManager] refusing to change profile of space \(spaceId): import in progress")
            if showAlerts {
                // Before the alert: it blocks until the user dismisses it.
                reopenUnclaimed()
                let configuration = PhiAlertAppKitConfiguration(
                    title: NSLocalizedString("spaces.importProgress.changeProfileBlocked.title", value: "Can’t change this Space’s profile yet",
                        comment: "Title shown when changing a Space's profile is blocked by an in-progress import"
                    ),
                    message: NSLocalizedString("spaces.importProgress.changeProfileBlocked.message", value: "An import is still adding bookmarks to this Space. Wait for it to finish, then try again.",
                        comment: "Body shown when a Space action is blocked by an in-progress import"
                    ),
                    icon: .phiAlertIcon,
                    primaryAction: PhiAlertAppKitAction(
                        NSLocalizedString("spaces.importProgress.changeProfileBlocked.dismissButton", value: "OK", comment: "Dismiss button"),
                        role: .primary,
                        response: .alertFirstButtonReturn
                    )
                )
                _ = MainActor.assumeIsolated { NSApp.runPhiAlert(configuration) }
            }
            return nil
        }
        guard let space = spaces.first(where: { $0.spaceId == spaceId }) else {
            AppLogWarn("[SpaceManager] changeProfile: unknown space \(spaceId)")
            return nil
        }
        guard space.profileId != newProfileId else {
            AppLogInfo("[SpaceManager] changeProfile: \(spaceId) already on \(newProfileId); nothing to do")
            return nil
        }
        guard ProfileManager.shared.profile(for: newProfileId) != nil else {
            AppLogWarn("[SpaceManager] changeProfile: unknown profile \(newProfileId)")
            return nil
        }
        // A parked ghost re-binds by materializing FIRST: its tabs exist only
        // in the OLD profile's session file, and the capture below can read
        // live windows only. The re-entry finds no ghost and runs the
        // unchanged flow — which closes the just-materialized window like any
        // background window and replays its tabs on the new profile. A failed
        // materialization aborts the change with everything as it was (logged
        // by the materialize): re-binding anyway would strand the
        // parked window under a profile its Space no longer names.
        if let ghostWindowId = parkedGhostWindowId(forSpaceId: spaceId) {
            // The third fallback is the expected one here, not a defensive
            // tail: a ghost Space often has no live window, so a user who
            // re-profiles one from a windowless app reaches it every time.
            // What it mints is therefore paired per `reclaimMintedSlot`.
            let hostSlot = keySlot ?? userSlots.first
            let slot = hostSlot ?? createSlot(initialSpaceId: spaceId)
            AppLogInfo("[SpaceManager] changeProfile: materializing ghost window \(ghostWindowId) of \(spaceId) first")
            // Resolve the actual store even when the initial command was unscoped.
            // Profile loading can finish after a different account has bound.
            let originatingStoreIdentifier = storeIdentifier
            let carried = unclaimed
            unclaimed = nil
            var urls = carried?.urls ?? []
            slot.materializeParkedGhost(windowId: ghostWindowId, spaceId: spaceId, onDisplaced: {
                urls += Self.reopenableURLs(of: $0)
            }) { [weak self] ok in
                guard let self, let originatingStoreIdentifier,
                      self.acceptsStoreAction(from: originatingStoreIdentifier) else { return }
                guard ok else {
                    if let carried {
                        self.reopenDisplacedTabs(carried, spaceId: spaceId)
                    }
                    self.reclaimMintedSlot(slot, mintedForThisAttempt: hostSlot == nil)
                    return
                }
                let displaced = DisplacedTabs(slot: slot, urls: urls)
                if showAlerts {
                    self.changeProfile(spaceId: spaceId, toProfileId: newProfileId,
                                       expectedStoreIdentifier: originatingStoreIdentifier,
                                       displaced: displaced)
                } else {
                    // The sync round retries later, if at all.
                    self.reopenDisplacedTabs(displaced, spaceId: spaceId)
                }
            }
            return nil
        }
        AppLogInfo("[SpaceManager] changeProfile: \(spaceId) \(space.profileId) → \(newProfileId)")
        PostHogSDK.shared.capture("space_profile_changed", properties: [
            "total_profiles": ProfileManager.shared.userAssignableProfiles.count,
        ])
        // Capture before closing anything. Pinned tabs are excluded because
        // they are restored from their configured Space/Profile/App scope;
        // new-tab pages are excluded as well. keySlot first so the focused
        // window's tabs lead the reopened order, after any tabs a
        // materialized ghost displaced.
        var reopenURLs = unclaimed?.urls ?? []
        unclaimed = nil
        var respawnSlot: SpaceWindowSlot?
        var orderedSlots: [SpaceWindowSlot] = []
        if let keySlot, !keySlot.isAthenaSidebarHidden { orderedSlots.append(keySlot) }
        orderedSlots.append(contentsOf: userSlots.filter { $0 !== keySlot })
        for slot in orderedSlots {
            if respawnSlot == nil, slot.activeSpaceId == spaceId {
                respawnSlot = slot
            }
            guard let controller = slot.windowController(for: spaceId) else { continue }
            reopenURLs.append(contentsOf: Self.reopenableURLs(of: controller))
        }
        AppLogInfo("[SpaceManager] changeProfile: captured \(reopenURLs.count) tab(s); respawn slot \(respawnSlot == nil ? "NOT found" : "found")")
        if !reopenURLs.isEmpty || respawnSlot != nil {
            pendingProfileChangeReopens[spaceId] = PendingProfileChangeReopen(
                profileId: newProfileId,
                urls: reopenURLs,
                respawnSlot: respawnSlot
            )
        }
        return .some(respawnSlot)
    }

    /// The tabs a profile change reopens for `controller`'s window.
    private static func reopenableURLs(of controller: SpaceSessionWindowController) -> [String] {
        controller.browserState.normalTabs
            .compactMap(\.url)
            .filter { !$0.isEmpty && !$0.isNTP }
    }

    /// Reopens displaced tabs in the materialized window, for a profile change
    /// that is not going on now. Strict creation: a window that is gone must
    /// not send them to a new window on another profile.
    private func reopenDisplacedTabs(_ displaced: DisplacedTabs, spaceId: String) {
        guard !displaced.urls.isEmpty else { return }
        guard let controller = displaced.slot.windowController(for: spaceId),
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                  .createNewTabStrictly(withUrl:windowId:focusAfterCreate:))) else {
            AppLogWarn("[SpaceManager] changeProfile: no window of \(spaceId) to reopen \(displaced.urls.count) displaced tab(s) in")
            return
        }
        var reopened = 0
        for (index, url) in displaced.urls.enumerated()
        where bridge.createNewTabStrictly(withUrl: url, windowId: Int64(controller.windowId),
                                          focusAfterCreate: index == 0) {
            reopened += 1
        }
        AppLogInfo("[SpaceManager] changeProfile: reopened \(reopened) of \(displaced.urls.count) displaced tab(s) of \(spaceId) in window \(controller.windowId)")
    }

    /// Everything `changeProfile` does AFTER the store write.
    private func finishProfileChange(spaceId: String, respawnSlot: SpaceWindowSlot?) {
        // The respawn slot is deliberately untouched here: it keeps showing
        // the old window until the write lands, and `respawnWindow` then
        // swaps it for the new-profile window in place. Retreating it to
        // another Space first (the old approach) armed a deferred swap
        // animation whose completion and key-window churn raced the respawn
        // and could leave the slot on that other Space.
        for slot in slots where slot !== respawnSlot {
            guard slot.windowController(for: spaceId) != nil else { continue }
            if slot.isAthenaSidebarHidden {
                // This window belongs to the previous profile. Its owner
                // must never be rebound to a different identity.
                if let old = slot.evictWindow(for: spaceId) { slot.closeRetiredWindow(old) }
                continue
            }
            let closeOldWindow = { [weak slot] in
                guard let slot,
                      let controller = slot.windowController(for: spaceId) else { return }
                // Same guard as `deleteSpace`: if the retreat failed to spawn,
                // closing the still-visible window would be classified as
                // window-driven and cascade the whole slot shut.
                guard slot.visibleController !== controller else {
                    AppLogWarn("[SpaceManager] changeProfile: not closing \(spaceId)'s window — it is still visible (retreat to default did not complete)")
                    return
                }
                // Evict before closing so the asynchronous teardown's late
                // unregister can't run the visible-close side effects.
                slot.evictWindow(for: spaceId)
                // The window belongs to the old profile, which no longer
                // hosts this Space: its tabs reopen on the new one.
                slot.closeRetiredWindow(controller, recordsNothing: true)
            }
            if slot.activeSpaceId == spaceId {
                // As `closeSpaceWindows`: close once the retreat's slide has
                // settled. Closing synchronously tore the leaving session out
                // of the shell while the slide was still carrying its band.
                slot.activate(spaceId: currentDefaultSpaceId, onSwapSettled: closeOldWindow)
            } else {
                closeOldWindow()
            }
        }
    }

    /// Persists a new strip ordering. `spaceIds` is the full set of Spaces
    /// the user just shuffled (across every profile), in the order the strip
    /// should display them. Written as one global renumbering: per-profile
    /// renumbering would tie Spaces from different profiles on `sortOrder`,
    /// and the profileId tiebreak in `getAllSpaces` could then display an
    /// order other than the one the user produced.
    func reorder(spaceIds: [String], expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        guard let account = boundAccount else { return }
        // Incognito Spaces have no SwiftData rows to renumber; each one's
        // position is captured on its runtime descriptor (as an index into
        // the full list) and the store write gets the remaining ids. The
        // explicit refresh republishes the arrangement right away — a drag
        // that only moved an Incognito Space may leave every user Space's
        // sortOrder unchanged, so the store emission alone can't be relied on.
        var ordered = spaceIds
        for (index, spaceId) in spaceIds.enumerated() where Self.isIncognitoSpaceId(spaceId) {
            if let descriptorIndex = incognitoSpaces.firstIndex(where: { $0.spaceId == spaceId }) {
                incognitoSpaces[descriptorIndex].sortIndex = index
            }
        }
        ordered.removeAll { Self.isIncognitoSpaceId($0) }
        let known = Set(spaces.map(\.spaceId))
        _ = account
        reorderCoreSpaces(ordered.filter { known.contains($0) })
        if ordered.count != spaceIds.count {
            refreshIncognitoSpacePresence()
        }
    }

    // MARK: - Per-Space theme

    static func themeHarmony(_ harmony: Phi_Host_V1_PaletteHarmony) -> ThemePalette.Harmony {
        switch harmony {
        case .analogous: return .analogous
        case .complementary: return .complementary
        case .splitComplementary: return .splitComplementary
        default: return .single
        }
    }

    /// The compact harmony for hosts that do not read the full Mac palette.
    /// Three analogous colours project to `analogous`
    /// (docs/phi-data-core.md, "The merge of the Mac dev line at `d19373f7`").
    static func coreHarmony(_ harmony: ThemePalette.Harmony) -> Phi_Host_V1_PaletteHarmony {
        switch harmony {
        case .single: return .single
        case .analogous, .analogousThree: return .analogous
        case .complementary: return .complementary
        case .splitComplementary: return .splitComplementary
        }
    }

    func themePalette(forSpaceId spaceId: String) -> ThemePalette? {
        guard let palette = coreSpaceThemes[spaceId]?.palette else { return nil }
        if let json = palette.macJSON, let decoded = try? JSONDecoder().decode(ThemePalette.self, from: Data(json.utf8)) {
            return decoded
        }
        return ThemePalette(hue: palette.hue, saturation: palette.saturation, brightness: palette.brightness,
                            harmony: Self.themeHarmony(palette.harmony))
    }

    /// Previews a pointer edit in the Space's windows without writing account
    /// preferences or broadcasting application-wide theme changes per event.
    /// The editor commits through setThemePalette when tracking ends.
    func previewThemePalette(_ palette: ThemePalette, forSpaceId spaceId: String, expectedStoreIdentifier: UUID?) {
        guard acceptsStoreAction(from: expectedStoreIdentifier), boundAccount != nil else { return }
        MainActor.assumeIsolated {
            let theme = palette.applying(to: resolvedTheme(forSpaceId: spaceId))
            for slot in slots {
                if let controller = slot.windowController(for: spaceId) {
                    controller.browserState.themeContext.setTheme(theme)
                }
            }
        }
    }

    /// Persists one linked palette and broadcasts through the existing
    /// per-Space theme path, including every window presenting that Space.
    func setThemePalette(_ palette: ThemePalette, forSpaceId spaceId: String, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        guard themePalette(forSpaceId: spaceId) != palette else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(palette) else { return }
        let value = DataCoreSpacePresentation.palette(.init(hue: palette.hue, saturation: palette.saturation,
                                                            brightness: palette.brightness,
                                                            harmony: Self.coreHarmony(palette.harmony),
                                                            macJSON: String(decoding: data, as: UTF8.self)))
        let current = coreSpaceThemes[spaceId] ?? .none
        guard current.presenting(value) != current else { return }
        sendCoreThemeWrite(spaceId, optimistic: current.presenting(value)) { writer, creations in
            try await writer.setPresentation(space: spaceId, value, creations: creations)
        }
    }

    /// Returns the pinned theme id stored for `spaceId`, or nil when the
    /// Space has no entry yet (legacy "Follow Global" Spaces awaiting the
    /// one-shot migration, and runtime-only Spaces that were never themed).
    func themeId(forSpaceId spaceId: String) -> String? {
        coreSpaceThemes[spaceId]?.themeId
    }

    /// The theme id a Space's UI shows and edits. Every Space owns a theme;
    /// ids missing from the pin map resolve to the current global theme,
    /// which is what those Spaces render as today.
    func resolvedThemeId(forSpaceId spaceId: String) -> String {
        if let pinned = themeId(forSpaceId: spaceId) {
            return pinned
        }
        return MainActor.assumeIsolated { ThemeManager.shared.currentTheme.id }
    }

    /// Pins `themeId` to `spaceId` (nil only clears the stored entry — a
    /// cleanup affordance for ids that are going away, not a user-facing
    /// "follow global" anymore). The change is persisted, the Space's
    /// stored `colorHex` (sidebar tint) is re-derived to match, and the
    /// resolved theme is applied to every live controller bound to that
    /// Space — a Space can have a live controller in multiple slots
    /// simultaneously, so we iterate.
    func setTheme(forSpaceId spaceId: String, themeId: String?, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        // One command pins the theme, drops the palette and sets the Space's
        // colour to the one that the pinned theme resolves to, which is what
        // `syncColorHexWithTheme` writes with the legacy store.
        let optimistic = (coreSpaceThemes[spaceId] ?? .none).pinning(themeId)
        let previous = coreSpaceThemes[spaceId]
        coreSpaceThemes[spaceId] = optimistic
        let hex = MainActor.assumeIsolated {
            resolvedTheme(forSpaceId: spaceId)
                .color(for: .windowOverlayBackground, appearance: ThemeManager.shared.currentAppearance)
                .hexRGBString
        }
        coreSpaceThemes[spaceId] = previous
        sendCoreThemeWrite(spaceId, optimistic: optimistic) { writer, creations in
            try await writer.setTheme(space: spaceId, themeId: themeId, resolvedColorHex: hex,
                                      creations: creations)
        }
    }

    /// The Space's custom overlay saturation for `appearance`, or nil when
    /// it uses its theme's own saturation.
    func overlaySaturation(forSpaceId spaceId: String, appearance: Appearance) -> CGFloat? {
        let theme = coreSpaceThemes[spaceId]
        guard let value = appearance.isDark ? theme?.overlayDarkSaturation : theme?.overlayLightSaturation else {
            return nil
        }
        return CGFloat(value)
    }

    /// The overlay saturation the Space's slider should display: the custom
    /// value when one is stored, else the resolved registry theme's value.
    func effectiveOverlaySaturation(forSpaceId spaceId: String, appearance: Appearance) -> CGFloat {
        if let palette = themePalette(forSpaceId: spaceId) {
            return CGFloat(OverlaySaturationScale.saturation(forSlider: palette.saturation * 100))
        }
        if let custom = overlaySaturation(forSpaceId: spaceId, appearance: appearance) {
            return custom
        }
        return MainActor.assumeIsolated {
            let manager = ThemeManager.shared
            let base = manager.registeredThemes[resolvedThemeId(forSpaceId: spaceId)]
                ?? manager.currentTheme
            return base
                .color(for: .windowOverlayBackground, appearance: appearance)
                .hsbSaturationComponent
        }
    }

    /// Persists the current appearance's overlay saturation and, in dark mode,
    /// the matching dark window-background saturation, then applies the
    /// resolved theme to live windows.
    func setOverlaySaturation(_ saturation: CGFloat, forSpaceId spaceId: String, appearance: Appearance, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        if let palette = themePalette(forSpaceId: spaceId) {
            let radius = OverlaySaturationScale.sliderValue(forSaturation: Double(saturation)) / 100
            setThemePalette(palette.settingRadialPosition(radius), forSpaceId: spaceId,
                            expectedStoreIdentifier: expectedStoreIdentifier)
            return
        }
        let value: DataCoreSpacePresentation = appearance.isDark
            ? .overlayDarkSaturation(Double(saturation)) : .overlayLightSaturation(Double(saturation))
        let current = coreSpaceThemes[spaceId] ?? .none
        sendCoreThemeWrite(spaceId, optimistic: current.presenting(value)) { writer, creations in
            try await writer.setPresentation(space: spaceId, value, creations: creations)
        }

        let appliedTheme = resolvedTheme(forSpaceId: spaceId)
        Self.logAppliedThemeComponent(
            appliedTheme.color(for: .windowOverlayBackground, appearance: appearance),
            category: "OverlaySaturation",
            role: "windowOverlayBackground",
            spaceId: spaceId,
            appearance: appearance
        )
        Self.logAppliedThemeComponent(
            appliedTheme.color(for: .windowBackground, appearance: .dark),
            category: "WindowBackgroundSaturation",
            role: "windowBackground",
            spaceId: spaceId,
            appearance: .dark
        )
    }

    /// The Pure theme's custom slider position for the Space, or nil when
    /// the built-in theme value should be used.
    func pureThemeSliderValue(forSpaceId spaceId: String) -> Double? {
        coreSpaceThemes[spaceId]?.pureThemeSlider
    }

    /// The position the Pure-theme slider should display.
    func effectivePureThemeSliderValue(forSpaceId spaceId: String, appearance: Appearance) -> Double {
        if let palette = themePalette(forSpaceId: spaceId) { return (1 - palette.brightness) * 100 }
        if let custom = pureThemeSliderValue(forSpaceId: spaceId) {
            return custom
        }
        return MainActor.assumeIsolated {
            let manager = ThemeManager.shared
            let base = manager.registeredThemes[resolvedThemeId(forSpaceId: spaceId)]
                ?? manager.currentTheme
            let brightness = base
                .color(for: .windowOverlayBackground, appearance: appearance)
                .hsbBrightnessComponent
            return PureThemeBrightnessScale.sliderValue(
                forBrightness: Double(brightness),
                appearance: appearance
            )
        }
    }

    /// Persists one Pure-theme slider position and maps it to the separate
    /// light and dark brightness ranges.
    func setPureThemeSliderValue(_ sliderValue: Double, forSpaceId spaceId: String, expectedStoreIdentifier: UUID? = nil) {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { return }
        if let palette = themePalette(forSpaceId: spaceId) {
            setThemePalette(palette.settingBrightness(1 - sliderValue / 100),
                            forSpaceId: spaceId, expectedStoreIdentifier: expectedStoreIdentifier)
            return
        }
        let value = DataCoreSpacePresentation.pureThemeSlider(sliderValue)
        let current = coreSpaceThemes[spaceId] ?? .none
        sendCoreThemeWrite(spaceId, optimistic: current.presenting(value)) { writer, creations in
            try await writer.setPresentation(space: spaceId, value, creations: creations)
        }

        let appliedTheme = resolvedTheme(forSpaceId: spaceId)
        Self.logAppliedThemeComponent(
            appliedTheme.color(for: .windowOverlayBackground, appearance: .light),
            category: "PureThemeBrightness",
            role: "windowOverlayBackground",
            spaceId: spaceId,
            appearance: .light
        )
        Self.logAppliedThemeComponent(
            appliedTheme.color(for: .windowOverlayBackground, appearance: .dark),
            category: "PureThemeBrightness",
            role: "windowOverlayBackground",
            spaceId: spaceId,
            appearance: .dark
        )
        Self.logAppliedThemeComponent(
            appliedTheme.color(for: .windowBackground, appearance: .dark),
            category: "PureThemeBrightness",
            role: "windowBackground",
            spaceId: spaceId,
            appearance: .dark
        )
    }

    private static func logAppliedThemeComponent(
        _ color: NSColor,
        category: String,
        role: String,
        spaceId: String,
        appearance: Appearance
    ) {
        let resolvedColor = color.usingColorSpace(.extendedSRGB) ?? color
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        resolvedColor.getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        )
        AppLogDebug("[\(category)] applied \(role) space=\(spaceId) appearance=\(appearance) alpha=\(alpha) hsb=(h:\(hue), s:\(saturation), b:\(brightness))")
    }

    private func postSpaceThemeDidChange(spaceId: String) {
        NotificationCenter.default.post(
            name: .spaceThemeDidChange,
            object: self,
            userInfo: ["spaceId": spaceId]
        )
    }

    /// The default Space also supplies application-scoped chrome. Publish its
    /// resolved copy without writing the per-Space adjustment into the shared
    /// registry or the canonical built-in themes.
    private func publishResolvedDefaultSpaceThemeIfNeeded(spaceId: String) {
        guard spaceId == currentDefaultSpaceId else { return }
        MainActor.assumeIsolated {
            ThemeManager.shared.currentTheme = resolvedTheme(forSpaceId: spaceId)
        }
    }

    /// Whether the Space has a theme id, saturation, or Pure brightness that
    /// its windows must pin. Legacy opacity records are deliberately ignored
    /// because ThemeSnapshot V2 uses the standard overlay alpha.
    fileprivate func hasThemeCustomization(forSpaceId spaceId: String) -> Bool {
        return coreSpaceThemes[spaceId]?.isCustomized == true
    }

    /// A Space's theme as the core keeps it, for the Undo of its deletion.
    func themeRecords(forSpaceId spaceId: String) -> SpaceThemeRecords {
        let theme = coreSpaceThemes[spaceId] ?? .none
        return SpaceThemeRecords(themeId: theme.themeId,
                                 palette: themePalette(forSpaceId: spaceId),
                                 overlayLightSaturation: theme.overlayLightSaturation,
                                 overlayDarkSaturation: theme.overlayDarkSaturation,
                                 pureSliderValue: theme.pureThemeSlider)
    }

    /// Writes `records` to a recreated Space through the core's theme
    /// commands: the pin first (it drops a palette), then the palette, and
    /// without a palette the saturations and the slider, which a palette
    /// would take as edits of itself.
    func restoreThemeRecords(_ records: SpaceThemeRecords, forSpaceId spaceId: String) {
        if let themeId = records.themeId {
            setTheme(forSpaceId: spaceId, themeId: themeId)
        }
        if let palette = records.palette {
            setThemePalette(palette, forSpaceId: spaceId)
            return
        }
        if let saturation = records.overlayLightSaturation {
            setOverlaySaturation(CGFloat(saturation), forSpaceId: spaceId, appearance: .light)
        }
        if let saturation = records.overlayDarkSaturation {
            setOverlaySaturation(CGFloat(saturation), forSpaceId: spaceId, appearance: .dark)
        }
        if let value = records.pureSliderValue {
            setPureThemeSliderValue(value, forSpaceId: spaceId)
        }
    }

    /// Removes all per-Space theme maps' entries for a Space id that is
    /// going away for good; nothing else prunes them and the id never
    /// comes back.
    func clearThemeRecords(forSpaceId spaceId: String) {
        // The core removes a Space's appearance with the Space; the account's
        // defaults records are not written in any build.
        if coreSpaceThemes.removeValue(forKey: spaceId) != nil { postSpaceThemeDidChange(spaceId: spaceId) }
    }

    // MARK: - Per-Space URL routing

    /// Rules currently configured for `spaceId`, ordered by `sortOrder`.
    /// Reads from the in-memory snapshot kept by `urlRulesPublisher` — safe
    /// to call from any UI path.
    @MainActor
    func rules(forSpaceId spaceId: String) -> [SpaceRoutingRule] {
        cachedURLRules.filter { $0.spaceId == spaceId }
    }

    /// Snapshot of every Space's rules, in the order delivered by the
    /// publisher (sorted by `spaceId` then `sortOrder`). `spaceId` is a
    /// device-local id, so this order means nothing to the user; display
    /// surfaces read `rulesInDisplayOrder` instead.
    @MainActor
    var allRules: [SpaceRoutingRule] {
        cachedURLRules
    }

    /// Every rule in the order the universal URL Rules editor shows them.
    /// See `displayOrderedRules(_:spaceOrder:)`.
    @MainActor
    var rulesInDisplayOrder: [SpaceRoutingRule] {
        Self.displayOrderedRules(cachedURLRules, spaceOrder: spaces.map(\.spaceId))
    }

    /// Device-independent display order for URL rules. `sortOrder` is only a
    /// dense index within one target Space, and `spaceId` is a per-device
    /// local id, so grouping by `spaceId` gives each device its own arbitrary
    /// group order. The Space strip order syncs, so groups follow it: user
    /// Spaces in `spaceOrder`, then the generic Incognito target, then Kiosk,
    /// then targets this device does not resolve (including stale runtime
    /// Incognito ids), ordered by id. Within a group, rules follow
    /// `sortOrder`, then `syncId ?? id`. Display only: routing precedence is
    /// decided by `URLRouter` and `pushRoutingTableToChromium`.
    static func displayOrderedRules(_ rules: [SpaceRoutingRule],
                                    spaceOrder: [String]) -> [SpaceRoutingRule] {
        var rankBySpaceId: [String: Int] = [:]
        for spaceId in spaceOrder where !isIncognitoSpaceId(spaceId) && rankBySpaceId[spaceId] == nil {
            rankBySpaceId[spaceId] = rankBySpaceId.count
        }
        let incognitoRank = rankBySpaceId.count
        let kioskRank = incognitoRank + 1
        let unknownRank = incognitoRank + 2
        func groupRank(_ spaceId: String) -> Int {
            if let rank = rankBySpaceId[spaceId] { return rank }
            if spaceId == incognitoRuleTargetId { return incognitoRank }
            if spaceId == kioskRuleTargetId { return kioskRank }
            return unknownRank
        }
        return rules.sorted { lhs, rhs in
            let l = groupRank(lhs.spaceId)
            let r = groupRank(rhs.spaceId)
            if l != r { return l < r }
            // Only the unresolved group can mix target ids.
            if lhs.spaceId != rhs.spaceId { return lhs.spaceId < rhs.spaceId }
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            return (lhs.syncId ?? lhs.id) < (rhs.syncId ?? rhs.id)
        }
    }

    /// The ONE write face for URL rules (R-M3-4a-45 / R-M3-4a-49). Touches only the
    /// rows it names: `upserts` are matched by `id`, `deletedIds` are soft-deleted.
    /// Awaits the commit, then refreshes the routing table through the single path
    /// R-M3-4a-34 leaves standing — there is no optimistic push any more.
    @MainActor
    func applyRuleEdits(upserts: [LocalStore.URLRuleDraft],
                        deletedIds: Set<String>,
                        expectedStoreIdentifier: UUID? = nil) async throws {
        guard acceptsStoreAction(from: expectedStoreIdentifier) else { throw LocalStoreWriteError.storeUnavailable }
        guard let account = boundAccount else { throw LocalStoreWriteError.storeUnavailable }
        // One `EditRules` batch through the write path. A batch that the core
        // does not take throws, and the routing table is read again from the
        // core, so it never shows an edit that the core does not hold.
        _ = account
        let writer = MainActor.assumeIsolated { coreSpaceWriter() }
        guard let writer else { throw LocalStoreWriteError.storeUnavailable }
        let edits = upserts.map { draft in
            DataCoreRuleUpsert(id: draft.id,
                               content: draft.content.map {
                                   .init(host: $0.host, pathPrefix: $0.pathPrefix, ask: $0.askBeforeRouting)
                               },
                               target: draft.spaceId, sortOrder: draft.sortOrder)
        }
        let outcome: Phi_Host_V1_Outcome?
        do {
            outcome = try await writer.editRules(upserts: edits, deletes: deletedIds, targets: Self.coreRuleTargets)
        } catch {
            reloadURLRulesFromStore()
            throw error
        }
        reloadURLRulesFromStore()
        // Nothing to send is not a failure.
        guard outcome == nil || DataCoreSpaceWrites.rulesTaken(outcome) else {
            AppLogWarn("[SpaceManager] URL rule edits not taken: \(String(describing: outcome))")
            throw LocalStoreWriteError.targetNotWritable
        }
    }

    /// Read-only test surface: how many times `reloadURLRulesFromStore()` ran.
    private(set) var urlRuleReloadCountForTesting = 0

    // Test-only factory (CASE U-24c (a)): set boundAccount via init(testAccount:), without observers,
    // bind(to:), publishers, ensureDefaultSpace, shared or AccountController. Production must never call this;
    // Sources contains no references besides the definition.
    @MainActor
    static func makeForTesting(boundTo account: Account?) -> SpaceManager {
        SpaceManager(testAccount: account)
    }


    /// Orders a routing-table payload by (tieBreakKey, sortOrder, ruleId) —
    /// the three keys the C++ matcher reads on a full specificity tie.
    /// Payload order is no longer load-bearing: the C++ matcher decides ties
    /// with `IsMoreSpecific` over the same three keys (a strict total order),
    /// so this only keeps the payload byte-comparable between pushes
    /// (R-M3-4a-22 / R-M3-4a-43). A missing key reads as "" / 0.
    private static func canonicalizeRulesPayloadOrder(_ payload: inout [[String: Any]]) {
        payload.sort { lhs, rhs in
            let lhsKey = (lhs["tieBreakKey"] as? String) ?? ""
            let rhsKey = (rhs["tieBreakKey"] as? String) ?? ""
            if lhsKey != rhsKey { return lhsKey < rhsKey }
            let lhsOrder = ((lhs["sortOrder"] as? NSNumber)?.intValue) ?? 0
            let rhsOrder = ((rhs["sortOrder"] as? NSNumber)?.intValue) ?? 0
            if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
            let lhsId = (lhs["ruleId"] as? String) ?? ""
            let rhsId = (rhs["ruleId"] as? String) ?? ""
            return lhsId < rhsId
        }
    }


    /// Whether a rule targeting `spaceId` may route now: the generic
    /// Incognito and Kiosk targets always can, a user Space only while it is
    /// live (not deleted or hidden). The routing push and the App rule path
    /// share this predicate.
    func isLiveURLRuleTarget(_ spaceId: String) -> Bool {
        Self.isLiveURLRuleTarget(spaceId, liveTargets: Set(spaces.map(\.spaceId)))
    }

    private static func isLiveURLRuleTarget(_ spaceId: String,
                                            liveTargets: Set<String>) -> Bool {
        isRoutableRuleTarget(spaceId)
            && (spaceId == incognitoRuleTargetId
                || spaceId == kioskRuleTargetId
                || liveTargets.contains(spaceId))
    }

    /// Flattens the rules and the windows Chromium may route into directly
    /// and hands both to the Chromium bridge via the new
    /// `setSpaceRoutingTable:spaceWindowMap:` method. Idempotent — Chromium
    /// replaces its table atomically — so it's safe to call on every change
    /// without diffing. Invoked from:
    ///   - `handleURLRulesUpdate` when the persisted rules change.
    ///   - `SpaceWindowSlot.registerWindow`/`unregisterWindow` when a Space's
    ///     window comes or goes (mapping changed).
    ///   - `notifySlotBecameKey` when the keySlot moves (tie-break preference
    ///     for the new key slot's windows).
    ///   - `unbind` to clear Chromium's table when the user signs out.
    func pushRoutingTableToChromium() {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        let mapping = currentSpaceWindowMap()

        // User-Space rules and the generic Incognito target route; any other
        // id under the incognito prefix would be a stale runtime Space id —
        // keep such a row inert instead of routing into a Space that no
        // longer exists.
        // R-M3-4a-31: a rule whose target Space is gone or hidden must not
        // reach Chromium — it would compile into a kRouteToSpace carrying a
        // dead route_target_space_id (`phi_url_router.cc:249-252`) and ask
        // Swift to cold-spawn a Space that no longer exists. Hidden Spaces are
        // already absent from `spaces` (`handleSpacesUpdate`), so membership
        // is the whole predicate; do NOT consult any sync mapping state here
        // (RR-R9). Excluded rules stay in the store and in the editor: the
        // target coming back re-arms them.
        // App rules match the sender of an external open, which only Swift
        // sees (`AppController.application(_:open:)`); Chromium would read
        // their `app:` host as an exact host. Never push them.
        let liveTargets = Set(spaces.map(\.spaceId))
        let effectiveRules = cachedURLRules.filter {
            $0.sourceAppBundleId == nil
                && Self.isLiveURLRuleTarget($0.spaceId, liveTargets: liveTargets)
        }
        var rulesPayload: [[String: Any]] = effectiveRules.map { rule in
            var entry: [String: Any] = [
                "targetSpaceId": rule.spaceId,
                "host": rule.host,
                "ask": NSNumber(value: rule.askBeforeRouting),
                "sortOrder": NSNumber(value: rule.sortOrder),
                "tieBreakKey": ruleTieBreakKey(forTargetSpaceId: rule.spaceId),
                "ruleId": rule.syncId ?? rule.id,
            ]
            if let prefix = rule.pathPrefix, !prefix.isEmpty {
                entry["pathPrefix"] = prefix
            }
            return entry
        }
        // Already publisher-ordered; canonicalize anyway so all three push
        // paths share one explicit ordering invariant.
        Self.canonicalizeRulesPayloadOrder(&rulesPayload)
        // Chromium opens a routed URL straight into any window listed here
        // (`PhiURLRouter` kRoute, `Navigate(kShowWindow)`), wherever that
        // window is. Spaces are left out, so a rule match for another Space
        // always comes back through `routeAskedURL`, which moves the SOURCE
        // window's slot to the target Space: the link opens in the window it
        // was clicked in even when another window is showing that Space, and
        // the slot's fullscreen-aware swap runs. Chromium knows a window is
        // already in the target Space from `setWindowSpace`. Only the generic
        // Incognito target is listed, because no window carries that id as its
        // Space.
        let windowMapPayload = mapping
            .filter { $0.key == Self.incognitoRuleTargetId }
            .mapValues { NSNumber(value: $0) }
        bridge.setSpaceRoutingTable(rulesPayload, spaceWindowMap: windowMapPayload)
    }

    /// Pushes the Space list shown in the web-content right-click "Open Link In
    /// Space" submenu down to Chromium (replaces it atomically). Each entry
    /// carries the Space's id, name, and the id of its currently-open window
    /// (0 if none) so Chromium can exclude the Space the user right-clicked in,
    /// and its Profile, which Chromium checks before it opens a window on the
    /// Space for a closed tab.
    /// Shares `pushRoutingTableToChromium`'s trigger set via
    /// `pushSpaceStateToChromium`, plus `handleSpacesUpdate` for name/order
    /// changes that don't affect routing.
    func pushOpenLinkSpaceMenuToChromium() {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        // When the master Spaces feature is off, push an empty list so the
        // web-content "Open Link In Space" menu is hidden entirely.
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue() else {
            bridge.setOpenLinkSpaceMenu([])
            return
        }
        let mapping = currentSpaceWindowMap()
        let payload: [[String: Any]] = spaces.map { space in
            [
                "spaceId": space.spaceId,
                "name": space.name,
                "windowId": NSNumber(value: mapping[space.spaceId] ?? 0),
                "profileId": space.profileId,
            ]
        }
        bridge.setOpenLinkSpaceMenu(payload)
    }

    /// Pushes both the Space URL routing table and the "Open Link In Space"
    /// submenu list. Call whenever the Space set or the open-window mapping
    /// changes.
    func pushSpaceStateToChromium() {
        pushRoutingTableToChromium()
        pushOpenLinkSpaceMenuToChromium()
    }

    /// Opens `urlString` after a URL rule routed it here: an "ask first" match
    /// the user resolved in `PhiChromiumCoordinator`'s prompt, the right-click
    /// "Open link as" submenu, or a silent auto-route to a Space the source
    /// window is not in (`routeURL`). `spaceId == nil` means "keep it here"; the Kiosk
    /// sentinel opens a new Kiosk inheriting the source Browser's exact profile;
    /// any other id is brought to the front as a Space destination.
    ///
    /// The matching navigation was already cancelled on the Chromium side, so
    /// unresolved Space windows may fall back to the source window. If the
    /// final ordinary-tab destination has disappeared, report failure rather
    /// than reopening in an unrelated profile or re-entering the routing rule.
    @MainActor
    func routeAskedURL(_ urlString: String, toSpaceId spaceId: String?, sourceWindowId: Int64, sourceIsNewTab: Bool, ordinaryNewTab: Bool = false) {
        // Ignore delayed routing decisions from a private host, including
        // same-Space choices which would otherwise create an unrelated tab.
        if slots.contains(where: { $0.isAthenaSidebarHidden && $0.contains(windowId: Int(sourceWindowId)) }) {
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        // Bypass space routing for the re-open: the URL matched an ask-rule,
        // so a plain new tab would be caught by the same rule and prompt
        // again in a loop. The bridge exempts this one (url, window) pair.
        //
        // `activateWindow` is false when the slot's switch animation owns
        // fronting the target: the vertical push-in keeps the LEAVING window
        // front for its whole duration, so Chromium's window Activate() on the
        // open would surface the target mid-animation and the routed switch
        // would land with no visible animation. It stays true when no slot
        // switch is choreographing the window (same-Space opens and the
        // spawn-failure fallback), where surfacing is the point.
        let open: (_ windowId: Int64, _ activateWindow: Bool) -> Void = { windowId, activateWindow in
            if ordinaryNewTab,
               bridge.responds(to: #selector(PhiChromiumBridgeProtocol.createOrdinaryTab(withUrl:windowId:activateWindow:bypassSpaceRouting:))) {
                if !bridge.createOrdinaryTab(withUrl: urlString, windowId: windowId,
                                             activateWindow: activateWindow, bypassSpaceRouting: true) {
                    BrowserState.reportOrdinaryTabOpenFailure()
                }
            } else {
                BrowserWindowControllersManager.shared.getBrowserState(for: Int(windowId))?
                    .claimNextCreatedTabForNewTabPosition()
                bridge.openTabBypassingSpaceRouting(
                    withUrl: urlString, windowId: windowId, activateWindow: activateWindow)
            }
        }

        let sourceController = BrowserWindowControllersManager.shared
            .controller(for: Int(sourceWindowId))
        let currentSpaceId = sourceController?.spaceId
        // An incognito target — the rules' generic Incognito id, or a Space
        // that closed since the chooser was shown — resolves to a live
        // Incognito Space here, created on demand.
        let spaceId = spaceId.map {
            Self.isIncognitoSpaceId($0)
                ? resolveIncognitoRouteTarget($0, currentSpaceId: currentSpaceId)
                : $0
        }
        // Whether the source is a stranded new tab / NTP. The Chromium-side
        // `sourceIsNewTab` covers the regular web NTP path, and the Swift
        // focusing-tab fallback covers the native incognito NTP path.
        let sourceIsStranded = sourceIsNewTab
            || (!ordinaryNewTab && (sourceController?.browserState.focusingTab.map(Self.isStrandedNewTab) ?? false))

        if spaceId == Self.kioskRuleTargetId {
            let selector = NSSelectorFromString("openURLInKiosk:sourceWindowId:")
            let openedInKiosk = bridge.responds(to: selector)
                && bridge.openURL(inKiosk: urlString, sourceWindowId: sourceWindowId)
            if openedInKiosk {
                if sourceIsStranded {
                    refreshActiveNewTab(inWindow: sourceWindowId)
                }
            } else if sourceIsStranded {
                bridge.navigateActiveTabBypassingSpaceRouting(
                    withUrl: urlString, windowId: sourceWindowId)
            } else {
                open(sourceWindowId, true)
            }
            return
        }

        // Staying in the source window's current Space: the user kept the URL
        // here (`spaceId == nil`) or chose the Space it already lives in. When
        // the navigation started from a new tab / NTP, open the URL directly in
        // that NTP (in place, exempted from routing so an ask-rule doesn't
        // re-prompt) instead of spawning a separate tab; otherwise keep the
        // new-tab behavior.
        guard let spaceId, spaceId != currentSpaceId else {
            if sourceIsStranded {
                bridge.navigateActiveTabBypassingSpaceRouting(
                    withUrl: urlString, windowId: sourceWindowId)
            } else {
                open(sourceWindowId, true)
            }
            return
        }

        // The URL is going to a DIFFERENT Space. Keep the source new tab and
        // reset it to a clean NTP because the source navigation was cancelled
        // before it could complete. Do it before the slot swaps the source
        // window out of view so the reset lands while it's still mounted.
        if sourceIsStranded {
            refreshActiveNewTab(inWindow: sourceWindowId)
        }

        let sourceSlot = slots.first { $0.contains(windowId: Int(sourceWindowId)) }
        let slot = sourceSlot ?? keySlot ?? userSlots.first
        // Re-key the source window before a cold spawn. When the target Space
        // has no window yet, `activate` spawns one and, in native fullscreen,
        // tabs it into the source window's single macOS Space (`syncSlotTabGroup`
        // → `addTabbedWindow`). AppKit only keeps the spawned window in that
        // Space when the source window is the key window at spawn time. The
        // swipe/click and "ask first" paths satisfy this implicitly — they run
        // inside an AppKit user event on the focused window, and the chooser
        // dismissal even calls `makeKey()` on the source window — but the silent
        // auto-route reaches here straight from a Chromium IPC callback with no
        // such event, so the spawn strands the new window in its own macOS Space
        // (the stray window the user sees over the fullscreen). Asserting key
        // focus first mirrors the path that already works.
        if slot?.windowController(for: spaceId) == nil,
           let sourceWindow = BrowserWindowControllersManager.shared
               .controller(for: Int(sourceWindowId))?.window {
            sourceWindow.makeKey()
        }
        slot?.activate(spaceId: spaceId)
        if let controller = slot?.windowController(for: spaceId) {
            // The activate above is animating the slot to the target — the
            // slot fronts the target window when the animation settles, so
            // the open must not activate it early.
            open(Int64(controller.windowId), false)
            return
        }
        // Cold path: the Space's window spawns asynchronously. A
        // cross-/unloaded-profile target's `ensureProfileLoaded` completion can
        // land hundreds of ms later (the first cross-profile activation of a
        // session pays a disk profile load), so a single next-tick retry
        // deterministically misses it — the URL would then open in the source
        // window while a blank target window surfaces moments later. Retry on a
        // short escalating schedule, opening in the target as soon as its window
        // registers, and only fall back to the source window after the last
        // attempt, so the routed URL reaches the chosen Space when the spawn
        // merely lagged and is still never silently dropped. Mirrors
        // `scheduleRestoreVisibilityReconcile`'s coalesced-delay pattern.
        let retryDelays: [TimeInterval] = [0.05, 0.25, 0.6, 1.2]
        var didOpen = false
        for (index, delay) in retryDelays.enumerated() {
            let isLastAttempt = index == retryDelays.count - 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak slot] in
                guard !didOpen else { return }
                if let controller = slot?.windowController(for: spaceId) {
                    didOpen = true
                    // The slot surfaced (or is surfacing) the spawned window
                    // itself; activating here would cut any present animation
                    // short.
                    open(Int64(controller.windowId), false)
                } else if isLastAttempt {
                    didOpen = true
                    // Spawn failed — nothing choreographs the source window
                    // anymore, so activate it to honor "never silently
                    // dropped".
                    open(sourceWindowId, true)
                }
            }
        }
    }

    /// Opens external URLs directly in the Space selected by a URL Rule.
    /// This entry point deliberately bypasses Chromium's external-link Kiosk
    /// preference and exempts each created tab from being routed a second time.
    /// While windowless it restores the session first
    /// (`runAfterWindowlessRestore`); with the Kiosk preference off the
    /// restore has already settled before the link got here.
    @MainActor
    func openExternalURLs(
        _ urlStrings: [String],
        inURLRuleTargetSpaceId targetSpaceId: String
    ) {
        runAfterWindowlessRestore(
            entry: "external link for Space \(targetSpaceId)"
        ) { [weak self] in
            self?.openExternalURLsPastRestoreGate(
                urlStrings,
                inURLRuleTargetSpaceId: targetSpaceId
            )
        }
    }

    /// `openExternalURLs` without its gate, for a caller that has passed the
    /// gate already.
    @MainActor
    func openExternalURLsPastRestoreGate(
        _ urlStrings: [String],
        inURLRuleTargetSpaceId targetSpaceId: String
    ) {
        guard !urlStrings.isEmpty,
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return
        }
        let concreteTargetSpaceId = Self.isIncognitoSpaceId(targetSpaceId)
            ? resolveIncognitoRouteTarget(targetSpaceId, currentSpaceId: nil)
            : targetSpaceId
        guard spaces.contains(where: {
            $0.spaceId == concreteTargetSpaceId
        }) else {
            AppLogWarn(
                "[ExternalLinks] URL Rule target Space is unavailable: "
                    + concreteTargetSpaceId
            )
            return
        }

        // A link from another application has no source window, so it goes
        // where the target Space already is: a window showing it, the key
        // window first, then a slot holding its window behind another Space.
        // Taking the first slot that holds a window for the Space would switch
        // a window the user left on another Space while one shows the target.
        let slotsKeyFirst = (keySlot.map { [$0] } ?? [])
            + userSlots.filter { $0 !== keySlot }
        let showingSlot = slotsKeyFirst.first(where: {
            $0.visibleController?.spaceId == concreteTargetSpaceId
        })
        let existingSlot = showingSlot ?? slotsKeyFirst.first(where: {
            $0.windowController(for: concreteTargetSpaceId) != nil
        })
        let slot = existingSlot
            ?? keySlot
            ?? userSlots.first
            ?? createSlot(initialSpaceId: concreteTargetSpaceId)
        var didOpen = false
        let openIfReady = { [weak slot] () -> Bool in
            guard !didOpen,
                  let controller = slot?.windowController(
                    for: concreteTargetSpaceId
                  ) else {
                return false
            }
            didOpen = true
            for (offset, urlString) in urlStrings.enumerated() {
                controller.browserState
                    .claimNextCreatedTabForNewTabPosition(offset: offset)
                bridge.openTabBypassingSpaceRouting(
                    withUrl: urlString,
                    windowId: Int64(controller.windowId),
                    activateWindow: false
                )
            }
            return true
        }

        slot.activate(
            spaceId: concreteTargetSpaceId,
            animated: false,
            onSwapSettled: {
                _ = openIfReady()
            }
        )
        if openIfReady() {
            return
        }

        // A profile load or a concurrent activation can delay registration of
        // the target window. Follow the established URL-routing retry window
        // so the external URL remains owned by its matching Space and never
        // falls through to Chromium's Kiosk branch.
        let retryDelays: [TimeInterval] = [0.05, 0.25, 0.6, 1.2]
        for (index, delay) in retryDelays.enumerated() {
            let isLastAttempt = index == retryDelays.count - 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !openIfReady(), isLastAttempt, !didOpen else { return }
                AppLogWarn(
                    "[ExternalLinks] Failed to open URL Rule match in Space "
                        + concreteTargetSpaceId
                )
            }
        }
    }

    /// True when `tab` is a stranded new tab / NTP, the only source state for
    /// which Space routing reuses or refreshes the tab in place.
    static func isStrandedNewTab(_ tab: Tab) -> Bool {
        tab.isShowingNativeNTP || tab.isNTP || (tab.url?.isEmpty ?? true)
    }

    /// Resets `windowId`'s active new-tab page to a clean state after a Space
    /// URL rule routed a new-tab navigation to a DIFFERENT Space. Shared by
    /// `routeAskedURL`'s different-Space path and the `refreshNewTabInWindow`
    /// bridge callback.
    @MainActor
    func refreshActiveNewTab(inWindow windowId: Int64) {
        // Gate here too: the auto-route C++ callback can fire for a non-NTP
        // source, and only a stranded new tab should be reset.
        guard let controller = BrowserWindowControllersManager.shared
                .controller(for: Int(windowId)) as? SpaceSessionWindowController,
              let tab = controller.browserState.focusingTab,
              Self.isStrandedNewTab(tab) else { return }
        controller.mainSplitViewController.webContentContainerViewController
            .refreshActiveNewTab()
    }

    /// Picks one windowId per Space that is currently VISIBLE on screen. A
    /// Space can be active in multiple slots simultaneously; the keySlot wins
    /// the tiebreak.
    ///
    /// Only each slot's visible window is reported — never a non-visible sibling
    /// (a Space whose window the slot keeps off-screen, e.g. a session-restored
    /// window the slot hides behind the active Space).
    ///
    /// Feeds the "Open Link In Space" menu, and the one window the URL routing
    /// table lists (see `pushRoutingTableToChromium`). `visibleController`'s
    /// didSet re-pushes both so a Space switch keeps them fresh.
    private func currentSpaceWindowMap() -> [String: Int] {
        var result: [String: Int] = [:]
        var ordered: [SpaceWindowSlot] = []
        if let key = keySlot { ordered.append(key) }
        ordered.append(contentsOf: userSlots.filter { $0 !== keySlot })
        for slot in ordered {
            guard let controller = slot.visibleController,
                  result[controller.spaceId] == nil else { continue }
            result[controller.spaceId] = controller.windowId
        }
        // Alias the generic Incognito rule target to the first (strip-order)
        // Incognito Space's visible window, so the C++ router surfaces it
        // directly exactly as it would any other Space with an on-screen
        // window. With no live window the id stays unmapped and the router
        // hands the navigation to `routeAskedURL`, which resolves the target
        // — creating the Space when none exists.
        if let first = spaces.first(where: { Self.isIncognitoSpaceId($0.spaceId) }),
           let windowId = result[first.spaceId] {
            result[Self.incognitoRuleTargetId] = windowId
        }
        return result
    }

    /// Applied by `SpaceWindowSlot.registerWindow` so a freshly-spawned
    /// controller adopts its Space's theme before first paint.
    func applyPersistedTheme(to controller: SpaceSessionWindowController, spaceId: String) {
        // Only touch the context when the Space has something persisted —
        // leaving the default `mirrorsSharedTheme = true` (and an Incognito
        // window's fixed incognito theme) alone otherwise.
        guard hasThemeCustomization(forSpaceId: spaceId) else { return }
        applyResolvedTheme(forSpaceId: spaceId, to: controller)
    }

    /// Pre-view variant of `applyPersistedTheme`: seeds a freshly-created
    /// `BrowserState`'s theme context with the Space's persisted theme
    /// BEFORE any view is built from it. The registerWindow-time apply runs
    /// inside the same controller init but AFTER the view hierarchy is
    /// assembled (`MainSplitViewController(state:)` precedes
    /// `slot.registerWindow`), so views capture the context's default
    /// shared-theme initial value; the corrective `setTheme` then reaches
    /// them through `receive(on: .main)` sinks, which a session replay
    /// holding the main thread defers past first paint — the restored
    /// window visibly repaints from the default theme to the Space's one.
    /// Untouched when nothing is persisted (shared mirroring stays as
    /// configured). Incognito windows are skipped outright: a standalone
    /// incognito window is created with the persisted *normal* Space id, so
    /// the customization guard alone would let that Space's theme override
    /// the fixed incognito theme — and, being excluded from registerWindow,
    /// the window would never be corrected afterwards. (Incognito-Space
    /// windows are skipped too; their synthetic Space never carries
    /// customization, so nothing changes for them.) For normal windows
    /// the register-time apply still runs afterwards and is an idempotent
    /// re-assert. Kiosk windows keep their fixed neutral palette.
    func seedPersistedTheme(into browserState: BrowserState, spaceId: String) {
        guard !browserState.isIncognito, !browserState.isKioskWindow else { return }
        guard hasThemeCustomization(forSpaceId: spaceId) else { return }
        MainActor.assumeIsolated {
            let context = browserState.themeContext
            context.mirrorsSharedTheme = false
            context.spaceThemeResolver = { [weak self] in
                self?.resolvedTheme(forSpaceId: spaceId)
            }
            context.setTheme(resolvedTheme(forSpaceId: spaceId))
        }
    }

    /// The Theme instance `spaceId`'s windows display: its resolved registry
    /// theme with fixed V2 alpha, then the Space's saturation or Pure
    /// brightness when stored. The copy keeps the registry id so a pinned
    /// `BrowserThemeContext` can re-resolve it after registry-wide edits.
    func resolvedTheme(forSpaceId spaceId: String) -> Theme {
        MainActor.assumeIsolated {
            let manager = ThemeManager.shared
            let registeredBase = manager.registeredThemes[resolvedThemeId(forSpaceId: spaceId)]
                ?? manager.currentTheme
            let base = ThemeColorAdjustment.applyingStandardAlpha(to: registeredBase)
            if let palette = themePalette(forSpaceId: spaceId) {
                return palette.applying(to: base)
            }
            if base.id == Theme.pure.id {
                return applyingPureThemeBrightness(forSpaceId: spaceId, to: base)
            }
            return applyingSaturation(forSpaceId: spaceId, to: base)
        }
    }

    /// `base` copied with the Space's stored overlay and dark-window
    /// saturation applied under the fixed V2 alpha contract.
    fileprivate func applyingSaturation(forSpaceId spaceId: String, to base: Theme) -> Theme {
        let theme = coreSpaceThemes[spaceId]
        let overlayLight = theme?.overlayLightSaturation.map { CGFloat($0) }
        let overlayDark = theme?.overlayDarkSaturation.map { CGFloat($0) }
        let windowBackgroundDark = theme?.windowBackgroundDarkSaturation.map { CGFloat($0) }
        return ThemeColorAdjustment.applyingSaturation(
            light: overlayLight,
            dark: overlayDark,
            darkWindowBackground: windowBackgroundDark,
            to: base
        )
    }

    /// `base` copied with the Space's Pure-theme brightness applied to both
    /// overlay appearances and the dark window background.
    fileprivate func applyingPureThemeBrightness(forSpaceId spaceId: String, to base: Theme) -> Theme {
        guard let sliderValue = pureThemeSliderValue(forSpaceId: spaceId) else {
            return base
        }
        return ThemeColorAdjustment.applyingPureBrightness(
            sliderValue: sliderValue,
            to: base
        )
    }

    /// Applies `spaceId`'s resolved theme to `controller`'s theme context.
    /// Spaces with no persisted customization mirror the global theme —
    /// visually identical to what they resolve to. Touches
    /// `ThemeManager.shared`, which is `@MainActor`-isolated; every caller
    /// is on main already (UI menu actions, slot.registerWindow from
    /// `NSWindowController` init), so we assume main isolation rather than
    /// propagating the annotation through the whole call chain.
    fileprivate func applyResolvedTheme(forSpaceId spaceId: String, to controller: SpaceSessionWindowController) {
        MainActor.assumeIsolated {
            let context = controller.browserState.themeContext
            if hasThemeCustomization(forSpaceId: spaceId) {
                context.mirrorsSharedTheme = false
                // Registry-wide edits reach pinned windows by recomputing
                // from this Space's persisted color-component adjustments.
                context.spaceThemeResolver = { [weak self] in
                    self?.resolvedTheme(forSpaceId: spaceId)
                }
            } else {
                // Nothing persisted — restore mirroring so the change is
                // visible without waiting for the next global theme switch.
                context.mirrorsSharedTheme = true
                context.spaceThemeResolver = nil
            }
            context.setTheme(themeAsAppliedToWindows(forSpaceId: spaceId))
        }
    }

    /// The Theme a window bound to `spaceId` actually displays.
    ///
    /// Not the same as `resolvedTheme(forSpaceId:)`: a Space with nothing
    /// persisted gets the global theme, while a customized one gets the
    /// resolved copy carrying its own saturation or brightness. Extracted
    /// because a second caller needs the same answer without a window to ask —
    /// the reopen loading window, which paints its sidebar band before the
    /// window that will replace it exists (`sidebarTint(forSpaceId:)`). Nil
    /// spaceId means the slot has no active Space, which leaves the global
    /// theme as the only thing there is to say.
    ///
    /// No alpha normalisation here, and an earlier version of this function
    /// added one on the theory that a registry theme with a different overlay
    /// alpha would read differently through this path than through a window's.
    /// It cannot: `Theme.colorPair(for:)` forces the overlay role to
    /// `defaultOverlayAlpha` on every read, whoever is asking.
    fileprivate func themeAsAppliedToWindows(forSpaceId spaceId: String?) -> Theme {
        MainActor.assumeIsolated {
            guard let spaceId, hasThemeCustomization(forSpaceId: spaceId) else {
                return ThemeManager.shared.currentTheme
            }
            return resolvedTheme(forSpaceId: spaceId)
        }
    }

    /// The colour the sidebar of a window bound to `spaceId` fills itself with.
    ///
    /// `SidebarViewController`'s own role — `windowOverlayBackground`, the one
    /// it gives its root view — resolved against the very theme that window
    /// will be handed. Deliberately the role and not a colour picked to look
    /// close: a Space with a pinned theme or a moved saturation slider has its
    /// own sidebar colour, and only reading the role follows it.
    ///
    /// What it is NOT is the sidebar's pixels. The real one is an
    /// `NSVisualEffectView` with this colour layered over a `.fullScreenUI`
    /// material, so what the material picks up from behind the window is
    /// missing from a flat fill. The boundary between band and content is the
    /// thing that has to be exact, and that comes from the width, not from here.
    func sidebarTint(forSpaceId spaceId: String?) -> NSColor {
        MainActor.assumeIsolated {
            themeAsAppliedToWindows(forSpaceId: spaceId)
                .color(for: .windowOverlayBackground,
                       appearance: ThemeManager.shared.currentAppearance)
        }
    }

    /// Re-applies the Space's resolved theme to every live controller
    /// bound to it, across all slots.
    fileprivate func reapplyResolvedTheme(forSpaceId spaceId: String) {
        for slot in slots {
            if let controller = slot.windowController(for: spaceId) {
                applyResolvedTheme(forSpaceId: spaceId, to: controller)
            }
        }
    }

    // MARK: - Persistence helper used by slots

    /// Hands the captured tab URLs for `spaceId` to the spawn path — only
    /// when the spawned window's profile matches the pending intent, so a
    /// stale-profile spawn (persisted write still in flight) leaves the
    /// intent queued for the next spawn instead of replaying tabs into a
    /// window on the old profile.
    fileprivate func consumePendingProfileChangeReopenURLs(
        forSpaceId spaceId: String,
        profileId: String?
    ) -> [String]? {
        guard let pending = pendingProfileChangeReopens[spaceId],
              pending.profileId == profileId else { return nil }
        pendingProfileChangeReopens.removeValue(forKey: spaceId)
        return pending.urls
    }

    /// Slots call this after every `activate` so the persisted "last-active
    /// Space" tracks the most recent user choice across all slots. Used to
    /// initialize newly created slots (cold launch, additional windows
    /// without a pending spawn intent).
    fileprivate func persistActiveSpaceId(_ spaceId: String) {
        // Never remember an Incognito Space as last-active: cold launch and
        // new slots must always land on a persistent Space. Agent Spaces are
        // excluded for the same reason — they are deleted on completion (or
        // orphan-swept at launch), so a user watching one must not make it
        // the seed for the next window. Checked both by live task and by
        // model signature so a mid-deletion Space (task record already
        // dropped) is still caught.
        guard !Self.isIncognitoSpaceId(spaceId) else { return }
        guard !MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentSpace(spaceId) }),
              spaces.first(where: { $0.spaceId == spaceId })?.isAgentSpace != true else { return }
        boundAccount?.userDefaults.set(spaceId, forKey: .activeSpaceId)
    }

    // MARK: - Account / login binding

    @objc private func handleLoginCompleted() {
        refreshAccountBindingForBrowserAccess()
        let generation = storeBindingGeneration
        // Re-run the reconcile skipped before browser access. Async so it lands after
        // the window manager registers the dangling windows on this same
        // `.loginCompleted` post, so `activate` swaps instead of spawning.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.storeBindingGeneration == generation,
                  !self.isStoreBindingSuspended else { return }
            // Read fresh from the bound account; `self.spaces` may still hold the
            // pre-login default-account emission (bind refreshes it async).
            let spaces = self.boundAccount.map { self.storeSpaces(of: $0) } ?? self.spaces
            // A promotion can bind its target while default-Space creation is
            // fenced. Once login commits, retry the idempotent initialization;
            // its publisher emission will reconcile the populated store.
            guard !spaces.isEmpty else {
                self.ensureDefaultSpaceForCurrentAccountIfReady()
                return
            }
            self.handleSpacesUpdate(spaces)
        }
    }

    @objc private func handleAccountChanged(_ notification: Notification) {
        refreshAccountBindingForBrowserAccess()
    }

    @objc private func handleBrowserAccessStateDidChange() {
        refreshAccountBindingForBrowserAccess()
    }

    private func refreshAccountBindingForBrowserAccess() {
        guard let account = AccountController.shared.localDataAccount,
              account !== AccountController.defaultAccount
                || MainActor.assumeIsolated({ DataCoreGuestSignIn.guestMayOpen }) else {
            unbind()
            return
        }
        bind(to: account)
    }

    /// Displays were added, removed, or re-configured. A slot parks its windows
    /// wherever the user dragged the group, and nothing else re-checks that
    /// placement against the screens: AppKit's own repair runs through
    /// `constrainFrameRect:toScreen:`, which Phi's `BrowserNativeWidgetWindow`
    /// overrides so the client's deliberate off-screen placement survives being
    /// ordered in. That trade is only safe if the client notices when a layout
    /// change turns its placement into one the user cannot undo.
    ///
    /// Fires for far more than resolution changes (Dock and menu-bar geometry,
    /// display sleep/wake), which is fine — every slot whose placement is still
    /// usable is a no-op.
    @objc private func handleScreenParametersChanged() {
        for slot in slots {
            slot.revalidatePlacementForScreenChange()
        }
    }

    func bind(to account: Account) {
        guard boundAccount !== account || isStoreBindingSuspended else { return }
        // The data core decides whether it may take this account before the
        // legacy store creates its files, and the bind waits at most half a
        // second for the core's first data, so that its read model is loaded
        // when the bind returns (docs/phi-data-core.md, "The bounded wait").
        // On a timeout everything below runs as before.
        MainActor.assumeIsolated {
            _ = account.dataCore.openWithinDeadline()
        }
        guard MainActor.assumeIsolated({ !account.localStorage.isClosedForAccountDirectoryRemoval }) else { return }
        let rebindsSameAccount = boundAccount === account
        // Another user's mount ends here. Two objects of one user share one.
        if let previous = boundAccount, previous.userID != account.userID {
            previous.dataCore.close()
        }
        suspendStoreBinding()
        pendingDeletionSpaceIds.removeAll()
        boundAccount = account
        storeIdentifier = account.localStorage.identifier
        let generation = storeBindingGeneration
        // The pointer the next launch's cold-start pull follows to this
        // account's snapshot before anything binds (`coldStartPreferredProfiles`).
        Self.dailyBrowserDefaults?.set(account.userID, forKey: Self.lastBoundAccountUserIDKey)
        // Load before the first Chromium window arrives so
        // `claimRestoredWindow` can answer for session-restore callbacks
        // that race the SwiftData publishers below.
        loadRestoreSnapshot()

        // Seed `spaces` from a direct fetch SYNCHRONOUSLY, for the same
        // reason `loadRestoreSnapshot` runs here and not in the task below:
        // this bind runs on the main thread before Chromium is up, while the
        // task is queued on the MainActor and a cold-launch session replay
        // holds the main thread for seconds — measured ~1.4s from bind to
        // task entry, well past the restored windows' first paint, which
        // therefore rendered every `spaces` reader (Space pips, tints,
        // profile lookups) with defaults until the late delivery re-colored
        // them.
        //
        // DATA ONLY — deliberately NOT `handleSpacesUpdate`: bind can run
        // inside `SpaceManager.init` (the singleton's first touch), and the
        // full update path's side effects are unsafe that early — its login
        // gate (`checkLoginStatusOnChromiumLaunch`) reaches
        // `AccountController.account`'s didSet, whose shortcut reload asks
        // the bridge to rebuild the main menu before AppKit is ready
        // (startup crash in `NSMenu _setMenuName:`). Assigning the
        // @Published array is safe here — no subscribers exist yet, and the
        // didSet only snapshots ids and posts `spaceListDidChange`;
        // slot reconciliation, migrations, and the default-space theme
        // publish all run on the publisher's first emission, which replaces
        // this seed wholesale through `handleSpacesUpdate` as before. The
        // store fetch itself is the established synchronous main-context
        // pattern (`handleLoginCompleted` / `boundProfileId`); bind runs on
        // the main thread (account notifications post there), matching this
        // file's other `assumeIsolated` entries.
        let seededSpaces = MainActor.assumeIsolated {
            self.storeSpaces(of: account)
        }
        // A new mount decides its own fallback Space (Q6).
        coreFallbackDecisionKey = nil
        coreFallbackSpaceId = nil
        coreUnavailableSpaceIds = MainActor.assumeIsolated {
            DataCoreAvailability.unavailableSpaces(account.dataCore.readModel?.spaces)
        }
        coreDefaultSpaceRole = MainActor.assumeIsolated {
            self.coreSpaceFallback(of: account)?.decision.defaultSpace
                ?? DataCoreSpaceRows.defaultSpace(account.dataCore.readModel?.spaces)
        }
        coreSpaceThemes = MainActor.assumeIsolated {
            DataCoreSpaceRows.themes(account.dataCore.readModel?.spaces) ?? [:]
        }
        if !rebindsSameAccount {
            coreSpaceDeletions = DataCoreSpaceDeletions()
            coreSpaceCreations = DataCoreSpaceCreations()
        }
        // The synced settings follow the mounted store: loaded by the bounded
        // wait in the common case, so the windows built after the bind show
        // its values.
        MainActor.assumeIsolated {
            self.followCoreSettings(of: account)
        }
        lastStoreSpaces = Space.reconcile(seededSpaces, with: spaces)
        // The Spaces of an unavailable Profile are not shown (R4), from the
        // seed on, as `handleSpacesUpdate` leaves them out.
        spaces = lastStoreSpaces.filter { !coreUnavailableSpaceIds.contains($0.spaceId) }
        // A failed read must not replace this account's routing table with []. Rebinding the same
        // account after a suspension keeps its previous rules, which Chromium still holds. Another
        // account's rules must not route here, so they are cleared (after an unbind they already are).
        // The flag is still raised so held external opens are released; the rules publisher below reads
        // again on subscription and after every save, and its first readable snapshot replaces the cache.
        if let rules = MainActor.assumeIsolated({ self.storeURLRules(of: account) }) {
            cachedURLRules = rules
        } else {
            AppLogError("[SpaceManager] URL rule read failed at bind; waiting for the rules publisher")
            if !rebindsSameAccount { cachedURLRules = [] }
        }
        hasLoadedURLRules = true
        isStoreBindingSuspended = false

        Task { @MainActor [weak self] in
            guard let self, self.boundAccount === account,
                  self.storeBindingGeneration == generation,
                  !self.isStoreBindingSuspended else { return }
            // The Spaces are the core's (docs/phi-data-core.md, "The Spaces
            // family"): every strip of the mount's read model, from the one it
            // holds now (loaded by the bounded wait in the common case) or its
            // first snapshot after a missed deadline. Agent Spaces are
            // ephemeral — they should exist only while their (in-memory) task
            // runs; any that outlived their task, e.g. across this relaunch,
            // are swept at the first delivery so a stale "Agent" pip never
            // lingers in the switcher.
            var sweptOrphanedAgentSpaces = false
            self.spacesCancellable = DataCoreSpaceRows
                .updates(models: account.dataCore.readModels.eraseToAnyPublisher(),
                         store: account.localStorage.identifier)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] update in
                    guard let self, self.boundAccount === account,
                          self.storeBindingGeneration == generation,
                          !self.isStoreBindingSuspended else { return }
                    // R4: the Spaces of an unavailable Profile are not shown,
                    // and while the default Space's Profile is unavailable the
                    // first available Space is the default (Q6).
                    self.coreUnavailableSpaceIds = update.unavailable
                    let fallback = MainActor.assumeIsolated { self.coreSpaceFallback(of: account) }
                    self.coreDefaultSpaceRole = fallback?.decision.defaultSpace ?? update.defaultSpace
                    let themes = DataCoreSpaceRows.keepingRuntimeThemes(update.themes, from: self.coreSpaceThemes,
                                                                        isRuntime: Self.isIncognitoSpaceId)
                    let changedThemes = DataCoreSpaceRows.themeChanges(self.coreSpaceThemes, themes)
                    self.coreSpaceThemes = themes
                    self.handleSpacesUpdate(update.spaces)
                    for spaceId in changedThemes { self.themeDidChange(spaceId) }
                    MainActor.assumeIsolated { self.createCoreFallbackSpaceIfNeeded(fallback) }
                    if !sweptOrphanedAgentSpaces {
                        sweptOrphanedAgentSpaces = true
                        self.deleteOrphanedAgentSpaces(from: update.spaces)
                        // An agent tree can be prewarmed once the mount plans IDs.
                        self.scheduleSpacePrewarm()
                    }
                }
            // The URL rules are the core's (docs/phi-data-core.md, "The URL
            // rules"): every rules snapshot of the mount's read model.
            self.rulesCancellable = DataCoreRuleRows
                .updates(models: account.dataCore.readModels.eraseToAnyPublisher(),
                         targets: Self.coreRuleTargets)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] rules in
                    guard let self, self.boundAccount === account,
                          self.storeBindingGeneration == generation,
                          !self.isStoreBindingSuspended else { return }
                    self.handleURLRulesUpdate(rules)
                }
            // The synced settings (docs/phi-data-core.md, "The synced
            // settings"): every settings snapshot of the mount's read model.
            self.settingsCancellable = DataCoreSettingRows
                .updates(models: account.dataCore.readModels.eraseToAnyPublisher())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] model, registers in
                    guard let self, self.boundAccount === account,
                          self.storeBindingGeneration == generation,
                          !self.isStoreBindingSuspended else { return }
                    MainActor.assumeIsolated {
                        let mirror = self.coreSettingsMirror()
                        mirror.follow(model)
                        mirror.deliver(registers, from: model)
                    }
                }
            // R4: the pickers leave out the Profiles that the store holds as
            // unavailable; a change of the Profiles can also leave no Profile
            // for which a fallback Space was due (Q6).
            self.profileAvailabilityCancellable = DataCoreAvailability
                .profileUpdates(models: account.dataCore.readModels.eraseToAnyPublisher())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] unavailable in
                    guard let self, self.boundAccount === account,
                          self.storeBindingGeneration == generation,
                          !self.isStoreBindingSuspended else { return }
                    ProfileManager.shared.showCoreAvailability(unavailable: unavailable)
                    MainActor.assumeIsolated {
                        self.createCoreFallbackSpaceIfNeeded(self.coreSpaceFallback(of: account))
                    }
                }
            self.ensureDefaultSpaceForCurrentAccountIfReady()
            self.scheduleSpacePrewarm()
        }
    }

    /// Re-derives `spaces` from the last store emission after the set of
    /// Incognito Spaces changes (create, close, icon, reorder). Reuses
    /// `handleSpacesUpdate` wholesale so the slot reconciliation (switch
    /// slots off a closed Incognito Space) runs exactly as it would for a
    /// store-driven change.
    func refreshIncognitoSpacePresence() {
        handleSpacesUpdate(lastStoreSpaces)
    }

    /// Creates a new Incognito Space and puts it in the strip. All Incognito
    /// Spaces share the single Chromium OTR profile; the parent profile is
    /// warmed here so the first activation doesn't pay the load. The Space
    /// lives until `closeIncognitoSpace` tears it down or its last window
    /// closes (`reapIncognitoSpaceIfWindowless`); nothing about it persists.
    /// Bringing it to the front is the caller's job, as with `createSpace`.
    @MainActor
    @discardableResult
    func createIncognitoSpace(timing: SpaceSwitchTiming? = nil) -> String {
        timing?.mark("incognito.create.begin")
        // The lowest display number not in use, so a fresh Space never
        // shadows a live sibling and numbering restarts once all are closed.
        let usedOrdinals = Set(incognitoSpaces.map(\.ordinal))
        let ordinal = (1...).first { !usedOrdinals.contains($0) } ?? incognitoSpaces.count + 1
        let prepared = prewarmedIncognitoContent
        prewarmedIncognitoContent = nil
        let spaceId = prepared?.state.spaceId
            ?? "\(Self.incognitoSpaceIdPrefix).\(UUID().uuidString)"
        if let prepared { claimedSpaceContent[spaceId] = (prepared, prepared.state.profileId) }
        timing?.preparation = prepared == nil ? "spare_miss" : "spare_hit"
        timing?.mark("incognito.spare_claim.end")
        let descriptor = IncognitoSpaceDescriptor(
            spaceId: spaceId,
            ordinal: ordinal,
            iconName: Self.incognitoSpaceDefaultIcon,
            sortIndex: nil
        )
        incognitoSpaces.append(descriptor)
        timing?.mark("incognito.descriptor.end")
        timing?.mark("incognito.profile_preload.begin")
        ChromiumLauncher.sharedInstance().bridge?.ensureIncognitoSpaceProfileLoaded { success in
            timing?.mark(success ? "incognito.profile_preload.ready" : "incognito.profile_preload.failed")
            if timing?.presentationFinished == true { timing?.flush() }
            if !success {
                AppLogWarn("[SpaceManager] Incognito Space profile warm-up failed; first activation will retry")
            }
        }
        timing?.mark("incognito.profile_preload.return")
        refreshIncognitoSpacePresence()
        timing?.mark("incognito.space_list.publish.end")
        pushSpaceStateToChromium()
        timing?.mark("incognito.space_list.bridge.end")
        scheduleSpacePrewarm()
        timing?.mark("incognito.replacement.schedule.end")
        return descriptor.spaceId
    }

    /// Resolves an incognito route target to a live Incognito Space, creating
    /// one when none exists. An exact live id routes to itself (the "Open
    /// Link In Space" submenu names specific Incognito Spaces); the generic
    /// rule target (`incognitoRuleTargetId`, or a Space that closed since the
    /// chooser was shown) prefers the Space the navigation started in when
    /// that is already incognito — every Incognito Space shares one session,
    /// so hopping between them buys nothing — then the first live one in
    /// strip order.
    @MainActor
    private func resolveIncognitoRouteTarget(_ spaceId: String, currentSpaceId: String?) -> String {
        if spaces.contains(where: { $0.spaceId == spaceId }) {
            return spaceId
        }
        if let currentSpaceId, Self.isIncognitoSpaceId(currentSpaceId),
           spaces.contains(where: { $0.spaceId == currentSpaceId }) {
            return currentSpaceId
        }
        if let first = spaces.first(where: { Self.isIncognitoSpaceId($0.spaceId) }) {
            return first.spaceId
        }
        return createIncognitoSpace()
    }

    /// Asks the user to confirm closing the Incognito Space `spaceId` — the
    /// close also ends the Space itself — then tears it down. The prompt is
    /// skipped once "Do not ask again" has been checked. Returns true when
    /// the Space was closed. Called by the "Close Incognito Space" menu item
    /// and by both last-tab close paths (⌘W and the tab-row ✕).
    @MainActor
    @discardableResult
    func requestCloseIncognitoSpace(spaceId: String) -> Bool {
        guard incognitoSpaces.contains(where: { $0.spaceId == spaceId }) else { return false }
        if !PhiPreferences.GeneralSettings.suppressCloseIncognitoSpaceWarning.loadValue() {
            let configuration = PhiAlertAppKitConfiguration(
                title: NSLocalizedString("spaces.closeIncognitoConfirmation.confirmTitle", value: "Close this Incognito Space?",
                    comment: "Title of the confirmation shown when a close would tear down an Incognito Space"),
                message: NSLocalizedString("spaces.closeIncognitoConfirmation.message", value: "Closing it also closes all of its tabs.",
                    comment: "Body of the confirmation shown when a close would tear down an Incognito Space"),
                style: .critical,
                secondaryAction: PhiAlertAppKitAction(
                    NSLocalizedString("spaces.closeIncognitoConfirmation.cancelButton", value: "Cancel", comment: "Cancel button"),
                    response: .alertSecondButtonReturn
                ),
                primaryAction: PhiAlertAppKitAction(
                    NSLocalizedString("spaces.closeIncognitoConfirmation.closeButton", value: "Close", comment: "Confirm closing an Incognito Space"),
                    role: .primary,
                    response: .alertFirstButtonReturn
                )
            )
            let result = NSApp.runPhiAlert(
                configuration,
                suppressionTitle: NSLocalizedString("spaces.closeIncognitoConfirmation.doNotAskAgainCheckbox", value: "Do not ask again",
                    comment: "Suppression checkbox of the close-Incognito-Space confirmation")
            )
            guard result.response == .alertFirstButtonReturn else { return false }
            if result.suppressed {
                Self.dailyBrowserDefaults?.set(
                    true,
                    forKey: PhiPreferences.GeneralSettings.suppressCloseIncognitoSpaceWarning.rawValue
                )
            }
        }
        closeIncognitoSpace(spaceId: spaceId)
        return true
    }

    /// Tears down the Incognito Space `spaceId`: closes its windows in every
    /// slot after their retreat animations settle. The pip disappears at
    /// the start; the runtime descriptor survives until teardown. Closing the last Incognito Space window overall is
    /// what makes Chromium destroy the shared OTR profile and clear the
    /// private session — with another Incognito Space still open, the session
    /// data lives on in it.
    @MainActor
    func closeIncognitoSpace(spaceId: String) {
        guard incognitoSpaces.contains(where: { $0.spaceId == spaceId }),
              !pendingDeletionSpaceIds.contains(spaceId) else { return }
        let deletionStoreIdentifier = storeIdentifier
        pendingDeletionSpaceIds.insert(spaceId)
        closeSpaceWindows(spaceId: spaceId) { [weak self] succeeded in
            guard let self, self.storeIdentifier == deletionStoreIdentifier else { return }
            if succeeded { self.removeIncognitoSpaceDescriptor(spaceId) }
            self.pendingDeletionSpaceIds.remove(spaceId)
        }
    }

    /// Retires the Incognito Space `spaceId` once no slot holds a window for
    /// it anymore. Called (a runloop turn deferred) from
    /// `SpaceWindowSlot.unregisterWindow` so close paths that bypass
    /// `closeIncognitoSpace` — a window-driven slot cascade, a scripted
    /// window.close, the tab-driven hand-off — still take the Space with
    /// them instead of stranding an empty pip in the strip.
    fileprivate func reapIncognitoSpaceIfWindowless(_ spaceId: String) {
        guard !pendingDeletionSpaceIds.contains(spaceId),
              incognitoSpaces.contains(where: { $0.spaceId == spaceId }),
              !slots.contains(where: { $0.windowController(for: spaceId) != nil }) else { return }
        removeIncognitoSpaceDescriptor(spaceId)
    }

    /// A companion may abandon its own just-created Space before opening
    /// a tab. Never initiate a window close, or interrupt a local activation.
    @MainActor
    func discardUnopenedSidebarSpace(_ spaceId: String, storeID: UUID) {
        guard acceptsStoreAction(from: storeID), Self.isIncognitoSpaceId(spaceId),
              currentSpawn?.spaceId != spaceId,
              !slots.contains(where: { $0.activeSpaceId == spaceId || $0.hostsWindow(for: spaceId) })
        else { return }
        reapIncognitoSpaceIfWindowless(spaceId)
    }

    /// Drops the runtime record of an Incognito Space and republishes the
    /// strip. Its per-Space theme records are cleared too — the id is
    /// runtime-only, so a leftover entry could never be read again.
    private func removeIncognitoSpaceDescriptor(_ spaceId: String) {
        guard incognitoSpaces.contains(where: { $0.spaceId == spaceId }) else { return }
        incognitoSpaces.removeAll { $0.spaceId == spaceId }
        MainActor.assumeIsolated { SpaceUndoCenter.shared.removeEntries(spaceId: spaceId) }
        claimedSpaceContent.removeValue(forKey: spaceId)
        clearThemeRecords(forSpaceId: spaceId)
        refreshIncognitoSpacePresence()
        pushSpaceStateToChromium()
    }

    private func unbind() {
        discardSpacePrewarm()
        suspendStoreBinding()
        storeIdentifier = nil
        pendingDeletionSpaceIds.removeAll()
        let hadBoundAccount = boundAccount != nil
        boundAccount?.dataCore.close()
        boundAccount = nil
        if hadBoundAccount {
            observedNormalWindowProfileId = nil
            // Signed out: the next launch has no account's snapshot to answer
            // the cold-start pull from. The launch call with nothing bound yet
            // must not take this, or it would drop the pointer the pull is
            // about to follow.
            Self.dailyBrowserDefaults?.removeObject(forKey: Self.lastBoundAccountUserIDKey)
        }
        spacesCancellable?.cancel()
        spacesCancellable = nil
        rulesCancellable?.cancel()
        rulesCancellable = nil
        settingsCancellable?.cancel()
        settingsCancellable = nil
        // No store is mounted: nothing is sent, and the cache keeps the
        // values that it shows until the next mount's first delivery.
        MainActor.assumeIsolated {
            self.coreSettings?.follow(nil)
        }
        // No store says anything of availability: the native list is shown.
        profileAvailabilityCancellable?.cancel()
        profileAvailabilityCancellable = nil
        coreUnavailableSpaceIds = []
        ProfileManager.shared.showCoreAvailability(unavailable: [])
        cachedURLRules = []
        hasLoadedURLRules = false
        // `lastStoreSpaces` aliases the unbound store's live models; a
        // `refreshIncognitoSpacePresence()` after that store's container is
        // gone would otherwise replay destroyed models into
        // `handleSpacesUpdate` (same trap as the `spaces` didSet documents).
        lastStoreSpaces = []
        urlRulesRevision &+= 1
        spaces = []
        // Tear down each slot's NotificationCenter registrations before
        // dropping the registry — controllers may keep the slots alive past
        // this point, and their observers would otherwise keep firing
        // against slots the manager no longer tracks.
        for slot in slots {
            slot.invalidate()
        }
        // The one drain that does not go through `removeSlot`, and so the one
        // hole in the mint/removal pairing: without this line every mint since
        // the bind reads as still standing, which is the shape a leftover slot
        // has.
        AppLogInfo("[SpaceManager] registry drained on unbind: \(slots.count) slot(s)")
        slots.removeAll()
        keySlot = nil
        // The same family `loadRestoreSnapshot` resets, park set included: all
        // of it describes the previous session of the account being unbound.
        // The park set was the one field left behind, which kept an activation
        // of a signed-out account's Space routed at a window in a session file
        // this side can no longer reach. Nothing writes the snapshot while
        // unbound (there is no account to write to) and a rebind reloads it, so
        // this is hygiene rather than a record that could be lost — but leaving
        // one member of a family behind is how the next reader learns the wrong
        // rule.
        restoreEntries.removeAll()
        restoreIndexByWindowId.removeAll()
        restoredSlotsByIndex.removeAll()
        parkedGhostSpaceIdsByWindowId.removeAll()
        liveWindowMapsByRestoreIndex.removeAll()
        liveActiveSpaceIdsByRestoreIndex.removeAll()
        landingRestoreIndex = nil
        restoreReattachDeadline = nil
        coldStartReplayedWindowIdsByProfileId.removeAll()
        coldStartReceiptWindowIds.removeAll()
        coldStartRepairedEntryIndices.removeAll()
        pendingColdStartRepairEntryIndices.removeAll()
        pendingProfileChangeReopens.removeAll()
        // Incognito Spaces are session-scoped; sign-out ends them with
        // everything else.
        incognitoSpaces.removeAll()
        // spaces is now empty, so this also clears the "Open link as" submenu.
        pushSpaceStateToChromium()
    }

    private func handleURLRulesUpdate(_ rules: [SpaceRoutingRule]) {
        cachedURLRules = rules
        hasLoadedURLRules = true
        // §5.8 item 3: replacing the cache requires field refresh in any open editor sheet.
        urlRulesRevision &+= 1
        pushRoutingTableToChromium()
    }

    /// Refetch LocalStore rules (getAllURLRules filters soft-deleted rows, R-M3-4a-51), replace
    /// cachedURLRules, then pushRoutingTableToChromium. Non-private because every §6.6 write path calls it;
    /// sync landing goes through the coordinator on the main actor.
    ///
    /// Do not call private handleURLRulesUpdate with model objects forbidden to sync by §5.6, merely push
    /// stale cached rules, or rely on publisher deduplication over mutable SwiftData instances (R-M3-4a-34 /
    /// RR-R3).
    ///
    /// Do not cache the resolver (R-M3-4a-46): pushRoutingTableToChromium resolves tie-break keys anew per
    /// payload. Main-actor isolation is required because getAllURLRules reads mainContext, as for
    /// applyRemoteRebind.
    ///
    /// A failed store read keeps the previous cache and skips the push: replacing it with [] would clear every
    /// rule in Chromium's routing table until the next successful reload.
    @MainActor
    func reloadURLRulesFromStore() {
        guard let account = boundAccount else { return }
        guard let rules = MainActor.assumeIsolated({ storeURLRules(of: account) }) else {
            AppLogError("[SpaceManager] URL rule reload failed; keeping the previous routing table")
            return
        }
        cachedURLRules = rules
        hasLoadedURLRules = true
        urlRuleReloadCountForTesting += 1
        // §5.8 item 3: applyRuleEdits and every §6.6 write end here, ensuring every cache replacement emits a
        // revision.
        urlRulesRevision &+= 1
        pushRoutingTableToChromium()
    }

    private func handleSpacesUpdate(_ storeSpaces: [Space]) {
        guard !isStoreBindingSuspended else { return }
        // Strip any synthetic entry from the input first: callers like
        // `handleLoginCompleted` can fall back to re-feeding `self.spaces`,
        // which already carries the appended Incognito Spaces — without this
        // the append below would duplicate them. Also keeps a stray persisted
        // row under an incognito id (never written by this code) from
        // shadowing a synthetic Space.
        var updated = storeSpaces.filter { !Self.isIncognitoSpaceId($0.spaceId) }
        // Agent Spaces always trail user Spaces, whatever their stored
        // sortOrder: agent Spaces are appended at the global max on creation,
        // but a user Space created while one lives would otherwise land after
        // it. Grouping here — the single point every surface's order flows
        // through — keeps the strip, the switcher menus, and the ⌃-number
        // bindings agreeing, and lets the strip draw one divider between the
        // groups. Stable partition: each group keeps its stored order, and a
        // reorder commit (which persists the displayed order) renumbers the
        // store toward this arrangement rather than fighting it.
        updated = updated.filter { !$0.isAnyAgentSpace } + updated.filter(\.isAnyAgentSpace)
        migrateLegacyFollowGlobalPinsIfNeeded(storeSpaces: updated)
        lastStoreSpaces = Space.reconcile(updated, with: lastStoreSpaces)
        // AFTER `lastStoreSpaces` and the legacy migration: one filter here
        // takes the Spaces of a Profile that the core holds as unavailable
        // (docs/phi-data-core.md, "Profiles", R4) out of the strip, the
        // switcher, `userSpaces`, the settings list, the URL-rule targets and
        // the ^1..^9 shortcuts at once. A slot that shows one is reconciled
        // below as for a deleted Space.
        if !coreUnavailableSpaceIds.isEmpty {
            updated.removeAll { coreUnavailableSpaceIds.contains($0.spaceId) }
        }
        // Every live Incognito Space joins the list at its runtime position —
        // after all user Spaces (in ordinal order) until it's dragged,
        // clamped in case Spaces were deleted since. Because they flow
        // through `spaces` (and thus `validIds`), a slot sitting on one
        // survives unrelated store writes; on close its id drops out of
        // `validIds` and the reconciliation below switches those slots back
        // to a real Space.
        for descriptor in incognitoSpaces.sorted(by: {
            ($0.sortIndex ?? Int.max, $0.ordinal) < ($1.sortIndex ?? Int.max, $1.ordinal)
        }) {
            // A new Incognito Space (no recorded position) joins after the
            // user Spaces but before the agent group, so it never lands past
            // the strip's agent divider. Recomputed per insert — an earlier
            // default-positioned Incognito Space shifts the boundary.
            let defaultIndex = updated.firstIndex(where: \.isAnyAgentSpace) ?? updated.count
            let index = min(max(descriptor.sortIndex ?? defaultIndex, 0), updated.count)
            updated.insert(makeIncognitoSpace(descriptor: descriptor, sortOrder: index), at: index)
        }
        updated = Space.reconcile(updated, with: spaces)
        // Capture prior IDs before replacing spaces; refresh routing only if the set changes.
        let previousSpaceIds = Set(spaces.map(\.spaceId))
        spaces = updated
        let defaultSpaceId = currentDefaultSpaceId
        if updated.contains(where: { $0.spaceId == defaultSpaceId }) {
            publishResolvedDefaultSpaceThemeIfNeeded(spaceId: defaultSpaceId)
        }
        let validIds = Set(updated.map(\.spaceId))

        // Reconcile each slot: if its active Space has been deleted out
        // from under it, fall back to the persisted default (still valid)
        // or the first known Space. Slots that are still on a valid Space
        // are left alone. Agent and Incognito Spaces are skipped as
        // fallbacks (`isAutomaticSwitchTarget`): deleting a watched agent
        // Space must land the user on a regular Space, not the next agent
        // Space or Incognito. The unfiltered first Space stays as the last
        // resort so a degenerate list still resolves somewhere.
        let fallback: String? = {
            if let restored = persistedActiveSpaceId,
               let restoredModel = updated.first(where: { $0.spaceId == restored }),
               isAutomaticSwitchTarget(restoredModel) {
                return restored
            }
            return (updated.first(where: isAutomaticSwitchTarget) ?? updated.first)?.spaceId
        }()

        // Gate on browser access: before Guest entry or login, windows are
        // dangling and not yet in any slot's `windowsBySpaceId`, so `activate`'s
        // spawn guard cannot see them and would spawn a duplicate empty window.
        // Access-state changes re-run this once windows are registered.
        if ApplicationState.shared.canUseBrowser,
           !ApplicationState.shared.isGuestAccountPromotionInProgress {
            for slot in slots {
                // A slot mid-cascade is on its way out: activating a fallback
                // would respawn a window into it and fight the teardown. Hit
                // when an Incognito Space is reaped while its slot's
                // window-driven cascade is still draining.
                if slot.isTearingDown {
                    continue
                }
                if let current = slot.activeSpaceId, validIds.contains(current) {
                    continue
                }
                // A slot whose session restore is still in flight may sit on
                // a Space the store simply hasn't delivered yet: on cold
                // launch the SwiftData publisher's first emission races the
                // restored windows, and a partial list would misread the
                // snapshot's active Space as deleted — kicking the slot to a
                // fallback and overwriting the persisted active Space
                // mid-restore. Skip it; a genuinely deleted Space is
                // re-reconciled by the next store emission once the restore
                // settles.
                if isSessionRestoreInFlight {
                    continue
                }
                if let fallback {
                    slot.activate(spaceId: fallback)
                } else {
                    slot.clearActiveSpace()
                }
            }
        }

        // Maintain the persisted default so newly created slots and
        // cold-launch reads land somewhere valid.
        if let fallback,
           let persisted = persistedActiveSpaceId,
           !validIds.contains(persisted) {
            boundAccount?.userDefaults.set(fallback, forKey: .activeSpaceId)
        } else if persistedActiveSpaceId == nil, let first = updated.first {
            boundAccount?.userDefaults.set(first.spaceId, forKey: .activeSpaceId)
        }

        // Profile-change respawns: once a changed Space reports its new
        // profileId, replace its window in place in the slot it stayed
        // visible in — the spawn path reads the new binding and replays the
        // captured tabs. The slot reference is cleared before respawning so
        // a later publisher emission can't fire it twice; the URLs are
        // consumed by the spawn path, so they survive a dead slot and
        // replay on the next manual activation instead.
        for (spaceId, pending) in pendingProfileChangeReopens {
            let updatedProfileId = updated.first(where: { $0.spaceId == spaceId })?.profileId
            guard updatedProfileId == pending.profileId else {
                AppLogInfo("[SpaceManager] changeProfile: respawn for \(spaceId) waiting — store reports \(updatedProfileId ?? "nil"), expecting \(pending.profileId)")
                continue
            }
            guard let slot = pending.respawnSlot else {
                if pending.urls.isEmpty {
                    pendingProfileChangeReopens.removeValue(forKey: spaceId)
                }
                continue
            }
            AppLogInfo("[SpaceManager] changeProfile: respawning \(spaceId) on \(pending.profileId)")
            pendingProfileChangeReopens[spaceId]?.respawnSlot = nil
            slot.respawnWindow(forSpaceId: spaceId)
        }

        // R-M3-4a-50 row 6: appearing, disappearing or hidden Spaces affect routing through spaces/hidden
        // filtering (R-M3-4a-31). Refresh only when the set changes; name/icon/order changes are explicitly
        // excluded by §6.6.
        if validIds != previousSpaceIds {
            MainActor.assumeIsolated { reloadURLRulesFromStore() }
        }

        // Routing already refreshed above if the Space set changed. Here only refresh the submenu for
        // name/icon/order changes.
        pushOpenLinkSpaceMenuToChromium()

        // A cold-start repair adjudication deferred on an unresolved
        // Space→profile binding re-runs on this delivery — the store
        // arriving is the very signal it waited for.
        settlePendingColdStartRepairsIfNeeded()
    }
}

// MARK: - SpaceWindowSlot

/// Per-window-group container: one slot per user-perceived browser window.
///
/// Each slot owns a private set of `SpaceSessionWindowController`s — one per
/// Space ever surfaced from this slot (lazy: the controller is only spawned
/// the first time the slot activates that Space). Exactly one of the slot's
/// controllers is on-screen at a time, the rest are kept around but hidden;
/// switching Spaces inside this slot swaps which controller is visible —
/// from the user's POV, "this window's contents change".
///
/// The slot does NOT coordinate with other slots: another slot can show the
/// same Space with its own dedicated controller, and both are visible at
/// once.
final class SpaceWindowSlot: ObservableObject {

    @MainActor private(set) lazy var undoHistory = WindowUndoHistory()

    @MainActor private var storedMediaController: SidebarMediaController?

    @MainActor var sidebarMediaController: SidebarMediaController {
        if let storedMediaController { return storedMediaController }
        let controller = SidebarMediaController()
        storedMediaController = controller
        controller.activateSession = { [weak self] sessionID, completion in
            guard let self,
                  let target = self.windowsBySpaceId.values.first(where: {
                      ObjectIdentifier($0.browserState) == sessionID
                  }) else { completion(false); return }
            if self.visibleController === target { completion(true); return }
            self.activate(spaceId: target.spaceId, userInitiated: true,
                onActivationFailed: { completion(false) },
                onSwapSettled: { [weak self, weak target] in
                    guard let self, let target,
                          self.windowsBySpaceId[target.spaceId] === target,
                          self.visibleController === target else { completion(false); return }
                    completion(true)
                })
        }
        reconcileMediaSessions()
        return controller
    }

    @MainActor private func reconcileMediaSessions() {
        guard let storedMediaController else { return }
        let states = windowsBySpaceId.keys.sorted().compactMap { windowsBySpaceId[$0]?.browserState }
        storedMediaController.setSessions(states, presented: visibleController?.browserState)
        // Swipe previews can finish layout before the presented session changes.
        guard let split = visibleController?.mainSplitViewController else { return }
        if let sidebar = split.sidebarViewController, sidebar.isViewLoaded {
            sidebar.updateMediaActivation()
        }
        if let floating = split.webContentContainerViewController.floatingSidebarViewController,
           floating.isViewLoaded {
            floating.updateMediaActivation()
        }
    }

    @Published private(set) var activeSpaceId: String?

    /// The Space pip being drag-reordered in this window's strip, shared by
    /// every Space's strip: a pip press switches Spaces at once, so a drag
    /// that goes on from that press is sourced by the strip of the Space
    /// just left and dropped on the strip of the Space now shown.
    @Published var stripReorderDraggingId: String?

    /// The bottom Space switcher's scroll position, shared by the docked and
    /// floating sidebars of this window.
    var bottomSwitcherScrollOffset: CGFloat = 0

    /// The reorder surface of the strip on screen — the presented session's
    /// — for a drag that began as a press in another Space's strip.
    func presentedSpacesStripReorderView() -> SpacesStripReorderView? {
        activeStripRowView()?.reorderView
    }

    /// The last REGULAR Space (not agent, not Incognito) this slot surfaced.
    /// This is where a deletion retreat returns the user when the Space they
    /// are standing on goes away: a completed agent task must land them back
    /// on the Space they came from, not the global default. Updated wherever
    /// the slot surfaces a Space (`activate`, external-switch adoption);
    /// ephemeral Spaces are skipped so watching one never redirects the
    /// retreat.
    private(set) var lastRegularSpaceId: String?

    /// Bumped to ask this window's Spaces strip to open the icon/emoji picker for
    /// the active Space, anchored below its icon. Driven by the tab-area menu's
    /// "Change Icon…" item, which has no view of its own to anchor a popover.
    @Published var iconPickerRequestToken: Int = 0

    func requestIconPicker() {
        iconPickerRequestToken &+= 1
    }

    /// True while this window's inline "Create a Space" overlay is open in the
    /// sidebar. The Spaces strip stays visible above the form for reference and
    /// observes this to disable pip clicks — switching Spaces would swap the
    /// form's window away — while keeping the hover info card live (see
    /// `SpacesStripRowView`).
    @Published var isCreatingSpace: Bool = false

    /// Storage value (`IconPickerSelection.storageValue`) of the icon the
    /// create-Space form currently has selected, mirrored here while
    /// `isCreatingSpace` so the strip's dashed placeholder pip can show it.
    /// Nil outside a create session.
    @Published var creatingSpaceIconValue: String?

    /// The Space the user just deliberately switched to by clicking or picking
    /// it. The interaction dismisses its hover card, and the card must stay
    /// down while the pointer rests on that pip — including in the TARGET
    /// Space window's strip, a different view instance whose fresh hover would
    /// otherwise re-present the card right after the swap (a
    /// disappear-then-reappear blink). Lives on the slot because it must
    /// survive that window hand-off. Armed via `suppressHoverCard(spaceId:)`
    /// (so the timestamp is recorded) by every deliberate-switch affordance: a
    /// sidebar pip click, the horizontal chip's click (just before its
    /// switcher menu pops), and any switcher-menu pick — the chip's menu, the
    /// menu-bar Spaces menu, and the sidebar's "…" overflow menu, which all
    /// share `activateSpaceFromMenu`. Cleared when the pointer leaves the pip
    /// in the visible window's strip, moves onto another pip, or re-enters the
    /// clicked pip past the hand-off window (see `SpacesStripRowView` and
    /// `isHoverCardSuppressionStale`).
    @Published var hoverCardSuppressedSpaceId: String?

    /// When the suppression was armed, driving `isHoverCardSuppressionStale`.
    private var hoverCardSuppressedAt: Date?

    /// How long after the click an enter on the clicked pip can still be the
    /// window hand-off's own re-enter rather than the user coming back. The
    /// target strip's hover tracking comes up with the swap animation
    /// (0.3–0.4s); the margin past that is kept tight because a real
    /// move-out during the animation is ignored by the exit guard (its exit
    /// comes from the leaving window's strip), so this window is also how
    /// long a quick return to the pip can be wrongly swallowed.
    private static let hoverCardSuppressionHandOffWindow: TimeInterval = 0.6

    /// True once the suppression is old enough that a fresh enter on the
    /// clicked pip must be a genuine re-hover, not the swap hand-off. The
    /// strip lifts the suppression on such an enter — without this, a pointer
    /// that left the pip with no delivered hover-exit (moved away
    /// mid-animation before the target strip ever tracked it, or `.onHover`
    /// dropped the exit) would strand the suppression and silently swallow
    /// that pip's next hover card.
    var isHoverCardSuppressionStale: Bool {
        guard hoverCardSuppressedSpaceId != nil, let hoverCardSuppressedAt else { return false }
        return Date().timeIntervalSince(hoverCardSuppressedAt) > Self.hoverCardSuppressionHandOffWindow
    }

    /// Arms the click suppression for `spaceId` and records when, so a later
    /// enter on that pip can tell the swap's hand-off from a genuine re-hover.
    func suppressHoverCard(spaceId: String) {
        hoverCardSuppressedSpaceId = spaceId
        hoverCardSuppressedAt = Date()
    }

    /// True while the pointer is over the Spaces strip's row, revealing the
    /// strip's trailing add button. Lives on the slot because a Space switch
    /// swaps in a different window's strip — a fresh view instance whose local
    /// hover state would start false and blink the "+" off and back on while
    /// the pointer never left the row. `.onHover` alone cannot maintain this
    /// flag: the leaving window's strip receives a spurious hover-exit when it
    /// orders out at the end of the swap (the pointer never moved), while a
    /// genuine mid-swap move-off is delivered only to that same strip — or
    /// dropped outright. So exits are verified against the real pointer
    /// (`stripRowContainsPointer()`), and the watchdog below clears the flag
    /// once the pointer has actually left the row.
    @Published var isStripRowHovered: Bool = false {
        didSet {
            guard oldValue != isStripRowHovered else { return }
            if isStripRowHovered {
                startStripRowPointerWatchdog()
            } else {
                stopStripRowPointerWatchdog()
            }
        }
    }

    /// Whether the real pointer (`NSEvent.mouseLocation`) is inside the
    /// visible window's strip row right now — the authoritative signal
    /// `.onHover` is not (see `SpaceHoverTooltipController.pointerWatchdog`
    /// for the same technique). The row view is resolved from
    /// `visibleController` on EVERY call (same UI-chain the vertical swap's
    /// band snapshot uses) rather than registered once by whichever strip
    /// last joined a window: hover events come from the visible strip's own
    /// tracking area, so the geometry they are verified against must come
    /// from that same window — a hidden sibling's rect goes stale the moment
    /// the visible sidebar is resized or the window is moved (slot windows
    /// are only re-aligned at swap time) and would veto genuine hovers.
    /// Nil when no row is resolvable (incognito, previews, early bring-up):
    /// no authority, callers fall back to trusting the delivered event. The
    /// hair of outward inset keeps sub-pixel jitter at the row's edge from
    /// reading as "left".
    func stripRowContainsPointer() -> Bool? {
        guard let view = activeStripRowView(),
              let window = view.window else { return nil }
        let rectInWindow = view.convert(view.bounds, to: nil)
        let screenRect = window.convertToScreen(rectInWindow).insetBy(dx: -2, dy: -2)
        return screenRect.contains(NSEvent.mouseLocation)
    }

    /// The strip row actually presenting in the visible window. While the
    /// floating sidebar panel is up, the docked sidebar is collapsed — its
    /// row is out of the hierarchy (or zero-width), and verifying hovers
    /// against it would veto genuine floating-strip hovers — so the floating
    /// panel's row is the authority then; the docked sidebar's row otherwise.
    private func activeStripRowView() -> SpacesStripRowView? {
        guard let split = visibleController?.mainSplitViewController else { return nil }
        let webContent = split.webContentContainerViewController
        if let panel = webContent.floatingSidebarContainerView, panel.isHidden == false,
           let floatingRow = webContent.floatingSidebarViewController?.spacesStripRowView {
            return floatingRow
        }
        return split.sidebarViewController?.spacesStripRowView
    }

    /// The sidebar surface a vertical Space switch should animate
    /// `controller`'s band on: its floating panel content while the panel is
    /// up (the docked sidebar is collapsed then, so its band is zero-sized),
    /// its page of the docked sidebar otherwise. Same pointer-vs-presenting
    /// reasoning as `activeStripRowView`.
    fileprivate func spaceSwitchSurface(of controller: SpaceSessionWindowController) -> any SpaceSwitchBandSurface {
        let webContent = controller.mainSplitViewController.webContentContainerViewController
        if let panel = webContent.floatingSidebarContainerView, panel.isHidden == false,
           webContent.floatingSidebarViewController != nil {
            return controller.mainSplitViewController.floatingSidebarPage
        }
        return controller.mainSplitViewController.sidebarPage
    }

    /// Clears `isStripRowHovered` once the pointer actually leaves the row,
    /// independent of `.onHover` exit delivery: mid-swap the only strip
    /// tracking the row belongs to the leaving window (whose exits cannot be
    /// told apart from the spurious order-out one by event alone), and a fast
    /// leave can drop the exit entirely. Runs only while the flag is true;
    /// same 0.1s/`.common` cadence as the tooltip pointer watchdog. The flip
    /// animates via the strip's `.animation(_:value:)` on the add button.
    private var stripRowPointerWatchdog: Timer?

    /// Consecutive watchdog ticks that found the pointer outside the row.
    /// The row's screen rect lies for a beat while a spawned sibling window
    /// surfaces (observed: the rect sits ~17.5pt lower until
    /// `makeKeyAndOrderFrontHidingSlotTabBar`'s tab-bar hide settles the
    /// layout), so a single outside reading must never clear the flag — only
    /// a sustained one may.
    private var stripRowOutsideTickCount = 0
    private static let stripRowOutsideTicksToClear = 3

    private func startStripRowPointerWatchdog() {
        guard stripRowPointerWatchdog == nil else { return }
        stripRowOutsideTickCount = 0
        // `.common` mode so it keeps firing through scroll/resize tracking loops.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.stripRowContainsPointer() == false else {
                self.stripRowOutsideTickCount = 0
                return
            }
            self.stripRowOutsideTickCount += 1
            guard self.stripRowOutsideTickCount >= Self.stripRowOutsideTicksToClear else { return }
            self.isStripRowHovered = false
        }
        RunLoop.main.add(timer, forMode: .common)
        stripRowPointerWatchdog = timer
    }

    private func stopStripRowPointerWatchdog() {
        stripRowPointerWatchdog?.invalidate()
        stripRowPointerWatchdog = nil
        stripRowOutsideTickCount = 0
    }

    /// AppKit tab-group identity for every Chromium NSWindow hosted by this
    /// slot. This keeps all Space windows for one user-perceived window in
    /// the same native tab group, so AppKit owns frame/fullscreen desktop
    /// affinity while `SpaceWindowSlot` still owns Space selection and
    /// animations.
    private let tabbingIdentifier = "phi.space.slot.\(UUID().uuidString)"

    /// Whether this slot's visible window is currently in native macOS
    /// fullscreen. Maintained from the will-enter / will-exit fullscreen hooks
    /// (`windowFullScreenStateChanged`) rather than read from a live styleMask:
    /// the restore snapshot can be written during the will-enter callback,
    /// before AppKit has flipped the styleMask. Persisted in
    /// `slotsRestoreSnapshot` so the slot can reopen fullscreen next launch.
    private var isFullScreen = false

    /// Set when this slot is recreated for a snapshot entry that was fullscreen
    /// last session. Once `reconcileRestoreVisibility` has surfaced the active
    /// window the slot re-enters fullscreen on it exactly once, then clears
    /// this. See `applyPendingRestoreFullScreen`.
    private var pendingRestoreFullScreen = false

    /// spaceId → controller dedicated to this slot for that Space.
    /// Populated lazily by `activate`'s spawn path and `registerWindow`.
    private(set) var windowsBySpaceId: [String: SpaceSessionWindowController] = [:] {
        didSet { MainActor.assumeIsolated { reconcileMediaSessions() } }
    }

    /// Hosted mode: sessions built ahead of their Browser, one per user
    /// Space this slot presents but has not visited (see
    /// `SpaceSessionWindowController.isDormant`). Kept apart from
    /// `windowsBySpaceId`, which means "has a Chromium window": nothing that
    /// routes on window ids, persists the layout, or cascades closes sees a
    /// dormant session. `reconcileDormantSessions` keeps the map in step
    /// with the Space list; `activateHosted` presents one on the first
    /// switch and the Browser it spawns attaches to it.
    private(set) var dormantSessionsBySpaceId: [String: SpaceSessionWindowController] = [:]

    /// Hosted-window mode: the slot's one visible window. Created by the first
    /// session that registers (`ensureShell`), closed when the slot empties
    /// (`closeShellIfPresent`). Every session's `window` is this shell; the
    /// sessions' Chromium windows stay hidden behind it.
    private(set) var shell: ShellWindowCoordinator?

    /// Hosted mode: Spaces whose session arrived as a restored sibling and has
    /// not been presented yet. A Chromium presentation request for one of
    /// them (its restored tab finishing a load) is not the user's switch,
    /// unless it activates (`dropsPresentRequest`).
    private var restoredSiblingsAwaitingPresent: Set<String> = []

    /// The controller whose NSWindow is currently visible to the user in
    /// this slot. Kept in sync via `didBecomeKey` so any path that surfaces
    /// a window — our own `activate`, ⌘`, Dock click — is reflected here.
    ///
    /// The didSet swaps frame-change observers onto the new visible window so
    /// drags/resizes update the geometry later switches and spawns inherit (see
    /// `observeFrameChanges`).
    /// Weak-var auto-nil-out does NOT trigger didSet, so cleanup also runs
    /// from `deinit`.
    private(set) weak var visibleController: SpaceSessionWindowController? {
        didSet {
            guard oldValue !== visibleController else { return }
            MainActor.assumeIsolated { reconcileMediaSessions() }
            observeFrameChanges(on: visibleController)
            updateWindowsMenuExclusion()
            // The Space→window routing map reports only the visible window per
            // slot (see `SpaceManager.currentSpaceWindowMap`), so re-push it
            // whenever the visible Space changes — otherwise the C++ router
            // would keep resolving the previously-visible window for a now-hidden
            // Space and surface it directly instead of routing through the slot.
            manager?.pushSpaceStateToChromium()
            // Followers of "which window is the slot showing" (the docked
            // agent console re-homes on this) need a signal that also covers
            // PROGRAMMATIC switches: while Phi is inactive (the user is in
            // their terminal and the code agent switches Spaces),
            // makeKeyAndOrderFront cannot make the window key, so
            // didBecomeKey-based following never fires.
            NotificationCenter.default.post(
                name: .spaceSlotVisibleWindowDidChange, object: self)
        }
    }

    /// Set while a window-driven slot close is in flight, from the moment
    /// `cascadeCloseRemainingWindows` asks the pages until the last window is
    /// gone or the user stays on one. While set, each window's
    /// `unregisterWindow` just drops it from the map instead of re-running the
    /// hand-off/cascade logic.
    private var isCascadingSlotClose = false

    /// Hosted mode: the presented session that closed mid-cascade. Its tree
    /// stays in the shell until the shell closes with the last session, so it
    /// is held here — `visibleController` is weak — for whoever replaces it on
    /// screen (a background Space's `beforeunload` prompt, or a vetoed
    /// cascade's survivor) to take that tree out.
    private var cascadeClosedPresented: SpaceSessionWindowController?
    /// Set while a close started by `shellRequestedClose` is in flight.
    private var shellCloseTrace: ShellCloseTrace?
    /// That close took the shell off screen before its sessions drained.
    private var hidShellAheadOfTeardown = false
    private var memberCountAtLastVetoPoll: Int?

    /// The shell is off screen for a close whose sessions are still draining.
    var isShellHiddenForClose: Bool {
        hidShellAheadOfTeardown && shell?.window.isVisible == false
    }

    /// True while a window-driven close is cascading this slot's windows
    /// shut. Read by `SpaceManager.handleSpacesUpdate`'s reconciliation so a
    /// Space removal landing mid-cascade (an Incognito Space reaped as its
    /// windows close) doesn't respawn a window into a dying slot.
    var isTearingDown: Bool { isCascadingSlotClose }

    /// True while Chromium has created a window for this slot that has not
    /// registered here yet — the gap `pendingSpawnSpaceIdByWindowId` covers.
    /// Such a slot reads as windowless but is not one, which is why reclaiming
    /// a minted slot consults it (see `SpaceManager.reclaimsMintedSlot`).
    var isAwaitingSpawnedWindow: Bool { !pendingSpawnSpaceIdByWindowId.isEmpty }

    /// True while ANY spawn for this slot is in flight — from the `activate`
    /// that asked for the window through to its registration. That whole span
    /// is one in which an empty slot is not an abandoned one.
    ///
    /// Wider than `isAwaitingSpawnedWindow`, and the two are not
    /// interchangeable. That one is keyed by a windowId, which exists only
    /// once `createBrowser` has RETURNED, so it covers the gap's tail. The
    /// head — `activate`'s `pendingSpawnSpaceIds.insert`, then the async
    /// `ensureProfileLoaded` (~100–300ms on the session's first cross-profile
    /// activation), then the bridge call — leaves the slot looking like a bare
    /// shell; `respawnWindow` empties the map inside that same head
    /// (`evictWindow(removeSlotIfEmpty: false)`).
    ///
    /// Read by the windowless predicate (`SpaceManager.slotOccupancy`), which
    /// must not take either half of that gap for "no window is coming" — the
    /// Dock click landing in it would open a second one.
    /// `reclaimsMintedSlot` keeps the narrower test on purpose: what it needs
    /// to know is whether an arriving window would still be ROUTED into this
    /// slot, and that is exactly the windowId-keyed claim.
    var hasSpawnInFlight: Bool {
        isAwaitingSpawnedWindow || !pendingSpawnSpaceIds.isEmpty
    }

    /// One-line identity for a log bundle: the Space the slot sits on, the
    /// windows it still claims, whether a teardown is still draining it, and
    /// whether a spawn is still owed one — the last being the only state in
    /// which an EMPTY slot legitimately stays in the registry (a cascade drops
    /// its slot the moment the map empties, so `cascading` prints true only
    /// beside windows). Read by `SpaceManager.removeSlot` and by the
    /// windowless-reopen refusal.
    var diagnosticSummary: String {
        let windows = windowsBySpaceId
            .map { "\($0.key)#\($0.value.windowId)" }
            .sorted()
            .joined(separator: "+")
        return "slot(active=\(activeSpaceId ?? "nil")"
            + ", windows=[\(windows)]"
            + ", cascading=\(isCascadingSlotClose)"
            + ", awaitingSpawn=\(hasSpawnInFlight))"
    }

    /// windowId → spaceId we asked Chromium to spawn that window for, for
    /// THIS slot. `activate(spaceId:)` populates this synchronously right
    /// after calling `bridge.createBrowserWithWindowType` so the asynchronous
    /// `mainBrowserWindowCreated` callback can tag the resulting window
    /// correctly — even if the user has clicked a different Space pip in the
    /// gap between request and callback.
    private var pendingSpawnSpaceIdByWindowId: [Int: String] = [:]

    /// spaceIds this slot has a spawn in flight for. Unlike
    /// `pendingSpawnSpaceIdByWindowId` (keyed by a windowId that only exists
    /// AFTER `createBrowser` returns), this is set BEFORE the async
    /// `ensureProfileLoaded` + `createBrowser`, so it can gate a repeat
    /// activation of the same Space during that gap — the window when a second
    /// pip click would otherwise queue a duplicate spawn (see `activate`'s
    /// spawn path). Drained in `registerWindow` (success) and every spawn bail.
    private var pendingSpawnSpaceIds: Set<String> = []

    /// windowId → NSRect to apply to that window before it surfaces.
    ///
    /// Written by two producers, both keyed by one arrival and drained by the
    /// one consumer in `registerWindow`:
    ///
    ///   * `activate`'s spawn, so the new Space's NSWindow appears in the same
    ///     place the previously visible one was — the illusion that the user is
    ///     "swapping the contents" of one window;
    ///   * `SpaceManager.claimRestoredWindow`, for the single arrival this side
    ///     neither spawned nor Chromium replayed — restore's stand-in window,
    ///     which otherwise surfaces on `browser.window_placement`
    ///     (`restoredWindowPlacementFrame`).
    private var pendingFrameByWindowId: [Int: NSRect] = [:]

    /// The loading window standing in for this slot while its windows are
    /// replayed, lent to it by `SpaceManager.slotForRestoreIndex`. Nil whenever
    /// the feature is off. The manager keeps its own reference and owns the
    /// hand-off's end; this one exists so the slot can drop the loading window
    /// behind the restored window that arrives (`pinUnder`) and close it
    /// early if that window goes away again.
    private var reopenLoadingWindow: ReopenLoadingWindow?

    /// Where this slot reopened, when a reopen put a loading window there
    /// first. Every window that registers into the slot without a more specific
    /// pending frame is forced onto it, so the restored window and the loading
    /// window it replaces occupy the same rect — the alternative is trusting
    /// Chromium's replayed bounds to agree, which is exactly the assumption the
    /// no-jump promise cannot rest on. Measured: Chromium replays a slot the
    /// user parked overhanging a screen edge fully back on screen, 763pt away.
    ///
    /// In force until the restore settles (`endReopenPlacementOverride`) —
    /// this reopen's remaining windows are still arriving, and every one of
    /// them belongs on the same rect. Holding it past that would force the
    /// frame on windows this reopen never promised anything about: a later
    /// spawn that queues no frame of its own (a hidden agent-Space window)
    /// would be dragged onto the reopen rect. The loading window outlives the
    /// override rather than the other way round (`ReopenLoadingHandoff`), and
    /// nothing needs the two to end together: by then the restored window is
    /// on the rect and the loading window is behind it.
    ///
    /// Loses to a per-window entry in `pendingFrameByWindowId` — see the `??`
    /// in `registerWindow`. The two never disagree in practice on this leg:
    /// both are `restoreEntries[index].frame` handed over by the same
    /// `slotForRestoreIndex` call.
    private var reopenPlacementFrame: NSRect?

    /// Takes over the loading window standing in for this slot, and the frame
    /// it occupies. See `reopenLoadingWindow` and `reopenPlacementFrame`.
    fileprivate func adoptReopenLoadingWindow(_ window: ReopenLoadingWindow,
                                              placedAt frame: NSRect) {
        reopenLoadingWindow = window
        reopenPlacementFrame = frame
    }

    /// Closes this slot's loading window, if it still has one. The forced
    /// placement deliberately survives — see `reopenPlacementFrame`.
    private func closeReopenLoadingWindow() {
        reopenLoadingWindow?.close()
        reopenLoadingWindow = nil
    }

    /// Stops forcing this reopen's remembered frame on newly registered
    /// windows. Called from `SpaceManager` once the restore settles — before
    /// the loading window goes, which outlives it.
    fileprivate func endReopenPlacementOverride() {
        reopenPlacementFrame = nil
    }

    /// Ends the reopen hand-off for this slot: closes anything still up and
    /// stops forcing the reopen frame. Called from `SpaceManager` when the
    /// hand-off's deadline arrives.
    fileprivate func endReopenLoadingHandover() {
        closeReopenLoadingWindow()
        endReopenPlacementOverride()
    }

    /// spaceId → controller whose window a profile-change respawn left on
    /// screen until its replacement registers. Holds the only strong
    /// reference once the controller is evicted from `windowsBySpaceId`.
    /// Drained by `registerWindow`; the stale window is closed one turn
    /// later because registration runs inside Chromium's synchronous
    /// window-created callback, where closing a Browser re-entrantly is
    /// unsafe. See `respawnWindow(forSpaceId:)`.
    private var pendingCloseOnReplacementBySpaceId: [String: SpaceSessionWindowController] = [:]

    /// Windows in `pendingCloseOnReplacementBySpaceId` queued by a respawn,
    /// whose Space now lives on another profile: marked to record nothing
    /// when they close, not while queued, so a tab the user closes in the old
    /// window meanwhile still goes on the recently-closed list. A duplicate
    /// queued by `registerWindow` is not in here: its Space stays.
    private var respawnRetiredWindowIds: Set<Int> = []

    /// How long after a suppressed spurious key the fallout guard above stays
    /// armed. Observed fallout lands within ~100ms; the margin covers busy
    /// main-thread turns. Kept short so a coincidental legitimate external
    /// switch is refused for at most this long.
    private static let agentKeyFalloutWindow: TimeInterval = 3.0

    /// Space IDs whose imminent window close is driven by the user
    /// closing the last tab in the active Space, not by closing the
    /// window itself. Populated by `markTabDrivenClose` from
    /// `Tab.close()` just before dispatching
    /// `IDC_CLOSE_TAB` when only one tab remains; drained by
    /// `unregisterWindow` to decide whether to switch to a sibling
    /// Space (tab-driven) or cascade-close every Space (window-driven,
    /// the default). Note ⌘W is intentionally NOT tagged: it is treated
    /// as window-driven so it tears the whole slot down like ⇧⌘W. In an
    /// Incognito Space neither last-tab path gets this far — both are
    /// intercepted up front and routed into the confirmed Space teardown
    /// (`SpaceManager.requestCloseIncognitoSpace`) instead of dispatching
    /// the close.
    ///
    /// Cancelled by `cancelTabDrivenClose` on any signal that the
    /// window survived the last-tab close: entering placeholder mode,
    /// the Space's tab list going from empty back to non-empty (any
    /// tab newly inserted into the emptied strip), or a pending peek
    /// candidate settling (any outcome — presented, adopted, or
    /// discarded: the settlement prologs of `resolvePeekCandidate` /
    /// `finishPeekCandidate` cancel before the outcome branches, and any
    /// strip adoption cancels again unconditionally). A last-tab close in
    /// a normal non-Incognito window always lands in one of these, so
    /// the auto-close this marker predicts never happens and no user
    /// gesture carries a live marker into `unregisterWindow` — the
    /// tab-driven hand-off there is currently unreachable through this
    /// path.
    ///
    /// Stored as spaceId → expiration deadline rather than a plain
    /// set: when the dispatched `IDC_CLOSE_TAB` is vetoed (typically
    /// an `onbeforeunload` prompt the user cancels), the tab stays put —
    /// the window enters no placeholder, no insertion re-fills an
    /// emptied strip, and no `unregisterWindow` ever fires — so nothing
    /// cancels or drains the marker and a later window-driven close
    /// would otherwise misclassify itself as tab-driven. The TTL caps
    /// that stale window at `Self.tabDrivenCloseTTL` seconds. This
    /// residual is the only remaining way a live marker reaches
    /// `unregisterWindow`, and it is a known defect rather than an
    /// intended behavior.
    private var pendingTabDrivenCloseDeadlines: [String: Date] = [:]

    /// Maximum lifetime of a `pendingTabDrivenCloseDeadlines` entry.
    /// Realistic close-window roundtrip (dispatch IDC_CLOSE_TAB →
    /// Chromium closes tab → browser teardown → `[NSWindow close]` →
    /// `windowWillClose` → `unregisterWindow`) is well under 100ms,
    /// so 2s is comfortably above that ceiling while still expiring
    /// vetoed/swallowed markers before the user's next action can
    /// be misclassified.
    private static let tabDrivenCloseTTL: TimeInterval = 2.0

    /// Set for the duration of an `activate(spaceId:)` call so a Space
    /// switch Chromium requests from inside it (`presentRequestedSession`)
    /// is told apart from an external one and dropped: it answers the
    /// activation's own work before that activation has presented its Space.
    private var isPerformingActivate = false

    /// `NSWindow.didMove` / `didResize` tokens for the currently-visible
    /// window. Swapped wholesale by `observeFrameChanges` whenever
    /// `visibleController` changes — only the visible window can be dragged
    /// or resized (siblings are `orderOut`'d), so it is the authoritative source
    /// for the slot's remembered geometry.
    private var visibleFrameObservers: [NSObjectProtocol] = []

    /// Swapped onto the visible window alongside the two observers above, and
    /// for the same job: the sidebar's width lives on that window's
    /// `BrowserState`, so it has to follow the window the slot is showing. See
    /// `observeSidebarWidth`.
    private var visibleSidebarWidthObserver: AnyCancellable?

    /// The on-screen frame every Space window in this slot inherits when it is
    /// surfaced — the slot's single source of truth for position/size. Refreshed
    /// whenever the visible window moves or resizes (`observeFrameChanges`) and
    /// whenever a switch reads a live source frame (`resolveInheritedFrame`).
    /// Both the switch path and the spawn path inherit from it, so continuity
    /// no longer depends on the previous window still being alive and on-screen
    /// at the instant of the switch (e.g. an async cross-profile spawn whose
    /// source window closed during the profile load). Nil before the slot has
    /// ever had a positioned window, unless a saved entry seeded it
    /// (`seedRememberedGeometry`).
    private var lastKnownFrame: NSRect?

    /// `lastKnownFrame` minus the fullscreen rects — the geometry this slot
    /// would occupy as an ordinary window. Kept apart because the two answer
    /// different questions: `lastKnownFrame` is "surface the next Space here",
    /// which must follow the window into fullscreen, while this is "reopen here",
    /// which must not (a restored window always comes back windowed, so a
    /// screen-sized rect would be a lie every time it were used).
    ///
    /// Refreshed from the visible window's live frame whenever one is available
    /// — by the frame observer on every move/resize, and by `snapshotFrame` at
    /// each persist — so a slot that enters fullscreen keeps the position it
    /// had on the way in. Nil before the slot has ever had a positioned window
    /// outside fullscreen, unless a saved entry seeded it
    /// (`seedRememberedGeometry`).
    private var lastKnownWindowedFrame: NSRect?

    /// The other two things the cross-launch record carries about how this slot
    /// LOOKS, as opposed to where it sits: the sidebar's width and the leading
    /// traffic light's origin. Cached for the same reason as the frame above —
    /// a persist can run while the window is being torn down, and the last
    /// value the slot actually had beats none. Nil only before the slot has had
    /// a window to read them off. Written by `snapshotSidebarWidth` /
    /// `snapshotTrafficLightOrigin`, read by nothing else.
    private var lastKnownSidebarWidth: CGFloat?
    private var lastKnownTrafficLightOrigin: NSPoint?

    /// True for the duration of a `performHostedTwoViewSlide`. Read by
    /// `observeFrameChanges` to ignore the shell's animated `didMove`, which
    /// would otherwise overwrite the slot's remembered frame with a transient
    /// animation position.
    private var isAnimatingWindowSlide = false

    /// Cancellation handle for an in-flight two-view slide. Invoking it snaps
    /// both trees to their resting positions and clears
    /// `isAnimatingWindowSlide`.
    private var windowSlideCancel: (() -> Void)?

    /// Settles an in-flight vertical-layout band slide immediately
    /// (`HostedBandSlide.settle`): lands on the entering tree if it has been
    /// attached, otherwise puts the leaving band back. A superseding switch
    /// settles the previous slide before starting its own.
    private var verticalSwapCancel: (() -> Void)?

    /// Per-frame timer that transitions the LEAVING window's theme to the
    /// entering Space's theme during a vertical push-in, so the whole-window
    /// background color ramps source -> target while the band slides. The
    /// leaving window's theme is restored once the swap completes (it stays
    /// the source Space's window and must look correct when next activated).
    private var themeRampTimer: Timer?

    /// Covers the page slide and the full lifetime of a sidebar switch,
    /// including time spent waiting for a cold session. During a switch,
    /// `activate` accepts a new user switch only when the band slide can
    /// reverse or settle immediately.
    var isSwitchAnimationInFlight: Bool {
        isAnimatingWindowSlide || verticalSwapCancel != nil
    }

    /// Animation timing for the cross-Space slide. Routed through
    /// `PhiPreferences` so the sidebar tint cross-fade in vertical layout
    /// stays in sync with this slide — both pick up the debug override
    /// when present.
    private static var swapAnimationDuration: TimeInterval {
        PhiPreferences.GeneralSettings.loadSwitchSpaceAnimationDuration()
    }

    /// Grace period added past `swapAnimationDuration` before a vertical swap
    /// force-settles itself. The vertical paths finalize off `NSAnimationContext`'s
    /// completion handler, which can be dropped when the window is pushed to
    /// another macOS Space (or the app is occluded) mid-slide — stranding the
    /// band snapshot on the sidebar. A settled animation always fires its real
    /// completion within `duration`, so this margin only ever covers a lost one.
    private static let swapFinalizeFallbackMargin: TimeInterval = 0.5

    private weak var manager: SpaceManager?

    init(manager: SpaceManager, initialSpaceId: String?) {
        self.manager = manager
        self.activeSpaceId = initialSpaceId
    }

    // MARK: - Interactive Space switching

    /// Mouse side buttons and Shift-wheel step once in this window's strip
    /// order. Like a swipe, they stop at the edges instead of wrapping.
    func activateAdjacentSpace(by step: Int, onEdge: () -> Void) -> Bool {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              !isCreatingSpace, !isTearingDown, manager?.acceptsStoreAction() == true,
              let activeSpaceId else { return false }
        let spaces = presentedSpaces
        guard let index = spaces.firstIndex(where: { $0.spaceId == activeSpaceId }) else { return false }
        let target = index + step
        guard spaces.indices.contains(target) else {
            onEdge()
            return true
        }
        activate(spaceId: spaces[target].spaceId, userInitiated: true)
        return true
    }

    /// Shared across the resident sidebar trees: hit testing can move to the
    /// incoming tree during a swipe, but the gesture still belongs to this window.
    private let spaceSwipeTracker = SpaceSwipeTracker()
    private var spaceSwipeMonitor: Any?

    private func installSpaceSwipeMonitor() {
        guard spaceSwipeMonitor == nil else { return }
        // Once horizontal tracking starts, moving content must not transfer
        // the remaining events to another scroll view. New gestures still
        // go through normal hit testing (including scrolling an overflowing tab bar).
        spaceSwipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.shell?.window else { return event }
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                if self.activeHostedBandSlide?.isTrackingSwipe == true {
                    self.activeHostedBandSlide?.cancelInteractive()
                }
                self.spaceSwipeTracker.reset()
                return event
            }
            guard self.spaceSwipeTracker.consumesHorizontalGesture else { return event }
            return self.handleSpaceSwipe(event) ? nil : event
        }
    }

    @discardableResult
    func handleSpaceSwipe(_ event: NSEvent) -> Bool {
        handleSpaceSwipe(spaceSwipeTracker.handle(event))
    }

    @discardableResult
    func handleSpaceSwipe(_ outcome: SpaceSwipeTracker.Outcome) -> Bool {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              !isCreatingSpace, !isTearingDown, manager?.acceptsStoreAction() == true else {
            activeHostedBandSlide?.cancelInteractive()
            return false
        }
        switch outcome {
        case .passthrough:
            return false
        case .consumed:
            return true
        case let .update(distance, _, began):
            installSpaceSwipeMonitor()
            if began {
                if activeHostedBandSlide?.isTrackingSwipe == true {
                    activeHostedBandSlide?.cancelInteractive()
                }
                if isSwitchAnimationInFlight { return true }
            }
            guard began || activeHostedBandSlide?.isTrackingSwipe == true else { return true }
            guard let source = visibleController, let sourceID = activeSpaceId,
                  source.spaceId == sourceID,
                  let index = presentedSpaces.firstIndex(where: { $0.spaceId == sourceID }) else { return true }
            let step = distance < 0 ? 1 : -1
            let targetIndex = index + step
            let targetID = presentedSpaces.indices.contains(targetIndex)
                ? presentedSpaces[targetIndex].spaceId : sourceID
            if let slide = activeHostedBandSlide,
               slide.enteringSpaceId != targetID || slide.swipeStep != step {
                slide.cancelInteractive()
            }
            if activeHostedBandSlide == nil {
                guard let slide = beginHostedBandSlide(leaving: source, enteringSpaceId: targetID,
                    direction: step > 0 ? .forward : .backward, onSwapSettled: nil,
                    interactive: true) else { return true }
                if targetID != sourceID {
                    guard let target = nativeSessionForSwipe(spaceId: targetID) else {
                        slide.cancelInteractive()
                        return true
                    }
                    slide.attachEntering(target)
                }
            }
            activeHostedBandSlide?.updateSwipe(distance: distance)
            return true
        case let .end(distance, velocity, cancelled):
            activeHostedBandSlide?.endSwipe(distance: distance, velocity: velocity, cancelled: cancelled)
            return true
        }
    }

    /// A native preview may prepare a dormant tree, but never starts or
    /// presents its Chromium Browser until the user commits the gesture.
    private func nativeSessionForSwipe(spaceId: String) -> SpaceSessionWindowController? {
        if let session = windowsBySpaceId[spaceId] ?? dormantSessionsBySpaceId[spaceId] { return session }
        guard manager != nil, let shell,
              let space = presentedSpaces.first(where: { $0.spaceId == spaceId }),
              !space.isAnyAgentSpace,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.reserveWindowId)) else { return nil }
        let reserved = Int(bridge.reserveWindowId())
        guard reserved > 0 else { return nil }
        let session = MainActor.assumeIsolated {
            SpaceSessionWindowController(
                window: shell.window, windowId: reserved,
                browserType: SpaceManager.isIncognitoSpaceId(spaceId) ? .incognitoSpace : .normal,
                profileId: space.profileId, spaceId: spaceId, slot: self, dormant: true)
        }
        session.warmUpDormantTree()
        // NSWindowController initialization must not change the responder
        // chain while the source remains the actual presented session.
        shell.window.windowController = visibleController
        return session
    }

    // MARK: - Public

    /// Switches this slot's visible NSWindow to the one hosting `spaceId`.
    /// The target inherits the previous visible window's frame so the swap
    /// looks like the contents of one window changing. If no window is
    /// registered in this slot for the Space yet, ask Chromium to spawn one
    /// — the pending-frame map carries the inherited frame to
    /// `registerWindow` so it lands before the new window surfaces.
    private var activeSwitchTiming: (spaceId: String, trace: SpaceSwitchTiming)?

    func timingForSpaceSwitch(spaceId: String) -> SpaceSwitchTiming? {
        guard let activeSwitchTiming, activeSwitchTiming.spaceId == spaceId,
              !activeSwitchTiming.trace.presentationFinished else { return nil }
        return activeSwitchTiming.trace
    }

    var timingSidebarMode: String {
        if shell?.split.floatingSidebarHost.isVisible == true { return "floating" }
        if PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional { return "traditional" }
        return shell?.split.isSidebarCollapsed == true ? "collapsed" : "pinned"
    }

    func activate(
        spaceId: String,
        animated: Bool = true,
        userInitiated: Bool = false,
        onActivationFailed failure: (() -> Void)? = nil,
        onSwapSettled settled: (() -> Void)? = nil,
        timing suppliedTiming: SpaceSwitchTiming? = nil
    ) {
        guard !isAthenaSidebarHidden else {
            failure?()
            return
        }
        let timing = suppliedTiming ?? SpaceSwitchTiming(operation: "switch",
            event: userInitiated ? NSApp.currentEvent : nil)
        timing.sidebar = timingSidebarMode
        timing.target = SpaceManager.isIncognitoSpaceId(spaceId) ? "incognito" : "regular"
        timing.mark("activate.begin")
        defer { timing.mark("activate.return") }
        weak var preparedStrip: SpacesStripRowView?
        let onActivationFailed: (() -> Void)? = {
            preparedStrip?.releaseHeldSelection(for: spaceId)
            timing.mark("activation.failed_or_dropped")
            timing.presentationFinished = true
            timing.flush()
            failure?()
        }
        let onSwapSettled: (() -> Void)? = {
            preparedStrip?.releaseHeldSelection(for: spaceId)
            timing.mark("switch.settled")
            timing.presentationFinished = true
            timing.flush()
            settled?()
        }
        // A band slide in motion gives way to the next switch: it turns
        // around when the user goes back to the Space it is leaving, and
        // lands at once for any other (`presentHostedSession`). The switches
        // that cannot be interrupted that way — a slide still waiting for
        // its cold session, a swipe under the fingers, the traditional
        // layout's page slide — stay atomic: further user-initiated switches
        // (pip/icon click, keyboard shortcut, swipe, menu selection) are
        // dropped until they settle, so a second trigger can't stack on them.
        // Programmatic switches (deletion retreat, profile-change respawn, tab
        // move, instant `animated: false` presents) pass `userInitiated: false`
        // and always run — they must, to keep the slot consistent. Re-activating
        // the current Space is a no-op and never gated.
        AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)) from=\(activeSpaceId ?? "nil") userInitiated=\(userInitiated) animated=\(animated)")
        if userInitiated, spaceId != activeSpaceId, isSwitchAnimationInFlight,
           isAnimatingWindowSlide || activeHostedBandSlide?.isInterruptible != true {
            AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)) dropped: switch animation in flight")
            onActivationFailed?()
            return
        }
        guard let manager,
              !manager.pendingDeletionSpaceIds.contains(spaceId),
              manager.spaces.contains(where: { $0.spaceId == spaceId }) else {
            AppLogWarn("[SpaceWindowSlot] activate ignored: unknown spaceId \(spaceId)")
            onActivationFailed?()
            return
        }
        if userInitiated, !manager.acceptsStoreAction() {
            onActivationFailed?()
            return
        }
        // The reopen row of the switch decision — behind the validity guard
        // above, so a Space this side does not know is still answered as
        // unknown rather than as "dropped", and ahead of every side effect
        // below, so a dropped activation leaves nothing half-done. While an ARMED
        // windowless reopen's replay is in flight, every activation is
        // dropped; see `reopenDropsActivations` for why, for why an unarmed
        // reopen (the switch off, an older framework, a run that parked
        // nothing) keeps meeting activations exactly as it always did, and
        // for why `AppController`'s neighbouring gate is deliberately not
        // conditioned the same way. The log line makes the drop diagnosable.
        if SpaceManager.reopenDropsActivations(
            isSessionRestoreInFlight: manager.isSessionRestoreInFlight,
            isLazyReopenArmed: manager.lastReopenArmedLazyRestore) {
            AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)) dropped: lazy session restore in flight")
            onActivationFailed?()
            return
        }
        // Agent Space pre-hook. An agent Space's window is spawned hidden into
        // ONE slot — the window that was key when its task started — and that
        // slot alone presents the Space (`presents`): the other windows' strips,
        // menus and ⌃-cycling skip it. A switch can still land here from
        // another slot through the paths that resolve against the key slot —
        // the handoff prompt, autoview, a CDP / AppleScript activate — and
        // those surface the Space where it lives instead of moving its window.
        // The window used to be evicted from the hosting slot and re-registered
        // here; when the user had already surfaced the agent Space over there,
        // that ripped the hosting slot's on-screen window out from under it —
        // its own Space window was ordered out and never brought back — and
        // the stale slot back-pointer and native tab-group membership the move
        // left behind broke the next switch. Decided by table:
        // `SpaceManager.agentSpaceSwitchRoute`. Above the flags below so a
        // redirected or dropped switch changes nothing in this slot. Runs on
        // the main thread (all activation is UI-driven), so the main-actor
        // manager is reachable synchronously.
        if MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentSpace(spaceId) }) {
            switch agentSpaceSwitchRoute(for: spaceId) {
            case .local:
                // Mark the surface so the agent overlay mounts in watch mode.
                MainActor.assumeIsolated {
                    AgentSpaceManager.shared.userDidSurface(spaceId: spaceId)
                }
            case .surfaceInHost:
                guard let host = manager.slotHostingWindow(for: spaceId) else {
                    onActivationFailed?()
                    return
                }
                AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)): agent Space lives in another slot — surfacing it there")
                host.activate(
                    spaceId: spaceId,
                    animated: animated,
                    userInitiated: userInitiated,
                    onActivationFailed: failure,
                    onSwapSettled: settled,
                    timing: timing
                )
                return
            case .dropWhileSpawning:
                AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)): agent window still spawning in another slot, ignoring")
                onActivationFailed?()
                return
            }
        }
        if manager.spaces.first(where: { $0.spaceId == spaceId })?.isAgentSpace == true {
            timing.target = "agent"
        }
        timing.mark("activation.guards_and_routing.end")
        activeHostedBandSlide?.cancelInteractive()
        activeSwitchTiming = (spaceId, timing)
        isPerformingActivate = true
        defer { isPerformingActivate = false }

        let previousSpaceId = activeSpaceId

        // Leaving an agent Space needs no hook here: the hide that concealing
        // its page tree hands Chromium is undone on the Chromium side while the
        // agent drives (PhiWindowState::IsAgentDriven), so the agent's renderer
        // keeps painting off screen whenever and however the Space leaves the
        // screen, a switch or not.
        if spaceId != activeSpaceId {
            if animated, let previousSpaceId {
                preparedStrip = prepareNewIncognitoSelection(fromSpaceId: previousSpaceId,
                                                             toSpaceId: spaceId)
            }
            activeSpaceId = spaceId
            timing.mark("active_space.publish.end")
            manager.persistActiveSpaceId(spaceId)
            timing.mark("active_space.persist.end")
            // Mirror the per-slot active Space into the restore snapshot
            // so the next cold launch surfaces this Space — not whatever
            // was registered last.
            manager.persistSlotsSnapshot()
            timing.mark("slot_snapshot.persist.end")
            if userInitiated {
                PostHogSDK.shared.capture("space_switched", properties: [
                    "total_spaces": manager.userSpaceCountForAnalytics,
                ])
            }
        }
        timing.mark("switch_analytics.end")
        recordRegularSpace(spaceId)
        timing.mark("regular_space.record.end")

        activateHosted(spaceId: spaceId,
                       animated: animated,
                       direction: swapDirection(previousSpaceId: previousSpaceId,
                                                targetSpaceId: spaceId),
                       onActivationFailed: onActivationFailed,
                       onSwapSettled: onSwapSettled)
    }

    /// Materializes the parked ghost window `windowId` for `spaceId` into
    /// this slot: the window rebuilds from the session file — tabs, pins,
    /// groups and split layout intact — arrives through the same
    /// pending-spawn claim as a spawned window (`currentSpawn`; the
    /// window-created callback fires inside the bridge call, before any
    /// windowId-keyed intent could exist), and registers here. A ghost
    /// belongs to the (entry, Space) combination it was parked from, and the
    /// activation lookup is entry-scoped to match
    /// (`parkedGhostWindowId(forSpaceId:in:)`), so the asking slot IS the
    /// owner by the time this runs. The window still must not travel the
    /// restore claim: that track concealment-marks non-active siblings,
    /// which a user-initiated materialization must never do. Chromium shows
    /// the window itself (the foreign restore path), so the caller only
    /// decides what to do with the previously visible one.
    ///
    /// The ghost bookkeeping is consumed just before the bridge call — the
    /// registration inside it persists a snapshot, and that write must not
    /// fold the park entry in next to the live window — and put back
    /// (`reinstateParkedGhost`) whenever the answer leaves the ghost parked.
    /// Only "no such ghost" retires it for good: keeping the record then
    /// would pin the Space on a materialization that can never succeed, where
    /// dropping it lets the next activation open the Space fresh. Every other
    /// refusal — an unresolvable profile, a load failure, and Chromium's own
    /// "not right now" (its profile still loading, or a reopen replay of it
    /// still in flight) — is transient with the parked window still described
    /// by the session file, so the record has to survive: without it the next
    /// switch spawns an empty window that stands beside the parked one as a
    /// doubled Space. Which of the two happened is what the failure log line
    /// says (`GhostMaterializeFailure`).
    ///
    /// `completion` runs with the outcome once the attempt settles (the
    /// profile load may be asynchronous); on failure nothing is on screen,
    /// nothing is said to the user beyond the log line, and the records are
    /// exactly as retryable as the failure was.
    ///
    /// `onDisplaced` runs just before a successful `completion` when the
    /// rebuilt window replaced a live one of the same Space here. That window
    /// closes on the next turn, so its tabs are still readable.
    func materializeParkedGhost(windowId: Int, spaceId: String,
                                reservedWindowId: Int = 0,
                                onDisplaced: ((SpaceSessionWindowController) -> Void)? = nil,
                                completion: @escaping (Bool) -> Void) {
        let timing = hostedSpawnTimings[spaceId]
        guard let manager else {
            completion(false)
            return
        }
        // Same repeat gate as a spawn, spanning the async profile load: a
        // second activation of the Space while this attempt is in flight
        // must not queue a second window.
        if pendingSpawnSpaceIds.contains(spaceId) {
            AppLogInfo("[SpaceWindowSlot] materialize(\(spaceId)): attempt already in flight, ignoring repeat")
            completion(false)
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                  .materializeGhostWindow(_:profileId:outcomeCompletion:))) else {
            // Unreachable in practice — records only exist when arming
            // probed the selector family — but a stale build combination
            // must fail loudly rather than trap. Logged as its own line
            // rather than through `failMaterialize`: the repeat gate is not
            // claimed yet, and this is a build accident rather than one of
            // the two record outcomes.
            AppLogWarn("[SpaceWindowSlot] materialize(\(spaceId)): bridge unavailable or too old")
            completion(false)
            return
        }
        // Claimed here rather than after the profile resolves, so that EVERY
        // path from this point on — including the failing ones — holds the
        // repeat gate until the attempt has settled (`failMaterialize`).
        pendingSpawnSpaceIds.insert(spaceId)
        // The ghost was parked under the profile its Space is bound to —
        // an unresolvable binding means the record cannot be honored.
        guard let profileId = manager.boundProfileId(forSpaceId: spaceId),
              !profileId.isEmpty else {
            failMaterialize(.recordKept, spaceId: spaceId,
                            reason: "no bound profile for ghost \(windowId)",
                            completion: completion)
            return
        }
        // Captured before the (possibly asynchronous) profile load, exactly
        // like the spawn path: the source window can close during the gap,
        // and the slot's shared frame resolution is only valid while it is
        // alive.
        let previous = visibleController
        let inheritedFrame = resolveInheritedFrame(from: previous)
        // One-turn hop before the (possibly synchronous) profile load and the
        // synchronous foreign-restore rebuild, for the same reason the spawn
        // path hops before `createBrowser`: the switch's push-in commits its
        // Core Animation transaction at the end of THIS turn, and only an
        // already-committed slide keeps playing in the render server through
        // the rebuild's main-thread block. Unconditional (the `changeProfile`
        // leg pays one harmless turn) so the primitive has one shape; the
        // repeat gate was claimed synchronously above, so a second activation
        // arriving inside the hop is still refused.
        DispatchQueue.main.async {
            timing?.mark("ghost.profile_load.begin")
            bridge.ensureProfileLoaded(profileId) { [weak self, weak manager] success in
                timing?.mark(success ? "ghost.profile_load.ready" : "ghost.profile_load.failed")
                guard let self, let manager else {
                    completion(false)
                    return
                }
                guard success else {
                    // Transient: the records stay, a later attempt may succeed.
                    self.failMaterialize(
                        .recordKept, spaceId: spaceId,
                        reason: "ensureProfileLoaded failed for \(profileId), ghost \(windowId)",
                        completion: completion)
                    return
                }
                let consumed = manager.consumeParkedGhost(windowId: windowId)
                let live = self.windowsBySpaceId[spaceId]
                // The intent claim: the coordinator's first-priority pending-spawn
                // lookup resolves the arriving window to THIS slot and Space via
                // `currentSpawn`, and `registerWindow` applies the inherited
                // frame and sidebar shape — the reopened Space surfaces where the
                // slot sits, keeping the one-window illusion.
                manager.currentSpawn = SpaceManager.SpawnContext(
                    slot: self,
                    spaceId: spaceId,
                    inheritedFrame: inheritedFrame
                )
                // Seeded with the answer that keeps every record: a framework
                // that returns without calling back must not be read as "your
                // saved window is gone".
                var outcome = PhiGhostMaterializeOutcome.refusedForNow
                timing?.mark("ghost.browser_rebuild.begin")
                // Synchronous: the window callback (claim + registration) and the
                // completion both run inside this call.
                if reservedWindowId > 0,
                   bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                       .materializeGhostWindow(_:profileId:reservedWindowId:outcomeCompletion:))) {
                    bridge.materializeGhostWindow(Int32(windowId), profileId: profileId,
                                                  reservedWindowId: Int64(reservedWindowId)) { reported in
                        outcome = reported
                    }
                } else {
                    bridge.materializeGhostWindow(Int32(windowId), profileId: profileId) { reported in
                        outcome = reported
                    }
                }
                timing?.mark("ghost.browser_rebuild.end")
                manager.currentSpawn = nil
                if let failure = SpaceManager.materializeFailure(for: outcome) {
                    let reason: String
                    switch failure {
                    case .recordKept:
                        // Refused with the ghost still parked: put the
                        // bookkeeping back so the next switch materializes again
                        // instead of opening a window beside it. Nothing to put
                        // back if the record had already gone (an invalidation
                        // landing inside the profile load) — which is a refusal
                        // no later switch will reach anyway.
                        if let consumed {
                            manager.reinstateParkedGhost(consumed)
                        }
                        reason = "chromium refused ghost \(windowId) for now"
                    case .recordDropped:
                        reason = "chromium held no ghost \(windowId), the record was stale"
                    }
                    self.failMaterialize(failure, spaceId: spaceId,
                                         reason: reason, completion: completion)
                    return
                }
                self.pendingSpawnSpaceIds.remove(spaceId)
                // Re-assert the slot frame, twice, exactly as the spawn path
                // does after `createBrowser` — and with a stronger reason: the
                // foreign restore rebuilt this window AT THE GHOST'S SAVED
                // BOUNDS (the parked record round-trips
                // CreateSetWindowBoundsCommand), and its remote_cocoa bounds
                // updates land after `registerWindow` applied the inherited
                // frame inside the ctor. Left alone, the reveal can present
                // the window at — or moving through — wherever it sat when it
                // was parked, which reads as the whole window flashing at the
                // wrong place. The deferred re-assert is enqueued here, before
                // the reveal's own one-turn hop, so FIFO ordering runs it
                // ahead of the present. Both are idempotent no-ops once the
                // frame has stuck.
                if let inheritedFrame {
                    self.windowsBySpaceId[spaceId]?.window?.setFrame(inheritedFrame, display: false)
                    DispatchQueue.main.async { [weak self] in
                        self?.windowsBySpaceId[spaceId]?.window?.setFrame(inheritedFrame, display: false)
                    }
                }
                AppLogInfo("[SpaceWindowSlot] materialize(\(spaceId)): window \(windowId) rebuilt live")
                if let live, self.windowsBySpaceId[spaceId] !== live {
                    onDisplaced?(live)
                }
                completion(true)
            }
        }
    }

    /// Ends a failed materialization: writes the one account of it, reports
    /// it to the caller, and releases the repeat gate on the next turn of the
    /// runloop.
    ///
    /// The log line is this failure's whole surface — it used to be an alert.
    /// `reason` says what refused, the consequence table says what that left
    /// behind, and the severity follows the outcome, since a dropped record
    /// is the branch where saved tabs are gone for good. Written here rather
    /// than at the four refusal sites so that one failure stays one line.
    ///
    /// The gate release keeps its one-turn deferral, but the span it covers
    /// is now smaller than the alert's was, deliberately. What it still
    /// covers is the caller's SYNCHRONOUS unwinding out of `completion(false)`
    /// below — `reclaimMintedSlot`, the entry unbind, an un-animated
    /// `onActivationFailed`. What it does NOT cover is the animated leg:
    /// `spawnFailed` mid-slide only marks the switch failed and leaves the
    /// restore to `slideSettled`, which lands after this release. That is the
    /// gate staying inside its own responsibility — "a materialize attempt is
    /// in flight for this Space", which by then is over — rather than growing
    /// a second one. An activation arriving during the land-back is not a
    /// race: `activate` force-settles the in-flight switch through
    /// `verticalSwapCancel` (`SpawnSwitchAnimation.settle`) before it spawns.
    ///
    /// Residue, accepted: the gate is released by Space id, so an account
    /// transition that re-keys the pending-spawn claim inside that turn
    /// (`prepareAccountTransitionPendingWindow`) leaves the destination Space
    /// claimed until a window registers for it. Every asynchronous spawn in
    /// this class releases by id across its own await and carries the same
    /// residue.
    private func failMaterialize(_ outcome: SpaceManager.GhostMaterializeFailure,
                                 spaceId: String,
                                 reason: String,
                                 completion: @escaping (Bool) -> Void) {
        let line = "[SpaceWindowSlot] materialize(\(spaceId)): \(reason); "
            + SpaceManager.GhostMaterializeFailureLog.consequence(for: outcome)
        switch outcome {
        case .recordKept:
            AppLogWarn(line)
        case .recordDropped:
            AppLogError(line)
        }
        completion(false)
        DispatchQueue.main.async { [weak self] in
            self?.pendingSpawnSpaceIds.remove(spaceId)
        }
    }

    // MARK: - Hosted window mode

    /// Returns the slot's shell, creating it on first use. `initialFrame` is
    /// honoured only for a new shell: the frame queued for the arriving window
    /// (spawn inheritance, reopen placement), else the slot's last known
    /// frame, else a centred default.
    /// The frame the shell should open with when the window with `windowId`
    /// is the one creating it: the frame queued for that window (spawn
    /// inheritance, tear-off placement, reopen placement), else nil for the
    /// slot's last known frame. Peeks only — `registerHostedSession` consumes
    /// the queued entry — so the coordinator can create the shell ahead of
    /// the session without losing the placement.
    func initialShellFrame(forWindowId windowId: Int) -> NSRect? {
        pendingFrameByWindowId[windowId] ?? reopenPlacementFrame
    }

    @discardableResult
    func ensureShell(initialFrame: NSRect?, chromiumFrame: NSRect? = nil) -> ShellWindowCoordinator {
        if let shell { return shell }
        // Validate saved placement, but preserve an explicit creation frame.
        let frame = Self.plausibleShellFrame(initialFrame ?? lastKnownFrame) ?? chromiumFrame
        let controller = ShellWindowCoordinator(slot: self, frame: frame)
        shell = controller
        AppLogInfo("[SpaceWindowSlot] shell created frame=\(controller.window.frame)")
        return controller
    }

    private(set) var awaitsInitialChromiumShow = false
    // Unlike a dormant session, a sidebar shell cannot be revealed by
    // Chromium Show(), even after the process has other visible windows.
    private(set) var isAthenaSidebarHidden = false

    var hasAthenaLentTab: Bool {
        windowsBySpaceId.values.contains { controller in
            controller.browserState.tabs.contains(where: { $0.isLentToAthena })
        }
    }

    @MainActor
    @discardableResult
    func revealBorrowedWindowOnReopen() -> Bool {
        guard hasAthenaLentTab, let shell,
              let controller = visibleController ?? windowsBySpaceId.values.first else { return false }
        shell.show()
        presentRequestedSession(controller)
        return true
    }

    func prepareShellForChromiumWindow(windowId: Int, frame: NSRect,
                                       waitsForShow: Bool) -> ShellWindowCoordinator {
        if visibleController == nil, waitsForShow {
            awaitsInitialChromiumShow = true
        }
        return ensureShell(initialFrame: initialShellFrame(forWindowId: windowId),
                           chromiumFrame: frame)
    }

    /// A remembered frame smaller than any usable browser window is a record
    /// of a window that was shrunk by accident, not a placement the user
    /// chose; open at the default size on that origin instead of restoring
    /// the accident.
    static func plausibleShellFrame(_ frame: NSRect?) -> NSRect? {
        guard let frame else { return nil }
        let minimum = NSSize(width: 640, height: 480)
        guard frame.width < minimum.width || frame.height < minimum.height else { return frame }
        var size = ShellWindowCoordinator.defaultContentSize
        var origin = frame.origin
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            size = ShellWindowCoordinator.fittedDefaultSize(in: visible)
            origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
            origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
        }
        return NSRect(origin: origin, size: size)
    }

    /// Why a closing shell stays on screen until its teardown is done: AppKit
    /// owns the way out of a fullscreen Space, and a miniaturized shell is
    /// not on screen to begin with.
    private func earlyHideSkipReason(for shell: ShellWindowCoordinator) -> String? {
        if shellFullScreenTransitionTarget != nil { return "fullscreen transition" }
        if fullscreenTargetDisplayId != nil { return "display move" }
        if shell.window.styleMask.contains(.fullScreen) { return "fullscreen" }
        if shell.window.isMiniaturized { return "miniaturized" }
        return nil
    }

    /// Takes the shell off screen once no member's close is waiting on the
    /// user any more — each is past its beforeunload phase (`.unloading`) or
    /// delete-scheduled (`.gone`) — rather than once the last of them has
    /// been torn down. A member a prompt is holding is not there yet, so a
    /// close that can still be vetoed keeps its shell.
    private func hideShellIfCloseIsCommitted() {
        guard let shellClose = shellCloseTrace, isCascadingSlotClose,
              !hidShellAheadOfTeardown, !hasSpawnInFlight,
              let shell, earlyHideSkipReason(for: shell) == nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              !windowsBySpaceId.isEmpty else { return }
        var unloading = 0
        for controller in windowsBySpaceId.values {
            switch bridge.windowCloseState(forWindowId: Int64(controller.windowId)) {
            case .gone: break
            case .unloading: unloading += 1
            default: return
            }
        }
        hidShellAheadOfTeardown = true
        shell.hideAheadOfTeardown()
        shellClose.log("early hide: no member waits on the user, remaining=\(windowsBySpaceId.count) unloading=\(unloading)")
    }

    /// Closes the shell for good. Called when the slot leaves the registry;
    /// without a shell only the observers and dormant sessions are dropped.
    func closeShellIfPresent(hidingFirstFor shellClose: ShellCloseTrace? = nil) {
        // The sidebar-width subscription retains the shell's sidebar host
        // view, whose resident strips retain this slot: without the explicit
        // teardown neither is ever released.
        invalidate()
        // A close the user asked for leaves the screen before the dormant
        // trees are taken apart, not after.
        if let shellClose, let shell, !isShellHiddenForClose {
            if let reason = earlyHideSkipReason(for: shell) {
                shellClose.log("early hide skipped: \(reason)")
            } else {
                shell.hideForTeardown()
                shellClose.log("orderOut/flush returned")
            }
        }
        discardDormantSessions()
        guard let shell else { return }
        self.shell = nil
        let waitForFullscreen = shellClose != nil && shellFullScreenTransitionTarget != nil
        shell.closeForTeardown(afterFullscreenTransition: waitForFullscreen)
    }

    /// Hosted counterpart of the window-centric tail of `registerWindow`:
    /// decides whether the session is the one the user is about to see,
    /// and presents it — or, for a restored
    /// sibling, keeps its selected tab's load deferred until it is presented.
    private func registerHostedSession(_ controller: SpaceSessionWindowController,
                                       spaceId: String) {
        let timing = hostedSpawnTimings[spaceId]
        timing?.mark("session.register.begin")
        defer { timing?.mark("session.register.end") }
        let pendingFrame = pendingFrameByWindowId.removeValue(forKey: controller.windowId)
            ?? reopenPlacementFrame
        ensureShell(initialFrame: pendingFrame)
        // The Mac half of concealment (alpha, tab-group exclusion) has no
        // window to act on; only the Chromium half — deferring the restored
        // tab's load — still applies to a sibling that is not presented now.
        let concealAsRestoredSibling = pendingRestoreConcealSpaceIds.remove(spaceId) != nil
        // A switch's own spawn is presented the moment it exists: its Swift
        // side (pinned tabs, bookmarks, sidebar) is complete already, and it
        // joins the slide that `activateHosted` started; the normal tabs
        // appear in it as Chromium delivers them, exactly like a warm Space.
        let shouldBecomeVisible = visibleController == nil || spaceId == activeSpaceId
        defer {
            scheduleDormantReconcile()
            manager?.scheduleSpacePrewarm()
        }
        if visibleController === controller {
            // A dormant session the switch presented ahead of its spawn;
            // `attachChromiumWindow` told Chromium it is presented. Nothing
            // to re-present (a slide may still be carrying its view).
            pendingHostedTransition = nil
            Self.setRestoredSiblingConcealedIfSupported(false, windowId: Int64(controller.windowId))
            closeReopenLoadingWindow()
        } else if shouldBecomeVisible {
            let transition = pendingHostedTransition
            pendingHostedTransition = nil
            presentHostedSession(controller, transition: transition)
            closeReopenLoadingWindow()
        } else {
            // `NSWindowController.init(window:)` made this background session
            // the shell's window controller; the responder chain (menu actions
            // implemented on the session) must keep pointing at the presented
            // one.
            shell?.window.windowController = visibleController
            // Resident in the column (hidden) so its first switch starts on
            // the next frame; a turn later, off the registration's own pass.
            DispatchQueue.main.async { [weak controller] in
                controller?.hostSidebarViewInShell()
            }
            if concealAsRestoredSibling {
                restoredSiblingsAwaitingPresent.insert(spaceId)
                Self.setRestoredSiblingConcealedIfSupported(true, windowId: Int64(controller.windowId))
            }
        }
        if let replaced = pendingCloseOnReplacementBySpaceId.removeValue(forKey: spaceId),
           replaced !== controller {
            AppLogInfo("[SpaceWindowSlot] registerHostedSession(\(spaceId)): closing replaced window \(replaced.windowId)")
            if respawnRetiredWindowIds.remove(replaced.windowId) != nil {
                SpaceManager.markWindowRecordsNothingOnClose(
                    windowId: Int64(replaced.windowId), bridge: ChromiumLauncher.sharedInstance().bridge)
            }
            DispatchQueue.main.async {
                replaced.closeChromiumWindow()
            }
        }
        manager?.applyPersistedTheme(to: controller, spaceId: spaceId)
    }

    /// The shell is the window on screen, so it carries the title of
    /// `controller`, the session it presents, which the Dock menu, the Window
    /// menu and Mission Control list: its Browser's (the active tab's), or
    /// the Space name while no tab gives one. A dormant session has no
    /// Browser yet, and in placeholder mode Chromium leaves the closed last
    /// tab's title on the window. `inPlaceholderMode` is passed in because
    /// `BrowserState` publishes that flag before it changes.
    func retitleShell(presenting controller: SpaceSessionWindowController, inPlaceholderMode: Bool) {
        guard let window = shell?.window else { return }
        let title = (inPlaceholderMode ? nil : controller.hostedChromiumWindow?.title)
            ?? manager?.spaces.first(where: { $0.spaceId == controller.spaceId })?.name ?? "Phi"
        // Reassigning the same title still invalidates native titlebar layout.
        guard window.title != title else { return }
        window.title = title
    }

    /// Puts `controller`'s content in the shell and makes it the slot's
    /// visible session. The previous session is concealed first so its
    /// window-level surfaces are gone before the entering one takes them.
    private func presentHostedSession(_ controller: SpaceSessionWindowController,
                                      transition: HostedTransition? = nil) {
        let timing = timingForSpaceSwitch(spaceId: controller.spaceId)
        timing?.mark("presentation.begin")
        guard let shell else {
            transition?.onSwapSettled?()
            return
        }
        // A slide still in flight for another Space (a second switch landed
        // mid-slide, or a cold spawn was superseded) lands first, so the
        // shell shows what `visibleController` says and this switch starts
        // from it.
        // Going back to the Space that slide is leaving turns it around
        // where it is instead: the bands were never at rest to start over from.
        var slideInMotion: HostedBandSlide?
        if let slide = activeHostedBandSlide,
           !slide.accepts(controller), !slide.carries(controller) {
            if let transition, shell.window.isVisible, Self.swapAnimationDuration > 0,
               !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional,
               slide.canReverse(to: controller) {
                slide.reverse(onSwapSettled: transition.onSwapSettled)
                // The forward switch's settle callback ran in there.
                if activeHostedBandSlide === slide, slide.carries(controller) {
                    slideInMotion = slide
                }
            } else {
                slide.settle()
            }
        }
        let previous = visibleController
        let switching = previous != nil && previous !== controller
        let animates = switching && transition != nil && shell.window.isVisible
            && Self.swapAnimationDuration > 0
        let bandSlide = animates
            && !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        // The band slide starts first: both sides are in the window and
        // laid out already, so its first frame can go out before the
        // sessions change hands below.
        if bandSlide, slideInMotion == nil, let previous, let transition {
            if let slide = activeHostedBandSlide, slide.accepts(controller) {
                // Started ahead of the spawn; the seeded session joins the
                // slide in flight.
                slide.attachEntering(controller)
                slideInMotion = slide
            } else if let slide = beginHostedBandSlide(leaving: previous,
                                                       enteringSpaceId: controller.spaceId,
                                                       direction: transition.direction,
                                                       onSwapSettled: transition.onSwapSettled) {
                slide.attachEntering(controller)
                slideInMotion = slide
            }
        }
        if switching {
            // The leaving view stays in the shell while the slide runs; the
            // entering view is added above it (or, for the vertical band
            // slide, its resident sidebar band slides in).
            previous?.concealFromShell(removingView: false, deferringChromium: animates)
        }
        timing?.mark("leaving.conceal.end")
        AppLogInfo("[SpaceWindowSlot] present \(controller.spaceId): previous=\(previous?.spaceId ?? "nil") switching=\(switching) transition=\(transition != nil) animates=\(animates) bandSlide=\(bandSlide) duration=\(Self.swapAnimationDuration)")
        timing?.mark("session.present.begin")
        controller.presentInShell(installingView: !bandSlide, completing: !animates, deferringChromium: animates)
        timing?.mark("session.present.end")
        if animates {
            // The switch's first frame goes out before Chromium hears about
            // it: both round trips (the leaving Browser un-presented, the
            // entering one presented and activated) run one turn later, in
            // this order, so Chromium never sees two presented in the shell.
            // Skipped for a side the user has switched again meanwhile.
            DispatchQueue.main.async { [weak previous, weak controller] in
                timing?.mark("chromium.visibility.begin")
                previous?.pushConcealmentToChromium()
                timing?.mark("chromium.conceal.end")
                controller?.pushPresentationToChromium()
                timing?.mark("chromium.present.end")
                if timing?.presentationFinished == true { timing?.flush() }
            }
        }
        visibleController = controller
        restoredSiblingsAwaitingPresent.remove(controller.spaceId)
        retitleShell(presenting: controller,
                     inPlaceholderMode: controller.browserState.isInPlaceholderMode)
        Self.setRestoredSiblingConcealedIfSupported(false, windowId: Int64(controller.windowId))
        if !awaitsInitialChromiumShow && !isAthenaSidebarHidden {
            if shell.window.isMiniaturized {
                shell.window.deminiaturize(nil)
            }
            if !shell.window.isVisible {
                shell.show()
                applyPendingRestoreFullScreen(activeWindow: shell.window)
            } else if !shell.window.isKeyWindow {
                shell.window.makeKeyAndOrderFront(nil)
            }
        }
        timing?.mark("shell.show.end")
        AppLogInfo("[SpaceWindowSlot] presented \(controller.spaceId) window=\(controller.windowId) shellFrame=\(shell.window.frame)")
        if switching, let previous {
            if animates, let transition {
                if bandSlide {
                    if slideInMotion == nil {
                        // Nothing to slide (no band on screen): present at once.
                        controller.installSessionViewInShell()
                        previous.removeSessionViewFromShell()
                        controller.completePresentationInShell()
                        transition.onSwapSettled?()
                    }
                } else {
                    performHostedTwoViewSlide(entering: controller,
                                              leaving: previous,
                                              direction: transition.direction,
                                              onSwapSettled: transition.onSwapSettled)
                }
            } else {
                previous.removeSessionViewFromShell()
                transition?.onSwapSettled?()
            }
        } else {
            transition?.onSwapSettled?()
        }
    }

    /// The hosted switch: a warm Space is presented at once; a cold one is
    /// spawned hidden and presented by its registration. Either way the
    /// entering view slides in live over the leaving one when `animated`.
    private func activateHosted(spaceId: String,
                                animated: Bool,
                                direction: SwapDirection,
                                onActivationFailed: (() -> Void)?,
                                onSwapSettled: (() -> Void)?) {
        let timing = timingForSpaceSwitch(spaceId: spaceId)
        timing?.mark("hosted.begin")
        // An empty slot has nothing to slide from, and on the cold path a
        // transition would settle inside the window's registration, ahead of
        // the spawn's seed: a caller that puts a page in the window there
        // (a Kiosk moved into a fresh window) is still unknown to
        // `BrowserState`, so the seed lands on top and takes focus. Without
        // a transition the cold path settles after the seed; the live and
        // dormant paths settle at once from an empty slot either way.
        let transition: HostedTransition? = animated && visibleController != nil
            ? HostedTransition(direction: direction, onSwapSettled: onSwapSettled)
            : nil
        if windowsBySpaceId[spaceId] == nil, dormantSessionsBySpaceId[spaceId] == nil {
            MainActor.assumeIsolated {
                timing?.mark("spare.adopt.begin")
                manager?.adoptPrewarmedIncognitoContent(spaceId: spaceId, in: self)
                timing?.mark("spare.adopt.end")
            }
        }
        if let target = windowsBySpaceId[spaceId] {
            timing?.preparation = "live"
            timing?.mark("target.live")
            var emptyLiveSpaceOpensOmniBox = false
            if target.browserState.tabs.isEmpty,
               manager?.windowIdsAwaitingRestoredTabs.contains(target.windowId) != true,
               !MainActor.assumeIsolated({
                   AgentSpaceManager.shared.isAgentSpace(spaceId)
               }) {
                timing?.mark("live.initial_tab.begin")
                // Same rule as the spawn seed: a new tab is auto-created only
                // under the New Tab Page "New tab behavior". Under Omnibox the
                // window stays (or is put) in placeholder mode and the omnibox
                // opens over it once the Space is presented.
                if let bridge = ChromiumLauncher.sharedInstance().bridge,
                   Self.emptyWindowOpensOmniBox(bridge: bridge, windowId: Int64(target.windowId)) {
                    emptyLiveSpaceOpensOmniBox = true
                    MainActor.assumeIsolated {
                        target.browserState.hidePlaceholderPage()
                    }
                    AppLogInfo("[SpaceWindowSlot] activate(\(spaceId)): empty live Space opens the omnibox, no seed tab")
                } else {
                    target.browserState.createQuickLookupTab()
                }
                timing?.mark("live.initial_tab.end")
            }
            if visibleController === target {
                presentHostedSession(target)
                onSwapSettled?()
            } else {
                presentHostedSession(target, transition: transition)
                if transition == nil {
                    onSwapSettled?()
                }
            }
            if emptyLiveSpaceOpensOmniBox {
                // Opens now when the session is already on screen; otherwise
                // marks the omnibox as owed and `completePresentationInShell`
                // opens it.
                target.openOmniBoxForEmptyWindowIfConfigured()
            }
            return
        }
        // A dormant session is the warm case for everything the Mac side
        // owns: present it now, complete, and spawn its Browser under the
        // window id it was built with. Chromium's tabs land in it as they
        // are created, as for a warm Space.
        if let dormant = dormantSessionsBySpaceId[spaceId] {
            if timing?.preparation != "spare_hit" { timing?.preparation = "dormant" }
            timing?.mark("target.dormant")
            // `onSwapSettled` callers act on the target's Browser (move a tab
            // into it, report the opened window), which a dormant session only
            // gets once the spawn below lands: settle when both the
            // presentation and the spawn are done.
            var settlesAwaited = 2
            let settleOnce: () -> Void = {
                settlesAwaited -= 1
                if settlesAwaited == 0 { onSwapSettled?() }
            }
            let previous = visibleController
            if visibleController === dormant {
                presentHostedSession(dormant)
                settleOnce()
            } else {
                let dormantTransition = transition.map {
                    HostedTransition(direction: $0.direction, onSwapSettled: settleOnce)
                }
                presentHostedSession(dormant, transition: dormantTransition)
                if dormantTransition == nil {
                    settleOnce()
                }
            }
            // One turn later: the switch's first frame goes out before the
            // Browser is created (a synchronous bridge call that costs tens
            // of milliseconds), which the slide does not need.
            let reservedWindowId = dormant.windowId
            DispatchQueue.main.async { [weak self, weak dormant, weak previous] in
                self?.spawnHostedSession(spaceId: spaceId,
                                         reservedWindowId: reservedWindowId,
                                         timing: timing,
                                         onActivationFailed: { [weak self, weak dormant, weak previous] in
                                             if self?.pendingSpawnSpaceIds.contains(spaceId) == true {
                                                 // A repeat while the first spawn is in flight:
                                                 // this call's spawn never lands, so settle on the
                                                 // presentation alone, as before.
                                                 settleOnce()
                                             } else if let self, let dormant, let previous,
                                                dormant.isDormant,
                                                self.visibleController === dormant,
                                                self.activeSpaceId == spaceId,
                                                self.windowsBySpaceId[previous.spaceId] === previous {
                                                 // The spawn failed for good: don't leave a session
                                                 // with no Browser on screen when the Space it
                                                 // replaced is still live.
                                                 AppLogWarn("[SpaceWindowSlot] dormant spawn of \(spaceId) failed; returning to \(previous.spaceId)")
                                                 self.activeSpaceId = previous.spaceId
                                                 self.manager?.persistActiveSpaceId(previous.spaceId)
                                                 self.presentHostedSession(previous)
                                             }
                                             onActivationFailed?()
                                         },
                                         onSpawned: { _ in settleOnce() })
            }
            return
        }
        if timing?.preparation != "spare_miss" { timing?.preparation = "cold" }
        timing?.mark("target.cold")
        // Arm the transition before spawning. Keep the outgoing content
        // stationary until registration supplies the incoming native band;
        // pinned tabs, bookmarks and New Tab can then slide in together.
        var coldSlide: HostedBandSlide?
        if let transition, let previous = visibleController,
           !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional {
            coldSlide = beginHostedBandSlide(leaving: previous,
                                             enteringSpaceId: spaceId,
                                             direction: transition.direction,
                                             onSwapSettled: transition.onSwapSettled)
        }
        pendingHostedTransition = transition
        // Let the current frame finish before the synchronous spawn. Both
        // callbacks touch only this switch's own slide and transition: a
        // later switch may have replaced them by the time the spawn ends.
        DispatchQueue.main.async { [weak self, weak coldSlide] in
            guard let self else { return }
            self.spawnHostedSession(spaceId: spaceId,
                                    timing: timing,
                                    onActivationFailed: { [weak self, weak coldSlide] in
                                        if let transition, self?.pendingHostedTransition === transition {
                                            self?.pendingHostedTransition = nil
                                        }
                                        coldSlide?.fail()
                                        onActivationFailed?()
                                    },
                                    onSpawned: { [weak self] registered in
                                        guard let self else { return }
                                        // The registration presented the session and
                                        // consumed the transition; if it did not (the
                                        // active Space moved on meanwhile), nothing is
                                        // owed beyond settling.
                                        if let transition, self.pendingHostedTransition === transition {
                                            self.pendingHostedTransition = nil
                                            coldSlide?.settle()
                                            onSwapSettled?()
                                        } else if transition == nil {
                                            onSwapSettled?()
                                        }
                                    })
        }
    }

    /// One independently presentable session for a signed Athena sidebar.
    /// The caller already loaded the exact regular or Incognito Space profile.
    /// Leave the Browser empty until the caller checks its returned identity.
    @MainActor
    func spawnSidebarBrowser(space: Space, bridge: PhiChromiumBridgeProtocol) -> [String: Any]? {
        guard let manager, manager.currentSpawn == nil, manager.acceptsStoreAction(),
              manager.spaces.contains(where: { $0 === space }), windowsBySpaceId.isEmpty,
              activeSpaceId == space.spaceId, !isAwaitingSpawnedWindow else { return nil }
        let incognito = SpaceManager.isIncognitoSpaceId(space.spaceId)
        isAthenaSidebarHidden = true
        awaitsInitialChromiumShow = true
        manager.currentSpawn = SpaceManager.SpawnContext(slot: self, spaceId: space.spaceId, inheritedFrame: nil)
        defer { manager.currentSpawn = nil }
        // Regular hidden windows used by ordinary Spaces are restorable.
        // Only this dedicated creation path may opt out of session tracking.
        let result = incognito
            ? bridge.createIncognitoAthenaSidebar?()
            : bridge.createAthenaSidebar?(profileId: space.profileId)
        guard let result,
              let id = result["windowId"] as? NSNumber else { return nil }
        if !contains(windowId: id.intValue) {
            pendingSpawnSpaceIdByWindowId[id.intValue] = space.spaceId
        }
        return result
    }

    /// Spawns a Space's Chromium window WITHOUT surfacing or activating it.
    /// Reuses the same spawn primitives as `activate` (the pendingSpawn
    /// gate, `ensureProfileLoaded`, the `currentSpawn` attribution the
    /// coordinator claims, and the immediate quick-lookup-tab seed), but skips the
    /// activeSpaceId flip, persistActiveSpaceId, swap animation, and orderOut —
    /// the window is created hidden, which Chromium never Show()s, so it stays
    /// ordered out until the user switches to its Space. `browserType` picks
    /// the window: `.agentSpace` (the default — an agent Space's window,
    /// through `createAgentBrowser`) or `.normal` (a user Space's ordinary
    /// window, the background half of `SpaceManager.openWindow`; it inherits
    /// the slot's frame so it lands where the slot sits when it is later
    /// surfaced). `completion` receives the new windowId (or nil on failure).
    func spawnHiddenWindow(forSpaceId spaceId: String,
                           browserType: ChromiumBrowserType = .agentSpace,
                           completion: @escaping (Int?) -> Void) {
        guard let manager else { completion(nil); return }
        if pendingSpawnSpaceIds.contains(spaceId) {
            AppLogInfo("[SpaceWindowSlot] spawnHiddenWindow(\(spaceId)): spawn already in flight")
            completion(nil)
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            AppLogWarn("[SpaceWindowSlot] spawnHiddenWindow cannot spawn: bridge unavailable")
            completion(nil)
            return
        }
        let targetProfileId = manager.spaces.first(where: { $0.spaceId == spaceId })?.profileId
        let inheritedFrame = browserType == .normal
            ? resolveInheritedFrame(from: visibleController) : nil
        if browserType == .normal, visibleController == nil {
            // An empty slot would present the registered session and show its
            // shell; a hidden spawn must not surface anything. The caller
            // reveals the shell behind the user's windows
            // (`orderBackSpawnedWindow`) or leaves it for a later switch.
            awaitsInitialChromiumShow = true
        }
        // Only an agent spawn can take the prewarmed agent spare.
        let preparedSession: SpaceSessionWindowController? = browserType == .agentSpace
            ? MainActor.assumeIsolated { manager.adoptPrewarmedAgentContent(spaceId: spaceId, in: self) }
            : nil
        let failSpawn: () -> Void = { [weak self, weak preparedSession] in
            self?.pendingSpawnSpaceIds.remove(spaceId)
            if let self, let preparedSession,
               self.dormantSessionsBySpaceId[spaceId] === preparedSession {
                self.dormantSessionsBySpaceId.removeValue(forKey: spaceId)
                preparedSession.discardDormant()
            }
            completion(nil)
        }

        let spawn: () -> Void = { [weak self, weak manager] in
            guard let self, let manager, manager.acceptsStoreAction(),
                  manager.spaces.contains(where: { $0.spaceId == spaceId && $0.profileId == targetProfileId })
            else { failSpawn(); return }
            manager.currentSpawn = SpaceManager.SpawnContext(
                slot: self,
                spaceId: spaceId,
                inheritedFrame: inheritedFrame
            )
            let dict: [String: Any]?
            if let preparedSession {
                dict = bridge.createBrowser(withWindowType: .agentSpace, profileId: targetProfileId,
                    hidden: true, reservedWindowId: Int64(preparedSession.windowId))
            } else if browserType == .agentSpace {
                dict = bridge.createAgentBrowser(withProfileId: targetProfileId)
            } else {
                dict = bridge.createBrowser(withWindowType: browserType,
                                            profileId: targetProfileId,
                                            hidden: true)
            }
            manager.currentSpawn = nil
            guard let dict else {
                AppLogWarn("[SpaceWindowSlot] spawnHiddenWindow(\(spaceId)): createBrowser(\(browserType.rawValue)) returned nil")
                failSpawn()
                return
            }
            guard let windowIdNumber = dict["windowId"] as? NSNumber else {
                AppLogWarn("[SpaceWindowSlot] spawnHiddenWindow(\(spaceId)): createBrowser(\(browserType.rawValue)) returned no windowId")
                failSpawn()
                return
            }
            let id = windowIdNumber.intValue
            if !self.contains(windowId: id),
               self.pendingSpawnSpaceIdByWindowId[id] == nil {
                self.pendingSpawnSpaceIdByWindowId[id] = spaceId
            }
            // Same re-assert as `activate`'s spawn: Chromium's WindowSizer
            // can snap the fresh window back to its creation bounds after
            // `registerWindow` applied the inherited frame in the ctor.
            if let inheritedFrame {
                self.windowsBySpaceId[spaceId]?.window?.setFrame(inheritedFrame, display: false)
            }
            // The agent drives navigation itself, but seed a quick-lookup tab
            // so the window has a live tab for the runtime to bind to —
            // immediately: session restore can never repopulate this window
            // (agent browsers set omit_from_session_restore, and the bridge
            // suppresses restore around the spawn call itself), so there is no
            // burst to defer past. The old 0.6s defer only delayed the runtime
            // — and its slot-local `windowsBySpaceId` re-check silently skipped
            // the seed whenever the map had changed underneath it in the
            // meantime. Chromium neither activates a hidden window on tab
            // creation nor asks for it to be presented
            // (TabsProxy::NewQuickLookupTab), so this cannot front the window
            // or switch to its Space either.
            bridge.createQuickLookupTab(withWindowId: windowIdNumber.int64Value,
                                        customGuid: nil)
            completion(id)
        }

        pendingSpawnSpaceIds.insert(spaceId)
        if let pid = targetProfileId, !pid.isEmpty {
            bridge.ensureProfileLoaded(pid) { success in
                guard success else {
                    AppLogWarn("[SpaceWindowSlot] spawnHiddenWindow: ensureProfileLoaded failed for \(pid)")
                    failSpawn()
                    return
                }
                spawn()
            }
        } else {
            spawn()
        }
    }

    /// Cold path of the hosted switch. Mirrors `activate`'s spawn leg without
    /// the animation and reveal machinery: the window is created hidden, the
    /// registration inside `createBrowser` presents it (`activeSpaceId` was
    /// flipped before), and the first tab is seeded afterwards.
    private var hostedSpawnTimings: [String: SpaceSwitchTiming] = [:]

    /// Generation of the latest hosted spawn attempt per Space, bumped when an
    /// attempt claims `pendingSpawnSpaceIds` in `spawnHostedSession` and when
    /// `abandonStalledSpawn` gives a stalled attempt up. An attempt whose
    /// profile load calls back after its generation moved on creates no
    /// window and leaves the mark alone. A window of an abandoned attempt that
    /// registers anyway is queued for close by `registerWindow`'s replace path.
    private var hostedSpawnGenerationBySpaceId: [String: Int] = [:]

    /// The latest hosted spawn attempt's generation for `spaceId` (0 before
    /// the first attempt).
    func hostedSpawnGeneration(for spaceId: String) -> Int {
        hostedSpawnGenerationBySpaceId[spaceId] ?? 0
    }

    /// Gives up a spawn of `spaceId` that is marked in flight but stalled (its
    /// profile load never called back or its window never registered): the
    /// in-flight mark is removed so a new attempt can claim it, and the
    /// generation moves on so the stalled attempt's late callback creates
    /// nothing. Only the pairing reset's retry calls it.
    func abandonStalledSpawn(for spaceId: String) {
        guard pendingSpawnSpaceIds.remove(spaceId) != nil else { return }
        hostedSpawnGenerationBySpaceId[spaceId, default: 0] += 1
        AppLogInfo("[SpaceWindowSlot] abandonStalledSpawn(\(spaceId)): stalled spawn given up; generation \(hostedSpawnGenerationBySpaceId[spaceId] ?? 0)")
    }

    func timingForHostedSpawn(spaceId: String) -> SpaceSwitchTiming? {
        hostedSpawnTimings[spaceId]
    }

    /// Whether a freshly spawned, empty window should open the omnibox instead
    /// of being seeded with a new tab: the "New tab behavior" setting is
    /// Omnibox AND Chromium put the window into placeholder mode (which it
    /// refuses for windows that cannot hold one, e.g. Incognito — those keep
    /// the seed tab). A new tab is auto-created only under New Tab Page.
    static func emptyWindowOpensOmniBox(bridge: PhiChromiumBridgeProtocol, windowId: Int64) -> Bool {
        guard !PhiPreferences.GeneralSettings.openNewTabPageOnCmdT.loadValue(),
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol
                  .enterPlaceholderModeIfEmpty(forWindowId:))) else {
            return false
        }
        return bridge.enterPlaceholderModeIfEmpty(forWindowId: windowId)
    }

    private func spawnHostedSession(spaceId: String,
                                    reservedWindowId: Int = 0,
                                    timing: SpaceSwitchTiming? = nil,
                                    onActivationFailed failure: (() -> Void)?,
                                    onSpawned completion: @escaping (SpaceSessionWindowController) -> Void) {
        timing?.mark("spawn.deferred_entry")
        let finishTiming = { [weak self] in
            if self?.hostedSpawnTimings[spaceId] === timing {
                self?.hostedSpawnTimings.removeValue(forKey: spaceId)
            }
            timing?.flush()
        }
        let onActivationFailed: (() -> Void)? = {
            timing?.mark("spawn.failed_or_superseded")
            finishTiming()
            failure?()
        }
        let onSpawned: (SpaceSessionWindowController) -> Void = { controller in
            timing?.mark("spawn.complete")
            completion(controller)
            finishTiming()
        }
        guard let manager else {
            onActivationFailed?()
            return
        }
        // Both callers spawn only for a Space with no window, a turn before
        // this runs. A window registered in that turn came from a second
        // activation whose profile was loaded, so its spawn registered
        // synchronously; spawning again would replace that window in
        // `registerWindow` and close it with whatever was just moved into it.
        if let registered = windowsBySpaceId[spaceId] {
            AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): window \(registered.windowId) already registered, not spawning again")
            if activeSpaceId == spaceId {
                onSpawned(registered)
            } else {
                onActivationFailed?()
            }
            return
        }
        if pendingSpawnSpaceIds.contains(spaceId) {
            AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): spawn already in flight, ignoring repeat")
            onActivationFailed?()
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            AppLogWarn("[SpaceWindowSlot] spawnHostedSession cannot spawn: bridge unavailable")
            onActivationFailed?()
            return
        }
        hostedSpawnTimings[spaceId] = timing
        if let ghostWindowId = manager.parkedGhostWindowId(forSpaceId: spaceId, in: self) {
            timing?.mark("ghost.materialize.begin")
            AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): materializing ghost \(ghostWindowId) reserved=\(reservedWindowId)")
            materializeParkedGhost(windowId: ghostWindowId, spaceId: spaceId,
                                   reservedWindowId: reservedWindowId) { [weak self] success in
                guard let self else { return }
                guard success, let registered = self.windowsBySpaceId[spaceId],
                      self.activeSpaceId == spaceId else {
                    onActivationFailed?()
                    return
                }
                onSpawned(registered)
            }
            return
        }
        let targetProfileId = manager.spaces.first(where: { $0.spaceId == spaceId })?.profileId
        let isIncognitoSpace = SpaceManager.isIncognitoSpaceId(spaceId)
        let previous = visibleController
        let inheritedFrame = resolveInheritedFrame(from: previous)
        let generation = hostedSpawnGeneration(for: spaceId) + 1
        let spawn: () -> Void = { [weak self, weak previous, weak manager] in
            guard let self else {
                onActivationFailed?()
                return
            }
            guard self.hostedSpawnGeneration(for: spaceId) == generation else {
                AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): attempt \(generation) abandoned; not creating a window")
                onActivationFailed?()
                return
            }
            manager?.currentSpawn = SpaceManager.SpawnContext(
                slot: self,
                spaceId: spaceId,
                inheritedFrame: inheritedFrame
            )
            timing?.mark("browser.create.begin")
            let dict = bridge.createBrowser(withWindowType: isIncognitoSpace ? .incognitoSpace : .normal,
                                            profileId: isIncognitoSpace ? nil : targetProfileId,
                                            hidden: true,
                                            reservedWindowId: Int64(reservedWindowId))
            timing?.mark("browser.create.end")
            manager?.currentSpawn = nil
            guard let dict, let windowIdNumber = dict["windowId"] as? NSNumber else {
                AppLogWarn("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): createBrowser returned no window")
                self.pendingSpawnSpaceIds.remove(spaceId)
                onActivationFailed?()
                return
            }
            let id = windowIdNumber.intValue
            AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): reserved=\(reservedWindowId) created=\(id)")
            if !self.contains(windowId: id) {
                if self.pendingSpawnSpaceIdByWindowId[id] == nil {
                    self.pendingSpawnSpaceIdByWindowId[id] = spaceId
                }
            }
            timing?.mark("initial_tab.seed.begin")
            if self.windowsBySpaceId[spaceId]?.browserState.tabs.isEmpty != false {
                if let reopenURLs = manager?.consumePendingProfileChangeReopenURLs(
                    forSpaceId: spaceId,
                    profileId: targetProfileId
                ), !reopenURLs.isEmpty {
                    AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): replaying \(reopenURLs.count) captured tab(s)")
                    for (index, url) in reopenURLs.enumerated() {
                        bridge.createNewTab(withUrl: url,
                                            windowId: windowIdNumber.int64Value,
                                            customGuid: nil,
                                            focusAfterCreate: index == 0)
                    }
                } else if SpaceWindowSlot.emptyWindowOpensOmniBox(bridge: bridge,
                                                                  windowId: windowIdNumber.int64Value) {
                    // Omnibox "New tab behavior": no seed tab. The window
                    // starts in placeholder mode and the session opens the
                    // omnibox once it is presented
                    // (`openOmniBoxForEmptyWindowIfConfigured`).
                    AppLogInfo("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): empty Space opens the omnibox, no seed tab")
                } else {
                    if let state = self.windowsBySpaceId[spaceId]?.browserState,
                       state.isIncognito {
                        state.enqueueNativeNTP()
                    }
                    bridge.createQuickLookupTab(withWindowId: windowIdNumber.int64Value,
                                                customGuid: nil)
                }
            }
            timing?.mark("initial_tab.seed.end")
            guard let registered = self.windowsBySpaceId[spaceId] else {
                AppLogWarn("[SpaceWindowSlot] spawnHostedSession(\(spaceId)): window \(id) not registered synchronously")
                onActivationFailed?()
                return
            }
            guard self.activeSpaceId == spaceId else {
                onActivationFailed?()
                return
            }
            onSpawned(registered)
        }
        pendingSpawnSpaceIds.insert(spaceId)
        hostedSpawnGenerationBySpaceId[spaceId] = generation
        timing?.mark("profile.load.begin")
        if isIncognitoSpace {
            bridge.ensureIncognitoSpaceProfileLoaded { [weak self] success in
                timing?.mark(success ? "profile.load.ready" : "profile.load.failed")
                guard success else {
                    AppLogWarn("[SpaceWindowSlot] ensureIncognitoSpaceProfileLoaded failed; not spawning")
                    // An abandoned attempt must not clear a newer attempt's mark.
                    if self?.hostedSpawnGeneration(for: spaceId) == generation {
                        self?.pendingSpawnSpaceIds.remove(spaceId)
                    }
                    onActivationFailed?()
                    return
                }
                spawn()
            }
        } else if let pid = targetProfileId, !pid.isEmpty {
            bridge.ensureProfileLoaded(pid) { [weak self] success in
                timing?.mark(success ? "profile.load.ready" : "profile.load.failed")
                guard success else {
                    AppLogWarn("[SpaceWindowSlot] ensureProfileLoaded failed for \(pid); not spawning")
                    if self?.hostedSpawnGeneration(for: spaceId) == generation {
                        self?.pendingSpawnSpaceIds.remove(spaceId)
                    }
                    onActivationFailed?()
                    return
                }
                spawn()
            }
        } else {
            timing?.mark("profile.load.skipped")
            spawn()
        }
    }

    // MARK: - Dormant sessions

    func registerDormantSession(_ controller: SpaceSessionWindowController, for spaceId: String) {
        if let existing = dormantSessionsBySpaceId[spaceId], existing !== controller {
            existing.discardDormant()
        }
        dormantSessionsBySpaceId[spaceId] = controller
    }

    /// The dormant session whose reserved window id a spawned Browser
    /// carries, if any.
    func dormantSession(forWindowId windowId: Int) -> SpaceSessionWindowController? {
        dormantSessionsBySpaceId.values.first { $0.windowId == windowId }
    }

    private var dormantReconcileScheduled = false

    /// Coalesces reconciles onto the next runloop turn: registrations and
    /// Space-list changes arrive in bursts, and the trees are built off the
    /// switch's own turn.
    func scheduleDormantReconcile() {
        guard !dormantReconcileScheduled else { return }
        dormantReconcileScheduled = true
        // Long enough for a launch restore's window burst to land, so the
        // sessions built here are the ones the restore did not bring back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.dormantReconcileScheduled = false
            self.reconcileDormantSessions()
        }
    }

    /// Gives every user Space this slot presents a session: a live one if
    /// its window exists, a dormant one otherwise. Drops dormant sessions
    /// whose Space left the slot or changed profile. Waits for a session
    /// restore to settle, since restored windows arrive with their own ids.
    func reconcileDormantSessions() {
        guard let manager, let shell, !manager.isSessionRestoreInFlight,
              visibleController != nil,
              let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.reserveWindowId)) else { return }
        // A claimed incognito/agent tree is already a real, requested Space.
        // Keep it while its asynchronous profile/Browser startup is pending;
        // do not prepare every other ephemeral Space in every shell.
        let claimedEphemeralSpaces = manager.spaces.filter {
            (SpaceManager.isIncognitoSpaceId($0.spaceId) || $0.isAgentSpace)
                && dormantSessionsBySpaceId[$0.spaceId] != nil
        }
        let wanted = (manager.userSpaces + claimedEphemeralSpaces).filter {
            presents($0) && windowsBySpaceId[$0.spaceId] == nil
        }
        let wantedIds = Set(wanted.map(\.spaceId))
        var droppedPresented = false
        for (spaceId, session) in dormantSessionsBySpaceId
        where !wantedIds.contains(spaceId) || session.profileId != wanted.first(where: { $0.spaceId == spaceId })?.profileId {
            if activeHostedBandSlide?.carries(session) == true || visibleController === session {
                activeHostedBandSlide?.cancelInteractive()
            }
            dormantSessionsBySpaceId.removeValue(forKey: spaceId)
            AppLogInfo("[SpaceWindowSlot] dropping dormant session \(session.windowId) for \(spaceId)")
            if visibleController === session {
                visibleController = nil
                droppedPresented = true
            }
            session.discardDormant()
        }
        defer {
            // The shell was showing the dormant session just dropped (its Space
            // changed profile before its Browser arrived). Nothing else would
            // re-present — the guard above now refuses every later reconcile —
            // so the shell stayed blank. Surface the active Space again through
            // the ordinary switch, which spawns its Browser.
            if droppedPresented, visibleController == nil,
               let spaceId = activeSpaceId ?? windowsBySpaceId.keys.first {
                AppLogInfo("[SpaceWindowSlot] presented dormant session dropped; re-presenting \(spaceId)")
                activate(spaceId: spaceId, animated: false)
            }
        }
        for space in wanted where dormantSessionsBySpaceId[space.spaceId] == nil
            && !pendingSpawnSpaceIds.contains(space.spaceId) {
            let reserved = Int(bridge.reserveWindowId())
            guard reserved > 0 else { continue }
            let session = MainActor.assumeIsolated {
                SpaceSessionWindowController(
                    window: shell.window,
                    windowId: reserved,
                    browserType: .normal,
                    profileId: space.profileId,
                    spaceId: space.spaceId,
                    slot: self,
                    dormant: true
                )
            }
            session.warmUpDormantTree()
            AppLogInfo("[SpaceWindowSlot] dormant session \(reserved) built for \(space.spaceId)")
        }
    }

    /// Slot teardown: dormant sessions have no Chromium window to close.
    func discardDormantSessions() {
        let sessions = Array(dormantSessionsBySpaceId.values)
        dormantSessionsBySpaceId.removeAll()
        for session in sessions {
            if visibleController === session {
                visibleController = nil
            }
            session.discardDormant()
        }
    }

    /// Hosted counterpart of `unregisterWindow`'s decision tail. A session
    /// closing while presented is the user closing the window (or the last
    /// tab): every other session is closed through Chromium and the shell goes
    /// with the last one. A tab-driven close with a viable sibling hands off
    /// to it instead. A background session closing is just dropped.
    private func unregisterHostedSession(_ controller: SpaceSessionWindowController,
                                         spaceId: String,
                                         wasVisible: Bool,
                                         isTabDriven: Bool) {
        if wasVisible {
            // No `setPresented:NO` for a Browser that is closing: this runs
            // inside its own window's willClose, and Chromium's unpresent
            // (tab fullscreen exit, toolbar popup teardown) would reach into a
            // BrowserView mid-teardown for a presentation that dies with it.
            controller.concealFromShell(deferringChromium: true)
            visibleController = nil
        } else {
            controller.leaveShell()
        }
        let siblingWithTabs = (wasVisible && isTabDriven) ? firstSiblingWithTabs() : nil
        if let siblingWithTabs {
            AppLogInfo("[SpaceWindowSlot] tab-driven close of \(spaceId); switching to sibling \(siblingWithTabs)")
            activate(spaceId: siblingWithTabs)
        } else if wasVisible, !windowsBySpaceId.isEmpty {
            AppLogInfo("[SpaceWindowSlot] window-driven close of \(spaceId); cascading \(windowsBySpaceId.count) sibling(s) via Chromium")
            isCascadingSlotClose = true
            cascadeCloseRemainingWindows()
        }
        if windowsBySpaceId.isEmpty, !presentsDormantSession {
            closeReopenLoadingWindow()
            manager?.removeSlot(self)
        }
    }

    /// The shell shows a dormant session whose Browser is still on its way
    /// (a cold switch's spawn in flight). The live-session map says nothing
    /// about it, so a background session closing or being evicted must not
    /// read that map's emptiness as "the slot is done" and close the shell
    /// under the Space the user is looking at.
    private var presentsDormantSession: Bool {
        visibleController?.isDormant == true
    }

    /// Whether a presentation request is dropped because the Space came back
    /// with a restore and was never shown. Chromium shows such a window without
    /// activating it for as long as it is marked concealed; an activating
    /// request means it put a closed tab back there for the user to look at.
    static func dropsPresentRequest(awaitsFirstPresent: Bool, activating: Bool) -> Bool {
        awaitsFirstPresent && !activating
    }

    /// Only the original session's authenticated return may reveal this shell.
    @MainActor
    func returnSidebarSession(_ controller: SpaceSessionWindowController) -> Bool {
        guard EmbeddedTabReturn.permits(self, controller) else { return false }
        // Both roles clear the private-host marker. Chromium alone decides
        // whether the promoted window may participate in session restore.
        guard ChromiumLauncher.sharedInstance().bridge?.promoteAthenaSidebar?(
            windowId: Int64(controller.windowId)) == true else { return false }
        isAthenaSidebarHidden = false
        manager?.hasEverHostedSlotWindow = true
        presentRequestedSession(controller)
        manager?.persistSlotsSnapshot()
        return true
    }

    /// Chromium asked for `controller`'s window on screen. Switches to its
    /// Space when it is a background session, then fronts the shell and the
    /// app — what an activating Show() of a real window did.
    func presentRequestedSession(_ controller: SpaceSessionWindowController, activate shouldActivate: Bool = true) {
        guard !isAthenaSidebarHidden, windowsBySpaceId[controller.spaceId] === controller else { return }
        if Self.dropsPresentRequest(
            awaitsFirstPresent: restoredSiblingsAwaitingPresent.contains(controller.spaceId),
            activating: shouldActivate) {
            AppLogInfo("[SpaceWindowSlot] presentRequestedSession(\(controller.spaceId)) dropped: restored sibling not yet surfaced")
            return
        }
        // Inactive shows may surface the initial session, never a background
        // Space. Restore emits inactive shows for every concealed sibling.
        guard shouldActivate || visibleController === controller else { return }
        // A switch requested while an activation runs is Chromium answering
        // that activation's own work — the initial tab of an empty live Space
        // shows its window — before the activation has presented the Space.
        // Following it re-enters the activation, which seeds another tab.
        // A cascade's `beforeunload` show is still adopted below.
        if isPerformingActivate, !isCascadingSlotClose, visibleController !== controller {
            AppLogInfo("[SpaceWindowSlot] presentRequestedSession(\(controller.spaceId)) dropped: activation in progress")
            return
        }
        if isCascadingSlotClose, visibleController !== controller {
            // Mid-cascade the only Chromium show is a `beforeunload` prompt
            // (Chromium activates its tab, then parents the dialog to the
            // Browser the shell presents). Dropping it left the prompt with
            // nowhere to appear and the cascade waiting on it forever.
            adoptSessionForDisplayDuringCascade(controller)
        } else if visibleController != nil, visibleController !== controller {
            let spaceId = controller.spaceId
            // An agent Space is only surfaced by the user (`activate`), which
            // makes it active first. Its Browser shows itself as the agent
            // navigates; adopting that would pull the user onto it.
            let isAgentSpace = MainActor.assumeIsolated { AgentSpaceManager.shared.isAgentSpace(spaceId) }
                || manager?.spaces.first(where: { $0.spaceId == spaceId })?.isAgentSpace == true
            if isAgentSpace, activeSpaceId != spaceId {
                AppLogInfo("[SpaceWindowSlot] presentRequestedSession(\(spaceId)) dropped: agent Space not surfaced by the user")
                return
            }
            // A Space mid-deletion (its row already gone) is never a switch
            // the user made.
            if let manager, !manager.spaces.isEmpty,
               !manager.spaces.contains(where: { $0.spaceId == spaceId }) {
                AppLogInfo("[SpaceWindowSlot] presentRequestedSession(\(spaceId)) dropped: unknown Space")
                return
            }
        }
        awaitsInitialChromiumShow = false
        if visibleController !== controller {
            AppLogInfo("[SpaceWindowSlot] presentRequestedSession(\(controller.spaceId)): switching Space on Chromium's request")
            activate(spaceId: controller.spaceId, animated: true)
        }
        if let shell {
            if shouldActivate, shell.window.isMiniaturized {
                shell.window.deminiaturize(nil)
            }
            if shouldActivate {
                shell.window.makeKeyAndOrderFront(nil)
            } else if !shell.window.isVisible, !shell.window.isMiniaturized {
                shell.window.orderBack(nil)
            }
            controller.reassertPresentedToChromium()
            applyPendingRestoreFullScreen(activeWindow: shell.window)
        }
        if shouldActivate { NSApp.activate(ignoringOtherApps: true) }
    }

    /// The parked ghosts the window close in flight took along (ADR 0013), as
    /// sent to Chromium; empty when none is in flight.
    private var windowCloseGhosts: [[String: Any]] = []

    var windowCloseGhostWindowIds: Set<Int> {
        Set(windowCloseGhosts.compactMap { $0["windowId"] as? Int })
    }

    /// The shell's close button. With sessions still open this starts the
    /// same window-driven cascade a session close does and refuses the
    /// AppKit close; the shell is closed by `removeSlot` once the cascade has
    /// drained (or kept if a `beforeunload` prompt vetoes it).
    func shellRequestedClose() -> Bool {
        if windowsBySpaceId.isEmpty { return true }
        if hasAthenaLentTab {
            // The tab's WebContents is still mounted in Athena. Keep its
            // Chromium window and Space alive, and treat the shell close as a
            // request to hide the Phi presentation only.
            AppLogInfo("[SpaceWindowSlot] shell close deferred while a tab is lent to Athena")
            shell?.hideAheadOfTeardown()
            return false
        }
        guard !isCascadingSlotClose else { return false }
        manager?.flushPendingSlotsSnapshotPersist()
        AppLogInfo("[SpaceWindowSlot] shell close requested; cascading \(windowsBySpaceId.count) session(s) via Chromium")
        let trace = ShellCloseTrace()
        shellCloseTrace = trace
        let tabCount = windowsBySpaceId.values.reduce(0) { $0 + $1.browserState.tabs.count }
        trace.log("begin live=\(windowsBySpaceId.count) tabs=\(tabCount) dormant=\(dormantSessionsBySpaceId.count)")
        isCascadingSlotClose = true
        windowCloseGhosts = SpaceManager.sendWindowCloseRecord(
            UUID().uuidString,
            windowIds: windowsBySpaceId.values.map(\.windowId),
            frontWindowId: visibleController?.windowId,
            parkedGhosts: manager?.windowCloseGhosts(for: self) ?? [],
            bridge: ChromiumLauncher.sharedInstance().bridge)
        hidShellAheadOfTeardown = false
        memberCountAtLastVetoPoll = nil
        cascadeCloseRemainingWindows()
        return false
    }

    /// The shell window is gone (teardown, or AppKit closed it on quit).
    func shellDidClose() {
        shell = nil
        discardDormantSessions()
        // The shell went with no live session left (a vetoed cascade whose
        // survivor then closed on its own, a presented dormant session whose
        // spawn never landed): nothing remains to present, so the slot
        // leaves the registry as it does when its last window unregisters.
        // `removeSlot`'s own shell close is a no-op here — `shell` is nil.
        if windowsBySpaceId.isEmpty, let manager,
           manager.slots.contains(where: { $0 === self }) {
            AppLogInfo("[SpaceWindowSlot] shell closed with no sessions; removing slot")
            manager.removeSlot(self)
        }
    }

    func shellDidBecomeKey() {
        manager?.notifySlotBecameKey(self)
        // Chromium sees no widget activation for a shell (its browser windows
        // are never key), so the activation order it keeps is refreshed here.
        visibleController?.reassertPresentedToChromium()
    }

    /// Key left the shell's group — the shell and its child windows — for
    /// somewhere outside it (see `ShellWindowCoordinator.reconcileKeyGroup`).
    func shellDidResignKey() {
        visibleController?.pushActiveToChromium(false)
    }

    /// Key came back into the shell's group through one of its child windows
    /// (a reader or peek panel clicked directly), which is not the shell
    /// becoming key: `shellDidBecomeKey` does not run, so the key slot and
    /// the presented Browser's activation are brought up to date here.
    func shellGroupDidGainKey() {
        manager?.notifySlotBecameKey(self)
        visibleController?.pushActiveToChromium(true)
    }

    func shellFullScreenWillChange(isFullScreen: Bool) {
        shellFullScreenTransitionTarget = isFullScreen
        // An enter a session asked for is that session's; one the user
        // started is no session's. A move to another display passes through
        // an exit and an enter of its own (`isFullScreen` stays set across
        // them), which neither give the fullscreen back nor take it over.
        if isFullScreen {
            if !self.isFullScreen {
                shellFullscreenOwner = fullscreenRequestSession
            }
        } else if fullscreenTargetDisplayId == nil {
            shellFullscreenOwner = nil
        }
        // AppKit must leave its native fullscreen Space to change monitors.
        // That intermediate exit is not a DOM/browser fullscreen exit.
        if fullscreenTargetDisplayId != nil {
            if isFullScreen {
                visibleController?.browserState.toggleFullScreenMode(true)
                windowFullScreenStateChanged(isFullScreen: true)
            }
            return
        }
        if !isFullScreen {
            restoredFullScreenOwesKey = false
        }
        if isFullScreen, !self.isFullScreen {
            windowedFrameBeforeFullscreen = shell?.window.frame
        }
        visibleController?.browserState.toggleFullScreenMode(isFullScreen)
        // Chromium sees no transition on its hidden window; the presented
        // Browser learns the shell's state here (a no-op for the
        // transitions Chromium asked for itself).
        visibleController?.pushShellFullscreenToChromium(isFullScreen)
        windowFullScreenStateChanged(isFullScreen: isFullScreen)
    }

    func shellFullScreenDidSettle() {
        shellFullScreenTransitionTarget = nil
        let deferred = deferredShellFullscreen
        deferredShellFullscreen = nil
        // An exit held for the settle: the owner's from the background, or
        // the presented session's own when its page left fullscreen while
        // the enter ran (a video entering picture-in-picture, a script).
        if releasesShellFullscreenAfterTransition || deferred == false {
            releasesShellFullscreenAfterTransition = false
            // The presented session's exit keeps its request pending until
            // the exit's settle, as a real window would: completing it here
            // would report an enter Chromium has already left (a round of
            // browser fullscreen, its bubble and its notifications). A page
            // asking for fullscreen again in the meantime completes it at
            // once (no transition to wait for), which stands the exit down.
            let holdsRequest = deferred == false
            // AppKit drops a toggle sent from inside its did-enter callback,
            // which is where this runs (a failed enter lands here too); the
            // next turn's lands. Leaving that early, AppKit can bring the
            // window back at the screen's visible frame instead of where it
            // was, so the exit's settle puts it back (unless a display move
            // already holds a return frame).
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shellFullScreenTransitionTarget == nil,
                      self.fullscreenTargetDisplayId == nil,
                      self.shellIsOrWillBeFullScreen,
                      !holdsRequest || self.fullscreenRequestSession != nil else { return }
                AppLogInfo("[SpaceWindowSlot] owner requested shell fullscreen=false: leaving after the transition")
                if self.fullscreenReturnFrame == nil {
                    self.fullscreenReturnFrame = self.windowedFrameBeforeFullscreen
                }
                self.toggleShellFullScreen()
            }
            if holdsRequest { return }
        } else if deferred == true, shell?.window.styleMask.contains(.fullScreen) == false {
            shell?.window.toggleFullScreen(nil)
            return
        }
        if continueFullscreenDisplayMove() { return }
        if shell?.window.styleMask.contains(.fullScreen) == false,
           let frame = fullscreenReturnFrame {
            fullscreenReturnFrame = nil
            shell?.window.setFrame(frame, display: true)
        }
        reconcileFullScreenWithWindowState()
        fullscreenRequestSession?.completeShellFullscreenTransition()
        fullscreenRequestSession = nil
        if restoredFullScreenOwesKey {
            restoredFullScreenOwesKey = false
            // One turn later, so an exit held for this settle goes first and
            // the state is read once AppKit is done with the transition.
            DispatchQueue.main.async { [weak self] in
                self?.takeKeyForRestoredFullScreen()
            }
        }
    }

    func shellFullScreenDidFail() {
        restoredFullScreenOwesKey = false
        fullscreenTargetDisplayId = nil
        deferredShellFullscreen = nil
        shellFullScreenDidSettle()
    }

    /// The state a native fullscreen transition announced by will-enter or
    /// will-exit is heading for, until did-enter/did-exit (or a failed
    /// enter) settles it. On an exit AppKit clears `.fullScreen` from the
    /// style mask inside the same `toggleFullScreen:` call, right after it
    /// posts will-exit, so only a will-exit handler still sees the old
    /// mask. A request arriving mid-transition must compare against this
    /// rather than the mask, or it would toggle the shell straight back.
    private var shellFullScreenTransitionTarget: Bool?
    private var deferredShellFullscreen: Bool?
    /// The session whose request put the shell into fullscreen; nil when
    /// the user did. Chromium asks to leave fullscreen with a Space only
    /// when that Space's tab brought it (`IsFullscreenCausedByTab`), and the
    /// shell follows its owner's exit even from the background.
    private weak var shellFullscreenOwner: SpaceSessionWindowController?
    /// The owner left fullscreen while a transition ran: the shell follows
    /// once it settles. Kept apart from `deferredShellFullscreen`, which the
    /// presented session's echo of the same enter overwrites.
    private var releasesShellFullscreenAfterTransition = false
    private var fullscreenTargetDisplayId: Int64?
    private weak var fullscreenRequestSession: SpaceSessionWindowController?
    private var fullscreenReturnFrame: NSRect?
    private var windowedFrameBeforeFullscreen: NSRect?
    /// Stand in for AppKit in tests, which cannot put the shell's style mask
    /// in fullscreen outside a real transition: `toggleShellFullScreen` (a
    /// presented session's request, an owner's release, a restored slot's
    /// re-entry) calls the closure instead of the shell window, and
    /// `shellIsOrWillBeFullScreen` reads the flag in place of the mask. The
    /// settle's replay of a deferred enter and a display move still toggle
    /// the window directly.
    var toggleShellFullScreenForTesting: (() -> Void)?
    var shellIsFullScreenForTesting: Bool?

    private func toggleShellFullScreen() {
        if let toggleShellFullScreenForTesting {
            toggleShellFullScreenForTesting()
        } else {
            shell?.window.toggleFullScreen(nil)
        }
    }

    private func screen(forDisplayId displayId: Int64) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.int64Value == displayId
        }
    }

    /// Continue only at native transition boundaries, never toggle AppKit
    /// fullscreen twice while the same transition is still running.
    private func continueFullscreenDisplayMove() -> Bool {
        guard let targetId = fullscreenTargetDisplayId, let shell else { return false }
        guard let screen = screen(forDisplayId: targetId) else {
            fullscreenTargetDisplayId = nil
            return false
        }
        if shell.window.styleMask.contains(.fullScreen) {
            if shell.window.screen == screen {
                fullscreenTargetDisplayId = nil
                return false
            }
            shell.window.toggleFullScreen(nil)
        } else {
            var frame = fullscreenReturnFrame ?? shell.window.frame
            frame.size.width = min(frame.width, screen.visibleFrame.width)
            frame.size.height = min(frame.height, screen.visibleFrame.height)
            frame.origin = NSPoint(x: screen.visibleFrame.midX - frame.width / 2,
                                   y: screen.visibleFrame.midY - frame.height / 2)
            shell.window.setFrame(frame, display: true)
            shell.window.toggleFullScreen(nil)
        }
        return true
    }

    /// Where the shell is, or is on its way to.
    private var shellIsOrWillBeFullScreen: Bool {
        if let target = shellFullScreenTransitionTarget { return target }
        return shellIsFullScreenForTesting ?? shell?.window.styleMask.contains(.fullScreen) ?? false
    }

    /// Hosted mode: Chromium changed the presented Browser's fullscreen
    /// state — a page's fullscreen request or exit, a fullscreen change
    /// Chromium makes itself (the fullscreen command, an extension or agent
    /// changing the window's state), press-and-hold Esc — and the shell
    /// follows. View > Enter Full Screen and its Ctrl-Cmd-F are not among
    /// these: they send AppKit's `toggleFullScreen:` to the shell, which
    /// arrives as `shellFullScreenWillChange`. Chromium's logical state
    /// is the one source of truth here: it already decides, for instance,
    /// that a page leaving fullscreen inside a window the user had
    /// fullscreened keeps the window fullscreen, so the shell simply takes
    /// the state Chromium arrived at. The transitions this side started
    /// (`shellFullScreenWillChange`) come back through here with the state
    /// the shell is already heading for, and are no-ops. A background
    /// session is brought in step by Chromium at once (the presented
    /// session's report is passed on to the window's other Space
    /// instances); the push at its next present (`applyWindowChrome`) is
    /// the fallback. One exception: the exit of the session owning the
    /// shell's fullscreen (`shellFullscreenOwner`). A Space leaving the
    /// shell takes its tab out of fullscreen (`UnpresentHostedBrowser`), and
    /// Chromium asks for the window to follow only when that tab put it
    /// there, as a real window leaves fullscreen when its tab switches away
    /// from a fullscreen page; the shell follows that, though the Space is
    /// in the background by then. The user's own fullscreen (the green
    /// button, View > Enter Full Screen, Ctrl-Cmd-F) has no owner and stays.
    func sessionRequestedShellFullscreen(_ controller: SpaceSessionWindowController,
                                         fullscreen: Bool, targetDisplayId: Int64 = -1) {
        // `isPresented` as well as `visibleController`: a session being
        // concealed has already withdrawn (`concealFromShell`) when Chromium
        // drops its tab fullscreen, but a non-animated switch pushes that
        // to Chromium before the slot's `visibleController` moves on. It is
        // a background session either way.
        guard let shell, controller === visibleController, controller.isPresented else {
            // Chromium withholds completion until the shell reports; the
            // shell's own transitions are the presented session's to hear
            // (`shellFullScreenWillChange`), so answer now rather than leave
            // this one pending.
            controller.completeShellFullscreenTransition()
            if !fullscreen, controller === shellFullscreenOwner, shellIsOrWillBeFullScreen {
                AppLogInfo("[SpaceWindowSlot] owner \(controller.windowId) requested shell fullscreen=false from the background (mid-transition=\(shellFullScreenTransitionTarget != nil))")
                // Mid-transition the presented session's echo of the enter
                // would overwrite `deferredShellFullscreen`.
                if shellFullScreenTransitionTarget != nil {
                    releasesShellFullscreenAfterTransition = true
                } else {
                    toggleShellFullScreen()
                }
            }
            // A background Space's page entering fullscreen (an agent pressing
            // "f", a request racing a switch away) has no shell of its own to
            // fill; left on, it would be lifted over the Space on screen. Its
            // leaving the shell would have exited it (`UnpresentHostedBrowser`),
            // so release it the same way, after Chromium has committed it.
            if fullscreen {
                DispatchQueue.main.async { [weak controller] in
                    guard let controller, !controller.isPresented else { return }
                    controller.pushShellFullscreenToChromium(false)
                }
            }
            return
        }
        // Every request completes once the shell has settled (or right away
        // when nothing changes), so Chromium's fullscreen state change lands
        // after the native transition, as it does for a real window.
        fullscreenRequestSession = controller
        if fullscreen, let target = screen(forDisplayId: targetDisplayId),
           target != shell.window.screen || fullscreenTargetDisplayId != nil {
            if fullscreenReturnFrame == nil {
                fullscreenReturnFrame = shell.window.styleMask.contains(.fullScreen)
                    ? windowedFrameBeforeFullscreen : shell.window.frame
            }
            fullscreenTargetDisplayId = targetDisplayId
            deferredShellFullscreen = nil
            if shellFullScreenTransitionTarget == nil {
                _ = continueFullscreenDisplayMove()
            }
            return
        }
        if !fullscreen {
            fullscreenTargetDisplayId = nil
        }
        if fullscreenTargetDisplayId != nil { return }
        if let transition = shellFullScreenTransitionTarget {
            AppLogInfo("[SpaceWindowSlot] session \(controller.windowId) requested shell fullscreen=\(fullscreen) during a transition to \(transition)")
            deferredShellFullscreen = fullscreen != transition ? fullscreen : nil
            return
        }
        guard fullscreen != shellIsOrWillBeFullScreen else {
            controller.completeShellFullscreenTransition()
            fullscreenRequestSession = nil
            return
        }
        AppLogInfo("[SpaceWindowSlot] session \(controller.windowId) requested shell fullscreen=\(fullscreen)")
        toggleShellFullScreen()
    }

    /// A page of `controller` entered or left content fullscreen. For the
    /// session owning the shell's fullscreen that changes what the restore
    /// record says (`snapshotIsFullScreen`), and nothing else writes it
    /// before the shell's next transition.
    func sessionContentFullscreenDidChange(_ controller: SpaceSessionWindowController) {
        guard controller === shellFullscreenOwner else { return }
        manager?.persistSlotsSnapshot()
    }

    func shellFrameDidChange() {
        visibleController?.mirrorFrameToChromiumWindow()
    }

    func shellDidDeminiaturize() {
        visibleController?.mainSplitViewController.phiHandleRestoreFromMinimized()
    }

    /// A hosted switch animation: what the entering session slides in from
    /// and what runs once the leaving session's view is out of the shell.
    /// A class so a cold switch can tell its own pending transition from one a
    /// later switch put in its place.
    fileprivate final class HostedTransition {
        let direction: SwapDirection
        let onSwapSettled: (() -> Void)?

        init(direction: SwapDirection, onSwapSettled: (() -> Void)?) {
            self.direction = direction
            self.onSwapSettled = onSwapSettled
        }
    }

    /// The transition a cold switch owes its spawned session: set by
    /// `activateHosted` before the spawn, consumed by the registration that
    /// presents the window inside `createBrowser`.
    private var pendingHostedTransition: HostedTransition?

    /// Live two-view slide for the traditional layout, the hosted form of
    /// `performHorizontalWindowSlide`. Both Space trees stay in the shell for
    /// the duration: the entering view starts one width aside and slides to rest
    /// while the leaving view slides out the other way, both painting live
    /// (video keeps playing, spinners keep turning). No snapshot is taken.
    /// The leaving view is removed from the shell when the slide lands.
    private func performHostedTwoViewSlide(entering: SpaceSessionWindowController,
                                           leaving: SpaceSessionWindowController,
                                           direction: SwapDirection,
                                           onSwapSettled: (() -> Void)?) {
        windowSlideCancel?()
        guard let shell,
              entering.mainSplitViewController.isViewLoaded,
              leaving.mainSplitViewController.isViewLoaded else {
            leaving.removeSessionViewFromShell()
            entering.completePresentationInShell()
            onSwapSettled?()
            return
        }
        // The page area only: in the traditional layout the sidebar column
        // is collapsed, and the shell's split stays put either way.
        let root = shell.split.contentHost.view
        let enteringView = entering.mainSplitViewController.view
        let leavingView = leaving.mainSplitViewController.view
        guard enteringView.superview === root, leavingView.superview === root else {
            leaving.removeSessionViewFromShell()
            entering.completePresentationInShell()
            onSwapSettled?()
            return
        }
        // Each tree slides in its own appearance; the window takes the
        // entering one's only at the landing (`pinContentAppearanceForSwitch`).
        leaving.pinContentAppearanceForSwitch()
        entering.pinContentAppearanceForSwitch()
        root.layoutSubtreeIfNeeded()
        let width = root.bounds.width
        let forward = (direction == .forward)
        let enteringStartDx: CGFloat = forward ? width : -width
        let leavingEndDx: CGFloat = forward ? -width : width

        enteringView.wantsLayer = true
        leavingView.wantsLayer = true

        isAnimatingWindowSlide = true
        let duration = Self.swapAnimationDuration
        let animationKey = "phi.hostedTwoViewSlide"
        var didFinish = false
        var fallback: Timer?
        let finalize: () -> Void = { [weak self, weak entering, weak leaving, weak enteringView, weak leavingView] in
            guard !didFinish else { return }
            didFinish = true
            fallback?.invalidate()
            fallback = nil
            // The leaving tree leaves the shell while still translated off
            // screen; its transform is only reset once detached.
            leaving?.removeSessionViewFromShell()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for view in [enteringView, leavingView] {
                view?.layer?.removeAnimation(forKey: animationKey)
                view?.layer?.transform = CATransform3DIdentity
            }
            CATransaction.commit()
            entering?.completePresentationInShell()
            self?.shell?.split.contentHost.backdrop.appearance = nil
            self?.isAnimatingWindowSlide = false
            self?.windowSlideCancel = nil
            onSwapSettled?()
        }
        windowSlideCancel = finalize
        if duration <= 0 {
            finalize()
            return
        }
        // Core Animation, not a timer, for the same reason as the band
        // slide: a cold switch blocks the main thread materializing the
        // parked Chromium window, and only a committed animation keeps
        // playing through that.
        let animate: (NSView, CGFloat, CGFloat) -> Void = { view, from, to in
            guard let layer = view.layer else { return }
            layer.transform = CATransform3DMakeTranslation(to, 0, 0)
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = from
            slide.toValue = to
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(slide, forKey: animationKey)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(finalize)
        animate(enteringView, enteringStartDx, 0)
        animate(leavingView, 0, leavingEndDx)
        // The page-area backdrop ramps to the entering theme with the slide.
        let contentHost = shell.split.contentHost
        let fromFill = contentHost.backdrop.presentedFill
        contentHost.backdrop.appearance = entering.resolvedContentAppearance
        contentHost.followTheme(of: entering)
        if let fromFill {
            contentHost.backdrop.animateFill(from: fromFill, duration: duration)
        }
        CATransaction.commit()
        fallback = scheduleCommonModesFallbackTimer(after: duration + Self.swapFinalizeFallbackMargin) {
            finalize()
        }
    }

    /// Live vertical-layout switch, the hosted form of `performVerticalSidebarPushIn`:
    /// only the sidebar band moves. The leaving tree stays on screen with its
    /// page; its band views slide out while the entering sidebar content —
    /// resident in the column already, shown with only its band visible —
    /// slides its own band in, both live. The leaving window theme and
    /// sidebar tint ramp to the entering Space's colors underneath, and when
    /// the slide has landed AND the entering tree is attached, the entering
    /// tree takes the whole shell, exactly where the old code fronted the
    /// target window.
    ///
    /// A cold switch is armed before spawning, but motion waits until the
    /// target's native rows and backing layers are ready. A warm switch has
    /// those immediately. Neither path slides an empty destination in.
    final class HostedBandSlide {
        private weak var slot: SpaceWindowSlot?
        private weak var leaving: SpaceSessionWindowController?
        private weak var entering: SpaceSessionWindowController?
        /// The entering surface whose backdrop is hidden for the slide.
        private weak var enteringSurface: (any SpaceSwitchBandSurface)?
        private weak var leavingFloatingSurface: FloatingSidebarViewController?
        /// The Space the slide was started for. Only that Space's session may
        /// join it; any other presentation settles it first.
        let enteringSpaceId: String
        private let root: NSView
        private let bandFrame: NSRect
        private var leavingBandViews: [NSView]
        private let leavingBandContainer: NSView
        /// The leaving surface's pinned strip, left out of the slide when
        /// the entering Space shows the same pinned collection.
        private let leavingPinnedStrip: NSView?
        private let leavingContainerMaskedToBounds: Bool
        /// The entering side mirrors the leaving one: its resident sidebar
        /// content is shown with everything but the band faded out, its band
        /// clipped to its container and translated in from off screen. No
        /// view moves in the hierarchy for the slide.
        private var enteringBandViews: [NSView] = []
        private weak var enteringBandContainer: NSView?
        private var enteringContainerMaskedToBounds = false
        private var enteringChromeAlphas: [(view: NSView, alpha: CGFloat)] = []
        /// The entering band kept transparent until
        /// `startMotion`: AppKit can put a view's layer transform back
        /// when it syncs layer geometry, so the start offset alone does not
        /// keep it off the frames that go out before the motion.
        private var enteringHeldViews: [NSView] = []
        /// Band views and container that were not layer-backed before the
        /// slide gave them a layer to translate. They get it back afterwards:
        /// a layer left behind keeps the band's last drawing as its contents,
        /// which is what surfaced as ghost rows over the next Space's list.
        private var viewsToUnback: [NSView] = []
        private let enteringStartDx: CGFloat
        private let leavingEndDx: CGFloat
        private let duration: TimeInterval
        private let restoreLeavingTheme: () -> Void
        private let startLeavingChrome: () -> Void
        private let startThemeRamp: (CFTimeInterval) -> Void
        private let updateInteractiveChrome: (CGFloat) -> Void
        private let interactive: Bool
        private let pageSlide: Bool
        private var swipeProgress: CGFloat = 0
        private var swipeDistance: CGFloat = 0
        private var swipeReady = false
        private var swipeSettling = false
        private var swipeTimer: Timer?
        private var swipeObservers: [NSObjectProtocol] = []
        private var swipeAppearances: [(view: NSView, appearance: NSAppearance?)] = []
        private weak var swipeStrip: SpacesStripRowView?
        var isTrackingSwipe: Bool { interactive && !finished && !swipeSettling }
        var swipeStep: Int { enteringStartDx > 0 ? 1 : -1 }
        /// The slide is a Core Animation animation, not a timer: once its
        /// transaction is committed the render server plays it whatever the
        /// main thread does next — and a cold switch blocks the main thread
        /// for ~100 ms right after the switch, materializing the parked
        /// Chromium window. A timer-driven slide froze through that block
        /// and jumped to its end when the thread came back, which read as no
        /// animation at all. None of the slide's animations sets a begin
        /// time: Core Animation gives them all the moment their shared
        /// transaction is committed, so the commit's own layout and display —
        /// tens of milliseconds in a full window — hold the slide back
        /// instead of being cut out of its 100 ms. `startTime` is that
        /// moment, read back once the commit is through.
        private static let slideAnimationKey = "phi.hostedBandSlide"
        private static let swipePositionKey = "phi.hostedBandSwipePosition"
        private var startTime: CFTimeInterval = 0
        var timing: SpaceSwitchTiming?
        private var fallbackTimer: Timer?
        private var slideDone = false
        private var finished = false
        /// Counts the times the bands were set in motion, so the end of
        /// animations a turn-around replaced is not taken for the slide's.
        private var motionGeneration = 0
        /// The slide was turned around and lands on the Space it was leaving.
        private var reversed = false
        var onSwapSettled: (() -> Void)?

        init(slot: SpaceWindowSlot,
             leaving: SpaceSessionWindowController,
             enteringSpaceId: String,
             root: NSView,
             bandFrame: NSRect,
             leavingBandViews: [NSView],
             leavingBandContainer: NSView,
             leavingPinnedStrip: NSView? = nil,
             direction: SwapDirection,
             duration: TimeInterval,
             interactive: Bool = false,
             pageSlide: Bool = false,
             updateInteractiveChrome: @escaping (CGFloat) -> Void = { _ in },
             startLeavingChrome: @escaping () -> Void = {},
             startThemeRamp: @escaping (CFTimeInterval) -> Void = { _ in },
             restoreLeavingTheme: @escaping () -> Void) {
            self.slot = slot
            self.leaving = leaving
            self.enteringSpaceId = enteringSpaceId
            if slot.shell?.split.floatingSidebarHost.isVisible == true {
                leavingFloatingSurface = slot.shell?.split.floatingSidebarHost.floatingSidebarViewController
            }
            self.root = root
            self.bandFrame = bandFrame
            self.leavingBandViews = leavingBandViews
            self.leavingBandContainer = leavingBandContainer
            self.leavingPinnedStrip = leavingPinnedStrip
            viewsToUnback = ([leavingBandContainer] + leavingBandViews).filter { !$0.wantsLayer }
            leavingBandContainer.wantsLayer = true
            for view in leavingBandViews {
                view.wantsLayer = true
            }
            leavingContainerMaskedToBounds = leavingBandContainer.layer?.masksToBounds ?? false
            self.duration = duration
            self.interactive = interactive
            self.pageSlide = pageSlide
            self.updateInteractiveChrome = updateInteractiveChrome
            self.restoreLeavingTheme = restoreLeavingTheme
            self.startLeavingChrome = startLeavingChrome
            self.startThemeRamp = startThemeRamp
            let forward = (direction == .forward)
            // The bands overlap by one content inset rather than abutting:
            // each list keeps 8pt of bare margin at its sides, and two
            // margins meeting read as an empty strip travelling between
            // the Spaces. Overlapped, the content keeps the list's own
            // rhythm across the seam; the margins hold nothing to collide.
            let travel = max(1, bandFrame.width - (pageSlide ? 0 : Self.bandContentInset))
            enteringStartDx = forward ? travel : -travel
            leavingEndDx = forward ? -travel : travel
        }

        /// Direct manipulation holds the finger position between events.
        /// Only release starts a bounded settling timer.
        func updateSwipe(distance: CGFloat) {
            guard isTrackingSwipe else { return }
            swipeDistance = distance
            swipeProgress = min(1, abs(distance) / max(1, abs(enteringStartDx)))
            applySwipeProgress()
        }

        private func applySwipeProgress() {
            guard interactive, !finished else { return }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let edge = enteringSpaceId == leaving?.spaceId
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            leavingBandContainer.layer?.masksToBounds = true
            if edge {
                let resistance = min(60, bandFrame.width * 0.18)
                let offset = reduceMotion ? 0 : resistance * (1 - exp(-abs(swipeDistance) / 120))
                    * (swipeDistance < 0 ? -1 : 1)
                for view in leavingBandViews {
                    holdSwipePosition(of: view, at: offset)
                }
            } else if swipeReady {
                let p: CGFloat = reduceMotion ? 0 : swipeProgress
                for view in leavingBandViews {
                    holdSwipePosition(of: view, at: leavingEndDx * p)
                }
                for view in enteringBandViews {
                    holdSwipePosition(of: view, at: enteringStartDx * (1 - p))
                }
                updateInteractiveChrome(p)
                if let source = leaving?.spaceId {
                    swipeStrip?.setSwipeSelection(source: source, target: enteringSpaceId, progress: p)
                }
            }
            CATransaction.commit()
        }

        /// AppKit can reset a backing layer's model transform during layout.
        /// A constant presentation value survives that reset, without advancing
        /// the drag on a clock. Each event replaces it at the new finger position.
        private func holdSwipePosition(of view: NSView, at offset: CGFloat) {
            guard let layer = view.layer else { return }
            layer.transform = CATransform3DMakeTranslation(offset, 0, 0)
            let hold = CABasicAnimation(keyPath: "transform.translation.x")
            hold.fromValue = offset
            hold.toValue = offset
            hold.duration = 1
            hold.repeatCount = .infinity
            layer.add(hold, forKey: Self.swipePositionKey)
        }

        func endSwipe(distance: CGFloat, velocity: CGFloat, cancelled: Bool) {
            guard isTrackingSwipe else { return }
            updateSwipe(distance: distance)
            swipeSettling = true
            let completes = !cancelled && swipeReady && entering != nil
                && SpaceSwipeTracker.shouldComplete(distance: distance, velocity: velocity,
                                                     width: abs(enteringStartDx))
            let initial = swipeProgress
            let initialDistance = swipeDistance
            let destination: CGFloat = completes ? 1 : 0
            let seconds = SpaceSwipeTracker.settlingDuration(progress: initial, completes: completes,
                                                             velocity: velocity, width: abs(enteringStartDx))
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || duration <= 0 {
                finishInteractive(commit: completes)
                return
            }
            let start = CACurrentMediaTime()
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] timer in
                guard let self, !self.finished else { timer.invalidate(); return }
                let t = min(1, (CACurrentMediaTime() - start) / seconds)
                let eased = CGFloat(1 - pow(1 - t, 3))
                self.swipeProgress = initial + (destination - initial) * eased
                self.swipeDistance = initialDistance * (1 - eased)
                self.applySwipeProgress()
                if t >= 1 { self.finishInteractive(commit: completes) }
            }
            swipeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        func cancelInteractive() {
            guard interactive, !finished else { return }
            finishInteractive(commit: false)
        }

        private func finishInteractive(commit: Bool) {
            guard interactive, !finished else { return }
            finished = true
            swipeTimer?.invalidate()
            swipeTimer = nil
            for observer in swipeObservers { NotificationCenter.default.removeObserver(observer) }
            swipeObservers.removeAll()
            let slot = slot
            let source = leaving
            let canCommit = commit && source != nil && entering != nil
                && slot?.visibleController === source
                && slot?.manager?.acceptsStoreAction() == true
                && slot?.presentedSpaces.contains(where: { $0.spaceId == enteringSpaceId }) == true
            let restoreSource = {
                if self.pageSlide {
                    self.entering?.removeSessionViewFromShell()
                    source?.installPageTreeInShell()
                } else {
                    self.entering?.concealSidebarViewInShell()
                }
                if let source {
                    source.presentSidebarViewInShell()
                    slot?.shell?.split.floatingSidebarHost.present(source.browserState)
                    slot?.shell?.split.sidebarHost.followTheme(of: source)
                    slot?.shell?.split.contentHost.followTheme(of: source)
                }
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if canCommit {
                // Keep the landed destination visible during the hand-over.
                // Restoring the source on screen first can flash it during a
                // synchronous layout/display inside normal activation.
                if pageSlide { source?.removeSessionViewFromShell() }
                else { source?.concealSidebarViewInShell() }
                if let entering {
                    slot?.shell?.split.floatingSidebarHost.present(entering.browserState)
                    slot?.shell?.split.sidebarHost.followTheme(of: entering)
                    slot?.shell?.split.contentHost.followTheme(of: entering)
                }
            }
            restoreEnteringChrome()
            restoreLeavingBand()
            enteringSurface?.setSwitchBandContentHidden(false)
            enteringSurface?.setSpaceSwitchBackdropHidden(false)
            restoreLeavingTheme()
            for (view, appearance) in swipeAppearances { view.appearance = appearance }
            swipeAppearances.removeAll()
            if !canCommit { restoreSource() }
            slot?.hostedBandSlideDidEnd(self)
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                swipeStrip?.clearSwipeSelection()
                if canCommit {
                    // The preview already travelled to its destination. The normal
                    // activation performs the one real hand-over without replaying.
                    slot?.activate(spaceId: enteringSpaceId, animated: false, userInitiated: true)
                    if slot?.activeSpaceId != enteringSpaceId {
                        restoreSource()
                    }
                }
            }
            CATransaction.commit()
        }

        /// The horizontal inset a sidebar list keeps around its rows
        /// (`PinnedTabLayout`'s and the tab list's side margin).
        private static let bandContentInset: CGFloat = 8

        /// Whether two Spaces list the same pinned rows, i.e. show one
        /// shared pinned collection rather than two that merely look alike.
        static func showSamePinnedTabs(_ a: BrowserState, _ b: BrowserState) -> Bool {
            let rows = a.pinnedTabs.map(\.guidInLocalDB)
            return !rows.isEmpty && !rows.contains(nil) && rows == b.pinnedTabs.map(\.guidInLocalDB)
        }

        func start() {
            timing?.mark("animation.armed")
            slot?.shell?.split.floatingSidebarHost.beginSpaceSwitch()
            if interactive {
                if let leaving, let slot {
                    swipeStrip = slot.spaceSwitchSurface(of: leaving).spacesStripRowView
                }
                if let window = slot?.shell?.window {
                    for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didResizeNotification] {
                        swipeObservers.append(NotificationCenter.default.addObserver(forName: name,
                            object: window, queue: .main) { [weak self] _ in self?.cancelInteractive() })
                    }
                }
                swipeObservers.append(NotificationCenter.default.addObserver(forName: .spaceListDidChange,
                    object: nil, queue: .main) { [weak self] _ in
                        guard let self, let slot = self.slot else { return }
                        if !slot.presentedSpaces.contains(where: { $0.spaceId == self.enteringSpaceId }) {
                            self.cancelInteractive()
                        }
                    })
                return
            }
            // Keep the outgoing band intact while a cold session is built.
            // Starting its motion now would slide into an empty destination.
            fallbackTimer = scheduleCommonModesFallbackTimer(after: duration + 0.5) { [weak self] in
                self?.settle()
            }
        }

        private func startBandAnimations() {
            startLeavingChrome()
            fallbackTimer?.invalidate()
            fallbackTimer = scheduleCommonModesFallbackTimer(after: duration + 0.5) { [weak self] in
                self?.settle()
            }
            leavingBandContainer.layer?.masksToBounds = true
            observeMotionEnd()
            for view in leavingBandViews {
                animate(view, from: 0, to: leavingEndDx)
            }
        }

        /// Reports the end of the animations added to the current transaction.
        private func observeMotionEnd() {
            motionGeneration += 1
            let generation = motionGeneration
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.motionGeneration == generation else { return }
                self.slideAnimationsDidComplete()
            }
        }

        /// Translates `view`'s band layer from `from` to `to`, starting with
        /// the slide's commit. The model value is the end state, so a
        /// finished animation leaves the band where the slide put it.
        private func animate(_ view: NSView, from: CGFloat, to: CGFloat) {
            guard let layer = view.layer else { return }
            layer.transform = CATransform3DMakeTranslation(to, 0, 0)
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = from
            slide.toValue = to
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(slide, forKey: Self.slideAnimationKey)
        }

        /// When the committed slide began, on the global clock.
        private var committedStartTime: CFTimeInterval? {
            for view in leavingBandViews + enteringBandViews {
                guard let layer = view.layer,
                      let begin = layer.animation(forKey: Self.slideAnimationKey)?.beginTime,
                      begin > 0 else { continue }
                return layer.convertTime(begin, to: nil)
            }
            return nil
        }

        private func slideAnimationsDidComplete() {
            guard !finished else { return }
            slideDone = true
            timing?.mark("animation.completion_callback")
            AppLogDebug("[SpaceWindowSlot] band slide done \(Int((CACurrentMediaTime() - startTime) * 1000))ms after start")
            finishIfReady()
        }

        /// Whether `controller` is the session this slide is waiting for.
        func accepts(_ controller: SpaceSessionWindowController) -> Bool {
            !finished && entering == nil && controller.spaceId == enteringSpaceId
        }

        /// Whether `controller` is the session this slide lands on.
        func carries(_ controller: SpaceSessionWindowController) -> Bool {
            (reversed ? leaving : entering) === controller
        }

        /// Whether the next switch may cut this slide short: it is in
        /// motion on its own clock, not waiting for a cold session and not
        /// under the user's fingers.
        var isInterruptible: Bool {
            !interactive && !finished && motionGeneration > 0
        }

        /// Whether presenting `controller` is going back to the Space this
        /// slide is leaving, which it can do by turning around.
        func canReverse(to controller: SpaceSessionWindowController) -> Bool {
            isInterruptible && !reversed && entering != nil && leaving === controller
        }

        /// Turns the slide around where it is: both bands head back from the
        /// positions they show, the backdrops ramp back, and the slide lands
        /// on the Space it was leaving. The switch it was started for is
        /// over; `settled` is the one that brought the user back.
        func reverse(onSwapSettled settled: (() -> Void)?) {
            guard let leaving, canReverse(to: leaving) else { return }
            let forwardSettled = onSwapSettled
            onSwapSettled = settled
            reversed = true
            slideDone = false
            timing = slot?.timingForSpaceSwitch(spaceId: leaving.spaceId)
            timing?.mark("animation.reverse.begin")
            fallbackTimer?.invalidate()
            fallbackTimer = scheduleCommonModesFallbackTimer(after: duration + 0.5) { [weak self] in
                self?.settle()
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            observeMotionEnd()
            for view in leavingBandViews { turn(view, to: 0) }
            for view in enteringBandViews { turn(view, to: enteringStartDx) }
            // The leaving Space's own theme comes back at once; the
            // backdrops, which are what shows the difference, ramp.
            restoreLeavingTheme()
            if let surface = enteringSurface as? SidebarSpacePageViewController, surface.style == .floating {
                leavingFloatingSurface?.animateSpaceSwitchBackdrop(
                    to: leaving.mainSplitViewController.floatingSidebarPage, duration: duration)
            }
            rampBackdrops(to: leaving)
            CATransaction.commit()
            CATransaction.flush()
            startTime = committedStartTime ?? CACurrentMediaTime()
            timing?.mark("animation.clock_start", atMediaTime: startTime)
            timing?.mark("animation.transaction_submitted")
            forwardSettled?()
        }

        /// Sends `view`'s band from where it shows now to `to`.
        private func turn(_ view: NSView, to: CGFloat) {
            guard let layer = view.layer else { return }
            let shown = (layer.presentation()?.value(forKeyPath: "transform.translation.x") as? NSNumber)
                .map { CGFloat($0.doubleValue) }
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = shown ?? layer.transform.m41
            slide.toValue = to
            slide.duration = duration
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.transform = CATransform3DMakeTranslation(to, 0, 0)
            layer.add(slide, forKey: Self.slideAnimationKey)
        }

        /// The entering tree is ready (warm: at once; cold: once seeded).
        /// Both bands begin together after its native rows have been formed.
        func attachEntering(_ controller: SpaceSessionWindowController) {
            guard !finished, entering == nil else { return }
            entering = controller
            timing?.mark("animation.attach.begin")
            // A Space never shown in this window (no cached band, no tabs
            // until its spawned Browser reports one) slides in at once and
            // its rows fill in as the first tab lands, rather than holding
            // the switch on that Chromium round trip.
            beginEntering(controller)
        }

        private func beginEntering(_ controller: SpaceSessionWindowController) {
            if interactive {
                for session in [leaving, controller].compactMap({ $0 }) {
                    let main = session.mainSplitViewController
                    var views = [main.view, main.sidebarPage.view]
                    if !pageSlide { views.append(main.floatingSidebarPage.view) }
                    swipeAppearances += views.map { ($0, $0.appearance) }
                }
            }
            if pageSlide {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                leaving?.pinContentAppearanceForSwitch()
                controller.pinContentAppearanceForSwitch()
                let page = controller.mainSplitViewController.view
                page.wantsLayer = true
                page.layer?.transform = CATransform3DMakeTranslation(enteringStartDx, 0, 0)
                controller.installPageTreeInShell()
                enteringBandViews = [page]
                enteringBandContainer = root
                enteringContainerMaskedToBounds = root.layer?.masksToBounds ?? false
                root.layer?.masksToBounds = true
                swipeReady = true
                applySwipeProgress()
                CATransaction.commit()
                return
            }
            // Slide the entering page's band over the shared backdrop.
            // The header and bottom bar keep showing the leaving Space
            // until the slide lands and the page tree becomes visible.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Each side keeps its own appearance for the slide while the
            // shell window still wears the leaving one's (see
            // `pinContentAppearanceForSwitch`); pinned before the entering
            // band is formed so its rows draw in their final appearance.
            leaving?.pinContentAppearanceForSwitch()
            controller.pinContentAppearanceForSwitch()
            controller.showSidebarPageInShell()
            timing?.mark("sidebar.pinned.mount.end")
            slot?.shell?.split.floatingSidebarHost.present(controller.browserState, retainingPrevious: true)
            timing?.mark("sidebar.floating.mount.end")
            let surface = slot?.spaceSwitchSurface(of: controller)
                ?? controller.mainSplitViewController.sidebarPage
            surface.setSpaceSwitchBackdropHidden(true)
            enteringSurface = surface
            enteringBandViews = surface.spaceSwitchBandViews.filter { $0.superview != nil }
            // One pinned collection shown by both Spaces (the Pinned Tab
            // Scope puts them at one owner): sliding the same tiles out and
            // back in reads as the strip jumping in place. The leaving strip
            // stays put instead and the entering one, faded out with the
            // rest of the entering chrome below, takes over at the landing.
            if let leaving, let leavingPinnedStrip,
               leavingPinnedStrip.bounds.size == surface.spaceSwitchPinnedStrip.bounds.size,
               Self.showSamePinnedTabs(leaving.browserState, controller.browserState) {
                enteringBandViews.removeAll { $0 === surface.spaceSwitchPinnedStrip }
                leavingBandViews.removeAll { $0 === leavingPinnedStrip }
            }
            let container = surface.spaceSwitchBandContainer
            enteringBandContainer = container
            if let stack = container as? NSStackView {
                let band = Set(enteringBandViews.map(ObjectIdentifier.init))
                enteringChromeAlphas = stack.arrangedSubviews
                    .filter { !band.contains(ObjectIdentifier($0)) }
                    .map { ($0, $0.alphaValue) }
                for (view, _) in enteringChromeAlphas { view.alphaValue = 0 }
            }
            viewsToUnback += ([container] + enteringBandViews).filter { !$0.wantsLayer }
            container.wantsLayer = true
            for view in enteringBandViews { view.wantsLayer = true }
            enteringContainerMaskedToBounds = container.layer?.masksToBounds ?? false
            container.layer?.masksToBounds = true
            // The entering band waits where its motion starts from: AppKit
            // can put a layer transform back when it syncs layer geometry,
            // so it is also kept transparent until the motion is added.
            for view in enteringBandViews {
                view.layer?.transform = CATransform3DMakeTranslation(enteringStartDx, 0, 0)
            }
            timing?.mark("sidebar.prepare.begin")
            surface.prepareSpaceSwitchBand(timing: timing)
            timing?.mark("sidebar.prepare.end")
            enteringHeldViews = enteringBandViews
            for view in enteringHeldViews { view.alphaValue = 0 }
            if interactive {
                releaseEnteringHeldViews()
                swipeReady = true
                applySwipeProgress()
                CATransaction.commit()
                return
            }
            CATransaction.commit()
            // The motion goes to the render server now, while the bands are
            // all that changed in the window: everything else the switch
            // owes — the page tree below, the sessions' hand-over, the
            // Chromium round trips — runs while it plays instead of ahead of
            // its first frame.
            startMotion(controller)
            let pageTree = controller.mainSplitViewController.view
            pageTree.wantsLayer = true
            // Mount the target page for layout, but keep the leaving page
            // visible until `finishIfReady` reveals the target at landing.
            pageTree.layer?.opacity = 0
            controller.installPageTreeInShell()
            timing?.mark("page.install.end")
            AppLogDebug("[SpaceWindowSlot] band slide entering attached")
        }

        /// Puts every side of the slide in motion in one transaction, so on
        /// one clock: the leaving band out, the entering band in, and the
        /// backdrops.
        private func startMotion(_ controller: SpaceSessionWindowController) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            timing?.mark("animation.commit.begin")
            startBandAnimations()
            if let target = enteringSurface as? SidebarSpacePageViewController, target.style == .floating {
                leavingFloatingSurface?.animateSpaceSwitchBackdrop(to: target, duration: duration)
            }
            rampBackdrops(to: controller)
            for view in enteringBandViews {
                animate(view, from: enteringStartDx, to: 0)
            }
            releaseEnteringHeldViews()
            CATransaction.commit()
            // Nested in the run loop's implicit transaction, the commit
            // above only reaches the render server when this turn ends, and
            // a dormant switch's Browser spawn runs later in the same main
            // queue drain, blocking ~100 ms: the slide would only start once
            // that is over. Send it now.
            CATransaction.flush()
            startTime = committedStartTime ?? CACurrentMediaTime()
            timing?.mark("animation.clock_start", atMediaTime: startTime)
            timing?.mark("animation.transaction_submitted")
            // The theme ramp is driven from this thread; it shares the
            // slide's clock by starting from the same moment.
            startThemeRamp(startTime)
            finishIfReady()
        }

        /// Ramps the shell's backdrops to `controller`'s look from what they
        /// show now.
        private func rampBackdrops(to controller: SpaceSessionWindowController) {
            guard let split = slot?.shell?.split else { return }
            for backdrop in [split.sidebarHost.backdrop, split.contentHost.backdrop] {
                let from = backdrop.presentedFill
                // The backdrop's material resolves against its own
                // appearance, not the theme it follows: left inheriting
                // the window's, an Incognito Space's backdrop kept the
                // leaving Space's material until the landing.
                backdrop.appearance = controller.resolvedContentAppearance
                if backdrop === split.sidebarHost.backdrop {
                    split.sidebarHost.followTheme(of: controller)
                } else {
                    split.contentHost.followTheme(of: controller)
                }
                if let from {
                    backdrop.animateFill(from: from, duration: duration)
                }
            }
        }

        private func releaseEnteringHeldViews() {
            for view in enteringHeldViews { view.alphaValue = 1 }
            enteringHeldViews = []
        }

        /// Puts the entering content back to normal once it is the column's:
        /// band at rest, container clipping as it was, header and bottom bar
        /// visible again.
        private func restoreEnteringChrome() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            releaseEnteringHeldViews()
            for view in enteringBandViews {
                view.layer?.removeAnimation(forKey: Self.slideAnimationKey)
                view.layer?.removeAnimation(forKey: Self.swipePositionKey)
                view.layer?.transform = CATransform3DIdentity
            }
            enteringBandContainer?.layer?.masksToBounds = enteringContainerMaskedToBounds
            for (view, alpha) in enteringChromeAlphas {
                view.alphaValue = alpha
            }
            enteringChromeAlphas = []
            CATransaction.commit()
        }

        private func restoreLeavingBand() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for view in leavingBandViews {
                view.layer?.removeAnimation(forKey: Self.slideAnimationKey)
                view.layer?.removeAnimation(forKey: Self.swipePositionKey)
                view.layer?.transform = CATransform3DIdentity
            }
            leavingBandContainer.layer?.masksToBounds = leavingContainerMaskedToBounds
            leavingFloatingSurface?.setSpaceSwitchBackdropHidden(false)
            if !viewsToUnback.isEmpty {
                for view in viewsToUnback { view.wantsLayer = false }
                viewsToUnback = []
                for view in [leavingBandContainer] + leavingBandViews {
                    view.needsDisplay = true
                }
            }
            // Resident layers retain their pixels. Normal row/state updates
            // invalidate changed content; a slide alone needs no repaint.
            CATransaction.commit()
        }

        /// Resolves the slide now: lands on the entering tree if it has been
        /// attached, otherwise puts the leaving band back.
        func settle() {
            if interactive { cancelInteractive(); return }
            guard !finished else { return }
            timing?.mark("animation.forced_settle")
            fallbackTimer?.invalidate()
            fallbackTimer = nil
            slideDone = true
            if entering != nil {
                finishIfReady()
            } else {
                fail()
            }
        }

        /// The spawn did not produce a session: put the leaving band back.
        func fail() {
            if interactive { cancelInteractive(); return }
            guard !finished else { return }
            timing?.mark("animation.failed")
            finished = true
            fallbackTimer?.invalidate()
            fallbackTimer = nil
            restoreLeavingBand()
            enteringSurface?.setSwitchBandContentHidden(false)
            enteringSurface?.setSpaceSwitchBackdropHidden(false)
            restoreLeavingTheme()
            releaseBackdropAppearance()
            slot?.hostedBandSlideDidEnd(self)
            onSwapSettled?()
        }

        /// Hands the shell backdrops' appearance back to the window, which
        /// wears the presented session's again (see `startMotion`).
        private func releaseBackdropAppearance() {
            guard let split = slot?.shell?.split else { return }
            split.sidebarHost.backdrop.appearance = nil
            split.contentHost.backdrop.appearance = nil
        }

        private func finishIfReady() {
            guard !finished, slideDone, let entering else { return }
            timing?.mark("animation.cleanup.begin")
            finished = true
            fallbackTimer?.invalidate()
            fallbackTimer = nil
            // Commit the sidebar page, shared controls and page tree together
            // so a nested commit cannot expose a partially updated shell.
            // A slide that was turned around lands on the Space it was
            // leaving, whose page never left the screen.
            let landing = reversed ? (leaving ?? entering) : entering
            let departing = landing === entering ? leaving : entering
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            restoreEnteringChrome()
            if let pageLayer = landing.mainSplitViewController.view.layer {
                // Reveal the target page instantly when the sidebar lands,
                // including when a new switch forces this one to settle.
                pageLayer.opacity = 1
            }
            departing?.concealSidebarViewInShell()
            landing.installSessionViewInShell()
            departing?.removeSessionViewFromShell()
            // The entering page tree was mounted transparent; one that
            // leaves without having landed must not stay that way.
            departing?.mainSplitViewController.view.layer?.opacity = 1
            restoreLeavingBand()
            restoreLeavingTheme()
            enteringSurface?.setSpaceSwitchBackdropHidden(false)
            landing.completePresentationInShell()
            releaseBackdropAppearance()
            CATransaction.commit()
            timing?.mark("animation.cleanup.end")
            slot?.hostedBandSlideDidEnd(self)
            onSwapSettled?()
        }
    }

    /// The band slide in flight, if any. Started by `activateHosted` ahead of
    /// a cold spawn or by `presentHostedSession` for a warm switch; the
    /// entering session is attached by `presentHostedSession` either way.
    private var activeHostedBandSlide: HostedBandSlide?

    fileprivate func hostedBandSlideDidEnd(_ slide: HostedBandSlide) {
        if activeHostedBandSlide === slide {
            activeHostedBandSlide = nil
            verticalSwapCancel = nil
            shell?.split.floatingSidebarHost.finishSpaceSwitch()
        }
    }

    /// New Incognito Spaces have neither a rendered pip nor a ready Browser.
    /// Render their icon first and hold selection until the content slide
    /// starts. Existing Spaces keep the normal immediate-selection path.
    private func prepareNewIncognitoSelection(fromSpaceId: String,
                                              toSpaceId: String) -> SpacesStripRowView? {
        guard SpaceManager.isIncognitoSpaceId(toSpaceId),
              windowsBySpaceId[toSpaceId] == nil, dormantSessionsBySpaceId[toSpaceId] == nil,
              !PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional,
              !isCreatingSpace, Self.swapAnimationDuration > 0,
              let shell, shell.window.isVisible,
              let leaving = visibleController, leaving.spaceId == fromSpaceId,
              leaving.mainSplitViewController.isViewLoaded else { return nil }
        let surface = spaceSwitchSurface(of: leaving)
        guard surface.view.window === shell.window,
              !surface.view.isHiddenOrHasHiddenAncestor,
              !surface.spaceSwitchBandFrame.isEmpty,
              let strip = surface.spacesStripRowView, !strip.showsPagination else { return nil }
        strip.holdSelection(on: fromSpaceId, until: toSpaceId)
        return strip
    }

    /// Starts the band slide on the leaving session's sidebar. Returns nil
    /// when nothing can animate (no band, zero duration, shell not on
    /// screen), in which case the caller presents instantly.
    private func beginHostedBandSlide(leaving: SpaceSessionWindowController,
                                      enteringSpaceId: String,
                                      direction: SwapDirection,
                                      onSwapSettled: (() -> Void)?,
                                      interactive: Bool = false) -> HostedBandSlide? {
        let timing = timingForSpaceSwitch(spaceId: enteringSpaceId)
        timing?.mark("animation.setup.begin")
        verticalSwapCancel?()
        windowSlideCancel?()
        // Both sidebar modes animate in their persistent shell-owned host.
        // A collapsed docked column must not veto a visible floating panel.
        guard let shell, shell.window.isVisible,
              leaving.mainSplitViewController.isViewLoaded else { return nil }
        let prevSurface = spaceSwitchSurface(of: leaving)
        guard PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional && interactive
                || (prevSurface.view.window === shell.window && !prevSurface.view.isHiddenOrHasHiddenAncestor)
        else { return nil }
        let pageSlide = interactive && PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        let root = pageSlide ? shell.split.contentHost.view
            : ((prevSurface as? SidebarSpacePageViewController)?.style == .floating
                ? shell.split.floatingSidebarHost.view : shell.split.sidebarHost.view)
        let bandInSurface = prevSurface.spaceSwitchBandFrame
        let bandFrame = pageSlide ? root.bounds : prevSurface.view.convert(bandInSurface, to: root)
        let duration = Self.swapAnimationDuration
        AppLogInfo("[SpaceWindowSlot] band slide \(leaving.spaceId) -> \(enteringSpaceId): band=\(bandFrame) duration=\(duration)")
        guard (interactive || duration > 0), bandFrame.width > 0, bandFrame.height > 0 else {
            return nil
        }
        // A menu or keyboard switch can leave the create form open. Restore
        // its source theme before saving the theme the slide will put back.
        if !interactive, leaving.spaceId != enteringSpaceId {
            shell.split.sidebar?.dismissCreateSpaceOverlay(animated: false)
        }
        // Ramp the leaving tree's theme and tint to the entering Space's so
        // the hand-over lands on matching colors; restored afterwards since
        // the leaving tree keeps its own Space.
        let prevThemeContext = leaving.browserState.themeContext
        let sourceTheme = prevThemeContext.currentTheme
        let sourceMirrors = prevThemeContext.mirrorsSharedTheme
        // An Incognito Space has no persisted theme — `resolvedTheme` would
        // answer the global one — and always shows the fixed Incognito theme.
        let targetTheme = SpaceManager.isIncognitoSpaceId(enteringSpaceId)
            ? Theme.incognito
            : manager?.resolvedTheme(forSpaceId: enteringSpaceId) ?? sourceTheme
        let sourceColorHex = manager?.spaces.first(where: { $0.spaceId == leaving.spaceId })?.colorHex
        let targetColorHex = manager?.spaces.first(where: { $0.spaceId == enteringSpaceId })?.colorHex
        let slide = HostedBandSlide(
            slot: self,
            leaving: leaving,
            enteringSpaceId: enteringSpaceId,
            root: root,
            bandFrame: bandFrame,
            leavingBandViews: pageSlide ? [leaving.mainSplitViewController.view] : prevSurface.spaceSwitchBandViews,
            leavingBandContainer: pageSlide ? root : prevSurface.spaceSwitchBandContainer,
            leavingPinnedStrip: pageSlide ? nil : prevSurface.spaceSwitchPinnedStrip,
            direction: direction,
            duration: duration,
            interactive: interactive,
            pageSlide: pageSlide,
            updateInteractiveChrome: { progress in
                prevThemeContext.mirrorsSharedTheme = false
                prevThemeContext.setTheme(Self.interpolatedTheme(from: sourceTheme, to: targetTheme, progress: progress))
            },
            startLeavingChrome: { [weak prevSurface] in
                prevSurface?.spacesStripRowView?.releaseHeldSelection(for: enteringSpaceId, duration: duration)
                prevSurface?.rampSpaceTint(fromHex: sourceColorHex, toHex: targetColorHex, duration: duration)
            },
            startThemeRamp: { [weak self] startTime in
                self?.rampWindowTheme(prevThemeContext, from: sourceTheme, to: targetTheme,
                                      duration: duration, startTime: startTime)
            },
            restoreLeavingTheme: { [weak self, weak prevSurface] in
                prevSurface?.spacesStripRowView?.releaseHeldSelection(for: enteringSpaceId)
                self?.themeRampTimer?.invalidate()
                self?.themeRampTimer = nil
                prevThemeContext.setTheme(sourceTheme)
                prevThemeContext.mirrorsSharedTheme = sourceMirrors
            }
        )
        slide.timing = timing
        slide.onSwapSettled = onSwapSettled
        activeHostedBandSlide = slide
        verticalSwapCancel = { [weak slide] in slide?.settle() }
        slide.start()
        return slide
    }

    /// Returns the direction the new Space should appear to enter from.
    /// `.forward` means the target sits to the right of the previous Space in
    /// the strip → the new window slides in from the right, the previous
    /// slides off to the left. `.backward` mirrors that. Unknown previous
    /// (e.g. first activation) defaults to `.forward` so the motion is
    /// consistent.
    private func swapDirection(previousSpaceId: String?, targetSpaceId: String) -> SwapDirection {
        guard let manager,
              let previousSpaceId,
              let previousIdx = manager.spaces.firstIndex(where: { $0.spaceId == previousSpaceId }),
              let targetIdx = manager.spaces.firstIndex(where: { $0.spaceId == targetSpaceId }) else {
            return .forward
        }
        return targetIdx >= previousIdx ? .forward : .backward
    }

    enum SwapDirection { case forward, backward }

    /// Per-frame interpolation of `context`'s theme from `from` to `to` over
    /// `duration`. `BrowserThemeContext.setTheme` notifies themed views which
    /// re-resolve their colors synchronously, but the resulting layer writes
    /// don't animate on their own — so driving the model each frame is what
    /// makes the whole-window color transition visible. Mirroring is disabled
    /// for the duration so a global theme tick can't fight the ramp.
    ///
    /// `clampCatchUpStep` caps how much progress a single tick may advance
    /// after a main-thread block froze the timer (the spawn's createBrowser),
    /// so the stalled span lands across the few ticks left before the reveal
    /// instead of in one frame. The tick cadence and the progress→time
    /// mapping are unchanged (no rebase); landing trails the uncapped
    /// catch-up by at most two ticks (~33 ms). Only the fresh-spawn leg opts
    /// in: the clicked path stays behavior-identical to the pre-existing
    /// ramp, and the materialize leg deliberately does not opt in — its
    /// rebuild covers the whole slide, so a capped catch-up would freeze the
    /// leaving window's color mid-way and make the reveal cut LARGER, not
    /// smaller.
    private func rampWindowTheme(
        _ context: BrowserThemeContext,
        from: Theme,
        to: Theme,
        duration: TimeInterval,
        startTime start: CFTimeInterval = CACurrentMediaTime(),
        clampCatchUpStep: Bool = false
    ) {
        themeRampTimer?.invalidate()
        themeRampTimer = nil
        guard duration > 0 else {
            context.setTheme(to)
            return
        }
        context.mirrorsSharedTheme = false
        var lastProgress = 0.0
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak context] t in
            guard let context else { t.invalidate(); return }
            var progress = min(1.0, (CACurrentMediaTime() - start) / duration)
            if clampCatchUpStep, progress - lastProgress > 0.35 {
                progress = lastProgress + 0.35
            }
            lastProgress = progress
            let eased: CGFloat = progress < 0.5
                ? 2 * progress * progress
                : 1 - pow(-2 * progress + 2, 2) / 2
            context.setTheme(Self.interpolatedTheme(from: from, to: to, progress: eased))
            if progress >= 1.0 { t.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        themeRampTimer = timer
    }

    /// Builds a theme whose palette is `from` blended toward `to` by
    /// `progress`, across every `ColorRole` and the navigation gradient's
    /// stops, for both light and dark.
    static func interpolatedTheme(from: Theme, to: Theme, progress: CGFloat) -> Theme {
        let theme = Theme(id: to.id, name: to.name)
        for role in ColorRole.allCases {
            let f = from.colorPair(for: role)
            let t = to.colorPair(for: role)
            theme.setColor(
                light: lerpColor(f.light, t.light, progress),
                dark: lerpColor(f.dark, t.dark, progress),
                for: role
            )
        }
        theme.blendedNavigationColors = blendedNavigationColors(from: from, to: to, progress: progress)
        theme.blendedNavigationNoise = from.navigationNoise + (to.navigationNoise - from.navigationNoise) * progress
        return theme
    }

    /// Blend the primary and accents separately. A missing accent starts or
    /// ends transparent in the hue of the corresponding accent on the other side.
    private static func blendedNavigationColors(from: Theme, to: Theme, progress: CGFloat) -> [ColorPair] {
        let fromColors = navigationStops(of: from)
        let toColors = navigationStops(of: to)
        let count = max(fromColors.count, toColors.count)
        func transparent(_ colors: ColorPair) -> ColorPair {
            ColorPair(light: colors.light.withAlphaComponent(0), dark: colors.dark.withAlphaComponent(0))
        }
        return (0..<count).map { index in
            let source = index < fromColors.count ? fromColors[index] : transparent(toColors[index])
            let destination = index < toColors.count ? toColors[index] : transparent(fromColors[index])
            return ColorPair(light: lerpColor(source.light, destination.light, progress),
                             dark: lerpColor(source.dark, destination.dark, progress))
        }
    }

    /// A theme's navigation stops: its gradient's, or its flat overlay once.
    private static func navigationStops(of theme: Theme) -> [ColorPair] {
        guard let light = theme.navigationColors(for: .light),
              let dark = theme.navigationColors(for: .dark),
              light.count == dark.count else {
            return [theme.colorPair(for: .windowOverlayBackground)]
        }
        return zip(light, dark).map { ColorPair(light: $0, dark: $1) }
    }

    private static func lerpColor(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        // Some role defaults resolve to catalog/system colors that don't expose
        // RGBA components; if either side can't convert, snap to the target.
        guard let ca = a.usingColorSpace(.sRGB), let cb = b.usingColorSpace(.sRGB) else {
            return b
        }
        return NSColor(
            srgbRed: ca.redComponent + (cb.redComponent - ca.redComponent) * t,
            green: ca.greenComponent + (cb.greenComponent - ca.greenComponent) * t,
            blue: ca.blueComponent + (cb.blueComponent - ca.blueComponent) * t,
            alpha: ca.alphaComponent + (cb.alphaComponent - ca.alphaComponent) * t
        )
    }

    // MARK: - Native window tab group

    /// True when any window in this slot is currently in native macOS
    /// fullscreen. In fullscreen the slot's whole native tab group shares one
    /// macOS Space, so a sibling Space window that has been detached from the
    /// group must be re-attached before it is surfaced (a cold-launch restore
    /// reconcile hard-`orderOut`s siblings, which AppKit pops out of the group
    /// — see `reconcileRestoreVisibility`). Surfacing a still-detached window
    /// while the leaving window owns its own fullscreen Space otherwise makes
    /// macOS spawn a blank fullscreen Space. Consumed by `activate`'s switch
    /// path.
    private var slotHasFullScreenWindow: Bool {
        windowsBySpaceId.values.contains {
            $0.window?.styleMask.contains(.fullScreen) == true
        }
    }


    /// Adds or removes `.moveToActiveSpace` across every window in this slot in
    /// response to its visible window entering/leaving native fullscreen.
    /// Forwarded from `SpaceSessionWindowController`'s will-enter / will-exit
    /// fullscreen notifications.
    ///
    /// `.moveToActiveSpace` (armed on hidden slot windows — see
    /// `scheduleMoveToActiveSpaceStrip` for the lifecycle) makes macOS pull a
    /// window into the frontmost Space when it is shown or the app activates —
    /// exactly what a hidden sibling needs so it surfaces on the user's
    /// current desktop. But it is destructive for a window that owns its own
    /// native fullscreen Space: once a SECOND user-perceived window enters
    /// fullscreen (its own macOS Space), the next app activation drags this
    /// slot's fullscreen window out of its Space, leaving an empty black
    /// desktop in Mission Control. So a window must not carry
    /// `.moveToActiveSpace` while its slot is in fullscreen. Applied across
    /// the whole slot because its windows share one fullscreen Space (hidden
    /// siblings are re-grouped into it by `syncSlotTabGroup` on the next
    /// switch); the exit hook re-arms the slot's hidden windows. Corrections
    /// for transitions that settle differently than the will-hooks promised
    /// come in through `reconcileFullScreenWithWindowState`.
    func windowFullScreenStateChanged(isFullScreen: Bool) {
        self.isFullScreen = isFullScreen
        // Capture the new fullscreen state in the cross-launch snapshot so the
        // slot reopens fullscreen (or not) next launch. The will-enter/exit
        // hooks can fire before AppKit flips the styleMask, so the snapshot
        // reads `isFullScreen` (tracked here) rather than a live styleMask.
        manager?.persistSlotsSnapshot()
        if isFullScreen {
            // Will-enter is a promise, not a fact: AppKit can fail or cancel
            // the enter transition without ever firing will-exit (Chromium's
            // own fullscreen controller handles the same case). Re-derive from
            // the styleMask once the transition has settled — a no-op when the
            // enter completed or the user has already exited again.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.fullScreenEnterVerifyDelay) { [weak self] in
                self?.reconcileFullScreenWithWindowState()
            }
        }
    }

    /// How long after a will-enter fullscreen notification the slot verifies
    /// the transition actually landed. AppKit's enter animation settles well
    /// under a second; the margin covers slow machines and displays. A failed
    /// or cancelled enter fires NO will-exit, so without this check the flag —
    /// and everything keyed off it — would stay fullscreen forever.
    private static let fullScreenEnterVerifyDelay: TimeInterval = 3.0

    /// Re-derives `isFullScreen` from the slot windows' live styleMask and, on
    /// a mismatch, routes the correction through `windowFullScreenStateChanged`
    /// — the flag's single writer — so `.moveToActiveSpace` and the restore
    /// snapshot are corrected with it. Only called at transition SETTLE points
    /// (did-enter/did-exit, after a window close, the failed-enter verify):
    /// mid-transition the mask and the will-hooks legitimately disagree, so
    /// this must not run from arbitrary code.
    ///
    /// Heals the two paths that change fullscreen state without a will-exit:
    ///  - closing a fullscreen window (a tab-driven hand-off previously left
    ///    the flag stuck true — siblings kept `.moveToActiveSpace` stripped
    ///    and the snapshot force-restored fullscreen next launch);
    ///  - a failed/cancelled enter transition.
    /// Derived from the surviving windows rather than assumed false because
    /// AppKit can promote a tabbed sibling INTO a dying window's fullscreen
    /// Space — the flag staying true is then correct.
    func reconcileFullScreenWithWindowState() {
        // The verification timer can fire during a cross-display exit.
        guard fullscreenTargetDisplayId == nil else { return }
        syncPresentedSessionFullScreenWithShell()
        guard isFullScreen != slotHasFullScreenWindow else { return }
        windowFullScreenStateChanged(isFullScreen: slotHasFullScreenWindow)
    }

    /// Hosted: the presented session's own fullscreen state, and Chromium's
    /// logical state for its Browser, were set from the will-enter/will-exit
    /// promise (`shellFullScreenWillChange`). At a settle point they are
    /// re-derived from the shell's actual style mask the same way the slot
    /// flag above is, so a failed or cancelled enter — no will-exit ever
    /// fires — does not leave the session, or a tab's DOM fullscreen, in a
    /// fullscreen the shell never entered. Idempotent: a settle after a
    /// completed transition changes nothing.
    private func syncPresentedSessionFullScreenWithShell() {
        guard let shell, let visible = visibleController else { return }
        let isNativeFullScreen = shell.window.styleMask.contains(.fullScreen)
        if visible.browserState.isInFullScreenMode != isNativeFullScreen {
            visible.browserState.toggleFullScreenMode(isNativeFullScreen)
        }
        visible.pushShellFullscreenToChromium(isNativeFullScreen)
    }

    /// Marks this slot for fullscreen re-entry after a cold-launch restore. Set
    /// by `SpaceManager.slotForRestoreIndex` for a snapshot entry that was
    /// fullscreen last session; consumed once by `applyPendingRestoreFullScreen`.
    func markPendingRestoreFullScreen() {
        pendingRestoreFullScreen = true
    }

    /// Re-enters native fullscreen on the slot's active window after restore,
    /// if it was fullscreen last session. Runs at most once. The active window
    /// owns the slot's single fullscreen Space; siblings stay normal/hidden and
    /// re-group into it on the next switch (`syncSlotTabGroup`). Letting each
    /// restored window keep its own fullscreen state instead would make macOS
    /// spawn a separate Space per window and orphan the hidden ones — which is
    /// why restore comes back normal first (see Chromium session_restore.cc).
    /// True from the moment `applyPendingRestoreFullScreen` schedules the
    /// deferred `toggleFullScreen` until that toggle has been issued.
    /// `pendingRestoreFullScreen` is consumed at scheduling, but the slot's
    /// windows only start reporting `.fullScreen` once the toggle fires — a
    /// restore reconcile pass landing in that gap must still treat the slot
    /// as sharing a fullscreen Space, or it would hard-orderOut (and thereby
    /// detach) the siblings the previous pass just grouped for the re-entry.
    private var fullScreenReentryInFlight = false

    private func applyPendingRestoreFullScreen(activeWindow: NSWindow) {
        guard pendingRestoreFullScreen, activeWindow.isVisible else { return }
        pendingRestoreFullScreen = false
        guard !activeWindow.styleMask.contains(.fullScreen) else { return }
        fullScreenReentryInFlight = true
        // Defer one runloop turn so the just-surfaced window has settled before
        // the fullscreen transition begins; re-check the state at fire time.
        DispatchQueue.main.async { [weak self, weak activeWindow] in
            defer { self?.fullScreenReentryInFlight = false }
            guard let self, let activeWindow,
                  !activeWindow.styleMask.contains(.fullScreen) else { return }
            self.restoredFullScreenOwesKey = true
            self.toggleShellFullScreen()
        }
    }

    /// The re-entry issued by `applyPendingRestoreFullScreen` has yet to
    /// settle. AppKit brings the shell's fullscreen Space on screen without
    /// making the shell key, while Chromium activates the last active window
    /// when its replay ends, so key can stay on a shell in a Space the user no
    /// longer sees: shortcuts and menu commands then act on that one.
    private var restoredFullScreenOwesKey = false

    /// Where key and the shell are once a restored fullscreen has settled.
    struct RestoredFullScreenKeyState {
        var isAppActive: Bool
        var hasModalWindow: Bool
        /// The shell is in the Space its display shows.
        var isOnActiveSpace: Bool
        /// The shell or one of its child windows is key.
        var groupOwnsKey: Bool
        /// Nil when the app has no key window.
        var keyWindowIsOnActiveSpace: Bool?

        /// Only a shell the user is looking at takes key, and only from a
        /// window they are not: one still in view (Settings, a shell on
        /// another display) keeps it.
        var takesKey: Bool {
            isAppActive && !hasModalWindow && isOnActiveSpace && !groupOwnsKey
                && keyWindowIsOnActiveSpace != true
        }
    }

    /// Stand in for the window server in tests, which cannot put a shell in a
    /// fullscreen Space of its own.
    var restoredFullScreenKeyStateForTesting: RestoredFullScreenKeyState?
    var takeKeyForRestoredFullScreenForTesting: (() -> Void)?

    private func takeKeyForRestoredFullScreen() {
        guard let shell, shellFullScreenTransitionTarget == nil,
              fullscreenTargetDisplayId == nil, shellIsOrWillBeFullScreen else { return }
        let state = restoredFullScreenKeyStateForTesting ?? RestoredFullScreenKeyState(
            isAppActive: NSApp.isActive,
            hasModalWindow: NSApp.modalWindow != nil,
            isOnActiveSpace: shell.window.isOnActiveSpace,
            groupOwnsKey: shell.window.groupOwnsKey,
            keyWindowIsOnActiveSpace: NSApp.keyWindow?.isOnActiveSpace)
        AppLogInfo("[SpaceWindowSlot] restored fullscreen settled: takesKey=\(state.takesKey) \(state)")
        guard state.takesKey else { return }
        if let takeKeyForRestoredFullScreenForTesting {
            takeKeyForRestoredFullScreenForTesting()
        } else {
            shell.window.makeKeyAndOrderFront(nil)
        }
    }

    /// Hosted counterpart of ordering a spawned window in behind the user's
    /// windows: the reveal for a window the user did not ask to see — a
    /// background `SpaceManager.openWindow` into a slot minted because no
    /// user window was open. The shell goes on screen behind whatever the
    /// user is looking at, never key and without activating the app; a
    /// later switch to the Space fronts it through the normal path.
    func orderBackSpawnedWindow(_ controller: SpaceSessionWindowController) {
        guard !isAthenaSidebarHidden, let shell else { return }
        awaitsInitialChromiumShow = false
        if !shell.window.isVisible {
            shell.window.orderBack(nil)
        }
        AppLogInfo("[SpaceWindowSlot] ordered spawned window \(controller.windowId) in behind the user's windows")
    }

    /// Space ids whose next `registerWindow` belongs to a restored
    /// sibling-Space window that must stay invisible for the whole restore
    /// burst. Marked by `PhiChromiumCoordinator.mainBrowserWindowCreated`
    /// BEFORE the controller init (registration runs inside that init, so a
    /// post-init conceal would lose the race against the registration-time
    /// tab-group enrollment below); consumed by `registerWindow`.
    private var pendingRestoreConcealSpaceIds: Set<String> = []

    /// Marks the restored window that is about to register for `spaceId` as
    /// a concealed sibling: `registerWindow` then skips the slot tab-group
    /// enrollment for it and conceals the window before Chromium's
    /// post-construction Show() can surface it.
    ///
    /// Why concealment must include staying OUT of the native tab group:
    /// grouped windows share one frame, and AppKit's automatic tabbing makes
    /// the last-shown window the group's selected tab — a transparent
    /// selected tab renders the whole shared frame transparent (the visible
    /// active window "disappears" behind it until the reconcile pops the
    /// siblings out). As an ungrouped window it surfaces alone — transparent
    /// and inert — while the active window's frame stays untouched. The next
    /// `syncSlotTabGroup` regroups it once it is genuinely surfaced — the
    /// same regroup-on-resurface contract hidden siblings already follow
    /// after a hard orderOut (see `deferGroupingForReveal` in
    /// `registerWindow`).
    func markRestoredSiblingForConcealment(spaceId: String) {
        pendingRestoreConcealSpaceIds.insert(spaceId)
    }

    /// Which arriving window the coordinator marks: a window that came back
    /// through Chromium's session restore and is NOT the Space its slot is
    /// landing on. Every other window surfaces normally.
    ///
    /// `isRestoredWindow` is the load-bearing half, and the reason this is a
    /// rule rather than one more condition inline: a materialized ghost
    /// arrives through the pending-spawn claim, not the restore claim, and
    /// its slot is very often still showing the Space the user is switching
    /// AWAY from — so a predicate that only compared Spaces would conceal the
    /// window the user just asked for, and lose it (the restore-burst reveal
    /// that undoes concealment never runs for it).
    ///
    /// A slot with no landing Space still conceals: nil is the state of a
    /// slot whose entry named no active Space, and a restored sibling has no
    /// claim to be the one on screen just because nothing else has claimed it
    /// yet — the reconcile picks the visible window once the burst settles.
    ///
    /// Whether the window has a slot at all stays at the call site: an
    /// unslotted window (Incognito, shadow) is outside the whole question,
    /// not an answer of "do not conceal". Pure and static so the rule is
    /// pinned by table: it is one of the places a Chromium rebase is most
    /// likely to shift underneath this feature, and drift here shows up as a
    /// materialized window that is simply never visible.
    static func concealsRestoredSibling(isRestoredWindow: Bool,
                                        slotActiveSpaceId: String?,
                                        windowSpaceId: String) -> Bool {
        isRestoredWindow && slotActiveSpaceId != windowSpaceId
    }

    /// The framework half of the bridge pair can lag this header during
    /// development (it only re-syncs on a Chromium rebuild), and a hard call
    /// into a framework that predates this selector raises
    /// `doesNotRecognizeSelector` and takes the app down. Skipping is safe:
    /// an old framework never marks a window, and both directions are
    /// documented no-ops for unmarked windows — concealed restores just load
    /// eagerly, the pre-feature behavior.
    private static func setRestoredSiblingConcealedIfSupported(_ concealed: Bool, windowId: Int64) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.setRestoredSiblingConcealed(_:windowId:)))
        else { return }
        bridge.setRestoredSiblingConcealed(concealed, windowId: windowId)
    }

    /// Keeps the macOS Window menu (and Dock window list) showing exactly one
    /// entry per user-perceived window: the slot's visible Space. The sibling
    /// Space windows are real NSWindows tabbed into the slot's group but hidden
    /// behind the active one, so without this they'd each list as a separate
    /// "window" the user never opened. Re-run whenever the visible Space or the
    /// set of slot windows changes.
    private func updateWindowsMenuExclusion() {
        let visibleWindow = visibleController?.window
        for controller in windowsBySpaceId.values {
            guard let window = controller.window else { continue }
            window.isExcludedFromWindowsMenu = window !== visibleWindow
        }
    }

    // MARK: - Registration (called by SpaceManager / SpaceSessionWindowController)

    /// Registers (or replaces) the controller hosting `spaceId` in this slot.
    /// Idempotent. Window controllers call this from `init` once their slot
    /// has been resolved by the coordinator.
    ///
    /// Side effects beyond the map insert:
    ///  - Applies any pending frame queued by `activate`'s spawn path so the
    ///    new NSWindow surfaces in the previously visible window's frame.
    ///  - Observes the window's `didBecomeKey` so `visibleController` and
    ///    `activeSpaceId` track reality (manual ⌘`, Dock click, etc.) and
    ///    so the manager's `keySlot` updates to this slot.
    ///  - Initializes `visibleController` on the very first registration so
    ///    the first launched window owns the "visible" slot without waiting
    ///    for a key event.
    ///  - Applies any persisted per-Space theme override so the new window
    ///    adopts it on first paint.
    func registerWindow(_ controller: SpaceSessionWindowController, for spaceId: String) {
        // Defense in depth against a double-spawn for one (slot, Space): if a
        // live, DIFFERENT controller is already registered here, don't silently
        // overwrite it — that orphans a window the slot's sweeps and cascade
        // (which iterate `windowsBySpaceId`) can no longer reach. The
        // `pendingSpawnSpaceIds` gate in `activate` is the primary guard; this
        // catches any other path that manages to double-register. Tear down the
        // orphan's observers now (mirroring `evictWindow`) so its stale
        // didBecomeKey can't adopt this replacement, then retire its window via
        // the same deferred-close path a profile-change respawn uses (drained
        // near the end of this method).
        if let dormant = dormantSessionsBySpaceId.removeValue(forKey: spaceId), dormant !== controller {
            // A window for this Space arrived some other way (session
            // restore, a Chromium-side open): the pre-built session is
            // surplus.
            AppLogInfo("[SpaceWindowSlot] registerWindow(\(spaceId)): dropping dormant session \(dormant.windowId) for arriving window \(controller.windowId)")
            dormant.discardDormant()
        }
        if let existing = windowsBySpaceId[spaceId], existing !== controller {
            AppLogWarn("[SpaceWindowSlot] registerWindow(\(spaceId)): replacing already-registered window \(existing.windowId) with \(controller.windowId)")
            pendingCloseOnReplacementBySpaceId[spaceId] = existing
        }
        windowsBySpaceId[spaceId] = controller
        MainActor.assumeIsolated {
            controller.mainSplitViewController.useMediaController(sidebarMediaController)
        }
        manager?.noteSlotWindowsDidChange()
        // Chromium records its "recently closed" stack inside its own close
        // handshake, before AppKit reports the close, so it needs this pairing
        // up front to stamp the Space into the restore entry — that is what
        // lets a reopened window return to this Space instead of whichever one
        // is active. A window's Space never changes, so publishing once here is
        // enough; Chromium drops the entry with the window's Browser.
        ChromiumLauncher.sharedInstance().bridge?.setWindowSpace(
            spaceId, forWindowId: Int64(controller.windowId))
        if !isAthenaSidebarHidden { manager?.hasEverHostedSlotWindow = true }
        // The spawn for this Space has landed — clear the in-flight gate.
        pendingSpawnSpaceIds.remove(spaceId)
        // Drain any spawn-intent entry for this windowId. On the async
        // callback path `claimPendingSpawn` consumed it already; on the
        // synchronous path `absorbCurrentSpawn` wrote it moments ago and
        // nothing reads it after this point — leaving it would strand one
        // entry per spawn for the slot's lifetime.
        pendingSpawnSpaceIdByWindowId.removeValue(forKey: controller.windowId)
        defer {
            manager?.pushSpaceStateToChromium()
            // Snapshot the live layout so the next launch can route
            // session-restored windows back to their original Space. A reopen
            // replaying a saved group refuses here on every one of its windows
            // and writes once from its own completion instead — see
            // `SpaceManager.mayPersistSlotsSnapshot`.
            manager?.persistSlotsSnapshot()
        }
        registerHostedSession(controller, spaceId: spaceId)
    }

    /// Records that `spaceId`'s next window close is going to be the
    /// result of the user closing the last tab in this Space, not
    /// the result of closing the window itself. Called from
    /// `Tab.close()` — the tab-row ✕ button and every other UI path
    /// that funnels into it — right before dispatching the
    /// IDC_CLOSE_TAB command, when the active Space's tab count is
    /// about to drop to zero. ⌘W (`CommandDispatcher` IDC_CLOSE_TAB)
    /// deliberately does NOT call this: closing the last tab with ⌘W
    /// tears the whole slot down like ⇧⌘W instead of switching to a
    /// sibling Space. Incognito Spaces never get here on a last-tab
    /// close — both paths intercept it and route into the confirmed
    /// Space teardown (`SpaceManager.requestCloseIncognitoSpace`).
    ///
    /// The predicted auto-close does not actually happen any more: the
    /// window enters placeholder mode instead, and
    /// `cancelTabDrivenClose` drops the marker and the composite
    /// captured below — on placeholder entry, on the Space's tab
    /// list going from empty back to non-empty (a tab inserted into
    /// the emptied strip, which also covers a strip re-filled in place
    /// of placeholder entry), or on a pending peek candidate settling
    /// (the settlement prologs in `BrowserState` plus the unconditional
    /// cancel in `adoptPeekTabIntoStrip`). Both fields are
    /// kept because the vetoed-close residual documented on
    /// `pendingTabDrivenCloseDeadlines` still consumes them.
    func markTabDrivenClose(for spaceId: String) {
        pendingTabDrivenCloseDeadlines[spaceId] = Date().addingTimeInterval(Self.tabDrivenCloseTTL)
    }

    /// Cancels what `markTabDrivenClose` armed for `spaceId`, marker and
    /// pre-captured composite together. Called on the three signals that
    /// falsify the marker's prediction: Chromium reporting the window
    /// entered placeholder mode
    /// (`PhiChromiumCoordinator.windowDidEnterPlaceholderMode`), the
    /// Space's tab list going from empty back to non-empty
    /// (`BrowserState.handleNewTabFromChromium` and its peek-adoption
    /// twin `adoptPeekTabIntoStrip` — any insertion that re-fills an
    /// emptied strip), and a pending peek candidate settling — cancelled
    /// in the settlement prologs of `resolvePeekCandidate` and
    /// `finishPeekCandidate` before any outcome branch (present / adopt /
    /// discard), so the cancel is independent of whether the queued close
    /// event or the async resolve applies first; strip adoption cancels
    /// again unconditionally. Each way the last-tab close left the window
    /// standing, so the auto-close the marker predicts never happens. Left
    /// armed it would live out its TTL and misclassify the user's next
    /// genuine close of this window as a tab-driven hand-off, switching the
    /// slot to a sibling Space instead of closing it. Idempotent — most
    /// runs have nothing to cancel.
    func cancelTabDrivenClose(for spaceId: String) {
        pendingTabDrivenCloseDeadlines.removeValue(forKey: spaceId)
    }

    /// Drops the controller for `spaceId`. Behavior splits on whether the
    /// close was tab-driven or window-driven:
    ///
    /// - Tab-driven (the user just closed the last tab in the visible Space)
    ///   AND another Space in the slot still has tabs: activate that
    ///   sibling. The user-perceived window stays alive showing the
    ///   sibling Space's content. **Currently unreachable from any user
    ///   gesture**: a last-tab close now leaves the window standing on the
    ///   placeholder page (or on a fresh tab, should anything re-fill the
    ///   strip in its place), and either survival cancels the marker
    ///   (`cancelTabDrivenClose`), so no close arrives here still tagged.
    ///   The branch survives for the one residual that can still leave a
    ///   live marker behind — an `IDC_CLOSE_TAB` vetoed by an
    ///   `onbeforeunload` prompt, after which a genuine window close inside
    ///   the TTL still lands here (a known defect, see
    ///   `pendingTabDrivenCloseDeadlines`).
    /// - Otherwise (user closed the window itself, OR every other
    ///   Space is also empty): tear down every remaining Space via
    ///   `cascadeCloseRemainingWindows`, which closes them through Chromium so
    ///   the entire user-perceived window goes away as a unit. If
    ///   this leaves SpaceManager with no slots at all, the slot is simply
    ///   dropped and the app keeps running with no windows (closing a window
    ///   never quits the app; only Cmd+Q / the Quit menu item terminate).
    ///
    /// The window-driven cascade fires even when the closed controller was
    /// not the tracked `visibleController`, as long as the close was not
    /// tab-driven: in the slot's native tab group `visibleController` can lag
    /// AppKit's selected tab, and gating the cascade on `wasVisible` alone let
    /// a real window close strand the slot's other Spaces with live tabs.
    /// Background closes that should NOT cascade (deleteSpace / changeProfile /
    /// respawnWindow) evict the controller first, so they early-return on the
    /// identity guard below and never reach this branch.
    func unregisterWindow(_ controller: SpaceSessionWindowController, for spaceId: String) {
        // Identity check, not just a key lookup: `changeProfile` evicts a
        // window from the registry before closing it, and by the time the
        // asynchronous teardown reaches `windowWillClose` the Space's
        // replacement window may already be registered under the same
        // spaceId. A stale unregister must neither remove the replacement
        // nor run the visible-close side effects (sibling handoff/cascade).
        guard windowsBySpaceId[spaceId] === controller else {
            // An evicted hosted session (deleted Space, closed Incognito Space,
            // profile respawn) still has its page tree, sidebar and floating
            // content resident in the shared shell; its Browser is gone now,
            // so they leave with it. A still-presented one is left to whatever
            // presents next, which conceals it.
            if controller.isHosted, visibleController !== controller {
                controller.leaveShell()
            }
            return
        }
        // Land a debounced frame write while the slot is still whole. This is
        // the last moment it can be written truthfully: the map is drained on
        // the next line, the cascade below freezes persistence outright, and
        // the write `removeSlot` does on the way out no-ops for the last slot —
        // which is precisely the one a reopen restores from. A drag in the
        // second before the user hit the red X would otherwise be lost, and the
        // snapshot would keep an older position for good.
        // Mid-cascade this reduces to nothing: `persistSlotsSnapshot` refuses
        // to write while any slot is tearing down (and in the other states
        // `mayPersistSlotsSnapshot` names), so the flush cannot smuggle a
        // half-drained group into the snapshot. A refused flush keeps the
        // change pending rather than dropping it.
        manager?.flushPendingSlotsSnapshotPersist()
        windowsBySpaceId.removeValue(forKey: spaceId)
        // A restored sibling that closes before it was ever surfaced must not
        // leave its marker behind: the Space's next session in this slot
        // would have every presentation request dropped as "not yet surfaced".
        restoredSiblingsAwaitingPresent.remove(spaceId)
        manager?.noteSlotWindowsDidChange()
        defer { manager?.pushSpaceStateToChromium() }
        // Drain the marker unconditionally so a stale entry can't poison
        // a later re-spawn of the same Space in this slot. Honor it only
        // if it hasn't expired (see `tabDrivenCloseTTL`).
        let deadline = pendingTabDrivenCloseDeadlines.removeValue(forKey: spaceId)
        let isTabDriven = deadline.map { Date() < $0 } ?? false
        // An Incognito Space lives only as long as it has windows: once the
        // last one anywhere is gone, retire the Space itself. This covers
        // every close path that bypasses `closeIncognitoSpace` — a
        // window-driven slot cascade, a scripted window.close, the
        // tab-driven hand-off. Deferred a turn so a mid-cascade teardown
        // finishes reshaping this slot before the strip republishes
        // (`closeIncognitoSpace`'s own closes evict first and never get
        // here — the identity guard above already returned).
        if SpaceManager.isIncognitoSpaceId(spaceId) {
            DispatchQueue.main.async { [weak manager] in
                manager?.reapIncognitoSpaceIfWindowless(spaceId)
            }
        }
        // Closing a window fires no will-exit fullscreen notification, so a
        // fullscreen window that closes (e.g. a tab-driven close handing off
        // to a sibling below) would leave `isFullScreen` stuck true — siblings
        // keep `.moveToActiveSpace` stripped and the snapshot keeps
        // force-restoring fullscreen next launch. Deferred one turn: AppKit
        // may instead promote a tabbed sibling INTO the dying window's
        // fullscreen Space (the flag staying true is then correct), and that
        // promotion lands after willClose.
        if isFullScreen {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Never mid-cascade. The slot's window map is half-drained
                // there, so the reconcile reads "no fullscreen window left",
                // flips the flag, and persists a snapshot of a window group
                // that is already half gone — the group the next launch is
                // supposed to restore. The teardown settles the state either
                // way: it ends in `removeSlot` (which persists the surviving
                // slots) or, if vetoed, in `recoverFromVetoedCascade` (which
                // reconciles against the survivors).
                guard !self.isCascadingSlotClose else { return }
                self.reconcileFullScreenWithWindowState()
            }
        }
        // A window the controlled slot teardown is closing. It is already out
        // of the map (above); don't re-run a hand-off/cascade — the driver
        // (`cascadeCloseRemainingWindows`) already issued closes for the rest.
        // Just finish the slot once this drains the last window.
        if isCascadingSlotClose {
            // A background session's tree leaves the shell now. The presented
            // one stays on screen until the shell closes with the last
            // session, or until `recoverFromVetoedCascade` replaces it.
            if controller.isHosted, visibleController !== controller {
                controller.leaveShell()
            } else if controller.isHosted {
                cascadeClosedPresented = controller
            }
            shellCloseTrace?.log("session unregistered windowId=\(controller.windowId) remaining=\(windowsBySpaceId.count)")
            if windowsBySpaceId.isEmpty {
                isCascadingSlotClose = false
                cascadeClosedPresented = nil
                let shellClose = shellCloseTrace
                shellCloseTrace = nil
                manager?.removeSlot(self, shellClose: shellClose)
                shellClose?.log("slot removed, outcome=drained")
                manager?.answerReopenDeferredDuringHiddenClose()
            } else {
                hideShellIfCloseIsCommitted()
            }
            return
        }
        let wasVisible = (visibleController === controller)
        unregisterHostedSession(controller, spaceId: spaceId,
                                wasVisible: wasVisible, isTabDriven: isTabDriven)
    }

    /// Drives a window-driven slot teardown: closes every window still
    /// registered to this slot through Chromium, all of them or none.
    /// Chromium asks every Space's pages through `beforeunload` before it
    /// closes the first window, so staying on one page keeps the whole Window.
    ///
    /// AppKit's `NSWindow.close()` dropped the teardown of hidden,
    /// tab-grouped browser windows unpredictably; Chromium tears each Browser
    /// down deterministically. Each teardown later re-enters
    /// `unregisterWindow`, which (under `isCascadingSlotClose`) just drops
    /// that window from the map; the last drop clears the flag and removes
    /// the slot.
    private func cascadeCloseRemainingWindows() {
        // The Space on screen is asked first.
        let members = windowsBySpaceId.values.sorted {
            ($0 === visibleController ? 0 : 1, $0.windowId) < ($1 === visibleController ? 0 : 1, $1.windowId)
        }
        ChromiumLauncher.sharedInstance().bridge?.closeWindowGroup(
            members.map { NSNumber(value: $0.windowId) }
        ) { [weak self] closing in
            guard let self, self.isCascadingSlotClose, !self.windowsBySpaceId.isEmpty else { return }
            if closing {
                self.hideShellIfCloseIsCommitted()
                self.scheduleCascadeVetoRecovery()
            } else if self.manager?.isTerminating == true {
                // The quit closes these windows itself, or a page calls it off.
                self.scheduleCascadeVetoRecovery()
            } else {
                self.recoverFromVetoedCascade()
            }
        }
    }

    /// Poll interval for a cascade that is closing. A Chromium close
    /// roundtrip (close → browser teardown → `windowWillClose` →
    /// `unregisterWindow`) is well under 100ms, so a genuine cascade empties
    /// the slot far inside one interval.
    private static let cascadeVetoRecoveryDelay: TimeInterval = 2.0

    /// Watches a cascade whose every page agreed to close until the slot is
    /// empty. A page can still stop its own window from here: one that took a
    /// `beforeunload` handler only after it was asked prompts again. That
    /// window never re-enters `unregisterWindow`, and that drop is the only
    /// other thing that clears `isCascadingSlotClose`, so the flag would stay
    /// stuck for the slot's life and its Spaces become unroutable.
    ///
    /// Each deadline polls the close state of the windows still standing. The
    /// cascade is vetoed only when all of them report `.notAttempting` (the
    /// user kept them). Any `.attemptingClose` (a prompt is up) or `.gone`
    /// (mid-teardown) re-arms the timer, with no cap: a recovery fired while
    /// a prompt is unanswered would report the group close settled and commit
    /// the already-closed windows as plain closes.
    private func scheduleCascadeVetoRecovery() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cascadeVetoRecoveryDelay) { [weak self] in
            guard let self, self.isCascadingSlotClose,
                  !self.windowsBySpaceId.isEmpty else { return }
            var attempting = 0
            var gone = 0
            var kept = 0
            if let bridge = ChromiumLauncher.sharedInstance().bridge {
                for controller in self.windowsBySpaceId.values {
                    switch bridge.windowCloseState(forWindowId: Int64(controller.windowId)) {
                    case .attemptingClose, .unloading: attempting += 1
                    case .gone: gone += 1
                    case .notAttempting: kept += 1
                    @unknown default: attempting += 1
                    }
                }
            } else {
                // No bridge to interrogate — read as not-yet-terminal. Waiting
                // is always safe; recovering on a guess is the bug this poll
                // exists to prevent.
                attempting = self.windowsBySpaceId.count
            }
            guard attempting == 0, gone == 0 else {
                let closeId = self.shellCloseTrace.map { " close=\($0.id)" } ?? ""
                AppLogInfo("[SpaceWindowSlot] cascade close still in flight; re-polling (survivors=\(self.windowsBySpaceId.count) attempting=\(attempting) gone=\(gone) kept=\(kept))\(closeId)")
                // No member left since the last poll: the wait goes back on
                // screen, where it was before the early hide.
                if self.isShellHiddenForClose,
                   self.memberCountAtLastVetoPoll == self.windowsBySpaceId.count {
                    self.shellCloseTrace?.log("early hide undone: no member left in \(Self.cascadeVetoRecoveryDelay)s")
                    self.shell?.show()
                    self.manager?.answerReopenDeferredDuringHiddenClose()
                }
                self.memberCountAtLastVetoPoll = self.windowsBySpaceId.count
                self.scheduleCascadeVetoRecovery()
                return
            }
            self.recoverFromVetoedCascade()
        }
    }

    private func recoverFromVetoedCascade() {
        shellCloseTrace?.log("outcome=vetoed survivors=\(windowsBySpaceId.count)")
        shellCloseTrace = nil
        hidShellAheadOfTeardown = false
        isCascadingSlotClose = false
        // The survivors no longer close with the Window that was announced;
        // a later close of one of them must come back on its own.
        SpaceManager.sendWindowCloseRecord(
            "", windowIds: windowsBySpaceId.values.map(\.windowId), frontWindowId: nil,
            parkedGhosts: windowCloseGhosts,
            bridge: ChromiumLauncher.sharedInstance().bridge)
        windowCloseGhosts = []
        // Prefer the Space the user is looking at — the one whose beforeunload
        // prompt they answered was presented for it — then any surviving Space.
        // Every hosted session's `window` is the shared shell, so key/visible
        // state cannot tell the survivors apart.
        let presentedSurvivor = visibleController.flatMap { presented in
            windowsBySpaceId[presented.spaceId] === presented
                ? (key: presented.spaceId, value: presented) : nil
        }
        guard let survivor = presentedSurvivor ?? windowsBySpaceId.first else { return }
        AppLogInfo("[SpaceWindowSlot] cascade close vetoed; recovering on surviving Space \(survivor.key)")
        activeSpaceId = survivor.key
        // `visibleController`'s didSet re-pushes the Space→window routing map,
        // undoing the drop-out the stuck flag caused.
        presentHostedSession(survivor.value)
        // The session presented when the cascade began may already have
        // closed; presenting the survivor only conceals it, so take its tree
        // out of the shell as well.
        takeClosedPresentedOutOfShell()
        // `unregisterWindow`'s deferred reconcile skipped itself while the
        // cascade was armed, so a fullscreen slot whose teardown was vetoed
        // still carries the closed window's flag. Re-derive it from the
        // survivors before the snapshot below records it.
        reconcileFullScreenWithWindowState()
        // The frame observer refused every frame change while the cascade was
        // armed, so the slot's shared frame can be stale by now — a fullscreen
        // exit that landed mid-cascade is the concrete case. Re-seed it from the
        // window the user is actually left looking at. Skipped while the slot is
        // still fullscreen (the reconcile above has just refreshed that): the
        // survivor's frame is the screen rect there, and recording it would
        // discard the windowed frame every later switch and spawn inherits.
        if !slotHasFullScreenWindow {
            _ = resolveInheritedFrame(from: survivor.value)
        }
        manager?.persistActiveSpaceId(survivor.key)
        manager?.persistSlotsSnapshot()
        manager?.notifySlotBecameKey(self)
        // Windows survived the gesture, so the closes Chromium deferred are
        // plain window closes after all — let it commit them.
        manager?.reportWindowGroupCloseSettled()
    }

    /// Lets the slot's DISPLAY follow the window on screen during a window-driven
    /// cascade, without touching the persisted state that
    /// `handleWindowDidBecomeKey`'s cascade guard protects.
    ///
    /// That guard drops mid-cascade key changes as teardown churn — but the
    /// cascade honors `beforeunload`, so a background Space's prompt keeps its
    /// window on screen for as long as the user takes to answer, while
    /// `activeSpaceId` stays frozen on the Space presented before
    /// (measured: 6.3s of wrong icon, since `recoverFromVetoedCascade` unfreezes
    /// it only after the answer).
    ///
    /// Writes the display-facing pair only. Persistence must keep the closing
    /// group's own active Space (see the undo in `unregisterWindow`) so a "Leave"
    /// still reopens on it; `recoverFromVetoedCascade` persists the settled state.
    ///
    /// Hosted mode: the prompting Space has no window of its own to surface, so
    /// it is presented in the shell — without a slide, so its Browser is the
    /// presented one before Chromium parents the dialog to it.
    private func adoptSessionForDisplayDuringCascade(_ controller: SpaceSessionWindowController) {
        guard isCascadingSlotClose,
              windowsBySpaceId[controller.spaceId] === controller,
              visibleController !== controller else { return }
        AppLogInfo("[SpaceWindowSlot] cascade close in flight; presenting prompting Space \(controller.spaceId) for display")
        activeSpaceId = controller.spaceId
        presentHostedSession(controller)
        takeClosedPresentedOutOfShell()
    }

    /// The tree of the presented session that closed mid-cascade leaves the
    /// shell once another session has taken its place there.
    private func takeClosedPresentedOutOfShell() {
        guard let closed = cascadeClosedPresented else { return }
        cascadeClosedPresented = nil
        if closed !== visibleController {
            closed.leaveShell()
        }
    }

    /// Removes the controller registered for `spaceId` from this slot
    /// WITHOUT any of `unregisterWindow`'s visible-close side effects
    /// (sibling handoff / cascade). Used by `SpaceManager.changeProfile`
    /// before closing the old-profile window: window teardown is
    /// asynchronous, and an un-evicted registry entry would make the
    /// respawn's `activate` swap back to the dying window instead of
    /// spawning on the new profile — whose late unregister would then hand
    /// the slot off to a sibling Space. Eviction makes the respawn a
    /// guaranteed spawn and the late unregister a no-op (identity check).
    @discardableResult
    func evictWindow(for spaceId: String, removeSlotIfEmpty: Bool = true) -> SpaceSessionWindowController? {
        if activeHostedBandSlide?.enteringSpaceId == spaceId || activeSpaceId == spaceId {
            activeHostedBandSlide?.cancelInteractive()
        }
        guard let controller = windowsBySpaceId.removeValue(forKey: spaceId) else { return nil }
        restoredSiblingsAwaitingPresent.remove(spaceId)
        manager?.noteSlotWindowsDidChange()
        manager?.pushSpaceStateToChromium()
        manager?.persistSlotsSnapshot()
        if removeSlotIfEmpty, windowsBySpaceId.isEmpty, !presentsDormantSession {
            // A background slot whose only window was the evicted one is
            // done — mirror unregisterWindow's slot teardown, minus the
            // app-termination check (an eviction is never a user-driven
            // "close the last window" gesture). `respawnWindow` opts out:
            // its replacement registers into this slot momentarily.
            manager?.removeSlot(self)
        }
        return controller
    }

    /// Prepares one in-place Native controller replacement while Guest data
    /// is promoted into an account whose migration may have remapped the
    /// Space identifier.
    ///
    /// The old controller is removed from the registry without any close,
    /// sibling handoff, or spawn. The replacement is expected to register
    /// synchronously after this returns, using `destinationSpaceId`.
    @discardableResult
    func prepareAccountTransitionWindowReplacement(
        _ controller: SpaceSessionWindowController,
        from sourceSpaceId: String,
        to destinationSpaceId: String
    ) -> Bool {
        guard windowsBySpaceId[sourceSpaceId] === controller else {
            return false
        }

        prepareAccountTransitionPendingWindow(from: sourceSpaceId, to: destinationSpaceId)
        _ = evictWindow(for: sourceSpaceId, removeSlotIfEmpty: false)
        if activeSpaceId == sourceSpaceId || visibleController === controller {
            activeSpaceId = destinationSpaceId
        }
        manager?.pushSpaceStateToChromium()
        manager?.persistSlotsSnapshot()
        return true
    }

    /// Gives `controller` a window group of its own for `destinationSpaceId`
    /// when this group already has another window of that Space: registering
    /// it here would close that window with its pages. Nil when this group
    /// can take the replacement.
    func separateForAccountTransition(
        _ controller: SpaceSessionWindowController,
        from sourceSpaceId: String,
        to destinationSpaceId: String
    ) -> SpaceWindowSlot? {
        guard windowsBySpaceId[sourceSpaceId] === controller,
              let existing = windowsBySpaceId[destinationSpaceId], existing !== controller,
              let manager else { return nil }
        let wasShown = activeSpaceId == sourceSpaceId || visibleController === controller
        let separate = manager.createSlot(initialSpaceId: destinationSpaceId)
        _ = evictWindow(for: sourceSpaceId, removeSlotIfEmpty: false)
        if wasShown { activate(spaceId: destinationSpaceId, animated: false) }
        return separate
    }

    /// Remaps an empty slot captured while browser access was fenced.
    ///
    /// Crash recovery owns a Chromium window before its Native controller can
    /// be constructed. Apply the receipt's Space mapping to the slot and any
    /// still-pending spawn bookkeeping first, so registering the target-bound
    /// controller never publishes the retired Guest identifier.
    func prepareAccountTransitionPendingWindow(
        from sourceSpaceId: String,
        to destinationSpaceId: String
    ) {
        guard sourceSpaceId != destinationSpaceId else { return }

        if activeSpaceId == sourceSpaceId {
            activeSpaceId = destinationSpaceId
        }
        if lastRegularSpaceId == sourceSpaceId {
            lastRegularSpaceId = destinationSpaceId
        }
        if pendingSpawnSpaceIds.remove(sourceSpaceId) != nil {
            pendingSpawnSpaceIds.insert(destinationSpaceId)
        }
        let pendingWindowIds = pendingSpawnSpaceIdByWindowId.compactMap {
            windowId, spaceId in
            spaceId == sourceSpaceId ? windowId : nil
        }
        for windowId in pendingWindowIds {
            pendingSpawnSpaceIdByWindowId[windowId] = destinationSpaceId
        }
    }

    /// Profile-change respawn: replaces this slot's window for `spaceId` in
    /// place, with no detour through another Space. The current controller
    /// is evicted (so `activate` takes the spawn path and the old window's
    /// deferred unregister no-ops on the identity check) but its window
    /// stays on screen — the user keeps seeing the Space while the
    /// replacement spawns. The old window is closed only once the
    /// replacement registers (`registerWindow` drains
    /// `pendingCloseOnReplacementBySpaceId`): a profile load can make the
    /// spawn complete asynchronously, and closing up front would leave the
    /// slot window-less if the spawn fails.
    ///
    /// With `retryingStalledReplacement`, a call that finds the Space still
    /// active with no registered window but a pending replacement retries
    /// it: the earlier activation was dropped or its spawn stalled, and the
    /// old window is still on screen. It activates again; the pending old
    /// window stays queued, so the replacement's registration still closes
    /// it. A spawn still marked in flight (`pendingSpawnSpaceIds`) is given
    /// up first (`abandonStalledSpawn`): a spawn that never registers leaves
    /// the mark set, and the only caller (the pairing reset's rebind) retries
    /// after waiting its whole timeout, when a spawn still marked in flight is
    /// a stalled one. Its late profile-load callback creates nothing, and a
    /// window of it that registers anyway is queued for close like any
    /// replaced window. Without the flag this state is left alone, as the
    /// profile-change path always did.
    func respawnWindow(forSpaceId spaceId: String, animated: Bool = true,
                       retryingStalledReplacement: Bool = false) {
        if retryingStalledReplacement, activeSpaceId == spaceId, windowsBySpaceId[spaceId] == nil,
           hasPendingReplacement(for: spaceId) {
            AppLogInfo("[SpaceWindowSlot] respawnWindow(\(spaceId)): replacement never registered (spawn in flight: \(pendingSpawnSpaceIds.contains(spaceId))); activating again")
            abandonStalledSpawn(for: spaceId)
            activate(spaceId: spaceId, animated: animated)
            return
        }
        guard activeSpaceId == spaceId, let old = windowsBySpaceId[spaceId] else {
            // The slot moved on (user switched Spaces in the gap) or the
            // window is already gone — just retire any leftover window;
            // the queued tab replay runs on the next manual activation.
            AppLogInfo("[SpaceWindowSlot] respawnWindow(\(spaceId)): fallback — active=\(activeSpaceId ?? "nil"), window \(windowsBySpaceId[spaceId] == nil ? "absent" : "present")")
            if let leftover = evictWindow(for: spaceId) {
                closeRetiredWindow(leftover, recordsNothing: true)
            }
            return
        }
        AppLogInfo("[SpaceWindowSlot] respawnWindow(\(spaceId)): replacing window \(old.windowId) in place")
        evictWindow(for: spaceId, removeSlotIfEmpty: false)
        // Every respawn re-binds the Space to another profile, so the old
        // window's profile no longer hosts it: it is marked when it closes.
        respawnRetiredWindowIds.insert(old.windowId)
        pendingCloseOnReplacementBySpaceId[spaceId] = old
        activate(spaceId: spaceId, animated: animated)
    }

    /// Whether a respawn's old window for `spaceId` is still waiting for its
    /// replacement to register (`pendingCloseOnReplacementBySpaceId`).
    func hasPendingReplacement(for spaceId: String) -> Bool {
        pendingCloseOnReplacementBySpaceId[spaceId] != nil
    }

    /// Closes a respawn's old window for `spaceId` that still waits for its
    /// replacement although this slot has moved to another Space: no
    /// replacement will register here until the user returns to the Space,
    /// which then spawns on the Space's current binding.
    func closePendingReplacement(for spaceId: String) {
        guard let old = pendingCloseOnReplacementBySpaceId.removeValue(forKey: spaceId) else { return }
        AppLogInfo("[SpaceWindowSlot] closePendingReplacement(\(spaceId)): closing window \(old.windowId); slot is on \(activeSpaceId ?? "nil")")
        closeRetiredWindow(old, recordsNothing: respawnRetiredWindowIds.remove(old.windowId) != nil)
    }

    /// First Space in STRIP order (`manager.spaces`) that has a live
    /// controller with tabs in this slot. Deterministic, unlike iterating
    /// `windowsBySpaceId` directly — dictionary order made the tab-driven
    /// hand-off target vary between identical closes. Falls back to any
    /// tabbed sibling for a controller bound to a Space mid-deletion (no
    /// strip row anymore); an arbitrary hand-off still beats cascading the
    /// slot shut. Agent and Incognito Spaces are never hand-off targets
    /// (both scans): a last-tab close must not dump the user into an agent's
    /// hidden workspace or the Incognito Space.
    ///
    /// Only the tab-driven hand-off consults this, so it is currently
    /// unreachable outside the residual documented on `unregisterWindow`.
    private func firstSiblingWithTabs() -> String? {
        if let manager {
            for space in manager.spaces where manager.isAutomaticSwitchTarget(space) {
                if let candidate = windowsBySpaceId[space.spaceId],
                   !candidate.browserState.tabs.isEmpty {
                    return space.spaceId
                }
            }
        }
        return windowsBySpaceId.first(where: { entry in
            !SpaceManager.isIncognitoSpaceId(entry.key)
                && !MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentSpace(entry.key) })
                && !entry.value.browserState.tabs.isEmpty
        })?.key
    }

    /// Consumes a pending spawn intent for `windowId`. Returns nil when this
    /// windowId wasn't spawned by this slot.
    func consumePendingSpawnSpaceId(forWindowId windowId: Int) -> String? {
        pendingSpawnSpaceIdByWindowId.removeValue(forKey: windowId)
    }

    /// Called by `SpaceManager.claimPendingSpawn` when the windowId-keyed
    /// lookup missed but `currentSpawn` matches this slot. Backfills the
    /// per-windowId maps so the subsequent `registerWindow` (which fires
    /// inside the synchronous Chromium callback) picks up the inherited
    /// frame just as it would on the async path. Sidebar geometry stays on
    /// the shell and is never carried by a spawn.
    fileprivate func absorbCurrentSpawn(ctx: SpaceManager.SpawnContext, windowId: Int) {
        pendingSpawnSpaceIdByWindowId[windowId] = ctx.spaceId
        if let frame = ctx.inheritedFrame {
            pendingFrameByWindowId[windowId] = frame
        }
    }

    /// The restore twin of `absorbCurrentSpawn`'s frame line: queues the rect a
    /// window this slot did NOT spawn must surface on, for the `registerWindow`
    /// that follows to apply. Written unconditionally because the key is a
    /// windowId Chromium minted for this one arrival — nothing else can have
    /// queued against it — and only from
    /// `SpaceManager.claimRestoredWindow`, which owns the rule about which
    /// arrivals qualify.
    fileprivate func queueRestorePlacementFrame(_ frame: NSRect,
                                                forArrivingWindowId windowId: Int) {
        pendingFrameByWindowId[windowId] = frame
    }

    /// Returns the controller this slot has registered for `spaceId`, or
    /// nil. Used by theme application across slots.
    func windowController(for spaceId: String) -> SpaceSessionWindowController? {
        windowsBySpaceId[spaceId]
    }

    /// Whether this slot owns `spaceId`'s window — registered, or spawning
    /// and about to register (`pendingSpawnSpaceIds`). The in-flight half is
    /// what keeps an agent Space from being offered elsewhere during its spawn
    /// gap, and a switch resolved against another slot in that gap from
    /// spawning a second window for it.
    func hostsWindow(for spaceId: String) -> Bool {
        windowsBySpaceId[spaceId] != nil || pendingSpawnSpaceIds.contains(spaceId)
    }

    /// The route a switch to agent Space `spaceId` takes from this slot — see
    /// `SpaceManager.agentSpaceSwitchRoute` for the rule. `slotHostingWindow`
    /// names at most one slot: a window registers into exactly one map, and
    /// nothing moves it between slots any more.
    private func agentSpaceSwitchRoute(for spaceId: String) -> SpaceManager.AgentSpaceSwitchRoute {
        guard let manager else { return .local }
        let host = manager.slotHostingWindow(for: spaceId)
        let hostedElsewhere = host.map { $0 !== self } ?? false
        return SpaceManager.agentSpaceSwitchRoute(
            hostsWindowHere: host === self,
            anotherSlotHostsWindow: hostedElsewhere && host?.windowsBySpaceId[spaceId] != nil,
            anotherSlotIsSpawning: hostedElsewhere && host?.windowsBySpaceId[spaceId] == nil
        )
    }

    /// Whether this slot's switchers — the Spaces strip, the horizontal
    /// picker, the Spaces menu, ⌃-number and next/previous cycling — offer
    /// `space`. Every user Space is offered everywhere. An agent Space is
    /// offered only by the slot hosting its window: the agent operates one
    /// window, and only that window shows its Space. With no host at all (a
    /// persistent agent Space between tasks) it is offered everywhere and
    /// spawns into whichever slot activates it, as before. Views re-evaluate
    /// this through `SpaceManager.slotWindowsVersion` when any slot's map
    /// changes; the spawn gap itself publishes nothing, so a strip can offer a
    /// brand-new agent pip for the ~100ms until its window registers — the
    /// switch route drops such a click rather than acting on it.
    func presents(_ space: Space) -> Bool {
        guard space.isAnyAgentSpace else { return true }
        return agentSpaceSwitchRoute(for: space.spaceId) == .local
    }

    /// `manager.spaces` — strip order — reduced to what this slot presents.
    var presentedSpaces: [Space] {
        guard let manager else { return [] }
        return manager.spaces.filter {
            !manager.pendingDeletionSpaceIds.contains($0.spaceId) && presents($0)
        }
    }

    /// The Spaces this slot currently hosts a window for. Read by
    /// `SpaceManager.repairSlotsWithAbsentActiveSpace` to tell a slot whose
    /// active Space came back from one whose did not, and to pick a stand-in
    /// among the Spaces that did.
    var spaceIdsWithWindow: Set<String> {
        Set(windowsBySpaceId.keys)
    }

    /// Does this slot host the given Chromium windowId?
    func contains(windowId: Int) -> Bool {
        windowsBySpaceId.values.contains { $0.windowId == windowId }
    }

    /// Read-only snapshot of `windowId → spaceId` for every controller
    /// this slot currently owns. Used by `SpaceManager.persistSlotsSnapshot`
    /// to write the cross-launch restore record.
    fileprivate func snapshotWindowMap() -> [Int: String] {
        // Preserve slot indices in the planner. An empty map cannot be
        // adopted, selected as the landing entry or saved as a ghost.
        guard !isAthenaSidebarHidden else { return [:] }
        var map: [Int: String] = [:]
        for (spaceId, controller) in windowsBySpaceId {
            map[controller.windowId] = spaceId
        }
        return map
    }

    /// Whether the slot was in native fullscreen at the last persist, for the
    /// cross-launch restore record. Read by `SpaceManager.persistSlotsSnapshot`
    /// (and the tests). A page's fullscreen is not a layout to reopen: while the session owning
    /// the shell's fullscreen still has its page in it, the record says
    /// windowed. A quit freezes the record (`markTerminating`) before
    /// Chromium's exit from the page's fullscreen could rewrite it.
    func snapshotIsFullScreen() -> Bool {
        if shellFullscreenOwner?.browserState.focusingTab?.isInContentFullscreen == true {
            return false
        }
        return isFullScreen
    }

    /// Where this slot should reopen, for the cross-launch restore record. Read
    /// by `SpaceManager.persistSlotsSnapshot`.
    ///
    /// Prefers the visible window's live frame and refreshes the cache from it
    /// — the same read-live-then-fall-back shape as `resolveInheritedFrame`, so
    /// a persist triggered while the window is mid-teardown still answers with
    /// the last position the window actually held. A fullscreen slot answers
    /// with its pre-fullscreen geometry: the live frame is the screen rect
    /// there, which `lastKnownWindowedFrame` deliberately never adopts.
    fileprivate func snapshotFrame() -> NSRect? {
        if let frame = visibleController?.window?.frame,
           !frame.isEmpty,
           !NSScreen.screens.contains(where: { $0.frame.equalTo(frame) }) {
            lastKnownWindowedFrame = frame
        }
        return lastKnownWindowedFrame
    }

    /// How wide this slot's sidebar is, for the cross-launch restore record.
    /// Read by `SpaceManager.persistSlotsSnapshot`, and by nothing else — the
    /// live value is the shell split's `sidebarWidth`.
    ///
    /// Same read-live-then-fall-back shape as `snapshotFrame`, and for the same
    /// reason: a persist can be triggered while the window is mid-teardown, and
    /// the last width the slot actually had is a better answer than none.
    ///
    /// Zero can mean collapsed or not yet laid out. Adopt it only when the
    /// owning split is collapsed, including in `.comfortable` layout. A new
    /// slot otherwise has no remembered width until the shell lays out.
    fileprivate func snapshotSidebarWidth() -> CGFloat? {
        if let split = shell?.split,
           split.userSidebarWidth > 0 || split.isSidebarCollapsed {
            lastKnownSidebarWidth = split.userSidebarWidth
        }
        return lastKnownSidebarWidth
    }

    /// Where this slot's window has its leading traffic light, as a distance
    /// from the top-left of its frame, for the cross-launch restore record.
    /// Read by `SpaceManager.persistSlotsSnapshot`.
    ///
    /// Skipped while the sidebar is on the right, and while the slot is
    /// fullscreen, the same exclusion `lastKnownWindowedFrame` makes: AppKit lays a fullscreen titlebar out
    /// differently, and the loading window is only ever placed for a slot that
    /// was NOT fullscreen. Caching it means a slot that has been fullscreen
    /// since launch still answers with the windowed origin it had before.
    fileprivate func snapshotTrafficLightOrigin() -> NSPoint? {
        // Right-sidebar windows hold their lights in the top-right corner.
        if !isFullScreen, !SidebarPosition.isOnRight,
           let window = visibleController?.window,
           let origin = ReopenLoadingWindow.measuredTrafficLightOrigin(in: window) {
            lastKnownTrafficLightOrigin = origin
        }
        return lastKnownTrafficLightOrigin
    }

    /// Used by `SpaceManager.handleSpacesUpdate` when a slot's active Space
    /// has been deleted and no fallback Space exists.
    fileprivate func clearActiveSpace() {
        activeSpaceId = nil
    }

    /// Records `spaceId` as the slot's last surfaced regular Space (see
    /// `lastRegularSpaceId`). Ephemeral Spaces — agent (by live task or model
    /// signature, matching `persistActiveSpaceId`) and Incognito — are
    /// skipped, so surfacing one to watch leaves the retreat anchor on the
    /// Space the user came from.
    private func recordRegularSpace(_ spaceId: String) {
        guard !SpaceManager.isIncognitoSpaceId(spaceId) else { return }
        guard !MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentSpace(spaceId) }),
              manager?.spaces.first(where: { $0.spaceId == spaceId })?.isAgentSpace != true
        else { return }
        lastRegularSpaceId = spaceId
    }

    /// Closes a window that has been evicted from this slot, first parking key
    /// (and native-tab-group selection) on the slot's visible window and
    /// arming the fallout guard. Closing a window that still holds key or
    /// group selection makes AppKit promote a successor itself — potentially a
    /// hidden sibling, whose key event would then be adopted as an external
    /// switch and yank the user onto a Space they never chose (observed when
    /// a completed agent task's window closed while the user was watching it).
    ///
    /// `recordsNothing` is for a window whose Space is gone (deleted, or moved
    /// to another profile); see `SpaceManager.markWindowRecordsNothingOnClose`.
    func closeRetiredWindow(_ controller: SpaceSessionWindowController, recordsNothing: Bool = false) {
        if recordsNothing {
            SpaceManager.markWindowRecordsNothingOnClose(
                windowId: Int64(controller.windowId), bridge: ChromiumLauncher.sharedInstance().bridge)
        }
        controller.closeChromiumWindow()
    }

    /// Swap the move/resize observers onto `controller`'s window so the slot's
    /// remembered geometry follows the window currently visible to the user.
    /// Switch and spawn paths apply that geometry when another Space surfaces;
    /// grouped windows continue to share geometry through AppKit.
    private func observeFrameChanges(on controller: SpaceSessionWindowController?) {
        for token in visibleFrameObservers {
            NotificationCenter.default.removeObserver(token)
        }
        visibleFrameObservers.removeAll()
        // Clear the old subscription even when no session is presented;
        // sidebar geometry is observed from the slot's shell.
        observeSidebarWidth(on: controller)
        guard let window = controller?.window else { return }
        let recordFrameChange: () -> Void = { [weak self, weak window] in
            guard let self,
                  !self.isAnimatingWindowSlide,
                  let window,
                  let visible = self.visibleController,
                  visible.window === window else { return }
            let frame = window.frame
            // Every frame change that reaches here is adopted as the slot's
            // position — including programmatic ones. This slot used to keep a
            // post-swap "pin" that reverted repositions no mouse button was
            // driving, because AppKit rewrote a just-ordered-in window's frame
            // into the screen's `visibleFrame` and the slot legitimately parks
            // its windows partly off-screen. That rewrite is now refused at the
            // source (Phi's `BrowserNativeWidgetWindow` overrides
            // `constrainFrameRect:toScreen:`), which left the pin with nothing
            // to consume it and therefore permanently armed after every switch —
            // at which point it only undid legitimate repositioning: Window >
            // Zoom, keyboard tiling, and AppKit re-homing a window off a display
            // the user just unplugged. "No mouse button held" was never a sound
            // proxy for "not the user" either; it also matches the didMove
            // AppKit posts right after a drag's mouse-up.
            // A frame change landing while the slot is cascading its windows
            // shut is teardown churn, not placement: Chromium is surfacing
            // whichever sibling still has a `beforeunload` prompt to answer.
            // Refuse it as the slot's authoritative frame — that value seeds
            // every later switch and spawn, so letting one in here outlives the
            // gesture (measured before this guard: a cascade rewrote
            // `lastKnownFrame` from the user's position to the screen work area,
            // and the surviving window kept it after "Cancel").
            //
            // Deliberately not qualified by `pressedMouseButtons`: that reads
            // any button anywhere, not "this window is being dragged", so it
            // would only open a hole for a reposition landing while the user
            // happens to be holding the mouse down. Nor is it safe to assume the
            // user cannot move the window meanwhile — a `beforeunload` prompt is
            // app-modal in Chromium's dialog queue, but its view is
            // `ModalType::kWindow`, i.e. a sheet, and a sheet does not stop the
            // parent being dragged. What makes refusing safe is the recovery
            // path, not the assumption: a vetoed cascade re-seeds this from the
            // survivor's live frame (`recoverFromVetoedCascade`), and a cascade
            // that runs to completion takes the slot with it.
            //
            // Known cost, accepted: with several dirty Spaces the user can drag
            // the window while the FIRST prompt is up, answer "Leave" to it, and
            // then "Cancel" a later sibling's prompt. That drag is refused here
            // and the dragged window is gone before the recovery runs, so the
            // slot settles on the survivor's older position instead. Accepting
            // that transient frame into the cache re-opens the hole this guard
            // closes, and `pressedMouseButtons` is the unreliable proxy that was
            // removed from here for good reason. Losing one drag on that path is
            // the cheaper failure.
            if self.isCascadingSlotClose {
                return
            }
            // The visible window is the slot's authoritative position now;
            // record it so a later spawn/switch inherits the user's drag even
            // if the source window is gone by then.
            self.lastKnownFrame = frame
            // Never record a fullscreen rect as the slot's windowed geometry.
            // `lastKnownFrame` above still follows fullscreen for switches inside
            // that Space, while `lastKnownWindowedFrame` must retain the ordinary
            // rect used for restore. Keyed on the frame rather than the window's
            // `.fullScreen` styleMask because the will-enter / will-exit hooks run
            // before AppKit flips that mask; the didResize delivered on exit
            // already carries the settled windowed rect.
            if NSScreen.screens.contains(where: { $0.frame.equalTo(frame) }) {
                return
            }
            // Past the fullscreen filter, so this is a windowed rect: the
            // geometry the slot should reopen at. Recording it here is what
            // makes moving and resizing reach the restore snapshot at all —
            // every other trigger of a snapshot write is a layout event
            // (registering a window, switching Space, fullscreen, key, evicting
            // a window), so without this a drag was remembered only until the
            // next one of those happened to fire, if one ever did.
            //
            // Skipped while the slot is fullscreen, on top of the exact-screen
            // check above: the will-enter hook arms that flag before AppKit
            // animates the window up to the screen, and the intermediate rects
            // that animation posts match no display exactly — the check above
            // would wave them through and the slot would remember a size it was
            // never parked at. Leaving fullscreen needs no such guard: the flag
            // is already false by then, and the trailing-edge debounce means
            // only the settled windowed rect is ever written.
            //
            // Also gated on the value actually changing, so the writes stay
            // tied to the user moving the window: a Space switch re-asserts the
            // slot's inherited frame on the entering window, which lands here
            // as a frame change carrying no new position.
            if !self.isFullScreen, self.lastKnownWindowedFrame != frame {
                self.lastKnownWindowedFrame = frame
                self.manager?.scheduleSlotsSnapshotPersist()
            }
        }
        let move = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window,
            queue: .main,
            using: { _ in recordFrameChange() }
        )
        let resize = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main,
            using: { _ in recordFrameChange() }
        )
        visibleFrameObservers = [move, resize]
    }

    /// Keeps the snapshot's sidebar width current, the same way the two
    /// observers above keep its frame current.
    ///
    /// Needed for exactly the reason the frame needed it: dragging the split
    /// divider changes nothing a window notification reports, and every other
    /// trigger of a snapshot write is a layout event — registering a window,
    /// switching Space, fullscreen, key, evicting a window. Without this, a
    /// user who widened the sidebar and then closed the window would reopen to
    /// a band at the OLD width, and a band whose edge is not where the restored
    /// sidebar ends is the position jump this whole feature exists to prevent.
    /// (`unregisterWindow`'s flush covers the close-inside-the-debounce case,
    /// as it does for a drag.)
    ///
    /// The publisher delivers its current value on subscribe; switching the
    /// presented session is not a resize. The seed goes through
    /// `snapshotSidebarWidth`'s filter so a not-yet-laid-out window cannot
    /// donate its initial zero.
    private func observeSidebarWidth(on controller: SpaceSessionWindowController?) {
        visibleSidebarWidthObserver = nil
        guard controller != nil, let split = shell?.split else { return }
        _ = snapshotSidebarWidth()
        visibleSidebarWidthObserver = split.sidebarWidthPublisher
            .dropFirst()
            .sink { [weak self, weak split] _ in
                guard let self, let split,
                      self.shell?.split === split,
                      // The two refusals the frame path makes, for the same
                      // reasons: a slot cascading shut is producing teardown
                      // churn rather than layout the user asked for, and a
                      // Space-switch slide can produce transient layout.
                      !self.isCascadingSlotClose,
                      !self.isAnimatingWindowSlide,
                      // Library's widening is not the user's width.
                      case let width = split.userSidebarWidth,
                      // Same "is this zero real" test as the snapshot read.
                      width > 0 || split.isSidebarCollapsed,
                      self.lastKnownSidebarWidth != width else { return }
                self.lastKnownSidebarWidth = width
                self.manager?.scheduleSlotsSnapshotPersist()
            }
    }

    /// The frame `frame` has to be corrected to for the current screen layout,
    /// or nil when it is still usable as-is.
    ///
    /// The correction itself is `SpaceManager.clampedSlotFrame` — the same rule
    /// a saved frame is read back through, so a slot repaired live and a slot
    /// reopened from the snapshot land in the same place. This wrapper only
    /// adds "nil when nothing changed", which its caller uses to skip a
    /// pointless `setFrame`.
    private static func screenRepairedFrame(for frame: NSRect) -> NSRect? {
        let screens = SpaceManager.currentScreenGeometries()
        guard !screens.isEmpty else { return nil }
        let repaired = SpaceManager.clampedSlotFrame(frame, toScreens: screens)
        return repaired.equalTo(frame) ? nil : repaired
    }

    /// Re-checks this slot's placement after a screen-layout change and pulls
    /// the visible window back when the new layout left it unreachable. The
    /// frame observer records the correction so later switches and spawns
    /// inherit it, exactly as it does for a user drag.
    ///
    /// Skipped in fullscreen (the frame is legitimately the whole screen there)
    /// and mid-cascade (the slot is tearing down, and the observer refuses
    /// frame changes for the duration anyway).
    fileprivate func revalidatePlacementForScreenChange() {
        guard !isCascadingSlotClose, !slotHasFullScreenWindow,
              let visibleWindow = visibleController?.window,
              let repaired = Self.screenRepairedFrame(for: visibleWindow.frame)
        else { return }
        AppLogInfo("[SpaceWindowSlot] screen layout changed; repairing unreachable slot frame \(visibleWindow.frame) -> \(repaired)")
        visibleWindow.setFrame(repaired, display: true)
    }

    /// The frame a window surfaced in this slot should adopt so every Space
    /// reads as one window whose contents change. Prefers the live `source`
    /// window's current frame — the freshest signal — and refreshes
    /// `lastKnownFrame` from it; falls back to the cache when `source` is gone
    /// or was never positioned (an async cross-profile spawn whose source
    /// window closed during the profile load, a tab-driven hand-off from a
    /// window mid-close). Returns nil only before the slot has ever had a
    /// positioned window.
    private func resolveInheritedFrame(from source: SpaceSessionWindowController?) -> NSRect? {
        if let frame = source?.window?.frame, !frame.isEmpty {
            lastKnownFrame = frame
        }
        return lastKnownFrame
    }

    /// Hands a slot minted for a saved snapshot entry the geometry the record
    /// remembers for it: where the group sat. The spawn that follows inherits
    /// it through the route it already uses — `resolveInheritedFrame` →
    /// `SpawnContext.inheritedFrame` → `pendingFrameByWindowId` — so the window
    /// arrives where the user left the group instead of on Chromium's own
    /// `browser.window_placement`. No new route and no second source of truth:
    /// this is the slot remembering what a window of its own would have told
    /// it, one step before it has one.
    ///
    /// Handed the rect rather than the entry it came from, and that is the
    /// layer boundary rather than an omission: `SlotRestoreEntry` is private to
    /// `SpaceManager`, and a slot reads no part of the restore record anywhere
    /// else.
    ///
    /// Sidebar width is restored by the shell split's AppKit autosave when
    /// the shell is created. Session registration does not apply a second
    /// width or collapsed state over that window-owned geometry.
    ///
    /// Never overwrites what the slot already remembers, and the guards are
    /// load-bearing rather than tidy: `slotForRestoreIndex` hands the same slot
    /// back for every window of a group, and a slot that has been on screen
    /// holds a live position the record cannot improve on — seeding over it
    /// would drag the user's window back to wherever the last snapshot froze
    /// it. It asks BOTH caches because they can legitimately diverge —
    /// `snapshotFrame` writes the windowed one alone — so a slot that knows
    /// either of them already knows better than the record does.
    ///
    /// Both frames are seeded, for the reason a live window keeps both current:
    /// `lastKnownFrame` is what the spawn inherits, `lastKnownWindowedFrame` is
    /// what the next persist writes back. An entry claimed straight into
    /// fullscreen (`markPendingRestoreFullScreen`) never gives the frame
    /// observer a windowed rect to record, so seeding only the first would have
    /// that entry spawn on its remembered rect and then lose it on the write
    /// that follows.
    ///
    /// A nil frame means the record carries none — an entry written before the
    /// field existed, or one whose stored value no longer parses
    /// (`SpaceManager.decodedSlotFrame`) — and leaves the spawn placed exactly
    /// as it is today. The frame is trusted as given: it arrives non-empty from
    /// the decoder and already clamped to the screens attached now
    /// (`SpaceManager.loadRestoreSnapshot`).
    fileprivate func seedRememberedGeometry(frame: NSRect?) {
        guard let frame, lastKnownFrame == nil, lastKnownWindowedFrame == nil
        else { return }
        lastKnownFrame = frame
        lastKnownWindowedFrame = frame
        // Paired with the mint line this lands right after: together they say
        // whether the window about to be spawned was placed by the record or
        // left to Chromium, which is the whole of the reopen's placement from a
        // log bundle. Silent when nothing was taken, so a slot that already
        // knew better does not read like one that was seeded.
        AppLogInfo("[SpaceWindowSlot] seeded from the saved entry: frame=\(NSStringFromRect(frame))")
    }

    /// Tears down every NotificationCenter registration this slot owns —
    /// the per-window `didBecomeKey` observations and the visible-window
    /// frame observers. The blocks capture the slot weakly, but without
    /// explicit removal NotificationCenter keeps the registrations (and
    /// blocks) alive until app exit, firing as no-ops against a slot the
    /// manager no longer tracks. Called by `closeShellIfPresent` when the
    /// slot leaves the registry, by `SpaceManager.unbind` when the account
    /// goes away while windows may still be open, and from `deinit`.
    fileprivate func invalidate() {
        activeHostedBandSlide?.cancelInteractive()
        if let spaceSwipeMonitor { NSEvent.removeMonitor(spaceSwipeMonitor) }
        spaceSwipeMonitor = nil
        for token in visibleFrameObservers {
            NotificationCenter.default.removeObserver(token)
        }
        visibleFrameObservers.removeAll()
        visibleSidebarWidthObserver = nil
        stopStripRowPointerWatchdog()
    }

    deinit {
        // Weak-var auto-nil-out of `visibleController` does NOT trigger its
        // didSet, so observers must be torn down here too — without this,
        // NotificationCenter holds stale entries until app exit.
        invalidate()
    }
}

extension Notification.Name {
    /// Posted by a `SpaceWindowSlot` (as the notification object) whenever the
    /// window it shows on screen changes — user switches and programmatic ones
    /// alike. Unlike `NSWindow.didBecomeKeyNotification`, this also fires while
    /// the app is inactive, where an ordered-front window cannot become key.
    static let spaceSlotVisibleWindowDidChange =
        Notification.Name("PhiSpaceSlotVisibleWindowDidChange")

    /// Posted by `SpaceManager` (as the notification object) whenever the
    /// ORDER of `spaces` changes — a Space created, deleted, reordered, or an
    /// agent Space appearing or ending — and whenever a slot's window map
    /// changes, since which slot hosts an agent Space's window decides which
    /// window lists it (`SpaceWindowSlot.presents`). Not posted for in-place
    /// edits (rename, icon, theme): only the position → Space mapping is at
    /// stake here.
    static let spaceListDidChange =
        Notification.Name("PhiSpaceListDidChange")
}

/// The loading window a windowless reopen puts on screen immediately, on the
/// frame the reopening slot's snapshot remembered, while Chromium replays the
/// session behind it.
///
/// It buys no time — nothing here makes the restore do less work, and it costs
/// the restore a little (see the switch below). What it removes is the second
/// and a half of blank desktop in between. It can only do that without a
/// position jump because the restored window is then FORCED onto this same rect
/// (`SpaceWindowSlot.registerWindow`) rather than trusted to come back with
/// bounds that happen to match.
///
/// Sharing a rect is necessary and not sufficient: the two windows also have to
/// be the same SHAPE, or the user watches one window be replaced by another
/// rather than one window fill in. So this is a titled window wearing the
/// browser window's own style mask and the same titlebar dressing (transparent
/// titlebar, hidden title). Titled is the point: the corner radius and the
/// window shadow come from an AppKit frame view at whatever values this macOS
/// uses, instead of being guessed at in a borderless window's content layer and
/// re-guessed every OS release.
///
/// Not quite for free, though, and this is the part that looks free and is not:
/// the fork puts its OWN frame view under the browser window
/// (`BrowserWindowFrame`), so the two shapes come from different classes and
/// agree only as far as they happen to. On macOS 26.5 they do not entirely:
///
/// - the **corners differ**. That frame view returns 20 from
///   `_getCachedWindowCornerRadius` where a stock one on this OS returns 16, and
///   the arcs measured off a real reopen sit up to ~2pt apart through the upper
///   half of the corner. Small, unfixable from this side, and NOT introduced
///   here — this window has had the stock radius since it became titled. Worth
///   knowing because an earlier note in this file claimed the two radii matched
///   point for point; they do not.
/// - the **traffic lights it moves outright**, and
///   `alignTrafficLights(to:)` below is what puts them back, at the origin
///   the snapshot saw on the window this one stands in for.
///
/// The bill for being titled is AppKit's frame constraint: it rewrites a titled
/// window's frame into the screen's `visibleFrame` on every order-in, and a
/// slot the user parked half off an edge would be dragged back — the position
/// jump this whole feature exists to prevent. Browser windows are exempted from
/// it in the Chromium fork
/// (`-[BrowserNativeWidgetWindow constrainFrameRect:toScreen:]`), and
/// `constrainFrameRect(_:to:)` below is the same refusal on this side.
/// Measured on this deployment target: the same overhanging frame ordered in on
/// a plain titled window comes back pulled to the work-area origin, on this one
/// it comes back untouched. `ReopenLoadingWindowPlacementTests` holds both ends
/// of that down.
///
/// Inside that shape it draws three things: the three traffic lights, in the
/// inactive grey a window that can be neither key nor main is entitled to; the
/// sidebar itself down the leading edge, at the width it had; and three dots in
/// the middle of whatever is left, taking it in turns to light. Nothing here
/// reads a preference, and every number the first two need — the rect, the
/// band's width, the lights' origin — comes off the slot snapshot, measured
/// from the very window this one stands in for. The band's COLOUR is the one
/// thing resolved live rather than stored, because a theme the user changed
/// while the app had no windows would otherwise be a stale fill. The dots need
/// nothing stored at all.
///
/// The dots are also the only thing here that moves, and how fast they move is
/// the only decision here that could cost measurable time — "could" because at
/// the rate it settled on it does not, and two rates above it do. The sweep is
/// in the spinner bullet below, along with what it does NOT bound: the cost of
/// the three layers existing at all, which the control arm also draws.
///
/// It has all three because the empty version was used in anger, three times.
/// The first report was that a blank rect reads as an application that has not
/// started rather than one that is loading — the same user finding
/// `.comfortable` the least bad of the three layouts, and finding it so because
/// its first painted frame carries a skeleton (lights, `+`, a search icon, an
/// empty tab strip) even though its tabs arrive no sooner and its total time to
/// tabs is LONGER. What reads as alive is having something in the window, not
/// having the right thing in it. The lights alone did not answer that — three
/// 14pt discs are about 0.05% of a 1183x788 rect — and the second report said
/// so: still no skeleton. The band is what `.comfortable` gets for free and the
/// other two layouts had nothing of. A rect split into a sidebar and a content
/// area reads as a browser window; a rect in one colour does not. The third
/// report was that a browser-shaped window with nothing happening in it is
/// still a window with nothing happening in it: there should be something in
/// the large blank area saying it is loading, in every layout. That is the one
/// requirement here about time passing rather than about shape, and it is the
/// only one that cannot be met by holding still.
///
/// Six visuals were considered; this is what is left standing:
///
/// - **A spinner could not be afforded; the thing it was saying could.** The
///   first version turned a 32pt ring here. Measured against the same scene
///   with the switch off, it put the first thing on screen ~780ms sooner and
///   the page's own first frame ~450ms LATER; with only the ring's animation
///   frozen and everything else identical, roughly two thirds of that second
///   number went away (n=3 per group, so the size is indicative and the
///   direction is not). The ring had been making the window server recomposite
///   this rect at 60fps for two seconds, to report that the main thread was too
///   busy to draw — spending the restore it exists to cover.
///
///   The bill is per recomposition and not per second the window is up, so when
///   the third report asked for the message back, the RATE was swept on the
///   real reopen instead of guessed at a second time. Four arms, one binary,
///   interleaved, 8 rounds each, all of them with the band in place — the
///   ring's number could not be reused, because it was measured before this
///   window had any vibrancy in it and vibrancy is not cheap to recomposite.
///   Median of the page's own first frame against a control that draws these
///   same three dots and does not animate them:
///
///   | rate | vs the still control | overlaps the control's range? |
///   |---|---|---|
///   | 3 steps a second | +14.0ms | yes, entirely |
///   | 15 steps a second | +44.0ms | **no, 8/8 apart** |
///   | interpolated, per display refresh | +133.5ms | **no, 8/8 apart** |
///
///   The bottom row is the positive control, and it is the reason the top row
///   means anything: this batch CAN see an animation's cost — it separated
///   44ms with no overlap at all — and it still could not separate three steps
///   a second. That +14.0ms is smaller than the difference in frame
///   quantisation between those same two arms (the 3-step arm's events land in
///   a 67ms gap against the control's 33ms, so it is reported an expected 17ms
///   late before the app has done anything at all). That is where
///   `activityStepsPerSecond` comes from. Raising it is not a free change of
///   taste; 15 was measured, and 15 costs. Making the dots BIGGER is free —
///   the bill is per recomposition, and nothing here was measured against
///   their size.
///
///   What the sweep does not bound: the three layers merely existing. The
///   control arm draws them too, so what is measured is the animation. The
///   nearest bound on the layers is the band — a full-height vibrancy view,
///   far heavier than three 8pt layers — at +7.5ms on this same metric, and
///   that is a cross-batch number.
/// - **Traffic lights need nothing known about the window** beyond where they
///   go. Phi leaves the browser window's own buttons in the titlebar — the
///   floating sidebar holds separate ones (`SidebarTrafficLightsView`) — and
///   only hides them for a collapsed sidebar in a non-traditional layout, which
///   a freshly restored window is not. What they are NOT is free: their
///   position had to be measured, because the style mask alone does not
///   reproduce it. See `trafficLightOrigin(remembered:)`.
/// - **The sidebar band needs one number, and it must be the real one.** A
///   guessed width would put the boundary somewhere the restored window's
///   sidebar does not end, and the band would step sideways at the hand-off —
///   worse than no band. So it is read from the snapshot and nowhere else, and
///   a snapshot that does not carry it draws nothing (`sidebarBandWidth`). The
///   objection this had to get past — that a band would have to be one of three
///   layouts, and `.comfortable` has no sidebar — turned out to cost nothing:
///   `.comfortable` keeps the sidebar collapsed permanently, a collapsed
///   sidebar records itself as width 0, and 0 draws nothing. One number covers
///   the width, the collapsed state and the layout together, and nothing here
///   reads `LayoutMode`.
/// - **A flat fill of the sidebar's theme colour shows nothing, measured.**
///   The obvious build — one `CALayer` filled with `windowOverlayBackground` —
///   was built first. On the default theme it is invisible: Pure's light
///   overlay is white at the standard overlay alpha over a white
///   `windowBackgroundColor`, so the two tones are one tone. The real sidebar's
///   separation (measured on a real reopen: 220 against the content's 253 on
///   the same row) comes from its `NSVisualEffectView` material. So the band is
///   that view, with that material, wearing that colour, resolved against the
///   theme the Space that is reopening will be given
///   (`SpaceManager.sidebarTint(forSpaceId:)`) — the sidebar's own recipe
///   rather than a colour chosen to look like its output, which is the
///   difference between following a theme and matching one.
/// - **The indicator is the one thing here that copies nothing**, and that is
///   allowed for the opposite reason to everything else: it corresponds to no
///   part of the restored window, so there is nowhere it can be drawn in the
///   wrong place relative to one. It is not replaced at the hand-off, it is
///   covered — measured on all three layouts, and the frame after it goes has
///   no trace of it left. What it must not be is a progress bar: that would
///   either state a fraction nobody here knows, or move continuously, which is
///   the expensive shape again under a different name.
/// - **The closing window's last frame is not obtainable.** Phi can only
///   capture those pixels synchronously on the close path, and under remote
///   CoreAnimation there is no app-side IOSurface to capture from. Not merely
///   unchosen — unbuildable, so do not spend a round rediscovering it.
///
/// What is deliberately absent is anything that is data: no tabs, no Space
/// chips, no favicons. The `+ New Tab` row was considered and left out on a
/// measured fact rather than on principle — it has no resting fill of its own
/// to reproduce (`NewTabButtonCellView` sets its background clear and fills
/// only on hover), so any shape drawn where it goes would be invented, and the
/// hand-off would then remove it.
///
/// What is left is the window itself: this rect, this shape, this shadow, this
/// background colour, three grey lights, a sidebar-coloured band, and three
/// dots taking turns in the middle of the content area, arriving where the
/// restored window will arrive. The restored window's first painted frame then
/// fills it in — one visual change, which is what the z-order hand-off below is
/// for.
final class ReopenLoadingWindow: NSWindow {
    /// Toggle at runtime:
    ///   defaults write <bundle-id> PhiReopenLoadingWindowEnabled -bool YES
    /// then relaunch. Off by default, and the measurements are why.
    ///
    /// Over 5 matched rounds each way on one six-Space scene, marker-anchored
    /// from the Dock click: the first thing on screen arrives 633ms sooner
    /// (median 65ms against 698ms), and the page's own first frame comes out
    /// level (1832ms against 1815ms — a difference far inside either arm's own
    /// spread of 176ms and 50ms, so no difference is claimed).
    ///
    /// The browser chrome is the problem, and it is not a matter of a median.
    /// With the switch off it is on screen in the restored window's very first
    /// painted frame, every round: 682-700ms, and the traffic lights are
    /// already coloured in it. With the switch on the same measurement splits
    /// in two — 746/748/748 against 1330/1374 — and across every round of this
    /// scene measured either way, about half land in the late half. The
    /// restored window's first frame is either flushed during a pause in the
    /// restore's window-creation burst or it waits for the end of the burst,
    /// and this window's existence is what decides that: with it off the pause
    /// was enough in 6 rounds out of 6. Neither its overlap with the restored
    /// window nor how long it stays up accounts for it (both were measured with
    /// it moved off the rect and with it closed on registration; neither
    /// changed the number), so the cost is paid by building and ordering it in
    /// at all, before the restore is even asked for. Why that should be is NOT
    /// established, and nothing here should be read as if it were.
    ///
    /// So the trade on offer is 633ms of earlier feedback against roughly even
    /// odds of the chrome arriving ~590ms later. That is a product call and not
    /// one this file can make — but it is a worse one than it looked while the
    /// late half was believed to be a z-order race. With the switch off nothing
    /// here is constructed and no other path consults it.
    static let featureEnabledKey = "PhiReopenLoadingWindowEnabled"

    static var isFeatureEnabled: Bool {
        UserDefaults.standard.bool(forKey: featureEnabledKey)
    }

    /// Whether one saved slot gets a loading window on this reopen.
    ///
    /// Pure, and answerable before any window exists: two of the facts are
    /// app-wide and three come straight off the slot's snapshot entry, so every
    /// slot in a multi-slot reopen decides for itself. Every "no" leaves the
    /// reopen behaving exactly as it does without the feature.
    ///
    /// - `featureEnabled`: the switch above.
    /// - `sessionRestoreEnabled`: with restore off the reopen opens a single
    ///   plain window on its own path — there is no replay to wait through.
    /// - `isWindowlessReopen`: with a browser window already on screen the
    ///   click has visible feedback already, and this would just be a second
    ///   window in the way.
    /// - `snapshotFrame`: nil for a slot saved before the snapshot carried
    ///   geometry, or one whose stored rect no longer parses. Inventing a
    ///   position would produce the jump this feature exists to prevent.
    /// - `slotWasFullScreen`: a restored window always comes back windowed and
    ///   only re-enters fullscreen once restore settles, so the sequence would
    ///   be loading window → normal window → fullscreen animation. Worse than today,
    ///   hence out of scope.
    static func shouldShow(featureEnabled: Bool,
                           sessionRestoreEnabled: Bool,
                           isWindowlessReopen: Bool,
                           snapshotFrame: NSRect?,
                           slotWasFullScreen: Bool) -> Bool {
        guard featureEnabled,
              sessionRestoreEnabled,
              isWindowlessReopen,
              snapshotFrame != nil,
              !slotWasFullScreen
        else { return false }
        return true
    }

    /// - Parameters:
    ///   - frame: the slot's remembered rect, already clamped to the screens
    ///     attached now.
    ///   - sidebarWidth: how wide the slot's sidebar was, from the snapshot.
    ///     Nil for a snapshot written before that was recorded, `0` for a
    ///     collapsed one; both mean no band (`sidebarBandWidth`).
    ///   - sidebarTint: the colour that sidebar filled itself with. Only read
    ///     when there is a band to draw.
    ///   - trafficLightOrigin: where the restored window's leading light sat,
    ///     from the snapshot. Nil falls back to a constant copied out of the
    ///     fork (`copiedTrafficLightOrigin`).
    ///
    /// Every default is nil, and nil is the honest degradation rather than a
    /// convenience: it is exactly what an older snapshot supplies, and what the
    /// window does with it is what the first reopen after an upgrade will do.
    init(frame: NSRect,
         sidebarWidth: CGFloat? = nil,
         sidebarTint: NSColor? = nil,
         trafficLightOrigin: NSPoint? = nil) {
        // Resolved before `super.init` because it decides the style mask: no
        // usable origin, no buttons at all.
        // Right-sidebar windows hold their lights in the top-right corner, which a remembered leading
        // origin cannot describe, so the inert loading window shows none.
        let lightOrigin = SidebarPosition.isOnRight ? nil : Self.trafficLightOrigin(remembered: trafficLightOrigin)
        // Byte for byte the mask the fork gives a normal browser window
        // (`BrowserNativeWidgetMac::PopulateCreateWindowParams`: titled,
        // closable, miniaturizable, resizable, plus full-size content for the
        // `kBrowser` window class). Matching it is not decoration — it is what
        // brings the three traffic lights into existence. A titled window
        // WITHOUT closable/miniaturizable/resizable has no standard buttons at
        // all: `standardWindowButton` answers nil for all three, measured, so
        // before this they were not hidden here, they were absent.
        //
        // The mask gets them drawn. It does NOT get them in the right place —
        // that takes `alignTrafficLights(to:)`, called at the end of this
        // initializer — and when no origin can be trusted the mask reverts to
        // the buttonless one, so no lights are drawn at all.
        //
        // They are drawn in AppKit's inactive grey, because this window can
        // become neither key nor main (both refused below) — which is also the
        // honest reading of a window that takes no input. The restored window's
        // own first painted frame has them coloured, so the hand-off changes
        // their colour but not their position.
        super.init(contentRect: frame,
                   styleMask: lightOrigin != nil
                       ? [.titled, .closable, .miniaturizable, .resizable,
                          .fullSizeContentView]
                       : [.titled, .fullSizeContentView],
                   backing: .buffered,
                   defer: false)
        // Whatever the band and the dots do not cover is this colour, and with
        // no band it is nearly the whole rect: an opaque titled window's own
        // frame view fills itself with it and rounds the corners, which is why
        // the content view installed below carries only those two things and
        // never a background of its own.
        //
        // The value is the literal one
        // `BrowserWindowController.adoptOwnWindow` gives the browser window,
        // so the rect held here is already the colour the restored window
        // arrives in. Light and dark cannot diverge between the two either:
        // both resolve it against one app-wide preference —
        // `ThemeManager.userAppearanceChoice` sets `NSApp.appearance`, which
        // this window inherits, and is also what the browser window's own
        // `window.appearance` is built from. The one window that overrides it,
        // Incognito, is never a reopen target: Incognito Spaces are dropped
        // from the restore snapshot wholesale.
        backgroundColor = .windowBackgroundColor
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        isReleasedWhenClosed = false
        // Titled windows are restorable by default, and the browser window
        // turns that off for the same reason: AppKit re-creating a stand-in for
        // a window this app builds itself, on a launch it knows nothing about,
        // can only get in the way.
        isRestorable = false
        // Inert: it takes no input and becomes neither key nor main (both
        // refused below). A deliberate departure from the original sketch,
        // which had this window take key because the user just clicked the
        // Dock — the restored window is the one they type into, a reopen
        // already loses key on the target window for a few hundred ms, and
        // nothing here can accept a keystroke anyway.
        //
        // Pass-through was re-examined when the visual became a blank rect, and
        // again now that the rect carries three things shaped like buttons, and
        // kept both times. The app a click falls through to is the one the user
        // just left, and it is only reachable until the restored window is
        // pinned over this rect: 155 to 175ms after this window goes up, median
        // 165, over 16 reopens. (From this file's own two log lines, "loading
        // window shown at" to "loading window put under the restored one"; the
        // rounds and the command that recomputes it are in the ticket's
        // evidence directory.) Hit testing is geometric, so from then on the
        // restored window takes the click whether or not it has painted yet.
        //
        // Inside those 165ms the pointer is on the Dock tile the user just
        // pressed, which is the gesture that got here — nowhere near this
        // window's top-left corner. And a click that DID land there was going
        // to the application underneath anyway a moment earlier, so passing it
        // through is the behaviour that keeps doing what the user meant.
        // Swallowing clicks instead would put a window that can be neither key
        // nor main into the click path, where whether AppKit raises it over the
        // restored window is not something this codebase knows — and it being
        // raised is the one outcome worse than today.
        //
        // The lights are inert in the other direction too. No mouse event
        // reaches them because of this line, and the one path this line does
        // not close — an accessibility press — is closed by
        // `makeTrafficLightsUnpressable` below, which costs nothing visually.
        ignoresMouseEvents = true
        // Not a window the user opened, so it must appear in none of the places
        // the user's own windows are listed or cycled through — Window menu,
        // Cmd+` , Mission Control.
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        // No fade-in: the point of this window is to be on screen at the first
        // opportunity, and an implicit animation would spend the first frames
        // of that opportunity being invisible.
        animationBehavior = .none
        // The other half of the tax for being titled, and a separate one from
        // the order-in constraint below: `init(contentRect:)` moves an
        // overhanging rect up into the work area itself, before any
        // `constrainFrameRect` call it could be refused through. Measured: a
        // rect 60pt below the work area comes back 90pt above where it was
        // asked for. A plain `setFrame` after the fact does land exactly (that
        // path asks, and is refused), so put it back.
        setFrame(frame, display: false)
        // After the final `setFrame`, because all three read the settled size.
        // Content view before the lights as a precaution rather than a measured
        // need: installing one was checked and does NOT move the buttons, so
        // the order is only insurance against a future AppKit that lays the
        // titlebar out again when it gets one.
        // `testTheSidebarBandDoesNotDisturbTheLights` is what would notice.
        let host = NSView(frame: NSRect(origin: .zero, size: self.frame.size))
        // The width actually drawn, not the width remembered: with no tint
        // there is no band, and the indicator has to be centred in what the
        // window really looks like.
        var bandWidth: CGFloat?
        if let width = Self.sidebarBandWidth(remembered: sidebarWidth,
                                             inWindowOfWidth: self.frame.width),
           let sidebarTint {
            installSidebarBand(width: width, tint: sidebarTint, in: host)
            bandWidth = width
        }
        if let dots = Self.activityDotsFrame(besideBandOfWidth: bandWidth,
                                             inWindowOfSize: self.frame.size) {
            installActivityDots(dots, in: host)
        }
        contentView = host
        if let lightOrigin {
            alignTrafficLights(to: lightOrigin)
            makeTrafficLightsUnpressable()
        }
    }

    /// The band while there is one, so the tests can hold its geometry down.
    /// Nil is a real state — the snapshot remembered no width — and not a
    /// zero-width view, so a reopen without one costs exactly what it cost
    /// before the band existed.
    private(set) var sidebarBand: ColoredVisualEffectView?

    /// How wide a band to draw over the slot's sidebar, or nil for none.
    ///
    /// Nil in, nil out, and that is the rule the band exists under: a snapshot
    /// written before this was recorded has no width, and a default would be a
    /// guess. A band whose edge does not land exactly where the restored
    /// window's sidebar ends moves at the hand-off, which is the one thing this
    /// route exists to prevent — so no band beats a wrong band.
    ///
    /// `0` is a value rather than a gap: it is how a collapsed sidebar is
    /// recorded, and `.comfortable` records itself the same way because it
    /// keeps the sidebar collapsed permanently
    /// (`MainSplitViewController.updateLayoutForHorizontalTabs`). One number
    /// therefore settles the width, the collapsed state and which layouts draw
    /// anything. The current layout only gates the effective sidebar side;
    /// `.comfortable` is the layout that needs no help, since its own first
    /// painted frame already carries a tab-strip skeleton.
    ///
    /// A width that does not fit the window is refused outright rather than
    /// clamped, by the same rule: the frame is clamped to the screens attached
    /// now, so a slot saved on a wide display can in principle come back
    /// narrower than its own sidebar was, and a band clamped to the window is
    /// the whole rect in one colour — a solid block, not a browser window, and
    /// nowhere near where the restored sidebar will end. Unreachable in
    /// practice (`leftItemMaxWidth` is 500 and no display is narrower), which
    /// is the other reason not to invent a behaviour for it.
    static func sidebarBandWidth(remembered: CGFloat?,
                                 inWindowOfWidth windowWidth: CGFloat) -> CGFloat? {
        guard let remembered, remembered > 0, remembered <= windowWidth else { return nil }
        return remembered
    }

    /// Covers the leading `width` points of the window with the sidebar.
    ///
    /// Built the way `SidebarViewController.loadView` builds the real one — the
    /// same class, the same `.fullScreenUI` material, the same
    /// `windowOverlayBackground` colour over it — and that is not fastidiousness,
    /// it is the only thing that works. A flat fill of the colour alone was
    /// built first and is INVISIBLE on the default theme: Pure's light overlay
    /// is `0xFFFFFF` at the fixed 0.8 overlay alpha, over a window whose
    /// background is `NSColor.windowBackgroundColor`, which is white too, so
    /// the "two-tone split" composites to one tone. Measured off a real reopen
    /// at 8 device pixels per point, the restored window's sidebar reads 220
    /// and its content 253 on the same row — a 33-level step that comes from
    /// the MATERIAL, not from the token. Reproducing the token without the
    /// material reproduces none of it.
    ///
    /// Given the colour directly rather than through `themedBackgroundColor`,
    /// on purpose: that property would subscribe this window to theme changes
    /// and resolve against `ThemeManager.shared`, whereas the colour handed in
    /// here is already resolved against the theme the Space that is reopening
    /// will actually be given (`SpaceManager.sidebarTint(forSpaceId:)`).
    ///
    /// `state` is forced active because this window can be neither key nor
    /// main, and the default would render the material in its inactive variant
    /// while the restored window's sidebar — whose window does take key —
    /// renders the active one.
    ///
    /// A full-size-content window's content view spans the frame, so the band's
    /// coordinates are the frame's and the boundary is at exactly `width`.
    /// Nothing resizes this window after `init`, so it is placed once.
    private func installSidebarBand(width: CGFloat, tint: NSColor, in host: NSView) {
        let band = ColoredVisualEffectView(
            frame: NSRect(x: SidebarPosition.isOnRight ? frame.width - width : 0, y: 0, width: width, height: frame.height))
        band.material = .fullScreenUI
        band.state = .active
        band.backgroundColor = tint
        host.addSubview(band)
        sidebarBand = band
    }

    // MARK: - The activity indicator

    /// The three dots while there are any, so the tests can hold their geometry
    /// and their rhythm down. Nil is a real state — a content area too small to
    /// hold them draws none (`activityDotsFrame`) — rather than an empty view.
    private(set) var activityDots: NSView?

    /// Three, and the same three twice over: it is how many dots there are AND
    /// how many steps a cycle has, because each dot lights exactly once per
    /// cycle. Named rather than left as a literal because it is the one number
    /// here that couples the geometry to the timing, across three functions.
    static let activityDotCount = 3
    /// Sized to the traffic lights' own discs rather than picked by eye: at 8pt
    /// the group was 0.016% of the window by ink, a third of the lights the user
    /// had already called too little to notice, and it read as too small on a
    /// 1183x788 window. Matching them is the one non-arbitrary size available.
    ///
    /// Free to change. The A/B in `activityStepsPerSecond` priced the *rate* --
    /// the window server bills per recomposition -- and nothing here is billed
    /// by area: three 14pt discs animate 462pt² of a ~932,000pt² window.
    static let activityDotDiameter: CGFloat = 14
    static let activityDotGap: CGFloat = 12
    static let activityDotLitOpacity: Float = 1
    static let activityDotRestingOpacity: Float = 0.25
    static let activityAnimationKey = "phiReopenLoadingActivity"

    /// How many times a second the light moves on to the next dot.
    ///
    /// The one number this indicator costs anything through, and it was swept
    /// rather than chosen. See the class comment for the curve.
    static let activityStepsPerSecond: Double = 3

    /// The group, laid out in a row.
    private static var activityDotsSize: NSSize {
        NSSize(width: CGFloat(activityDotCount) * activityDotDiameter
                    + CGFloat(activityDotCount - 1) * activityDotGap,
               height: activityDotDiameter)
    }

    /// Where the group goes in the window's own coordinates, or nil for "no
    /// room for it".
    ///
    /// The blank area the user is looking at is the content area, so the group
    /// is centred in what is left of the rect once the band has taken the
    /// leading edge — not in the window. With no band (`.comfortable`, and any
    /// snapshot with no remembered width) that is the whole rect, which is
    /// exactly what is blank there. One number covers all three layouts here
    /// for the same reason it does for the band, and nothing in this class
    /// reads `LayoutMode`.
    ///
    /// Refused rather than squeezed when it does not fit, by the band's rule: a
    /// group crushed against the band or clipped by the window is not an
    /// indicator, it is a defect the user gets a second to look at. Vertically
    /// it is the window's own centre and not the content pane's, because the
    /// snapshot carries no toolbar height and inventing one is the same
    /// mistake — the offset is at most a tab strip's worth on one layout.
    ///
    /// Total rather than nearly-total, and the finiteness test is why. Every
    /// caller today hands in numbers that already passed a finite check
    /// (`decodedSidebarWidth`, `decodedSlotFrame`), so it is unreachable — but
    /// an infinity here would come back out as an infinite origin rather than
    /// as a refusal, and this campaign has already lost an afternoon to a
    /// non-finite number travelling further than anyone expected it to.
    static func activityDotsFrame(besideBandOfWidth bandWidth: CGFloat?,
                                  inWindowOfSize size: NSSize) -> NSRect? {
        let leading = bandWidth ?? 0
        guard leading.isFinite, size.width.isFinite, size.height.isFinite else { return nil }
        let group = activityDotsSize
        let contentWidth = size.width - leading
        guard contentWidth >= group.width, size.height >= group.height else { return nil }
        return NSRect(x: (SidebarPosition.isOnRight ? 0 : leading) + (contentWidth - group.width) / 2,
                      y: (size.height - group.height) / 2,
                      width: group.width,
                      height: group.height)
    }

    /// Puts the dots in the middle of the content area and starts them.
    ///
    /// The fill goes through the window's own appearance, and that wrapper is
    /// load-bearing rather than tidy. `NSAppearance.currentDrawing()` is Aqua
    /// outside a drawing context EVEN WHEN `NSApp.appearance` is darkAqua,
    /// which is exactly what `ThemeManager` sets for a dark theme — so a bare
    /// `.cgColor` here resolves the LIGHT variant, measured as black at 0.498
    /// alpha where the dark variant is white at 0.549. That is black dots on a
    /// dark window. It has nothing to do with the window not being on screen
    /// yet: measured before and after `orderFront`, the answer is identical.
    ///
    /// Layer-hosting rather than layer-backed — the dots ARE this view's
    /// content, so handing AppKit the layer is both simpler than asking for one
    /// and non-optional, which removes a `guard` that could only ever have
    /// failed silently.
    ///
    /// Nothing suppresses implicit actions here, and that is deliberate rather
    /// than an omission: a `CALayer` that has never been committed has no
    /// previous value to animate from, so setting frame, corner radius and
    /// colour before `addSublayer` attaches nothing. Measured on a live render
    /// server — the same mutations on an already-committed layer DO attach
    /// `position` and `backgroundColor` animations, which is the case a
    /// `CATransaction` would be for and is not the case here.
    /// `testTheIndicatorIsTheOnlyThingThatAnimates` is what notices if that
    /// ever stops being true.
    private func installActivityDots(_ rect: NSRect, in host: NSView) {
        let group = NSView(frame: rect)
        let root = CALayer()
        group.layer = root
        group.wantsLayer = true
        var resolved: CGColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = NSColor.secondaryLabelColor.cgColor
        }
        // The closure above is synchronous and unconditional, so this fallback
        // is unreachable. It is spelled out rather than force-unwrapped because
        // what it produces is the wrong variant, and a reader should be able to
        // see that rather than have to discover it.
        let fill = resolved ?? NSColor.secondaryLabelColor.cgColor
        let diameter = Self.activityDotDiameter
        let pitch = diameter + Self.activityDotGap
        for step in 0..<Self.activityDotCount {
            let dot = CALayer()
            dot.frame = NSRect(x: CGFloat(step) * pitch, y: 0,
                               width: diameter, height: diameter)
            dot.cornerRadius = diameter / 2
            dot.backgroundColor = fill
            // What a still one would look like, and what the first frame shows
            // before the render server picks the rhythm up. It is the rhythm's
            // own first keyframe, so there is no flash between the two.
            dot.opacity = step == 0
                ? Self.activityDotLitOpacity : Self.activityDotRestingOpacity
            root.addSublayer(dot)
            dot.add(Self.activityRhythm(lightingDotAt: step),
                    forKey: Self.activityAnimationKey)
        }
        host.addSubview(group)
        activityDots = group
    }

    /// One dot's share of the rhythm: lit for step `step` of three, resting for
    /// the other two, forever.
    ///
    /// Discrete on purpose and not as a style: the calculation mode is the
    /// whole cost argument. An interpolated animation of the same duration has
    /// a new value on every display refresh and puts the window server back to
    /// recompositing this rect at the refresh rate, which is what the ring it
    /// replaces was doing. Discrete holds each value until the next key time,
    /// so the work is three composites a cycle however long the cycle is.
    ///
    /// Driven by the render server rather than by a timer, which is not an
    /// implementation detail either: the main thread is saturated by the very
    /// restore this is reporting on, so anything clocked on it would freeze
    /// exactly when it is supposed to say "still working".
    private static func activityRhythm(lightingDotAt step: Int) -> CAKeyframeAnimation {
        let rhythm = CAKeyframeAnimation(keyPath: "opacity")
        rhythm.values = (0..<activityDotCount).map {
            $0 == step ? activityDotLitOpacity : activityDotRestingOpacity
        }
        // Discrete mode wants one more key time than value — the last one is
        // when the final value stops applying, not when it starts — which is
        // why these are generated from the count rather than written out.
        //
        // 🔴 Not a formality. Measured against a live render server: three key
        // times for three values makes the LAST DOT NEVER LIGHT and drops the
        // realized rate from 3 steps a second to 2, while every property on the
        // animation object still reads correctly. Nothing about the object
        // looks wrong, so `testTheIndicatorAdvancesInDiscreteStepsAtTheSettledRate`
        // asserts this array itself.
        rhythm.keyTimes = (0...activityDotCount).map {
            NSNumber(value: Double($0) / Double(activityDotCount))
        }
        rhythm.calculationMode = .discrete
        rhythm.duration = Double(activityDotCount) / activityStepsPerSecond
        // The window outlives any finite count worth choosing, and a stopped
        // indicator on a restore that has not stopped is a worse lie than none.
        rhythm.repeatCount = .infinity
        return rhythm
    }

    private static let trafficLightKinds: [NSWindow.ButtonType] =
        [.closeButton, .miniaturizeButton, .zoomButton]

    /// Takes the three lights out of the one path that can still reach them.
    ///
    /// `ignoresMouseEvents` stops the mouse and nothing in this app targets
    /// them, but an accessibility press is neither of those, and all three are
    /// live wiring: their actions read `_close:`, `miniaturize:` and
    /// `_setNeedsZoom:`. A press on close would destroy this window inside the
    /// gap `ReopenLoadingHandoff.revealGrace` exists to cover; a press on
    /// miniaturize would send a window the user never opened — and which is
    /// deliberately kept out of the Window menu and Cmd-` — to the Dock.
    ///
    /// Costs nothing to look at, which is why it is worth doing: rendered off
    /// screen on a window that can be neither key nor main, the enabled and
    /// disabled titlebars come out byte-identical. Looking exactly like the
    /// restored window's is the whole reason these are here, so a change that
    /// altered them by a pixel would not have been worth this.
    private func makeTrafficLightsUnpressable() {
        for kind in Self.trafficLightKinds {
            standardWindowButton(kind)?.isEnabled = false
        }
    }

    /// Where `window` has its leading traffic light, as a distance from the
    /// top-left corner of its frame — the one frame of reference the loading
    /// window and the window it stands in for share.
    ///
    /// The reader half of the pair; `alignTrafficLights(to:)` is the writer,
    /// and they must keep the same convention. Taken through window
    /// coordinates rather than the titlebar view's own so neither depends on
    /// how tall AppKit made that view or where it put it, and counted down
    /// from the frame height because window coordinates start at the bottom
    /// left.
    ///
    /// Called on a real browser window while the slot snapshot is being
    /// written, which is the whole point: it answers with what THIS Chromium on
    /// THIS macOS actually does, so nothing has to be copied out of the fork
    /// and kept in step with it.
    static func measuredTrafficLightOrigin(in window: NSWindow) -> NSPoint? {
        // The close button specifically, not whichever one exists: the origin
        // describes the LEADING light, so reading any other would shift the
        // group by a whole 23pt pitch.
        guard let leading = window.titlebarButton(.closeButton),
              let titlebar = leading.superview else { return nil }
        let height = window.frame.height
        guard height > 0 else { return nil }
        let inWindow = titlebar.convert(leading.frame.origin, to: nil)
        return NSPoint(x: inWindow.x,
                       y: height - inWindow.y - leading.frame.height)
    }

    /// Where to put the lights, or nil for "draw none at all".
    ///
    /// A remembered origin wins over the copied constant. It was read off the
    /// very window this one stands in for, on this machine, under this
    /// Chromium, in this layout — so it needs no cross-repository coupling, and
    /// a Chromium that moves its titlebar is followed automatically at the next
    /// persist. Without one, the constant below, which is a copy and carries
    /// all the problems a copy carries; reachable on the first reopen after
    /// this started being recorded, and on any older snapshot.
    ///
    /// The macOS 26 test governs BOTH, and deliberately: it is not about where
    /// the leading light goes, which a remembered origin does answer anywhere.
    /// It is about the other two. `alignTrafficLights(to:)` translates the
    /// group rigidly off the leading button, so it is right only if AppKit's
    /// 23pt pitch and 14pt discs match the fork's — and that was measured on
    /// 26.5 only. Below 26 the fork's inset override does not apply but its
    /// `_shouldCenterTrafficLights` still does, so the two frame views are
    /// known to differ there in a way nobody has looked at. Shipping an
    /// unmeasured misalignment is worse than shipping no lights, which is what
    /// this window did before it had any, and lifting this on the strength of
    /// one measured point would be claiming the other two for free.
    static func trafficLightOrigin(remembered: NSPoint?) -> NSPoint? {
        guard #available(macOS 26, *) else { return nil }
        return remembered ?? copiedTrafficLightOrigin
    }

    /// The fallback origin: where a restored window put its leading light when
    /// that was measured by hand off a real reopen. NOT where AppKit puts a
    /// plain titled window's.
    ///
    /// The fork installs its own `NSThemeFrame` subclass under every browser
    /// window (`BrowserWindowFrame`, in
    /// `components/remote_cocoa/app_shim/browser_native_widget_window_mac.mm`)
    /// and that class moves them: `_minXTitlebarWidgetInset` returns 13 on
    /// macOS 26, to sit concentric with the window corner it widens to 13 + 7 in
    /// the same file, and `_shouldCenterTrafficLights` returns YES.
    ///
    /// Measured off a real reopen on macOS 26.5, at 8 device pixels per point:
    /// the restored window's first disc has its origin at (13.00, 13.50) and a
    /// plain titled window's at (9.00, 9.00), with the same 14pt diameter and
    /// 23pt pitch in both, and the same numbers in `.performance`, `.balanced`
    /// and `.comfortable`. Four points is small; it is also exactly the kind of
    /// small this route cannot afford, because the hand-off is supposed to read
    /// as one window filling in and three discs stepping sideways as it does is
    /// the jump the whole route exists to remove.
    ///
    /// The x follows from the inset above. **Why the y is 13.5 and not 13 is not
    /// established** — 13.5 is what was measured, not what was derived, and an
    /// earlier version of this comment invented a cause for the half point that
    /// did not survive review. Note also that "centre" plausibly makes the y a
    /// function of the titlebar height, which `BrowserWindowFrame` takes from
    /// the browser view per window; it did not vary across the three layouts,
    /// which is the only evidence there is that it is a constant at all.
    ///
    /// That is the debt, and `trafficLightOrigin(in:)` above is what pays it
    /// off: a snapshot that has seen a real window never reaches this value.
    /// It stays for the reopens that have no such snapshot, and it stays a
    /// standing coupling to that file for exactly those — if the fork changes
    /// its inset, nothing here goes red and only a pixel round would notice.
    ///
    /// The other thing that could put the two sets out of step is the restored
    /// window hiding its own lights, which it does when the sidebar is
    /// collapsed in a non-traditional layout
    /// (`SpaceSessionWindowController.setupContentView`) — the sidebar's
    /// floating pair is drawn instead, at its own metrics. That would not be a
    /// four-point step, it would be three discs moving and changing size, so it
    /// matters more than the correction above.
    ///
    /// Sidebar visibility now belongs to the shell split and follows its
    /// autosaved collapse state. A session's creation or presentation does
    /// not reset that state; native/floating light visibility reads the same
    /// owning split as the rest of the window chrome.
    ///
    /// Nothing moves them either: the floating view draws its own and forwards
    /// clicks rather than reparenting the real ones, and the only other
    /// traffic-light path in this file (`performHorizontalWindowSlide`) belongs
    /// to a Space switch, which needs two windows in a slot and cannot be a
    /// reopen.
    static let copiedTrafficLightOrigin = NSPoint(x: 13.0, y: 13.5)

    /// Moves all three lights so the leading one sits on `origin`.
    private func alignTrafficLights(to origin: NSPoint) {
        // No version test of its own, and no test for whether the buttons
        // exist beyond this guard: the caller only reaches here with an origin,
        // and an origin is exactly what made the style mask ask for buttons.
        guard let leading = standardWindowButton(.closeButton),
              let titlebar = leading.superview else { return }
        // Same convention as `trafficLightOrigin(in:)`, inverted.
        let target = NSPoint(x: origin.x,
                             y: frame.height - origin.y - leading.frame.height)
        let have = titlebar.convert(leading.frame.origin, to: nil)
        let dx = target.x - have.x
        let dy = target.y - have.y
        // One translation for all three: the 23pt pitch already matches, so
        // only the group's position is wrong.
        for kind in Self.trafficLightKinds {
            guard let button = standardWindowButton(kind) else { continue }
            button.setFrameOrigin(NSPoint(x: button.frame.minX + dx,
                                          y: button.frame.minY + dy))
        }
    }

    override var canBecomeKey: Bool { false }

    /// The third tax for being titled, and the one with teeth: AppKit's default
    /// says any window with a title bar may be the app's MAIN window, and this
    /// one is frontmost and alone on screen for the first half second of a
    /// reopen. `NSApp.mainWindow` is what menu validation, the updater's theme
    /// lookup and the alert presenter fall back to — none of which this window
    /// can answer for. Same refusal `OverlayWindowController` and the Sparkle
    /// update window already make.
    override var canBecomeMain: Bool { false }

    /// See the class comment: AppKit would otherwise pull an overhanging frame
    /// back into the work area on order-in, and the restored window — exempted
    /// from the same constraint in the fork — would then arrive somewhere else.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// Gives up its shadow to the restored window that is about to be shown.
    ///
    /// Both windows are on the same rect, so their shadows fall on the same
    /// ring of desktop and would composite into one visibly heavier one — which
    /// would then LIGHTEN when this window is destroyed, exactly the visible
    /// event the z-order arrangement exists to avoid. From here the restored
    /// window's shadow is the one that belongs to the shape the user sees.
    /// Called before that window is shown, so no frame is ever composited with
    /// both.
    func yieldShadow() {
        hasShadow = false
        invalidateShadow()
    }

    /// Declares that this window belongs underneath the restored window that
    /// has come to replace it, from now until it is destroyed.
    ///
    /// This is the whole hand-off. Nothing waits for the restored window to
    /// paint, because nothing can see it paint: it is ordered in well before
    /// its first frame reaches the screen, and every state signal available
    /// fires inside that gap. Underneath it, the loading window shows through
    /// for exactly as long as there is nothing to show instead, and stops being
    /// visible the instant there is — so destroying it later
    /// (`ReopenLoadingHandoff`) is a decision the user cannot see.
    ///
    /// A standing child relationship, not a one-shot `order(.below:)`, and the
    /// name says so on purpose. This is declared inside Chromium's
    /// window-created callback, where the restored window exists but has never
    /// been ordered in, and ordering relative to a window that is not on screen
    /// is simply dropped (measured, not assumed). AppKit maintains a child
    /// ordering across every later ordering operation instead, including the
    /// parent's own show, so the restored window is above this one from its
    /// first frame with nothing left to repair. Declaring it against an unshown
    /// parent does not take this window off screen (also measured); the rect
    /// stays covered.
    ///
    /// Two further properties, both measured. This window is ordered out
    /// whenever the restored one is, which is what should happen while the
    /// restored window is the slot's active window — but it is a consequence of
    /// the relationship, not a guarantee this file is making, and the slot
    /// hard-`orderOut`s its windows from several ladders during this same span.
    /// And `close()` detaches a child by itself, so destroying this window
    /// needs no `removeChildWindow`; `unregisterWindow` and
    /// `ReopenLoadingHandoff` are the two paths that do destroy it.
    ///
    /// The relationship is to one window, and that is sound only because a
    /// reopen has at most one of these on screen: a windowless reopen's
    /// snapshot always holds exactly one entry, because `removeSlot` shrinks it
    /// on every close and the last close is the one that cannot (see T-b).
    /// Should several ever coexist, each would still be pinned under its own
    /// slot's window, which is what a shared window LEVEL could never express —
    /// and a level below normal is not the fix in any case, since it would also
    /// sink below the other application whose window is still on this rect,
    /// which is the whole thing being covered.
    func pinUnder(_ window: NSWindow) {
        window.addChildWindow(self, ordered: .below)
    }
}

/// Decides when a reopen's loading windows may be destroyed.
///
/// The loading window is not swapped for the restored window, it is left UNDER
/// it (`ReopenLoadingWindow.pinUnder`), so the awkward part of the hand-off
/// is gone by construction: from the first frame the restored window paints,
/// the loading window is covered, and every later moment to remove it looks the
/// same to the user. That leaves this type two things to get right, neither of
/// them a matter of hitting an instant:
///
/// - the moment must ARRIVE, including when the restore never reports settling
///   and when it brings no window back at all (`backstop`);
/// - it must not arrive while the restored window is still contributing no
///   pixels. Registration is not evidence of a painted window: a restored
///   window is ordered in several hundred milliseconds before its first frame
///   reaches the screen, and taking the loading window away inside that gap
///   uncovers the desktop (`revealGrace`).
///
/// Kept apart from `SpaceManager` because it is the one piece here with real
/// case analysis, and because none of the cases that matter — a restore that
/// never settles, one that settles instantly, one that brings nothing back —
/// can be produced on demand with a real reopen.
final class ReopenLoadingHandoff {
    /// Something the hand-off waits on.
    enum Fact {
        /// A restored window the user will actually see registered into one of
        /// this reopen's slots. Concealed siblings do not count: they register
        /// at alpha 0 and cover nothing.
        case restoredWindowRegistered
        /// Chromium reported every profile's restore settled — no further
        /// window is coming from this reopen.
        case restoreSettled
    }

    enum Outcome: Equatable {
        /// Keep the loading windows up and ask again after this many seconds.
        case wait(TimeInterval)
        /// Close them now.
        case tearDown
        /// Already closed; the caller has nothing to do.
        case alreadyTornDown
    }

    /// How long the loading window stays after the first restored window
    /// registers. Covers the gap between a window being ordered in and it
    /// painting, and that gap is much wider than it first looked: measured over
    /// 12 reopens of the six-Space scene it runs from 538ms to 1095ms, because
    /// the restored window's first frame is flushed either during a pause in
    /// the restore's window-creation burst or only once the burst ends. 1.5s
    /// clears the widest of those by about 400ms, which is the whole margin
    /// there is — do not shorten this without re-measuring that gap, and note
    /// that an earlier version of this comment justified it against 414ms,
    /// which was the gap on a round that caught the pause. Only ever the
    /// binding deadline on a restore that settles almost at once; on a real
    /// multi-Space reopen the settle is later still.
    static let revealGrace: TimeInterval = 1.5
    /// Hard cap from the moment the loading windows went up, for the restore
    /// that reports nothing back. Long enough never to fire on a slow but
    /// healthy reopen, short enough that a wedged one is not left covering this
    /// rect for the rest of the session.
    static let backstop: TimeInterval = 8.0

    private let startedAt: Date
    private var firstWindowAt: Date?
    private var settledAt: Date?
    private var isTornDown = false

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    /// Records a fact and re-decides.
    @discardableResult
    func record(_ fact: Fact, at now: Date) -> Outcome {
        guard !isTornDown else { return .alreadyTornDown }
        switch fact {
        case .restoredWindowRegistered:
            // First one only. The grace covers the window the user is looking
            // at; the tail of sibling Space windows that keeps arriving for
            // the rest of the restore must not keep pushing it out.
            if firstWindowAt == nil { firstWindowAt = now }
        case .restoreSettled:
            if settledAt == nil { settledAt = now }
        }
        return decide(at: now)
    }

    /// Re-decides without a new fact: an armed wait elapsed, or the run has
    /// just begun and needs its first one.
    func reconsider(at now: Date) -> Outcome {
        guard !isTornDown else { return .alreadyTornDown }
        return decide(at: now)
    }

    private func decide(at now: Date) -> Outcome {
        let backstopAt = startedAt.addingTimeInterval(Self.backstop)
        if now >= backstopAt { return tearDown() }
        // Still replaying: more windows may yet arrive on these frames.
        guard let settledAt else {
            return .wait(backstopAt.timeIntervalSince(now))
        }
        // Grace from the window that has to paint before the loading window may
        // go — or, when the restore brought nothing back, from the settle
        // itself. "Nothing restored" is not "nothing is coming": the reopen
        // answers it by spawning a plain window instead
        // (`spawnPersistedSpaceWindow`), and that window needs exactly the
        // cover a restored one needs. Timing the grace from the settle keeps
        // the loading window up across the spawn; if the spawned window
        // registers inside it, the line above takes over and the grace restarts
        // from the window, which is the later and safer of the two.
        let coverAt = (firstWindowAt ?? settledAt).addingTimeInterval(Self.revealGrace)
        if now >= coverAt { return tearDown() }
        return .wait(min(coverAt, backstopAt).timeIntervalSince(now))
    }

    private func tearDown() -> Outcome {
        isTornDown = true
        return .tearDown
    }
}

/// A one-shot switch-animation fallback timer scheduled in the common run-loop modes. The default
/// mode alone is starved while a modal session runs (the sync setup window), which would hold a
/// Space retreat until the modal closes whenever Core Animation drops the slide's completion.
private func scheduleCommonModesFallbackTimer(after interval: TimeInterval,
                                              _ fire: @escaping () -> Void) -> Timer {
    let timer = Timer(timeInterval: interval, repeats: false) { _ in fire() }
    RunLoop.main.add(timer, forMode: .common)
    return timer
}

/// What the data core's Space effects need of the windows
/// (`DataCoreAppSpaceWindows`, docs/phi-data-core.md). They take windows
/// off a Space and remove no row of the legacy store.
extension SpaceManager {
    /// Whether this manager is bound to the account with this ID.
    func isBound(toAccountID accountID: String) -> Bool {
        boundAccount?.userID == accountID
    }

    /// Whether a window shows the Space or can return to it: a window of a
    /// slot, or a parked window.
    func hasWindows(forSpaceId spaceId: String) -> Bool {
        slots.contains {
            $0.activeSpaceId == spaceId || $0.visibleController?.spaceId == spaceId
                || $0.windowsBySpaceId[spaceId] != nil
        } || parkedGhostSpaceIdsByWindowId.values.contains(spaceId)
    }

    /// Takes every window off the Space as a deletion does
    /// (`closeSpaceWindows`) and drops its parked windows. Whether every
    /// retreat succeeded. The core asks for it only as part of the Space's
    /// deletion (`hideSpace`), so the windows record nothing when they close,
    /// as the user's deletion does (dev `4e63a26b`).
    func takeWindowsOff(spaceId: String, completion: @escaping (Bool) -> Void) {
        closeSpaceWindows(spaceId: spaceId, recordsNothing: true) { [weak self] done in
            guard let self else {
                completion(false)
                return
            }
            if done {
                dropParkedGhosts(parkedGhostSpaceIdsByWindowId.filter { $0.value == spaceId },
                                 reason: "data core hide")
            }
            completion(done)
        }
    }

    /// Takes every window off the Space for "use your account's data"
    /// (docs/phi-data-core.md): every slot retreats to `target` without the
    /// slide, as the legacy pairing reset retreats, and fails rather than
    /// falling back to another Space; the Space's parked windows are dropped.
    /// Whether every retreat succeeded. The replace deletes the Space, so its
    /// windows record nothing when they close, as dev's pairing reset marks
    /// them (`4e63a26b`).
    func takeWindowsOff(spaceId: String, retreatingTo target: String, completion: @escaping (Bool) -> Void) {
        closeSpaceWindows(spaceId: spaceId, animated: false, retreatTargetSpaceId: target,
                          recordsNothing: true) { [weak self] done in
            guard let self else {
                completion(false)
                return
            }
            if done {
                dropParkedGhosts(parkedGhostSpaceIdsByWindowId.filter { $0.value == spaceId },
                                 reason: "data core replace")
            }
            completion(done)
        }
    }
}

// MARK: - The Spaces family's store (docs/phi-data-core.md, "The Spaces family")

extension SpaceManager {
    /// The account's Spaces as its store holds them: the core's read model,
    /// nil while it is not loaded (a missed cold-start deadline: no Spaces
    /// until the first snapshot, no last-known strip).
    @MainActor
    func storeSpacesIfLoaded(of account: Account) -> [Space]? {
        guard let model = account.dataCore.readModel else { return nil }
        return DataCoreSpaceRows.spaces(model.spaces, store: account.localStorage.identifier)
    }

    /// Creates a Space as `createSpace` does and returns its ID once its
    /// content can be written into it: on this branch when the core took the
    /// creation (the bookmarks are the core's since step B2, and the core
    /// refuses an import into a Space that it does not hold yet), nil when it
    /// did not. The legacy Pins need no Space fact for an import. For a caller
    /// that fills the Space right away (the browser migration).
    @MainActor
    func createSpaceReadyForContent(name: String, colorHex: String, iconName: String,
                                    profileId: String, makeDefaultActive: Bool = true,
                                    afterSpaceId: String? = nil) async -> String? {
        let creations = coreSpaceCreations
        guard let spaceId = createSpace(name: name, colorHex: colorHex, iconName: iconName,
                                        profileId: profileId, makeDefaultActive: makeDefaultActive,
                                        afterSpaceId: afterSpaceId) else {
            return nil
        }
        await creations.settled(spaceId)
        guard !withdrawnCoreSpaceCreations.contains(spaceId) else {
            AppLogWarn("[SpaceManager] the core did not create Space \(spaceId); nothing is written into it")
            return nil
        }
        return spaceId
    }

    /// The account's URL rules as its store holds them: the core's read
    /// model, nil while it is not loaded.
    @MainActor
    func storeURLRules(of account: Account) -> [SpaceRoutingRule]? {
        guard let model = account.dataCore.readModel else { return nil }
        return DataCoreRuleRows.rules(model.rules, targets: Self.coreRuleTargets)
    }

    /// The app's names of the rule targets that are not a Space.
    static let coreRuleTargets = DataCoreRuleTargets(defaultSpace: LocalStore.defaultSpaceId,
                                                     kiosk: LocalStore.kioskURLRuleTargetId,
                                                     incognito: incognitoRuleTargetId)

    /// `storeSpacesIfLoaded`, empty while not loaded.
    @MainActor
    func storeSpaces(of account: Account) -> [Space] {
        storeSpacesIfLoaded(of: account) ?? []
    }

    /// The writer of the bound account's Spaces, nil without a mount.
    @MainActor
    func coreSpaceWriter() -> DataCoreSpaceWriter? {
        guard let model = boundAccount?.dataCore.readModel, !model.isEnded else { return nil }
        return DataCoreSpaceWriter(model: model, session: model.session)
    }

    /// The writer of the bound account's (or the guest's) Profile works, nil
    /// without a mount (docs/phi-data-core.md, "Profiles").
    @MainActor
    func coreProfileWriter() -> DataCoreProfileWriter? {
        guard let model = boundAccount?.dataCore.readModel, !model.isEnded else { return nil }
        return DataCoreProfileWriter(session: model.session)
    }

    /// The fallback decision Q6 over the account's read model
    /// (`DataCoreSpaceFallback`), with the revisions it was taken at; nil
    /// without a model. A Space can be the default unless it is an agent's
    /// (`userSpaces`); a new Space never takes the agent's fallback Profile.
    @MainActor
    func coreSpaceFallback(of account: Account) -> (decision: DataCoreSpaceFallback, key: String)? {
        guard let model = account.dataCore.readModel else { return nil }
        let agentProfiles = Set(ProfileManager.shared.profiles.filter {
            PhiPreferences.AgentSpaces.isAgentProfile(profileId: $0.profileId, displayName: $0.displayName)
        }.map(\.profileId))
        let decision = DataCoreSpaceFallback.decide(
            strip: model.spaces, profiles: model.profiles,
            isUserSpace: { !AgentSpaceManager.isAgentSpaceModel(name: $0.name, iconName: $0.iconName,
                                                               colorHex: $0.colorHex) },
            excludedProfiles: agentProfiles)
        return (decision, "\(model.spaces?.revision ?? -1)/\(model.profiles?.revision ?? -1)")
    }

    /// Creates a Space for the decided Profile when no available Space is
    /// left (Q6), as the first rows make the default Space: once per pair of
    /// revisions, and not while the Space it made is shown (a creation in
    /// flight shows it at once). The new Space is the persisted active
    /// Space, so the slots that `handleSpacesUpdate` reconciles land on it.
    @MainActor
    func createCoreFallbackSpaceIfNeeded(_ fallback: (decision: DataCoreSpaceFallback, key: String)?) {
        guard let fallback, case .create(let profile) = fallback.decision,
              coreFallbackDecisionKey != fallback.key else { return }
        if let made = coreFallbackSpaceId, spaces.contains(where: { $0.spaceId == made }) { return }
        coreFallbackDecisionKey = fallback.key
        coreFallbackSpaceId = createSpace(name: LocalStore.defaultSpaceName,
                                          colorHex: LocalStore.defaultSpaceColorHex,
                                          iconName: LocalStore.defaultSpaceIconName,
                                          profileId: profile)
        AppLogInfo("[SpaceManager] no available Space was left: a Space for Profile \(profile) "
            + (coreFallbackSpaceId == nil ? "could not be created" : "is created"))
    }

    /// Edits a Space's name, colour or icon through the core; the strip
    /// follows when the read model publishes it.
    func editCoreSpace(_ spaceId: String, name: String? = nil, colorHex: String? = nil,
                       iconName: String? = nil) {
        MainActor.assumeIsolated {
            guard let writer = coreSpaceWriter() else { return }
            Task { @MainActor [weak self] in
                let outcome = try? await writer.edit(space: spaceId, name: name, colorHex: colorHex, iconName: iconName)
                guard !DataCoreSpaceWrites.taken(outcome) else { return }
                AppLogWarn("[SpaceManager] edit of Space \(spaceId) not taken: \(String(describing: outcome))")
                self?.republishCoreSpaces()
            }
        }
    }

    /// Reorders the strip through the core: the requested order, completed
    /// with the Spaces that it lacks (`DataCoreSpaceRows.completeOrder`).
    func reorderCoreSpaces(_ requested: [String]) {
        MainActor.assumeIsolated {
            guard let writer = coreSpaceWriter() else { return }
            Task { @MainActor [weak self] in
                let outcome = try? await writer.reorder(requesting: requested)
                guard !DataCoreSpaceWrites.taken(outcome) else { return }
                AppLogWarn("[SpaceManager] reorder not taken: \(String(describing: outcome))")
                // The strip may show the dragged order; the core's comes back.
                self?.republishCoreSpaces()
            }
        }
    }

    /// Binds a Space to another Profile through the core. The legacy rows of
    /// the other families that the legacy change retagged (the Space's
    /// bookmarks and, under the Space Pin scope, its Pins) are retagged after
    /// the core accepted it, without the Space row.
    func rebindCoreSpace(_ spaceId: String, toProfileId newProfileId: String,
                         completion: @escaping @MainActor (_ taken: Bool) -> Void) {
        guard let account = boundAccount else {
            MainActor.assumeIsolated { completion(false) }
            return
        }
        MainActor.assumeIsolated {
            guard let writer = coreSpaceWriter() else {
                completion(false)
                return
            }
            Task { @MainActor in
                let outcome = try? await writer.rebind(space: spaceId, profile: newProfileId)
                guard DataCoreSpaceWrites.taken(outcome) else {
                    AppLogWarn("[SpaceManager] rebind of Space \(spaceId) not taken: \(String(describing: outcome))")
                    completion(false)
                    return
                }
                // The core moved the Space's Pins and bookmarks with it.
                completion(true)
            }
        }
    }

    /// Puts the strip back to what the core holds after a write that was not
    /// taken, which no delivery will follow.
    @MainActor
    func republishCoreSpaces() {
        guard let account = boundAccount else { return }
        if let delivered = DataCoreSpaceRows.themes(account.dataCore.readModel?.spaces) {
            let themes = DataCoreSpaceRows.keepingRuntimeThemes(delivered, from: coreSpaceThemes,
                                                                isRuntime: Self.isIncognitoSpaceId)
            let changed = DataCoreSpaceRows.themeChanges(coreSpaceThemes, themes)
            coreSpaceThemes = themes
            for spaceId in changed { themeDidChange(spaceId) }
        }
        handleSpacesUpdate(storeSpaces(of: account))
    }

    /// The app's one mirror of the synced settings (docs/phi-data-core.md,
    /// "The synced settings"), made at the first bind; it watches the
    /// settings' `UserDefaults` places from then on.
    @MainActor
    func coreSettingsMirror() -> DataCoreSettingsMirror {
        if let coreSettings { return coreSettings }
        let mirror = DataCoreSettings.makeMirror()
        coreSettings = mirror
        return mirror
    }

    /// Points the synced settings at the account's mount and, when its
    /// settings are loaded, shows them now. Nil without a mount: nothing is
    /// sent until one is mounted.
    @MainActor
    func followCoreSettings(of account: Account) {
        let mirror = coreSettingsMirror()
        let model = account.dataCore.readModel
        mirror.follow(model)
        if let model, let registers = DataCoreSettingRows.registers(model.settings) {
            mirror.deliver(registers, from: model)
        }
    }

    /// Applies a Space's changed theme to its windows and to the app chrome.
    func themeDidChange(_ spaceId: String) {
        publishResolvedDefaultSpaceThemeIfNeeded(spaceId: spaceId)
        reapplyResolvedTheme(forSpaceId: spaceId)
        postSpaceThemeDidChange(spaceId: spaceId)
    }

    /// Sends a theme write with its value shown at once (`optimistic`), as the
    /// legacy write showed it; a write that is not taken puts the core's
    /// themes back.
    func sendCoreThemeWrite(_ spaceId: String, optimistic: DataCoreSpaceTheme,
                            _ send: @escaping @MainActor (DataCoreSpaceWriter, DataCoreSpaceCreations) async throws
                                -> Phi_Host_V1_Outcome?) {
        MainActor.assumeIsolated {
            // An Incognito Space has no row in the core: its theme lives in
            // the app with the Space, and nothing is sent.
            if Self.isIncognitoSpaceId(spaceId) {
                coreSpaceThemes[spaceId] = optimistic
                themeDidChange(spaceId)
                return
            }
            guard let writer = coreSpaceWriter() else { return }
            coreSpaceThemes[spaceId] = optimistic
            themeDidChange(spaceId)
            let creations = coreSpaceCreations
            Task { @MainActor [weak self] in
                let outcome = try? await send(writer, creations)
                guard !DataCoreSpaceWrites.taken(outcome) else { return }
                AppLogWarn("[SpaceManager] theme of Space \(spaceId) not taken: \(String(describing: outcome))")
                self?.republishCoreSpaces()
            }
        }
    }
}

/// A Space's theme as the core keeps it (`DataCoreSpaceTheme`), for the
/// Undo of a Space deletion.
struct SpaceThemeRecords {
    var themeId: String?
    var palette: ThemePalette?
    var overlayLightSaturation: Double?
    var overlayDarkSaturation: Double?
    var pureSliderValue: Double?
}

extension SpaceManager {
    /// What Undo needs to recreate a user Space that is about to be deleted.
    @MainActor
    func snapshot(ofSpace spaceId: String) -> SpaceSnapshot? {
        let ordered = userSpaces
        guard let index = ordered.firstIndex(where: { $0.spaceId == spaceId }),
              let store = boundAccount?.localStorage else { return nil }
        let space = ordered[index]
        return SpaceSnapshot(space: space,
                             afterSpaceId: index > 0 ? ordered[index - 1].spaceId : nil,
                             theme: themeRecords(forSpaceId: spaceId),
                             rules: rules(forSpaceId: spaceId),
                             store: store)
    }

    /// Creates a new Space from `snapshot` and returns its id, once the core
    /// took the creation: its Pins, bookmarks and rules name the Space.
    @MainActor
    func recreateSpace(from snapshot: SpaceSnapshot) async -> String? {
        guard let store = boundAccount?.localStorage, store.identifier == snapshot.storeIdentifier,
              let spaceId = await createSpaceReadyForContent(name: snapshot.name, colorHex: snapshot.colorHex,
                                                             iconName: snapshot.iconName,
                                                             profileId: snapshot.profileId,
                                                             makeDefaultActive: false,
                                                             afterSpaceId: snapshot.afterSpaceId),
              boundAccount?.localStorage === store else {
            return nil
        }
        if snapshot.afterSpaceId == nil {
            reorder(spaceIds: [spaceId] + spaces.map(\.spaceId).filter { $0 != spaceId })
        }
        restoreThemeRecords(snapshot.theme, forSpaceId: spaceId)
        snapshot.restoreContents(into: spaceId, store: store)
        let rules = snapshot.rules.map {
            LocalStore.URLRuleDraft(host: $0.host, pathPrefix: $0.pathPrefix, askBeforeRouting: $0.askBeforeRouting,
                                    spaceId: spaceId, sortOrder: $0.sortOrder)
        }
        if !rules.isEmpty {
            Task { @MainActor in
                do {
                    try await applyRuleEdits(upserts: rules, deletedIds: [])
                } catch {
                    AppLogError("[SpaceUndo] Failed to restore URL rules: \(error)")
                }
            }
        }
        return spaceId
    }
}

#if ATHENA_LIVE_QA
extension SpaceManager {
    /// Exercise the real last-window decision with a signed, isolated
    /// background browser. Never operate on a daily browser or remote URL.
    @MainActor
    func checkSidebarRestore(_ root: URL) async {
        guard ApplicationState.launchRole == .backgroundFixture,
              root.lastPathComponent.hasPrefix("AthenaPage-") else { return }
        let result = root.appendingPathComponent("restore-result")
        func record(_ value: String) {
            try? value.write(to: result, atomically: true, encoding: .utf8)
        }
        func wait(_ test: () -> Bool) async -> Bool {
            for _ in 0..<150 {
                if test() { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return false
        }
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("restore-relaunch").path) {
            guard await wait({
                let user = self.userSlots.first?.visibleController?.browserState
                return self.slots.count == 1 && user?.tabs.count == 2 &&
                    Set(user?.tabs.compactMap { $0.url.flatMap { URL(string: $0)?.path } } ?? []) ==
                        ["/workspace-one", "/second-user"]
            }) else { return record("cold-windows-\(slots.count)-\(userSlots.first?.visibleController?.browserState.tabs.count ?? -1)") }
            guard let user = userSlots.first?.visibleController?.browserState else { return record("cold-user") }
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("restore-split").path) {
                guard user.splits.count == 1, user.splits.first?.tabIds == user.tabs.map(\.guid) else { return record("cold-split") }
            } else {
                guard let group = user.tabs.first?.groupToken,
                      user.tabs.allSatisfy({ $0.groupToken == group }) else { return record("cold-group") }
            }
            return record("cold-passed")
        }
        guard await wait({ FileManager.default.fileExists(atPath: root.appendingPathComponent("restore-ready").path) }),
              let bridge = ChromiumLauncher.sharedInstance().bridge else { return record("not-ready") }
        // A fresh profile needs its initial window to initialize the
        // profile catalog. Retire that one blank startup shell explicitly.
        if userSlots.count == 2,
           let seed = userSlots.first(where: { slot in
               guard let tabs = slot.visibleController?.browserState.tabs else { return false }
               return tabs.allSatisfy { $0.url?.hasPrefix("chrome://newtab") == true ||
                   $0.url == "about:blank" || $0.url?.isEmpty != false }
           }) {
            _ = seed.shellRequestedClose()
        }
        guard await wait({ self.slots.count == 2 && self.userSlots.count == 1 }),
              let user = userSlots.first, let visible = user.visibleController,
              let hidden = slots.first(where: { $0.isAthenaSidebarHidden })?.visibleController,
              let url = visible.browserState.focusingTab?.url.flatMap({ URL(string: $0) }),
              url.host == "127.0.0.1", url.path == "/workspace-one",
              hidden.browserState.focusingTab?.url?.hasSuffix("/workspace-additional") == true,
              visible.windowId != hidden.windowId
        else { return record("hosts-\(slots.count)-\(userSlots.count)") }
        let second = url.deletingLastPathComponent().appendingPathComponent("second-user")
        guard bridge.createNewTabStrictly(withUrl: second.absoluteString, windowId: Int64(visible.windowId),
                                          focusAfterCreate: true),
              await wait({ visible.browserState.tabs.contains { $0.url == second.absoluteString && !$0.isLoading } })
        else { return record("second") }
        let hiddenID = hidden.windowId
        let expected = Set([url.absoluteString, second.absoluteString])
        let ids = visible.browserState.tabs.map { NSNumber(value: $0.guid) }
        guard ids.count == 2 else { return record("count") }
        let split = FileManager.default.fileExists(atPath: root.appendingPathComponent("restore-split").path)
        if split {
            let state = visible.browserState
            guard state.createSplit(tabIds: ids.map(\.intValue), layout: .vertical) != nil,
                  await wait({ state.splits.count == 1 }) else { return record("split") }
        } else {
            let token = bridge.createGroupFromTabs(withWindowId: Int64(visible.windowId), tabIds: ids,
                                                   title: "Restore QA", color: "blue")
            guard !token.isEmpty, await wait({ visible.browserState.tabs.allSatisfy { $0.groupToken == token } })
            else { return record("group") }
        }
        try? await Task.sleep(for: .seconds(3))
        guard hidden.slot?.snapshotWindowMap().isEmpty == true, !isWindowlessWithHostedSlots
        else { return record("snapshot") }
        _ = user.shellRequestedClose()
        guard await wait({ self.userSlots.isEmpty && self.isWindowlessWithHostedSlots })
        else { return record("blocked-\(slots.count)-\(liveNonShadowWindowCount)") }
        guard reopenOnPersistedSpaceIfWindowless() else { return record("declined") }
        guard await wait({
            !self.isSessionRestoreInFlight && self.userSlots.count == 1 &&
                Set(self.userSlots.first?.visibleController?.browserState.tabs.compactMap(\.url) ?? []) == expected
        }) else {
            return record("replay-\(userSlots.count)-\(userSlots.first?.visibleController?.browserState.tabs.count ?? -1)")
        }
        guard let restored = userSlots.first?.visibleController?.browserState,
              restored.tabs.count == 2, hidden.windowId == hiddenID,
              hidden.slot?.isAthenaSidebarHidden == true else { return record("ownership") }
        if split {
            guard await wait({
                restored.splits.count == 1 && restored.splits.first?.layout == .vertical &&
                    restored.splits.first?.tabIds == restored.tabs.map(\.guid)
            }) else { return record("split-restore") }
        } else {
            guard let group = restored.tabs.first?.groupToken,
                  restored.tabs.allSatisfy({ $0.groupToken == group }) else { return record("group-restore") }
        }
        record("passed")
    }
}
#endif
