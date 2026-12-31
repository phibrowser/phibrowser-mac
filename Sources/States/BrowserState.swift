// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Combine

/// Window-scoped browser state for tabs, layout, and sidebar UI.
class BrowserState {
    // Optional ownership prevents lifecycle revocation from opening a lazy
    // store or constructing an adapter in unsupported windows.
    var omniboxNativeSearchAdapter: OmniboxNativeSearchAdapter?
    enum AIChatSidebarOpenTrigger: String {
        case button
        case shortcut
        case restore
    }

    struct NormalTabRelativeOrderMove: Equatable {
        enum Anchor: Equatable {
            case before(Int)
            case after(Int)
        }

        let tabId: Int
        let anchor: Anchor
    }

    enum NormalTabRelativeOrderSyncOperation: Equatable {
        case tab(NormalTabRelativeOrderMove)
        case split(splitId: String, tabIds: [Int], toIndex: Int)
    }

    struct MultiSelectionBookmarkDeletionContext: Equatable {
        let folderCount: Int
        let bookmarkCount: Int

        var totalCount: Int { folderCount + bookmarkCount }
    }

    struct MultiSelectionContext: Equatable {
        let tabIds: Set<Int>
        let bookmarkGuids: Set<String>
        let containsBookmarkFolder: Bool
        let canOpenAsSplit: Bool
        let showsCloseItems: Bool
        let bookmarkDeletion: MultiSelectionBookmarkDeletionContext?
    }

    /// Insertion payload shared by saved-window restore and native duplication.
    /// The original restore seam also applies synchronously. `tabs` is in Chromium's final strip
    /// order with each context's `insertAfterTabId` anchoring the preceding
    /// entry; `splitActions` replay after the tabs (their pane wiring needs
    /// the tabs present); `activeTabId` applies last.
    struct RestoredWindowSnapshot {
        let tabs: [(tab: Tab, context: NativeTabCreationContext)]
        let activeTabId: Int?
        let splitActions: [SplitEvent.SplitAction]
        var indices: [Int: Int]? = nil
        var relationships: NativeTabRelationshipSnapshot? = nil
    }

    /// The extension side panel Chromium is showing in this window. One
    /// panel per window; it survives tab switches and does not participate
    /// in per-tab view churn. The wrapper's WebContents (and NSView) stay
    /// owned by Chromium's extension view host — never call `close` on the
    /// wrapper; `wrapper.nativeView` is invalid once the panel state goes
    /// nil (Chromium destroys the view right after pushing the close).
    struct ExtensionSidePanelState {
        let extensionId: String
        let displayName: String
        let iconPNG: Data?
        let wrapper: WebContentWrapper & NSObject
    }

    /// Fires synchronously at the end of a restored-window snapshot
    /// transaction, right after its single `normalTabs` publish. Subscribed
    /// WITHOUT `receive(on:)` (mirrors the synchronous `$isInPlaceholderMode`
    /// sink) so the sidebar builds its one root snapshot in the same
    /// main-thread turn as the state application — queue-hopping here would
    /// re-tie the visible list to main-queue availability (T3B amendment 1).
    let restoredWindowTransactionSignal = PassthroughSubject<Void, Never>()

    /// Guids of the restored-window batch that the in-flight transaction has
    /// not walked yet. Non-nil only while `handleRestoredWindowSnapshot` is
    /// applying (also reused for explicit duplication). Gates `updateNormalTabs()` into order-maintenance-only mode
    /// (the single publish happens in the transaction epilogue), and keeps
    /// unwalked batch tabs out of the order backfill so each walked tab's
    /// anchor resolution sees exactly the order the per-tab path would have
    /// produced at the same point.
    private var restoreTransactionPendingGuids: Set<Int>?

    /// Actual removals in one Chromium model notification; never spans an async wait.
    private var applyingRemovalIDs: Set<Int>?

    private struct NormalTabRelativeOrderSyncUnit {
        let tabIds: [Int]
        let splitId: String?

        var firstTabId: Int { tabIds[0] }
        var lastTabId: Int { tabIds[tabIds.count - 1] }
        var isSplit: Bool { splitId != nil }
    }

    private struct PinnedTabOriginNavigationContext {
        let tab: Tab
        let currentURL: String
        let originalURL: String
    }

    var athenaNewTabPending = false

    /// Tabs mirrored from Chromium, including their order.
    @Published var tabs: [Tab] = [] {
        didSet {
            if athenaNewTabPending && (tabs.isEmpty || tabs.contains(where: { !$0.isLentToAthena })) {
                athenaNewTabPending = false
            }
            syncSplitBookmarkPaneMarks()
        }
    }
    /// Non-pinned tabs shown in the sidebar list.
    @Published var normalTabs: [Tab] = []
    /// Pinned tabs managed on the native side.
    @Published var pinnedTabs: [Tab] = []

    /// Tab groups in this window, keyed by hex token. Mirrors Chromium's
    /// `TabGroupModel`; updated by the `handleTabGroup*` family.
    @Published var groups: [String: WebContentGroupInfo] = [:]

    /// Window-scoped presentation state; membership remains owned by `Tab.groupToken`.
    @Published var groupOverviewState: GroupOverviewState?

    /// Tab → token claims received from Chromium before the matching `Tab`
    /// arrived in `handleNewTabFromChromium`. The new-tab handler drains
    /// this map so the late-arriving Tab inherits its group membership.
    /// Without this, kJoined-before-NewTab races silently drop the membership
    /// permanently because `tab.groupToken` is the only source of truth.
    private var pendingGroupClaims: [Int: String] = [:]

    /// Native ordering for non-pinned tabs, stored as Chromium guids.
    private var normalTabOrder: [Int] = []

    /// Tabs that were placed by native order before Chromium's initial
    /// tab-index echo caught up. Protected tabs keep their native slot for
    /// one Chromium order echo, then return to normal Chromium resequencing.
    private var nativeOrderProtectedTabIds: Set<Int> = []
    private var newTabPlacementReconciler = NativeTabPlacementReconciler()
    
    /// Pending requests to mark the next created tab as a native NTP (incognito only).
    private var pendingNativeNtpCount: Int = 0

    private struct PendingNormalTabInsertion {
        let url: String?
        let guid: Int?
        let expectedGroupToken: String?
        let index: Int
        let syncChromiumOrder: Bool
        var icon: String? = nil

        func matches(tab: Tab) -> Bool {
            if let expectedGroupToken {
                return tab.groupToken == expectedGroupToken
            }
            if let guid { return tab.guid == guid }
            guard let url else { return false }
            return url.isEmpty || tab.url == url
        }
    }
    /// Pending insertion state for tabs created by drag/drop into the normal-tab section.
    /// Several bookmarks dropped at once wait together; any other request replaces what waits.
    private var pendingNormalTabInsertions: [PendingNormalTabInsertion] = []
    /// Unpinning a closed pin opens a new tab; the Undo entry names that tab
    /// once it arrives.
    var pendingClosedPinUnpin: PendingClosedPinUnpin?

    private struct PendingGroupedTabInsertion {
        let id: UUID
        let groupToken: String
        let url: String
        let index: Int
        let existingTabGuids: Set<Int>
        let icon: String?
    }
    private var pendingGroupedTabInsertions: [PendingGroupedTabInsertion] = []
    private static let pendingGroupedTabInsertionTimeoutSeconds: TimeInterval = 5

    private struct NewTabPositionClaim {
        let claimedAt: Date
        let offset: Int
    }
    private var newTabPositionClaims: [NewTabPositionClaim] = []
    private static let newTabPositionClaimTimeoutSeconds: TimeInterval = 5

    private struct PendingBookmarkGroupCreation {
        let bookmarkGuids: [String]
    }
    private var pendingBookmarkGroupCreations: [String: PendingBookmarkGroupCreation] = [:]
    private static let bookmarkGroupSeedTimeoutSeconds: TimeInterval = 5

    /// Pending insertion state for a CROSS-WINDOW group arrival. Set by
    /// the source's `moveGroupSliceToWindow` on this (target) state
    /// right before it fires Chromium's atomic detach + insert. Each
    /// of the N member tabs arrives via `handleNewTabFromChromium` —
    /// the early branch there matches the incoming tab's guid against
    /// `memberGuids` and inserts it at `atIndex + arrivedCount` so the
    /// final positions are `[atIndex, atIndex+N)`.
    ///
    /// Robust against out-of-order arrival because we always insert at
    /// "arrivedCount past atIndex" — earlier arrivals occupy the
    /// earlier slots, later arrivals slot in after them. (Chromium's
    /// `InsertDetachedTabGroupAt` should fire kInserted events in
    /// group-order, but this is defensive.)
    ///
    /// Cleared on completion (all N arrived) or timeout
    /// (`pendingGroupInsertionTimeoutSeconds` from request) or explicit
    /// cancel.
    private struct PendingGroupInsertion {
        let memberGuids: Set<Int>
        let atIndex: Int
        var arrivedCount: Int
        let requestedAt: Date
    }
    private var pendingGroupInsertion: PendingGroupInsertion?
    private static let pendingGroupInsertionTimeoutSeconds: TimeInterval = 4.0

    /// customGuid → split-partner request. When a tab created via
    /// `openNewTabAsSplit` arrives from Chromium, it is paired with the
    /// stored partner into a vertical split; the slot field decides which
    /// side the *new* tab takes (the partner takes the other slot).
    var pendingSplitPartnerByCustomGuid: [String: PendingSplitPartner] = [:] {
        willSet {
            MainActor.assumeIsolated {
                omniboxNativeSearchAdapter?.beginContextTransition(reason: "context_changed")
            }
        }
    }

    /// Tabs `openNewTabAsSplit` focuses before their split exists, from
    /// their arrival until Chromium's split echo reaches `splits`
    /// (`handleSplitCreated`) or `createSplit` fails. Their partner is the
    /// tab that had focus, so the page container mounts such a tab only with
    /// its split: mounted alone, it would take the partner's page out of the
    /// window (mac ADR 0011).
    @Published var tabsAwaitingSplit: Set<Int> = []

    /// Panes opening into a split that hides behind a bookmark, from their
    /// arrival until the split holds them (`handleSplitCreated`,
    /// `handleSplitContentsChanged`) or the request fails. Chromium echoes
    /// the split back a moment after its panes arrive, so `updateNormalTabs`
    /// keeps them out of the tab list meanwhile: listed, each would flash a
    /// row that vanishes once the split lands behind the bookmark cell.
    var splitPaneIdsOpeningBehindBookmark: Set<Int> = [] {
        didSet { syncSplitBookmarkPaneMarks() }
    }

    /// Panes of a bookmark-bound split the user is closing whole, from the
    /// close request until each is removed. See
    /// `noteBookmarkSplitClosing(_:)`.
    var splitPaneIdsClosingBehindBookmark: Set<Int> = []

    /// customGuid → target URLs. The tab is initially opened as NTP (to keep
    /// `CrossDomainNewTabNavigationThrottle` from intercepting the initial
    /// load while the customGuid marker is set); once Chromium echoes the
    /// tab back, the marker is cleared and the tab is navigated to the
    /// stored primary URL. Used by the bookmark "Open as Split" menu, where
    /// the arriving tab becomes the primary pane (inverse of
    /// `pendingSplitPartnerByCustomGuid`). `secondaryURL` is set only for
    /// split-view bookmarks; the partner NTP is navigated to it instead of
    /// being left blank.
    var pendingPrimarySplitTargetByGuid: [String: PendingPrimarySplit] = [:]

    /// customGuid → pending split-pane replacement. When a tab opened via
    /// `openTabAsPaneReplacement` (bookmark / closed-pinned dragged onto a
    /// split pane) arrives from Chromium, it is swapped into the recorded
    /// split slot and the evicted pane becomes a standalone tab. Mirrors
    /// `pendingSplitPartnerByCustomGuid` for the replace-a-pane flow.
    var pendingSplitSlotSwapByCustomGuid: [String: PendingSplitSlotSwap] = [:]

    /// splitIds whose pinned flag must be forced on the very next
    /// `handleSplitCreated`. The caller (e.g. drop-into-pinned-strip) pins
    /// the panes synchronously and registers the createId here so the
    /// pinned-inference in `handleSplitCreated` doesn't race the async
    /// `pinnedTabs` publisher feeding `isSplitMembersAllPinned`.
    var pendingPinnedSplitMarkByCreateId: Set<String> = []

    /// splitId → destination index (in `normalTabs` space) the caller wants
    /// the freshly-created split relocated to once it exists. Set by the
    /// closed-split drop paths (`openSplitBookmarkAsTabs`,
    /// `unpinClosedPinnedSplit`), whose two panes are materialized
    /// asynchronously and therefore land at the end of the strip. Consumed in
    /// `handleSplitCreated`, which then relocates the pair to the drop index.
    var pendingSplitMoveToNormalIndexByCreateId: [String: Int] = [:]
    /// splitId → URLs of the panes still to add to a closed split of three or
    /// four panes that is reopening. Drained one pane at a time as Chromium
    /// reports the split created or grown.
    var pendingSplitAdditionalPaneURLsById: [String: [String]] = [:]
    /// splitId → icons of those panes, in the same order; nil shows the favicon.
    var pendingSplitAdditionalPaneIconsById: [String: [String?]] = [:]
    /// Icon to give a split once Chromium echoes it back, by split id.
    var pendingSplitIconByCreateId: [String: String] = [:]

    /// splitId → the bookmarks bound to a split, its panes and the tab
    /// taking one pane's place, noted just before the pane is replaced. See
    /// `swapTabInSplit`.
    var pendingBoundSplitPaneSwaps: [String: (bookmarkGuids: [String], tabIds: [Int], incomingTabId: Int)] = [:] {
        didSet { syncSplitBookmarkPaneMarks() }
    }

    /// "Split with New Tab" under the Omnibox new-tab behavior: the focused
    /// tab is shown beside a blank pane while the omnibox picks the partner.
    /// No tab exists for that pane until the omnibox submits.
    @Published var pendingSplitPreview: PendingSplitPreview?

    private var nativeRelationGraph: NativeTabRelationGraph = .empty
    private var pendingSelectionOverride: NativePendingSelectionOverride?

    private var lastLegacyLayout: Bool?
    @Published var layoutMode: LayoutMode = .performance

    /// Evaluate on the destination window when the creation arrives. A source
    /// Space's layout must not override the target's insertion policy.
    var opensNewTabsAtTop: Bool {
        !layoutMode.isTraditional && PhiPreferences.GeneralSettings.newTabsAtTop.loadValue()
    }
    @Published var lastPhiAIEnabled: Bool = PhiPreferences.AISettings.phiAIEnabled.loadValue()
    private var lastSentinelOnLogin: Bool = PhiPreferences.AISettings.launchSentinelOnLogin.loadValue()
    
    /// Currently focused tab.
    @Published var focusingTab: Tab? {
        didSet {
            // Activating a different tab (new tab, switch, etc.) exits the
            // temporary multi-selection. Building a selection via Cmd+click
            // never reassigns this, so it won't interfere.
            if oldValue?.guid != focusingTab?.guid {
                MainActor.assumeIsolated {
                    AppController.shared?.tabArchiveCoordinator.noteUse(oldValue, in: self)
                    AppController.shared?.tabArchiveCoordinator.noteUse(focusingTab, in: self)
                    // Incognito windows report the parent profile's id; their
                    // tabs must not drive the regular profile's queries.
                    if !isIncognito, let url = oldValue?.url {
                        SitePreviewStore.shared.refreshWatched(leaving: url, profileID: profileId)
                    }
                }
                clearMultiSelection()
            }
        }
    }

    /// Temporary multi-selection. Empty == normal single-selection mode.
    @Published private(set) var multiSelection: TabMultiSelection = .empty

    /// Visible bookmark items in the sidebar bookmark section.
    /// This list is maintained by `SidebarTabListViewController` and is ordered by the current
    /// visual order in the sidebar (top-to-bottom).
    ///
    /// Note: This contains *all visible bookmark items* (opened or not). Switching to an unopened
    /// bookmark will open a new tab via `openBookmark(_:)`.
    @Published var visibleBookmarkTabs: [Bookmark] = []
    
    /// AI Chat tabs keyed by the associated tab identifier.
    @Published var aiChatTabs: [String: Tab] = [:]

    /// Identifiers whose AI Chat tab creation has been dispatched to Chromium
    /// but hasn't been mirrored back via `handleNewTabFromChromium` yet. Used
    /// to dedupe parallel `createAIChatTab(for:chromeTabId:)` requests from
    /// multiple chat view controllers (e.g. sidebar + traditional layout)
    /// before `aiChatTabs` is populated.
    var aiChatTabsBeingCreated: Set<String> = []

    /// Where AI Chat panel tabs are requested and panel records go to Chromium.
    let aiChatPanelBridge: AIChatPanelBridging

    /// Where a tab opened from a link is grouped with its Opener.
    let tabGroupBridge: TabGroupBridging

    /// Test seam: stands in for the sign-in and live-window gates of
    /// `createAIChatTab(for:chromeTabId:)`, which the test process cannot
    /// meet. nil in production.
    var aiChatTabCreationGateOverrideForTesting: Bool?

    /// Test seam: stands in for `ApplicationState.shared.isGuest` when a
    /// restored tab's panel record arrives (`restoreAIChatPanel`), which the
    /// test process cannot change without rewriting the persisted guest
    /// choice. nil in production.
    var guestModeOverrideForTesting: Bool?

    /// Panel records as last handed to Chromium, by page tab id. See
    /// `BrowserState+AIChatPanelRecord.swift`.
    var aiChatPanelRecordsPushed: [Int: AIChatPanelRecord] = [:]
    /// Conversations that came back with a page tab whose panel tab does not
    /// exist yet, by the tab's identifier; the panel is created on them.
    var pendingAIChatConversations: [String: String] = [:]
    /// Split panes Chromium announced it is removing whose `closeTab` has not
    /// run yet. See `splitPaneWillBeRemoved(_:)`.
    var splitPaneIdsBeingRemoved: Set<Int> = []
    /// The panes, in slot order, of the split each tab just left. Closing a
    /// pane, Chromium takes it out of the split before it reports the tab
    /// removed, so `prepareForActiveTabClose` reads the split here to keep
    /// focus inside it. Kept only until the current burst of Chromium events
    /// has been handled. See `noteSplitPanesLeft(_:previousTabIds:)`.
    var splitPaneTabIdsJustLeft: [Int: [Int]] = [:]
    /// Pinned-split writes this window sent to the store that no pinned-tabs
    /// emission has shown yet, by record guid. While one is pending the live
    /// split is the source of truth; otherwise the store is. See
    /// `reconcilePinnedSplitPartners()`.
    var pinnedSplitWritesInFlight: [String: PinnedSplitWriteInFlight] = [:]
    var aiChatCollapseWatches: [ObjectIdentifier: (tabId: Int, watch: AnyCancellable)] = [:]
    var aiChatPanelURLWatches: [ObjectIdentifier: AnyCancellable] = [:]
    var aiChatPanelRecordSubscriptions = Set<AnyCancellable>()

    // Request lifetime only; not a second sidebar ownership registry.
    var travelBackRunning = false
    @Published var travelBackHandoffs: [Int: TravelBackHandoff] = [:]
    @Published var profileMoveRequests: [Int: SidecarProfileMoveRequest] = [:]
    var profileMovesInFlight: Set<Int> = []
    /// User closes waiting for Chromium to confirm the removal; see `expectUndoableClose(of:kind:)`.
    var pendingUndoableClosures: [Int: CloseTabsUndoCommand] = [:]
    @Published var isRestoringClosedTabs = false

    let travelBackTabCreated = PassthroughSubject<(marker: String, tab: Tab), Never>()
    /// Sends each tab a link opened in the background, once it has its place
    /// in `normalTabs`, so the sidebar list can scroll it into view.
    let backgroundTabOpened = PassthroughSubject<Tab, Never>()
    
    /// Read-only views of the owning window's split, never per-Space state.
    var sidebarCollapsed: Bool {
        MainActor.assumeIsolated {
            isKioskWindow || (sessionWindowController?.mainSplitViewController.isSidebarCollapsed
                ?? layoutMode.isTraditional)
        }
    }

    var sidebarWidth: CGFloat {
        MainActor.assumeIsolated {
            isKioskWindow ? 0 : (sessionWindowController?.mainSplitViewController.sidebarWidth ?? 0)
        }
    }

    var sidebarCollapsedPublisher: AnyPublisher<Bool, Never> {
        windowControllerChanges.prepend(())
            .map { [weak self] _ -> AnyPublisher<Bool, Never> in
                MainActor.assumeIsolated {
                    guard let self else { return Just(false).eraseToAnyPublisher() }
                    guard !self.isKioskWindow, let controller = self.sessionWindowController else {
                        return Just(self.sidebarCollapsed).eraseToAnyPublisher()
                    }
                    return controller.mainSplitViewController.sidebarCollapsedPublisher
                }
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Whether the window's sidebar takes its width from the page area:
    /// false while it is collapsed and for the whole of a toggle in flight.
    /// The page's sidebar-side inset follows this rather than
    /// `sidebarCollapsed`, so it changes in the same turn as the page area's
    /// frame.
    var sidebarTakesPageSpace: Bool {
        MainActor.assumeIsolated {
            !isKioskWindow && (sessionWindowController?.mainSplitViewController.sidebarTakesPageSpace
                ?? !layoutMode.isTraditional)
        }
    }

    var sidebarTakesPageSpacePublisher: AnyPublisher<Bool, Never> {
        windowControllerChanges.prepend(())
            .map { [weak self] _ -> AnyPublisher<Bool, Never> in
                MainActor.assumeIsolated {
                    guard let self else { return Just(true).eraseToAnyPublisher() }
                    guard !self.isKioskWindow, let controller = self.sessionWindowController else {
                        return Just(self.sidebarTakesPageSpace).eraseToAnyPublisher()
                    }
                    return controller.mainSplitViewController.sidebarTakesPageSpacePublisher
                }
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var sidebarWidthPublisher: AnyPublisher<CGFloat, Never> {
        windowControllerChanges.prepend(())
            .map { [weak self] _ -> AnyPublisher<CGFloat, Never> in
                MainActor.assumeIsolated {
                    guard let self, !self.isKioskWindow, let controller = self.sessionWindowController else {
                        return Just(CGFloat.zero).eraseToAnyPublisher()
                    }
                    return controller.mainSplitViewController.sidebarWidthPublisher
                }
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
    @Published var aiChatCollapsed = true
    private var pendingAIChatSidebarOpenTrigger: AIChatSidebarOpenTrigger = .restore
    #if ATHENA_CANARY_TRIAL
    private var pendingSidebarShortcut: (tabId: Int, chatId: Int, session: UUID)?
    #endif
    @Published var isInFullScreenMode = false
    /// The content container owns this window's docked Transcript presentation.
    /// Docked consoles retain normal page padding without changing the preference.
    @Published var isTranscriptDocked = false
    /// The content container owns this: true while an open Peek scales and
    /// fades the page behind it. The page card then casts no edge shadow, on
    /// either side of the sidebar seam.
    @Published var isPageDeemphasizedForPeek = false
    @Published var targetURL: String = ""

    /// True while this window has no tabs and the placeholder shell holds its
    /// page area, with or without the chrome://dino page (`showsPlaceholderPage`).
    /// Drives every UI binding that hides sub-elements during placeholder mode.
    @Published private(set) var isInPlaceholderMode: Bool = false

    /// Wrapper around the Chromium-owned placeholder WebContents while in
    /// placeholder mode. Retained for the duration of placeholder mode;
    /// released on exit. Lifetime of the underlying NSView is owned by
    /// Chromium — wrapper.nativeView is invalid after exitPlaceholderMode
    /// returns.
    private(set) var placeholderWrapper: (WebContentWrapper & NSObject)? = nil

    /// Whether placeholder mode shows the chrome://dino page. Set on every
    /// entry: only a window that just lost its last tab shows it. A window
    /// that had no tab to lose (a new window or a Space opened empty under the
    /// Omnibox "New tab behavior") leaves its page area empty beneath the
    /// omnibox, and so does an empty Space the user switches to
    /// (`hidePlaceholderPage`).
    private(set) var showsPlaceholderPage = false

    /// The extension side panel currently shown in this window, nil when
    /// closed. Driven by PhiChromiumCoordinator.extensionSidePanelChanged;
    /// the container view controller mounts/unmounts the panel NSView from a
    /// SYNCHRONOUS subscription (no async hop — see the close contract on
    /// `ExtensionSidePanelState`).
    @Published private(set) var extensionSidePanel: ExtensionSidePanelState? = nil

    /// The view of this Space instance's content surface (chromium ADR 0014),
    /// which draws the pixels of every web view mounted below the view it is
    /// added to. Set once, right after the window is created, and only while
    /// Chromium's PhiContentSurface feature is on; nil means every web view
    /// draws itself. Chromium owns it; the container view controller installs
    /// it from a SYNCHRONOUS subscription. Driven by
    /// PhiChromiumCoordinator.contentSurfaceCreated.
    @Published private(set) var contentSurfaceView: NSView? = nil

    @Published var isDraggingTab = false

    /// Side-by-side tab splits, mirrored from Chromium (source of truth).
    @Published var splits: [SplitGroup] = [] {
        didSet { syncSplitBookmarkPaneMarks() }
    }

    /// The split whose name field is open in the sidebar.
    @Published var editingSplitTitleId: String?

    /// Pinned-tab DB guids that the user just asked to reopen as a split via
    /// `openPinnedSplit`. Auto-recreation only fires for guids in this set so
    /// that session-restored splits (which Chromium emits its own
    /// `splitCreated` for) don't race against a Mac-side `createSplit` call.
    /// Consumed pairwise once both halves have bound to a live Chromium tab.
    var pendingPinnedSplitRecreateGuids: Set<String> = []

    /// DB guids whose `createSplit` is currently in flight on the next
    /// runloop tick. A second `openPinnedSplit` for either guid is dropped
    /// while a queued async block is still scheduled, so a rapid double
    /// click on the merged cell can't fire two `createSplit` requests.
    var pinnedSplitRecreateInFlight: Set<String> = []

    /// Pinned-tab DB guids waiting to be opened as live tabs so they can
    /// immediately enter `openNewTabAsSplit` as the partner. Seeded by
    /// `openNewTabAsSplitFromUnopenedPinned` (right-click "Open as Split"
    /// on an unopened pinned cell — the pinned record's synthetic `guid`
    /// can't be fed directly to `openNewTabAsSplit` because no live
    /// Chromium tab carries that id). Drained per-guid in
    /// `handleNewTabFromChromium` once the pinned tab's live counterpart
    /// arrives, at which point the standard split-formation path runs and
    /// `demotePinnedTabLeavingPlaceholder` moves the freshly-bound tab
    /// out of the pinned strip while leaving a placeholder behind.
    var pendingSplitAfterPinnedOpen: Set<String> = []

    /// bookmark.guid → splitId of the split that was opened from that
    /// split-view bookmark. Lets `openBookmark` detect that the bookmark is
    /// already open (and re-activate its primary pane) instead of creating
    /// another duplicate split. Cleared when the split is removed.
    /// Window-scoped; saved with the account so a session restore can bind
    /// the split again (`saveSplitBookmarkBindings`).
    @Published var splitBookmarkBindings: [String: String] = [:] {
        didSet {
            saveSplitBookmarkBindings(since: oldValue)
            syncSplitBookmarkPaneMarks()
        }
    }

    /// Tab id → the wrapper this window last told Chromium the tab is a
    /// Split Bookmark pane through (`syncSplitBookmarkPaneMarks`). Kept by
    /// wrapper so a pane that leaves the window, still alive, is unmarked.
    /// `addressBarNavigationOpensNewTab(for:)` reads it too, so exactly the
    /// marked panes keep their page on an address-bar submission.
    private var markedSplitBookmarkPaneWrappers: [Int: WebContentWrapper & NSObject] = [:]

    /// Bookmarks a restored split was bound to before the bookmark store's
    /// first delivery could confirm they still exist.
    var restoredSplitBookmarkGuidsAwaitingStore: Set<String> = []

    let imagePreviewState: BrowserImagePreviewState
    /// Peek popup state (bound-tab cross-site previews); see the
    /// "Peek (bound-tab cross-site popups)" section below.
    let peekState = BrowserPeekState()
    /// Reader View overlay state (full-pane reading surface over the origin
    /// tab); see the "Reader View overlay" section below.
    let readerOverlayState = BrowserReaderOverlayState()
    /// Screen-share quick switch offered on hovered tab rows.
    private(set) lazy var tabSharingState = BrowserTabSharingState(windowId: windowId)
    let themeContext: BrowserThemeContext

    /// Tracks in-flight tab dragging within this BrowserState (not a singleton).
    @MainActor private(set) lazy var tabDraggingSession: TabDraggingSession = { .init(state: self) }()

    @MainActor private(set) lazy var tabSwitchManager: TabSwitchManager = { .init(browserState: self) }()
    
    /// Whether this window can accept a cross-window drag from `source`.
    /// - Same-profile normal windows: allowed
    /// - Incognito-to-incognito and Incognito-Space-to-Incognito-Space: allowed
    /// - Any other mix (normal vs off-the-record, incognito window vs
    ///   Incognito Space — distinct OTR profiles — or different profiles):
    ///   prohibited
    func canAcceptCrossWindowDrag(from source: BrowserState) -> Bool {
        if isIncognitoSpace != source.isIncognitoSpace { return false }
        if isIncognito && source.isIncognito { return true }
        if isIncognito != source.isIncognito { return false }
        return profileId == source.profileId
    }

    let windowId: Int
    let localStore: LocalStore
    @Published private(set) var profileId: String
    /// Shared by the docked and floating sidebars of this Space session, and persisted per Space.
    @Published var isBookmarkRootExpanded: Bool {
        didSet {
            guard isBookmarkRootExpanded != oldValue else { return }
            Self.setBookmarkRootCollapsed(!isBookmarkRootExpanded, spaceId: spaceId)
        }
    }

    /// Sent with the new state once every bookmark folder was expanded or collapsed.
    let allBookmarkFoldersToggled = PassthroughSubject<Bool, Never>()

    /// Expanding also opens the Space root, which would hide the folders otherwise.
    func setAllBookmarkFoldersExpanded(_ expanded: Bool) {
        for bookmark in bookmarkManager.getAllBookmarks() where bookmark.isFolder {
            bookmark.isExpanded = expanded
        }
        if expanded { isBookmarkRootExpanded = true }
        allBookmarkFoldersToggled.send(expanded)
    }

    private static let collapsedBookmarkRootSpaceIdsKey = "SidebarCollapsedBookmarkRootSpaceIds"

    private static func collapsedBookmarkRootSpaceIds() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedBookmarkRootSpaceIdsKey) ?? [])
    }

    private static func setBookmarkRootCollapsed(_ collapsed: Bool, spaceId: String) {
        var ids = collapsedBookmarkRootSpaceIds()
        let changed = collapsed ? ids.insert(spaceId).inserted : ids.remove(spaceId) != nil
        guard changed else { return }
        UserDefaults.standard.set(ids.sorted(), forKey: collapsedBookmarkRootSpaceIdsKey)
    }

    /// Identifies which Space this window renders. Persisted pinned tabs and
    /// bookmarks under the same Space share this id; see `Space`.
    let spaceId: String
    /// True for every off-the-record window — standalone incognito windows
    /// AND the Incognito Space's window — so all data-privacy guards
    /// (no bookmarks, no pinned tabs, no persistence, no AI features) apply
    /// to both. A missed distinction fails safe: the Incognito Space behaves
    /// like an incognito window.
    let isIncognito: Bool
    /// True only for the Incognito Space's window, backed by its own
    /// dedicated OTR profile. Refines `isIncognito` where the two kinds
    /// differ: the Incognito Space's window lives inside a Space slot and
    /// shows the Spaces UI; a standalone incognito window does not.
    let isIncognitoSpace: Bool
    /// Native agent content is isolated before a task or Browser exists.
    let isAgentSpace: Bool
    /// Whether this window participates in the Spaces UI (strip, picker,
    /// swipe/menu switching). Standalone incognito windows are orthogonal to
    /// Spaces; the Incognito Space's window is one.
    var participatesInSpaces: Bool {
        !isKioskWindow && (!isIncognito || isIncognitoSpace)
    }
    /// True for the minimal, ephemeral Kiosk browser window. Kiosk windows keep
    /// the regular tab/WebContents event path but opt out of profile-backed
    /// window presentation such as Spaces and pinned tabs. Extensions remain
    /// window-scoped and are available through the compact Kiosk toolbar.
    let isKioskWindow: Bool
    let searchSuggestionChanged = PassthroughSubject<([[String: Any]], String), Never>()
    
    // MARK: - AI Chat Tab Identifier Helpers
    
    /// Prefix for AI Chat tab customGuid.
    static let aiChatIdPrefix = "ai-chat-for:"

    /// Prefix carried only by transient NTP tabs that seed bookmark-manager
    /// group creation. Recognizing it lets stale arrivals shed the marker and
    /// become ordinary tabs instead of trying to reattach to persisted data.
    static let bookmarkGroupSeedGuidPrefix = "bookmark-group-seed:"
    
    private static var currentAIChatPrefix: String {
        #if ATHENA_CANARY_TRIAL
        aiChatIdPrefix + ApplicationState.shared.trialSidebarSession.uuidString + ":"
        #else
        aiChatIdPrefix
        #endif
    }

    /// Returns the AI Chat customGuid for a tab identifier.
    static func aiChatId(for identifier: String) -> String {
        return currentAIChatPrefix + identifier
    }
    
    /// Returns whether a customGuid belongs to an AI Chat tab.
    static func isAIChatId(_ customGuid: String?) -> Bool {
        guard let customGuid else { return false }
        return customGuid.hasPrefix(aiChatIdPrefix)
    }
    
    /// Extracts the associated tab identifier from an AI Chat customGuid.
    static func associatedIdentifier(from aiChatGuid: String) -> String? {
        let prefix = currentAIChatPrefix
        guard aiChatGuid.hasPrefix(prefix) else { return nil }
        return String(aiChatGuid.dropFirst(prefix.count))
    }

    static func isBookmarkGroupSeedGuid(_ customGuid: String?) -> Bool {
        customGuid?.hasPrefix(bookmarkGroupSeedGuidPrefix) == true
    }

    /// customGuid namespace persisted on a live peek tab so session restore
    /// can re-bind it to its opener: "phi-peek:" + the opener's key. The key
    /// is the opener's bookmark/pinned record guid when it has one, else the
    /// paired one-shot marker below. Stamped in `presentPeek`, rewritten by
    /// `setBinding` when the opener's binding changes, stripped in
    /// `adoptPeekTabIntoStrip`. Chromium exempts the "phi-peek" namespaces
    /// everywhere a non-empty custom_value changes behavior (cross-domain
    /// re-homing, tab-group blocking, the extensions' phiSaved bit) — see
    /// phi::IsPhiPeekMarkerValue, which must match these prefixes.
    static let peekTabGuidPrefix = "phi-peek:"

    /// customGuid stamped on an UNBOUND opener tab while it carries a peek —
    /// a normal tab, or a pane of a split that is not pinned:
    /// "phi-peek-opener:" + a pair UUID (such tabs have no record guid to
    /// address them across restarts). The peek's marker embeds this whole
    /// string as its opener key, so restore matching is a plain equality
    /// check either way. Also given by `setBinding` to an opener whose
    /// binding is cleared under a peek. Stripped when the peek ends.
    static let peekOpenerGuidPrefix = "phi-peek-opener:"

    static func isPeekTabGuid(_ customGuid: String?) -> Bool {
        customGuid?.hasPrefix(peekTabGuidPrefix) == true
    }

    static func isPeekOpenerGuid(_ customGuid: String?) -> Bool {
        customGuid?.hasPrefix(peekOpenerGuidPrefix) == true
    }

    static func peekOpenerLocalGuid(fromPeekTabGuid customGuid: String) -> String {
        String(customGuid.dropFirst(peekTabGuidPrefix.count))
    }
    
    /// Returns the identifier used to associate AI Chat tabs with a browser tab.
    /// A Peek opener's one-shot pairing marker is not the tab's identity, so a
    /// tab carrying one keeps its tab id; the Peek restore binding reads and
    /// writes `guidInLocalDB` itself.
    func getTabIdentifier(for tab: Tab) -> String {
        if let guidInDB = tab.guidInLocalDB, !guidInDB.isEmpty,
           !Self.isPeekOpenerGuid(guidInDB) {
            return guidInDB
        }
        return String(tab.guid)
    }

    /// Resolves the identifier under which a tab's AI Chat tab is keyed.
    /// For tabs inside a split, both panes resolve to a single shared key so the
    /// split shares exactly one chat tab and switching the active pane does not
    /// switch the chat. Outside a split, falls back to the per-tab identifier.
    func chatIdentifier(for tab: Tab) -> String {
        guard let group = splitGroup(forTabId: tab.guid) else {
            return getTabIdentifier(for: tab)
        }
        let paneIds = group.tabIds.compactMap { id in
            tabs.first(where: { $0.guid == id }).map { getTabIdentifier(for: $0) }
        }
        guard paneIds.count == group.paneCount else {
            return getTabIdentifier(for: tab)
        }
        if let owner = paneIds.first(where: { aiChatTabs[$0] != nil }) { return owner }
        if let owner = paneIds.first(where: { aiChatTabsBeingCreated.contains($0) }) { return owner }
        // No pane has a chat yet: bind to the caller's tab so the chat
        // follows the pane the user invoked from, not whichever pane happens
        // to be focused at split-creation time. Keyed by tab.guid, so
        // reordering the split's panes does not move the binding.
        return getTabIdentifier(for: tab)
    }

    // MARK: - Native NTP (Incognito)

    func enqueueNativeNTP() {
        pendingNativeNtpCount += 1
    }

    private func consumePendingNativeNTP() -> Bool {
        guard isIncognito, pendingNativeNtpCount > 0 else { return false }
        pendingNativeNtpCount -= 1
        return true
    }
    
    /// Migrates AI Chat association when a tab identifier changes.
    private func migrateAIChatTab(for tab: Tab, toNewIdentifier newIdentifier: String?) {
        let oldIdentifier = getTabIdentifier(for: tab)
        let targetIdentifier = newIdentifier ?? String(tab.guid)
        
        guard oldIdentifier != targetIdentifier else { return }
        
        if let aiChatTab = aiChatTabs[oldIdentifier] {
            aiChatTabs.removeValue(forKey: oldIdentifier)
            aiChatTabs[targetIdentifier] = aiChatTab
            AppLogInfo("🔄 [AIChat] Migrated AI Chat tab from '\(oldIdentifier)' to '\(targetIdentifier)'")
        }
        // A conversation waiting for the panel tab follows the tab the same way.
        if let conversationId = pendingAIChatConversations.removeValue(forKey: oldIdentifier) {
            pendingAIChatConversations[targetIdentifier] = conversationId
        }
    }

    /// Move the shared chat tab from one identifier to another (e.g. when a split
    /// pane closes and the chat tab must follow the surviving pane).
    func migrateAIChatTab(fromIdentifier oldId: String, toIdentifier newId: String) {
        guard oldId != newId, let aiChatTab = aiChatTabs.removeValue(forKey: oldId) else { return }
        aiChatTabs[newId] = aiChatTab
        AppLogInfo("🔄 [AIChat] Migrated split chat tab from '\(oldId)' to '\(newId)'")
    }

    // MARK: - Tab binding

    /// The one place that changes which bookmark or pinned record an open tab
    /// is bound to: binds an unbound tab, rebinds a bound one, or clears the
    /// binding (`nil` or an empty string). Moves the tab's AI Chat panel to
    /// the tab's new identifier, updates `guidInLocalDB`, then writes the
    /// binding to Chromium.
    ///
    /// A Peek open on the tab follows it: the Peek's restore marker is
    /// rewritten to name the new binding. When the binding is cleared, the
    /// tab gets (or keeps) a Peek opener marker for the Peek to name, as a
    /// normal tab that opens a Peek does.
    ///
    /// A caller that binds an unbound tab takes it out of its tab group
    /// first: Chromium does not allow a bound tab in a group. A tab that
    /// holds only a Peek opener marker counts as unbound.
    ///
    /// Callers pass bindings only: never one of the other values kept in the
    /// same slot (Peek markers and the one-shot markers a new tab arrives
    /// with). Not for the record objects of the pinned area.
    ///
    /// Pass `writeToChromium: false` to hold the Chromium write back, and
    /// call again with the same binding once it may go out.
    func setBinding(_ binding: String?, for tab: Tab, writeToChromium: Bool = true) {
        let newBinding = binding?.isEmpty == false ? binding : nil
        let isUnbound = tab.guidInLocalDB?.isEmpty != false || Self.isPeekOpenerGuid(tab.guidInLocalDB)
        assert(newBinding == nil || !isUnbound || tab.groupToken == nil,
               "A tab must leave its tab group before it is bound")
        migrateAIChatTab(for: tab, toNewIdentifier: newBinding)
        let peek = peekState.peek(forOpener: tab.guid)
        var stored = newBinding
        if stored == nil, peek != nil {
            stored = Self.isPeekOpenerGuid(tab.guidInLocalDB)
                ? tab.guidInLocalDB
                : Self.peekOpenerGuidPrefix + UUID().uuidString
        }
        tab.guidInLocalDB = stored
        if writeToChromium {
            tab.webContentWrapper?.updateTabCustomValue(stored ?? "")
        }
        guard let peek else { return }
        // An AI Chat id is not an opener key (`stampPeekRestoreBinding`).
        let marker = stored.flatMap { Self.isAIChatId($0) ? nil : Self.peekTabGuidPrefix + $0 }
        peek.guidInLocalDB = marker
        if writeToChromium {
            peek.webContentWrapper?.updateTabCustomValue(marker ?? "")
        }
    }

    private var cancellables = Set<AnyCancellable>()
    
    private(set) lazy var  bookmarkManager: BookmarkManager = { .init(with: self) }()
    private(set) lazy var  extensionManager: ExtensionManager = { .init(browserState: self) }()
    private(set) lazy var  downloadsManager: DownloadsManager = { .init(browserState: self) }()
    /// This Space's download toasts, kept while another Space is presented
    /// in the shell's shared overlay.
    private(set) lazy var livingDownloadsManager = LivingDownloadsManager(downloadsManager: downloadsManager)
    
    // Rebind read-only window publishers when a controller is attached. The
    // subject carries no sidebar value and does not retain the controller.
    private let windowControllerChanges = PassthroughSubject<Void, Never>()
    weak var windowController: BrowserWindowController? {
        willSet {
            guard windowController !== newValue else { return }
            MainActor.assumeIsolated {
                omniboxNativeSearchAdapter?.beginContextTransition(reason: "context_changed")
            }
        }
        didSet { windowControllerChanges.send(()) }
    }
    
    /// The window controller when it is a Space's, which has the page tree,
    /// the sidebar and the overlays.
    var sessionWindowController: SpaceSessionWindowController? {
        windowController as? SpaceSessionWindowController
    }

    @MainActor
    init(windowId: Int,
         localStore: LocalStore,
         profileId: String = LocalStore.defaultProfileId,
         spaceId: String = SpaceManager.shared.currentDefaultSpaceId,
         isIncognito: Bool = false,
         isIncognitoSpace: Bool = false,
         isKioskWindow: Bool = false,
         isAgentSpace: Bool = false,
         aiChatPanelBridge: AIChatPanelBridging = LiveAIChatPanelBridge(),
         tabGroupBridge: TabGroupBridging = LiveTabGroupBridge()) {
        self.windowId = windowId
        self.aiChatPanelBridge = aiChatPanelBridge
        self.tabGroupBridge = tabGroupBridge
        self.localStore = localStore
        self.profileId = profileId
        self.spaceId = spaceId
        _isBookmarkRootExpanded = Published(
            initialValue: !Self.collapsedBookmarkRootSpaceIds().contains(spaceId))
        self.isIncognito = isIncognito
        self.isIncognitoSpace = isIncognitoSpace
        self.isAgentSpace = isAgentSpace || AgentSpaceManager.shared.isAgentSpace(spaceId)
        self.isKioskWindow = isKioskWindow
        self.imagePreviewState = BrowserImagePreviewState(loader: ImagePreviewLoader())
        let themeContext = BrowserThemeContext(
            configuration: BrowserThemeConfigurationResolver.resolve(isIncognito: isIncognito),
            fixedTheme: isKioskWindow ? .pure : nil
        )
        #if DEBUG || NIGHTLY_BUILD
        themeContext.debugName = "space=\(spaceId.prefix(8)) win=\(windowId)\(isIncognito ? " incognito" : "")"
        #endif
        self.themeContext = themeContext
        self.layoutMode = Self.buildLayoutMode()
        // Agent Spaces are isolated workspaces, like incognito: they show none
        // of the profile's pinned tabs and grow no bookmarks of their own, so
        // the agent's window stays a clean, self-contained surface. A native
        // spare declares its agent role before any task or profile is bound.
        let isIsolated = isIncognito || isKioskWindow
            || self.isAgentSpace
        if isIsolated {
            pinnedTabs = []
            visibleBookmarkTabs = []
        } else {
            addPinnedTabObserver()
            _ = bookmarkManager
        }
        if !isKioskWindow {
            self.tabDraggingSession.isDraggingPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isDragging in
                    self?.isDraggingTab = isDragging
                }
                .store(in: &cancellables)
            _ = extensionManager
            tabSharingState.start()

            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    let newLayoutMode = Self.buildLayoutMode()
                    if self.layoutMode != newLayoutMode {
                        self.layoutMode = newLayoutMode
                        self.clearMultiSelection()
                        self.adoptPeekOnTraditionalLayoutIfNeeded()
                    }
                    self.adoptPeeksOnFeatureDisabledIfNeeded()
                    self.mayUpdateNormalTabsOnLayoutChanged()
                    self.updateAISettings()
                }
                .store(in: &cancellables)

            syncPhiExtensionsIfAIDisabled()
            if !isIncognito {
                watchAIChatPanelRecords()
            }
        }
    }
    
    /// The one permitted profile assignment after initialization: a native
    /// agent spare has no Browser, tabs, or profile-scoped store bindings yet.
    @MainActor
    @discardableResult
    func bindPrewarmedAgentProfile(_ profileId: String) -> Bool {
        guard isAgentSpace, self.profileId.isEmpty, !profileId.isEmpty,
              windowController == nil, tabs.isEmpty, !isIncognito else { return false }
        self.profileId = profileId
        bookmarkManager.bindPrewarmedAgentProfile()
        return true
    }

    private func makePinnedTab(from record: PinRecord) -> Tab {
        let tab = Tab(pin: record)
        // App-scoped rows intentionally have no persisted profile owner, but
        // a runtime tab still opens inside this window's Chromium profile.
        tab.profileId = profileId
        installPinImageWriter(on: tab, id: record.id)
        return tab
    }
    
    private func syncPinnedTabMetadata(_ existing: Tab, from localTab: Tab) {
        existing.customIcon = localTab.customIcon
        existing.pinnedSplitIcon = localTab.pinnedSplitIcon
        existing.pinnedLineageId = localTab.pinnedLineageId
        existing.pinnedCreatedDate = localTab.pinnedCreatedDate
        let persistedURL = localTab.pinnedUrl ?? localTab.url
        if let persistedURL, let index = existing.pendingSavedURLReplacements.firstIndex(of: persistedURL) {
            existing.pendingSavedURLReplacements.removeFirst(index + 1)
            existing.pinnedUrl = persistedURL
        } else if existing.pinnedUrl != persistedURL {
            existing.pinnedUrl = persistedURL
            navigateOpenPinnedTab(existing, to: persistedURL)
        }
        
        if existing.storedTitle != localTab.storedTitle {
            if let storedTitle = localTab.storedTitle, !storedTitle.isEmpty {
                existing.applyStoredTitle(storedTitle)
            } else {
                existing.storedTitle = nil
                existing.title = localTab.title
            }
        } else if let storedTitle = localTab.storedTitle, !storedTitle.isEmpty, existing.title != storedTitle {
            existing.title = storedTitle
        } else if localTab.storedTitle == nil, existing.title != localTab.title {
            existing.title = localTab.title
        }
        
        if existing.index != localTab.index {
            existing.setIndex(localTab.index)
        }
        existing.profileId = profileId

        if existing.splitPartnerGuid != localTab.splitPartnerGuid {
            existing.splitPartnerGuid = localTab.splitPartnerGuid
        }
        if existing.splitPaneGuids != localTab.splitPaneGuids {
            existing.splitPaneGuids = localTab.splitPaneGuids
        }
        if existing.splitLayout != localTab.splitLayout {
            existing.splitLayout = localTab.splitLayout
        }

        if existing.lastSeen != localTab.lastSeen {
            existing.lastSeen = localTab.lastSeen
        }

        existing.allowsProfileScopedFaviconPersistence = localTab.allowsProfileScopedFaviconPersistence

        if existing.cachedFaviconData != localTab.cachedFaviconData {
            existing.hydrateCachedFaviconData(localTab.cachedFaviconData)
        }

        if !existing.isOpenned {
            existing.url = persistedURL
        }
    }

    /// Retargets an open pinned tab in place: the load stays in the tab even
    /// when `url` is on another site, and the tab's binding is not touched.
    private func navigateOpenPinnedTab(_ tab: Tab, to url: String?) {
        guard let url, tab.isOpenned, let wrapper = tab.webContentWrapper else { return }
        if tab.url != url {
            tab.url = url
        }
        wrapper.navigateInPlace(toURL: url)
    }

    @MainActor
    func pinnedTabEditingURL(for guid: String, fallbackURL: String?) -> String {
        if let record = pinStore.record(id: guid) {
            return record.url
        }
        guard let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == guid }) else {
            return fallbackURL ?? ""
        }
        return pinnedTab.pinnedUrl ?? pinnedTab.url ?? fallbackURL ?? ""
    }
    
    @MainActor func addPinnedTabObserver() {
        guard !isIncognito else {
            pinnedTabs = []
            return
        }
        loadInitialPinnedTabs()

        $focusingTab
            .sink { [weak self] focusingTab in
                self?.updatePinnedTabActiveState(focusingTab)
            }
            .store(in: &cancellables)

        pinStore.pinUpdates(at: pinPlace)
            .sink { [weak self] delivery in
                self?.handlePinnedTabsChanged(delivery)
            }
            .store(in: &cancellables)
    }

    @MainActor private func loadInitialPinnedTabs() {
        guard !isIncognito else {
            pinnedTabs = []
            return
        }
        let records = pinStore.pins(at: pinPlace).rows
        pinnedTabs = dedupedPinnedRuntimeTabs(records.map { makePinnedTab(from: $0) })

        for pinnedTab in pinnedTabs {
            guard let localGuid = pinnedTab.guidInLocalDB else { continue }
            if let activeTab = tabs.first(where: { $0.guidInLocalDB == localGuid }) {
                pinnedTab.isOpenned = true
                pinnedTab.setWebContentsWrapper(wrapper: activeTab.webContentWrapper)
                pinnedTab.guid = activeTab.guid
                pinnedTab.hasPairedChat = activeTab.hasPairedChat
                pinnedTab.hasStartedChatGeneration = activeTab.hasStartedChatGeneration
                pinnedTab.isPairedChatGenerating = activeTab.isPairedChatGenerating
            }
        }
        updateNormalTabs()
    }

    private func handlePinnedTabsChanged(_ delivery: PinDelivery) {
        guard !isIncognito else {
            pinnedTabs = []
            return
        }
        // A scope application replaced rows: the records and live tabs take the
        // new IDs from its answer before they are matched, so the live web
        // contents stay attached.
        if !delivery.remap.isEmpty {
            rebindPinIdentifiers(delivery.remap)
        }
        let localTabs = delivery.list.rows.map { makePinnedTab(from: $0) }
        let existingTabs = pinnedTabs
        let scopeSyncMatches = pinnedTabScopeSyncMatches(
            localTabs: localTabs,
            existingTabs: existingTabs
        )
        // `dedupedPinnedRuntimeTabs` is not decoration: the rebind above re-points
        // surviving `Tab` objects at the migrated rows in place, and any repeat that
        // escapes here reaches the sidebar's diffable data source, which treats a
        // repeated identifier as a hard error.
        pinnedTabs = dedupedPinnedRuntimeTabs(localTabs.enumerated().map { index, localTab in
            if let existing = scopeSyncMatches[index] {
                syncPinnedTabMetadata(existing, from: localTab)
                return existing
            }
            return localTab
        })
        // A record that leaves the list (an unpin) still holds the live tab's
        // wrapper, and an off-screen sidebar item can keep the record alive.
        // Unbind it, or it goes on telling Chromium to keep the unpinned tab
        // loaded each time the Keep pinned tabs loaded setting changes.
        for dropped in existingTabs where !pinnedTabs.contains(where: { $0 === dropped }) {
            dropped.setWebContentsWrapper(wrapper: nil)
        }

        // Re-sync every pinned tab against the currently open Chromium tabs.
        syncAllPinnedTabsState()
        // The records now hold the store's values: retire this window's
        // writes the store has caught up with.
        confirmPinnedSplitWritesInFlight()
        // Stamp the pinned-split partner linkage from any live `isPinned`
        // group now that the records exist, so closing a just-pinned split
        // can't strand the pair unlinked while the store write is still in
        // flight; adopt what sync landed otherwise.
        reconcilePinnedSplitPartners()
        updateNormalTabs()
    }

    private func syncAllPinnedTabsState() {
        for pinnedTab in pinnedTabs {
            guard let localGuid = pinnedTab.guidInLocalDB else { continue }
            if let activeTab = tabs.first(where: { $0.guidInLocalDB == localGuid }) {
                pinnedTab.isOpenned = true
                pinnedTab.setWebContentsWrapper(wrapper: activeTab.webContentWrapper)
                pinnedTab.guid = activeTab.guid
                pinnedTab.hasPairedChat = activeTab.hasPairedChat
                pinnedTab.hasStartedChatGeneration = activeTab.hasStartedChatGeneration
                pinnedTab.isPairedChatGenerating = activeTab.isPairedChatGenerating
            } else {
                pinnedTab.isOpenned = false
                pinnedTab.guid = -1
                pinnedTab.setWebContentsWrapper(wrapper: nil)
                pinnedTab.hasPairedChat = false
                pinnedTab.hasStartedChatGeneration = false
                pinnedTab.isPairedChatGenerating = false
            }
            
            if pinnedTab.guidInLocalDB == focusingTab?.guidInLocalDB {
                pinnedTab.isActive = true
            }
        }
    }

    private func updatePinnedTabActiveState(_ focusingTab: Tab?) {
        for pinnedTab in pinnedTabs {
            pinnedTab.isActive = (pinnedTab.guid == focusingTab?.guid)
        }
        // Keep bookmark active state aligned with the focused Chromium tab.
        updateBookmarkActiveState(focusingTab)
    }
    
    private func updateBookmarkActiveState(_ focusingTab: Tab?) {
        guard !isIncognito else { return }
        let allBookmarks = bookmarkManager.getAllBookmarks()
        for bookmark in allBookmarks {
            // Split bookmarks aren't bound to a single Chromium tab; their
            // active state follows whether the focused tab sits in the split
            // we registered for that bookmark.
            if let splitId = splitBookmarkBindings[bookmark.guid],
               let group = splits.first(where: { $0.id == splitId }) {
                let isActive = focusingTab.map { group.contains(tabId: $0.guid) } ?? false
                if bookmark.isActive != isActive { bookmark.isActive = isActive }
                continue
            }
            bookmark.isActive = (bookmark.chromiumTabGuid == focusingTab?.guid)
        }
    }

    private func updateAISettings() {
        let aiEnabled = PhiPreferences.AISettings.phiAIEnabled.loadValue()
        let sentinelOnLogin = PhiPreferences.AISettings.launchSentinelOnLogin.loadValue()

        let aiChanged = aiEnabled != lastPhiAIEnabled
        let sentinelChanged = sentinelOnLogin != lastSentinelOnLogin

        guard aiChanged || sentinelChanged else { return }

        lastPhiAIEnabled = aiEnabled
        lastSentinelOnLogin = sentinelOnLogin

        if aiChanged {
            onAIEnabledChanged(aiEnabled, sentinelOnLogin: sentinelOnLogin)
        } else if sentinelChanged {
            updateSentinelRegistration(sentinelOnLogin)
        }
    }

    private func mayUpdateNormalTabsOnLayoutChanged() {
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        if lastLegacyLayout != nil && traditionalLayout == lastLegacyLayout {
            return
        }
        lastLegacyLayout = traditionalLayout
        if traditionalLayout {
            detachBookmarkTabsForComfortableLayout()
        }
        self.updateNormalTabs()
    }

    @discardableResult
    func detachBookmarkTabsForComfortableLayout(bookmarkGuids targetBookmarkGuids: Set<String>? = nil) -> Bool {
        guard !isIncognito else { return false }
        let allBookmarkGuids = Set(
            bookmarkManager.getAllBookmarks()
                .filter { !$0.isFolder }
                .map(\.guid)
        )
        let bookmarkGuids = targetBookmarkGuids.map { $0.intersection(allBookmarkGuids) } ?? allBookmarkGuids
        guard !bookmarkGuids.isEmpty else { return false }

        var detachedBookmarkGuids = clearPendingBookmarkSplitBindings(for: bookmarkGuids)
        for tab in tabs {
            guard !tab.isPinned,
                  let localGuid = tab.guidInLocalDB,
                  bookmarkGuids.contains(localGuid) else {
                continue
            }
            setBinding(nil, for: tab)
            detachedBookmarkGuids.insert(localGuid)
        }

        let boundSplitBookmarkGuids = splitBookmarkBindings.keys.filter { bookmarkGuids.contains($0) }
        for bookmarkGuid in boundSplitBookmarkGuids {
            splitBookmarkBindings.removeValue(forKey: bookmarkGuid)
            detachedBookmarkGuids.insert(bookmarkGuid)
        }

        guard !detachedBookmarkGuids.isEmpty else { return false }
        for bookmarkGuid in detachedBookmarkGuids {
            guard let bookmark = bookmarkManager.bookmark(withGuid: bookmarkGuid) else { continue }
            clearBookmarkOpenedStateForComfortableLayout(bookmark)
        }
        return true
    }

    private func clearPendingBookmarkSplitBindings(for bookmarkGuids: Set<String>) -> Set<String> {
        var clearedBookmarkGuids = Set<String>()

        for pendingGuid in Array(pendingPrimarySplitTargetByGuid.keys) {
            guard var pending = pendingPrimarySplitTargetByGuid[pendingGuid],
                  let bookmarkGuid = pending.boundBookmarkGuid,
                  bookmarkGuids.contains(bookmarkGuid) else {
                continue
            }
            pending.boundBookmarkGuid = nil
            pendingPrimarySplitTargetByGuid[pendingGuid] = pending
            clearedBookmarkGuids.insert(bookmarkGuid)
        }

        for pendingGuid in Array(pendingSplitPartnerByCustomGuid.keys) {
            guard var pending = pendingSplitPartnerByCustomGuid[pendingGuid],
                  let bookmarkGuid = pending.boundBookmarkGuid,
                  bookmarkGuids.contains(bookmarkGuid) else {
                continue
            }
            pending.boundBookmarkGuid = nil
            pendingSplitPartnerByCustomGuid[pendingGuid] = pending
            clearedBookmarkGuids.insert(bookmarkGuid)
        }

        return clearedBookmarkGuids
    }

    private func clearBookmarkOpenedStateForComfortableLayout(_ bookmark: Bookmark) {
        if bookmark.isOpened {
            bookmark.isOpened = false
        }
        if bookmark.chromiumTabGuid != -1 {
            bookmark.chromiumTabGuid = -1
        }
        bookmark.setWebContentWrapper(nil)
        bookmark.clearCanonicalFaviconSource()
        if bookmark.isActive {
            bookmark.isActive = false
        }
    }

    /// The window's full agent-listable tab inventory: the normal strip plus
    /// the live tabs the sidebar projects elsewhere — open pinned tabs,
    /// bookmark-opened tabs, and split-bookmark tabs — in `tabs` (Chromium
    /// strip) order, each tagged with the projection that owns it. Unlike
    /// `normalTabs` the classification ignores layout mode, so the agent
    /// surface lists the same tabs whichever layout the user runs. Tabs the
    /// mirror deliberately hides (AI chat tabs never enter `tabs`; a tab not
    /// yet placed in the normal order stays unlisted) are not included.
    /// Recomputes the exclusion sets the same way `updateNormalTabs` and
    /// `hiddenPinnedOrBookmarkTabIds` do.
    func agentTabInventory() -> [(tab: Tab, kind: String)] {
        let openedPinnedGuids = isIncognito
            ? Set<String>()
            : Set(pinnedTabs.filter { $0.isOpenned }.compactMap { $0.guidInLocalDB })
        let openedBookmarkGuids = isIncognito
            ? Set<String>()
            : Set(bookmarkManager.getAllBookmarks().filter { $0.isOpened }.map { $0.guid })
        let splitBookmarkBoundTabIds: Set<Int> = {
            var ids: Set<Int> = []
            for splitId in splitBookmarkBindings.values {
                guard let group = splits.first(where: { $0.id == splitId }) else { continue }
                ids.formUnion(group.tabIds)
            }
            return ids
        }()
        let normalGuids = Set(normalTabs.map(\.guid))
        return tabs.compactMap { tab in
            if tab.isPinned { return (tab, "pinned") }
            if let localGuid = tab.guidInLocalDB, !localGuid.isEmpty {
                if openedPinnedGuids.contains(localGuid) { return (tab, "pinned") }
                if openedBookmarkGuids.contains(localGuid) { return (tab, "bookmark") }
            }
            if splitBookmarkBoundTabIds.contains(tab.guid) { return (tab, "bookmark") }
            if tab.isLentToAthena || normalGuids.contains(tab.guid) { return (tab, "normal") }
            return nil
        }
    }

    func updateNormalTabs() {
        guard applyingRemovalIDs == nil else { return }

        let openedPinnedGuids = isIncognito
            ? []
            : Set(pinnedTabs.filter { $0.isOpenned }.compactMap { $0.guidInLocalDB })
        let openedBookmarkGuids = isIncognito
            ? []
            : Set(bookmarkManager.getAllBookmarks().filter { $0.isOpened }.map { $0.guid })

        // Tabs belonging to a split that's bound to a bookmark are
        // represented visually by the split-view bookmark cell, so hide
        // them from the sidebar tab list (mirrors the single-tab bookmark
        // binding that's filtered via `guidInLocalDB` above). Split tabs
        // have their `guidInLocalDB` cleared in
        // `consumePendingPrimarySplit`, so the lookup goes through
        // `splitBookmarkBindings` and the `SplitGroup` ids.
        let splitBookmarkBoundTabIds: Set<Int> = {
            var ids: Set<Int> = []
            for splitId in splitBookmarkBindings.values {
                guard let group = splits.first(where: { $0.id == splitId }) else { continue }
                ids.formUnion(group.tabIds)
            }
            return ids
        }()

        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        let normalTabGuids = tabs.compactMap { tab -> Int? in
            if let localGuid = tab.guidInLocalDB, !localGuid.isEmpty {
                if openedPinnedGuids.contains(localGuid) {
                    return nil
                }
                if !traditionalLayout {
                    if openedBookmarkGuids.contains(localGuid) {
                        return nil
                    }
                }
            }
            if tab.isPinned {
                return nil
            }
            if !traditionalLayout,
               splitBookmarkBoundTabIds.contains(tab.guid)
                || splitPaneIdsOpeningBehindBookmark.contains(tab.guid)
                || splitPaneIdsClosingBehindBookmark.contains(tab.guid) {
                return nil
            }
            return tab.guid
        }
        let normalTabGuidSet = Set(normalTabGuids)

        normalTabOrder.removeAll { !normalTabGuidSet.contains($0) }

        for guid in normalTabGuids where !normalTabOrder.contains(guid) {
            // Restore transaction: batch tabs the transaction has not walked
            // yet are already in `tabs` (single append) but must not enter
            // the order early — each one is placed when its turn comes, so
            // anchor lookups match the per-tab path's intermediate states.
            if restoreTransactionPendingGuids?.contains(guid) == true { continue }
            // A hidden pane Chromium is already removing stays hidden: a pane
            // closing out of a bookmark-bound split leaves the split (or
            // dissolves it) before its own removal lands, and listing it
            // would flash a row that vanishes.
            if splitPaneIdsBeingRemoved.contains(guid) { continue }
            normalTabOrder.append(guid)
        }

        enforceSplitAdjacency()

        // Restore transaction: order maintenance only. The projection publish
        // and the multi-selection prune run once in the transaction epilogue.
        if restoreTransactionPendingGuids != nil { return }

        let tabsByID = Dictionary(tabs.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        let projected = normalTabOrder.compactMap { tabsByID[$0] }.filter { !$0.isLentToAthena }
        if normalTabs.count != projected.count || !zip(normalTabs, projected).allSatisfy({ $0 === $1 }) {
            normalTabs = projected
        }

        if multiSelection.isActive {
            var pruned = multiSelection
            pruned.formIntersection(normalTabGuidSet)
            if pruned != multiSelection {
                multiSelection = pruned
            }
        }
    }

    /// Re-asserts the invariant that every split's panes are adjacent in
    /// `normalTabOrder`, in slot order. The merged tab-bar rendering in
    /// `SideTabView` and `TabBackgroundLayer` requires physical adjacency
    /// (see `splitPanePosition`), but `reorderTabs` can re-sequence
    /// `normalTabOrder` from a Chromium echo that's stale relative to a
    /// just-issued `placeTabAdjacent`, leaving the panes separated. Called
    /// from `updateNormalTabs` (every publish) and `handleSplitCreated`
    /// (every new SplitGroup). Returns true when the order changed.
    @discardableResult
    func enforceSplitAdjacency() -> Bool {
        var changed = false
        for group in splits {
            var indices: [Int] = []
            for tabId in group.tabIds {
                guard let index = normalTabOrder.firstIndex(of: tabId) else { break }
                indices.append(index)
            }
            guard indices.count == group.paneCount, let first = indices.first else { continue }
            if indices.enumerated().allSatisfy({ $0.element == first + $0.offset }) { continue }
            // Keep the run where its first pane sits; the others fall in
            // behind it in slot order.
            let anchorTabId = group.tabIds[0]
            normalTabOrder.removeAll { group.tabIds.contains($0) && $0 != anchorTabId }
            guard let anchor = normalTabOrder.firstIndex(of: anchorTabId) else { continue }
            normalTabOrder.insert(contentsOf: group.tabIds.dropFirst(), at: anchor + 1)
            changed = true
        }
        return changed
    }
    
    
    /// `url` opens that page in the pinned tab instead of its current one.
    func openOrFocusPinnedTab(_ tab: Tab, url: String? = nil) {
        // FIXME: FavoriteTabViewController can hand back a different object instance for the same
        // logical tab because it uses DifferenceDatasource. Resolve against `pinnedTabs` first.
        guard let guid = tab.guidInLocalDB, let realTab = pinnedTabs.first(where: { $0.guidInLocalDB == guid }) else {
            return
        }

        // Pinned-split pairs are rendered as one merged cell in the sidebar
        // and as one wide cell in the horizontal tab strip. Both surfaces
        // funnel clicks here, and the keyboard "go to pinned tab N" shortcut
        // also does. Route to `openPinnedSplit` so the partner pane comes
        // along instead of opening only the bound URL.
        //
        // `openPinnedSplit` is `@MainActor`; the existing call sites
        // (sidebar / tab strip / keyboard shortcuts) all dispatch from the
        // main thread, so `assumeIsolated` is safe here and avoids forcing
        // every caller of `openOrFocusPinnedTab` to become `@MainActor`.
        if let dbGuids = pinnedSplitDBGuids(forPinnedTab: realTab) {
            dbGuids.forEach { pinStore.submit(.markSeen(id: $0, at: Date())) }
            MainActor.assumeIsolated {
                openPinnedSplit(dbGuids: dbGuids, focusGuid: guid)
            }
            return
        }

        pinStore.submit(.markSeen(id: guid, at: Date()))
        if realTab.isOpenned, let wrapper = realTab.webContentWrapper {
            if let url {
                wrapper.navigateInPlace(toURL: url)
            }
            wrapper.setAsActiveTab()
        } else {
            createTab(url ?? realTab.url ?? "", customGuid: realTab.guidInLocalDB, focusAfterCreate: true,
                      fromPinOrBookmark: true)
        }
    }

    /// Closes the open tab of a pinned entry. For a pinned split this closes
    /// every open pane, including when the clicked pane itself was already
    /// closed.
    func closeOpenPinnedTab(_ tab: Tab) {
        guard let guid = tab.guidInLocalDB else { return }
        let dbGuids = pinnedTabs.first { $0.guidInLocalDB == guid }
            .flatMap { pinnedSplitDBGuids(forPinnedTab: $0) } ?? [guid]
        let liveTabs = dbGuids.compactMap { db in tabs.first { $0.guidInLocalDB == db } }
        if liveTabs.count > 1 {
            closeTabs(liveTabs)
        } else {
            liveTabs.first?.close()
        }
    }

    func navigatePinnedTabToOriginalURL(_ tab: Tab) {
        guard let context = pinnedTabOriginNavigationContext(for: tab) else {
            return
        }

        navigateOpenPinnedTab(context.tab, to: context.originalURL)
    }

    /// Preserves a pinned tab's current page as a normal background tab,
    /// then returns the pinned tab to its stored URL. The page's load stays
    /// in this Space even when a URL rule matches it.
    func separatePinnedTabFromCurrentURL(_ tab: Tab) {
        guard let context = pinnedTabOriginNavigationContext(for: tab) else {
            return
        }

        openBackgroundTabBypassingSpaceRouting(context.currentURL)
        navigateOpenPinnedTab(context.tab, to: context.originalURL)
    }

    private func pinnedTabOriginNavigationContext(
        for tab: Tab
    ) -> PinnedTabOriginNavigationContext? {
        guard let guid = tab.guidInLocalDB,
              let realTab = pinnedTabs.first(where: { $0.guidInLocalDB == guid }),
              realTab.isOpenned,
              let wrapper = realTab.webContentWrapper,
              let currentURL = wrapper.urlString ?? realTab.url,
              !currentURL.isEmpty,
              let originalURL = realTab.pinnedUrl,
              !originalURL.isEmpty,
              !URLProcessor.areEquivalentForOriginNavigation(currentURL, originalURL) else {
            return nil
        }

        return .init(
            tab: realTab,
            currentURL: currentURL,
            originalURL: originalURL
        )
    }
    
    func toggleSidebar(_ collapse: Bool? = nil) {
        MainActor.assumeIsolated {
            guard !isKioskWindow, !layoutMode.isTraditional else { return }
            sessionWindowController?.mainSplitViewController.setSidebarCollapsed(
                collapse ?? !sidebarCollapsed, animated: true)
        }
    }

    /// Toggle AI Chat for the currently focused tab
    /// The collapse state is now managed per-tab, not globally
    func toggleAIChat(
        _ collapse: Bool? = nil,
        trigger: AIChatSidebarOpenTrigger = .button
    ) {
        guard collapse == true
                || PhiPreferences.AISettings.phiAIEnabled.loadValue() else {
            return
        }
        // Defense in depth: any caller (extension, debug, etc.) hitting this
        // path during placeholder mode would operate on a stale focusingTab.
        // Primary entry points are gated upstream; this is the safety net.
        guard !isInPlaceholderMode else { return }
        // Overview owns the web content surface; allow forced collapse, but
        // block stale actions from reopening chat while overview is visible.
        if groupOverviewState != nil, collapse != true { return }

        // Dispatch to the focusing tab's AI Chat state, mirroring to its split
        // partner so both panes of a split share one expand/collapse state.
        if let tab = focusingTab {
            let nextCollapsed = collapse ?? !tab.aiChatCollapsed
            if !nextCollapsed {
                prepareAIChatSidebarOpen(trigger: trigger)
            }
            setAIChatCollapsed(for: tab, collapsed: nextCollapsed)
        }

        // Also update the global state for backward compatibility
        if let collapse {
            aiChatCollapsed = collapse
        } else {
            aiChatCollapsed.toggle()
        }
    }

    /// Records an explicit open source until the visible chat controller
    /// consumes it. State-driven openings use the default `.restore` source.
    /// Every explicit AI Chat expand entry funnels through here before
    /// flipping tab state, which makes it the choke point where an open
    /// extension side panel gets closed (the panel ↔ chat mutex).
    func prepareAIChatSidebarOpen(trigger: AIChatSidebarOpenTrigger) {
        pendingAIChatSidebarOpenTrigger = trigger
        #if ATHENA_CANARY_TRIAL
        // Only a reused panel needs an explicit handoff. New panels already
        // take focus when their web content becomes ready.
        pendingSidebarShortcut = nil
        if trigger == .shortcut, let tab = focusingTab, tab.aiChatCollapsed,
           let chat = aiChatTabs[chatIdentifier(for: tab)] {
            pendingSidebarShortcut = (tab.guid, chat.guid, ApplicationState.shared.trialSidebarSession)
        }
        #endif
        closeExtensionSidePanelForAIChatExpandIfNeeded()
    }

    #if ATHENA_CANARY_TRIAL
    // Split partners mirror the open, not the request to take the keyboard.
    func sidebarShortcut(for tab: Tab?, athenaActive: Bool) -> (tabId: Int, chatId: Int, session: UUID)? {
        guard athenaActive, let request = pendingSidebarShortcut,
              let tab, tab === focusingTab, tab.guid == request.tabId,
              request.session == ApplicationState.shared.trialSidebarSession,
              aiChatTabs[chatIdentifier(for: tab)]?.guid == request.chatId else { return nil }
        return request
    }
    #endif

    func consumeAIChatSidebarOpenTrigger() -> AIChatSidebarOpenTrigger {
        #if ATHENA_CANARY_TRIAL
        pendingSidebarShortcut = nil
        #endif
        defer { pendingAIChatSidebarOpenTrigger = .restore }
        return pendingAIChatSidebarOpenTrigger
    }

    /// Sets the AI Chat collapsed state for a tab, mirroring it to the tab's
    /// split partner so both panes of a split share one expand/collapse state.
    func setAIChatCollapsed(for tab: Tab, collapsed: Bool) {
        if !collapsed {
            // Mirrored expands (split-item KVO, split sync) bypass
            // prepareAIChatSidebarOpen; keep the panel ↔ chat mutex here too.
            closeExtensionSidePanelForAIChatExpandIfNeeded()
        }
        tab.toggleAIChat(collapsed)
        guard let group = splitGroup(forTabId: tab.guid) else { return }
        for partnerId in group.otherTabIds(of: tab.guid) {
            if let partner = tabs.first(where: { $0.guid == partnerId }),
               partner.aiChatCollapsed != collapsed {
                partner.toggleAIChat(collapsed)
            }
        }
    }

    /// "Open in Phi Chat" succeeded from the AI Chat panel that is the tab
    /// `chatTabId` (Chromium names the calling tab as of the request, over
    /// the bridge): collapse that panel, and only that one. Resolved by the
    /// chat tab rather than `focusingTab`, so the right panel closes even
    /// after the user moved to another tab or window meanwhile — the Phi Chat
    /// window itself takes focus as it opens. Nothing to do when no panel is
    /// that tab (the new tab page, a Phi Chat window, a panel closed since).
    /// The global `aiChatCollapsed` is left alone.
    @MainActor
    func handleCollapseAIChat(chatTabId: Int) {
        guard let identifier = aiChatTabs.first(where: { $0.value.guid == chatTabId })?.key,
              let tab = tab(forChatIdentifier: identifier) else {
            AppLogDebug("[AIChat] collapse request named no AI Chat panel: \(chatTabId)")
            return
        }
        setAIChatCollapsed(for: tab, collapsed: true)
    }

    // =========================================================================
    // Placeholder mode (last-tab close → chrome://dino shell)
    //
    // Driven by PhiChromiumCoordinator.windowDidEnter/ExitPlaceholderMode,
    // which are themselves triggered by Browser::Show/HidePlaceholder on the
    // Chromium side. The detach contract must complete synchronously before
    // native state can expose the placeholder wrapper.
    // =========================================================================

    @MainActor
    func enterPlaceholderMode(wrapper: WebContentWrapper & NSObject) {
        guard placeholderWrapper == nil else { return }  // Idempotent
        placeholderWrapper = wrapper
        // The tab that just left is still in `focusingTab`, and in `tabs` until
        // its queued close event applies. A window that never had a tab holds
        // nothing in either. Read before the clear below.
        showsPlaceholderPage = focusingTab != nil || !tabs.isEmpty
        // Clear stale focused tab. The just-closed tab is already gone from
        // `tabs`, but `focusingTab` still references it because nothing on the
        // close path nils it. Selectors that read `focusingTab` (e.g.
        // canBookmarkCurrentTab, address-bar context menu) would otherwise
        // operate on a destroyed Tab object during placeholder mode.
        focusingTab = nil
        isInPlaceholderMode = true
        AppLogInfo("🦖 [BrowserState] entered placeholder mode windowId=\(windowId)")
    }

    @MainActor
    func exitPlaceholderMode() {
        guard let wrapper = placeholderWrapper else { return }
        // CONTRACT (UAF prevention): detach NSView SYNCHRONOUSLY before
        // returning. Chromium calls placeholder_web_contents_.reset()
        // immediately after this bridge call returns; the underlying NSView
        // is destroyed at that point. If it's still in the AppKit hierarchy,
        // AppKit holds a dangling pointer.
        wrapper.nativeView?.removeFromSuperview()
        placeholderWrapper = nil
        isInPlaceholderMode = false
        // The new real tab's activeTabChanged event arrives shortly and sets
        // focusingTab. Until then, nil is correct.
        AppLogInfo("🦖 [BrowserState] exited placeholder mode windowId=\(windowId)")
    }

    /// Empties the page area of a window in placeholder mode, for a Space
    /// parked there by a last-tab close that the user switches back to. The
    /// mount is what puts a page on screen (chromium ADR 0015), so the web view
    /// leaves the hierarchy rather than being hidden in place.
    @MainActor
    func hidePlaceholderPage() {
        showsPlaceholderPage = false
        placeholderWrapper?.nativeView?.removeFromSuperview()
    }

    deinit {
        // Diagnostic only. By the time we get here both the Mac-side
        // windowWillClose handler AND Chromium's Browser::~Browser →
        // HidePlaceholder bridge call should have run exitPlaceholderMode,
        // leaving placeholderWrapper == nil. We deliberately do NOT touch
        // nativeView here: deinit is non-isolated and may run off the main
        // thread, and removeFromSuperview() is a main-thread AppKit call.
        // If this warn fires, the fix belongs in the teardown paths, not here.
        if placeholderWrapper != nil {
            AppLogWarn("🦖 [BrowserState] deinit reached with placeholderWrapper still set — teardown paths skipped windowId=\(windowId)")
        }
    }

    // =========================================================================
    // Extension side panel (window-level right slot)
    //
    // Driven by PhiChromiumCoordinator.extensionSidePanelChanged, which
    // relays PhiSidePanelUI's bridge pushes. Same synchronous-detach contract
    // as placeholder mode: on a close (nil) or a content replacement,
    // Chromium may destroy the outgoing panel view right after the bridge
    // call returns, so the outgoing NSView must leave the AppKit hierarchy
    // before this method returns.
    // =========================================================================

    @MainActor
    func updateExtensionSidePanel(_ newPanel: ExtensionSidePanelState?) {
        let previous = extensionSidePanel
        let outgoingWrapper = previous?.wrapper !== newPanel?.wrapper
            ? previous?.wrapper : nil
        if let outgoingWrapper, newPanel != nil {
            // Content replacement: detach the outgoing view before the
            // publish so the container's attach never sees two panel views
            // stacked in the slot.
            outgoingWrapper.nativeView?.removeFromSuperview()
        }
        extensionSidePanel = newPanel
        if let outgoingWrapper, newPanel == nil {
            // Close: published first so the container's synchronous sink
            // can snapshot the still-attached view for its slide-out
            // animation and detach it itself. This backstop keeps the
            // synchronous-detach contract (Chromium may destroy the NSView
            // right after this method returns) when no sink is installed.
            outgoingWrapper.nativeView?.removeFromSuperview()
        }
        if newPanel != nil, previous == nil {
            // Mutex with the AI Chat panel (CONTEXT.md: the two never show
            // at the same time): a panel open collapses AI Chat on every
            // tab of this window, so later tab switches can't bring a chat
            // back up beside the panel. Same sweep as `closeAllAIContent`,
            // minus the content teardown. The reverse direction lives in
            // `closeExtensionSidePanelForAIChatExpandIfNeeded`.
            for tab in tabs where !tab.aiChatCollapsed {
                tab.toggleAIChat(true)
            }
            aiChatCollapsed = true
            AppLogInfo("[ExtSidePanel] [BrowserState] panel opened windowId=\(windowId)")
        } else if newPanel == nil, previous != nil {
            AppLogInfo("[ExtSidePanel] [BrowserState] panel closed windowId=\(windowId)")
        }
    }

    @MainActor
    func adoptContentSurface(_ hostingView: NSView) {
        contentSurfaceView = hostingView
    }

    /// Asks Chromium to close the extension side panel of this window (the
    /// Mac-side close entry point; the panel header's close button lands
    /// here). Routes through SidePanelUI::Close so the extension observes
    /// the same event sequence as an icon toggle-close. The panel state
    /// flips when Chromium pushes the close back, not here.
    @MainActor
    func requestExtensionSidePanelClose() {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.closeExtensionSidePanel(_:)))
        else { return }
        bridge.closeExtensionSidePanel(Int64(windowId))
    }

    /// Test seam for the AI Chat ↔ extension side panel mutex: unit tests
    /// set this to observe the close request that normally goes to the
    /// Chromium bridge (absent in the test process) and to simulate
    /// Chromium's close push. nil in production.
    var extensionSidePanelCloseRequestOverrideForTesting: (() -> Void)?

    /// The other half of the panel ↔ AI Chat mutex: an AI Chat expand
    /// request closes an open extension side panel first. With the
    /// in-process bridge the close push lands back synchronously through
    /// `updateExtensionSidePanel(nil)` before the expand proceeds, and the
    /// extension observes its normal onClosed sequence. Called from every
    /// expand entry (`prepareAIChatSidebarOpen` covers the explicit toggle
    /// paths; `setAIChatCollapsed` covers state mirrors such as the split
    /// item's divider-drag KVO).
    private func closeExtensionSidePanelForAIChatExpandIfNeeded() {
        guard extensionSidePanel != nil else { return }
        if let requestClose = extensionSidePanelCloseRequestOverrideForTesting {
            requestClose()
            return
        }
        MainActor.assumeIsolated { requestExtensionSidePanelClose() }
    }

    func toggleFullScreenMode(_ fullScreen: Bool) {
        if fullScreen != isInFullScreenMode {
            isInFullScreenMode.toggle()
        }
    }
    
    @MainActor
    func focuseTab(_ tab: Tab) {
        guard !tab.isLentToAthena else { return }
        // AI Chat Tab cannot become focusingTab
        if let customGuid = tab.guidInLocalDB, Self.isAIChatId(customGuid) {
            return
        }

        if normalTabs.contains(where: { $0.guid == tab.guid }) {
            clearGroupOverview()
        }
        
        if focusingTab?.guid == tab.guid {
            return
        }
        tabs.forEach {
            if $0.guid == tab.guid {
                $0.setActive(true)
            } else {
                $0.setActive(false)
            }
        }
        tabSwitchManager.handleExternalFocusChange()
        focusingTab = tab
        notifyTravelBackSceneChanged(tabIds: [tab.guid])
        tabSwitchManager.recordActiveTab(tab)
        // Agent Space: the tab the agent just switched to is its operating tab
        // (kept as the active tab). Mask it like AI chat masks a tab it drives.
        // No-op for non-agent Spaces.
        AgentSpaceManager.shared.refreshOperatingMask(forSpaceId: spaceId, activeTabId: tab.guid)
    }

    // MARK: - Multi-selection

    @MainActor
    @discardableResult
    func toggleMultiSelection(for tab: Tab) -> Bool {
        guard TabMultiSelection.isEnabled else {
            clearMultiSelection()
            return false
        }

        // Pinned tabs stay outside sidebar multi-selection.
        if tab.isPinned {
            clearMultiSelection()
            openOrFocusPinnedTab(tab)
            return true
        }
        if let bookmarkGuid = bookmarkGuidBacking(tab) {
            multiSelection.toggleBookmark(bookmarkGuid)
            return true
        }
        // A group overview is a separate surface where multi-selection is
        // disabled: a Cmd+click activates the tab (which dismisses the
        // overview) rather than toggling the selection.
        if activeGroupOverviewToken != nil {
            clearMultiSelection()
            focuseTab(tab)
            return true
        }
        insertActiveBookmarkIntoMultiSelectionIfNeeded()
        // The active tab is always implicitly included; toggling it is a no-op.
        if tab.guid == focusingTab?.guid { return true }
        multiSelection.toggle(tab.guid)
        return true
    }

    @MainActor
    @discardableResult
    func toggleBookmarkMultiSelection(bookmarkGuid: String) -> Bool {
        guard TabMultiSelection.isEnabled else {
            clearMultiSelection()
            return false
        }
        guard bookmarkManager.bookmark(withGuid: bookmarkGuid) != nil else {
            return false
        }
        multiSelection.toggleBookmark(bookmarkGuid)
        return true
    }

    @MainActor
    @discardableResult
    func replaceMultiSelection(tabIds: Set<Int>, bookmarkGuids: Set<String>) -> Bool {
        guard TabMultiSelection.isEnabled else {
            clearMultiSelection()
            return false
        }
        guard activeGroupOverviewToken == nil else {
            clearMultiSelection()
            return false
        }

        var validTabIds = Set(
            normalTabs
                .filter { !$0.isPinned && bookmarkGuidBacking($0) == nil }
                .map(\.guid)
        )
        if let active = focusingTab, bookmarkGuidBacking(active) == nil {
            validTabIds.remove(active.guid)
        }

        let validBookmarkGuids = Set(bookmarkManager.getAllBookmarks().map(\.guid))
        multiSelection = TabMultiSelection(
            guids: tabIds.intersection(validTabIds),
            bookmarkGuids: bookmarkGuids.intersection(validBookmarkGuids)
        )
        return true
    }

    /// Cmd-click on a merged split row: toggles every pane of the split in
    /// the multi-selection as one unit.
    @MainActor
    @discardableResult
    func toggleMultiSelectionForSplit(panes: [Tab]) -> Bool {
        guard TabMultiSelection.isEnabled else {
            clearMultiSelection()
            return false
        }
        guard panes.count >= 2,
              activeGroupOverviewToken == nil,
              panes.allSatisfy({ !$0.isPinned && bookmarkGuidBacking($0) == nil }) else {
            clearMultiSelection()
            return false
        }
        insertActiveBookmarkIntoMultiSelectionIfNeeded()

        let paneIds = panes.map(\.guid)
        let selectableIds: [Int]
        if let activeGuid = focusingTab?.guid {
            selectableIds = paneIds.filter { $0 != activeGuid }
        } else {
            selectableIds = paneIds
        }
        guard !selectableIds.isEmpty else { return true }

        if selectableIds.contains(where: { multiSelection.contains($0) }) {
            selectableIds.forEach { multiSelection.remove($0) }
        } else {
            selectableIds.forEach { multiSelection.insert($0) }
        }
        return true
    }

    func clearMultiSelection() {
        guard multiSelection.isActive else { return }
        multiSelection = .empty
    }

    func pruneMultiSelectionBookmarks() {
        guard multiSelection.hasBookmarkSelection else { return }
        var pruned = multiSelection
        pruned.formBookmarkIntersection(Set(bookmarkManager.getAllBookmarks().map(\.guid)))
        if pruned != multiSelection {
            multiSelection = pruned
        }
    }

    @MainActor
    var multiSelectionContext: MultiSelectionContext {
        let bookmarkGuids = multiSelectionBookmarkGuidsIncludingImplicitActive
        let selectedBookmarks = bookmarkGuids.compactMap { bookmarkManager.bookmark(withGuid: $0) }
        let containsFolder = selectedBookmarks.contains { $0.isFolder }
        return MultiSelectionContext(
            tabIds: multiSelection.guids,
            bookmarkGuids: bookmarkGuids,
            containsBookmarkFolder: containsFolder,
            canOpenAsSplit: !containsFolder && multiSelectionCanOpenAsSplit,
            showsCloseItems: !containsFolder && !orderedMultiSelectedTabs.isEmpty,
            bookmarkDeletion: bookmarkDeletionContext(for: selectedBookmarks)
        )
    }

    private func insertActiveBookmarkIntoMultiSelectionIfNeeded() {
        guard let activeTab = focusingTab,
              let bookmarkGuid = bookmarkGuidBacking(activeTab) else {
            return
        }
        multiSelection.insertBookmark(bookmarkGuid)
    }

    private var multiSelectionBookmarkGuidsIncludingImplicitActive: Set<String> {
        var bookmarkGuids = multiSelection.bookmarkGuids
        guard multiSelection.isActive,
              let activeTab = focusingTab,
              let activeBookmarkGuid = bookmarkGuidBacking(activeTab) else {
            return bookmarkGuids
        }
        bookmarkGuids.insert(activeBookmarkGuid)
        return bookmarkGuids
    }

    @MainActor
    private var multiSelectionCanOpenAsSplit: Bool {
        let selectedUnitCount = multiSelectionTabUnits.count + orderedMultiSelectedBookmarkRoots.count
        return selectedUnitCount >= 2 && selectedUnitCount <= SplitGroup.maxPaneCount
            && multiSelectionSplitCandidates.count == selectedUnitCount
    }

    /// Selected tabs in authoritative tab order (active tab implicitly included).
    var orderedMultiSelectedTabs: [Tab] {
        var target = multiSelection.guids
        if multiSelection.isActive,
           let active = focusingTab,
           bookmarkGuidBacking(active) == nil {
            target.insert(active.guid)
        }
        return normalTabs.filter { target.contains($0.guid) }
    }

    /// Selected normal tabs in tab order, expanded so any selected split pane
    /// carries its partner through actions that should treat splits as tabs.
    var orderedMultiSelectedTabsIncludingSplitPartners: [Tab] {
        let selectedIds = Set(orderedMultiSelectedTabs.map(\.guid))
        let expandedIds = multiSelectionTabIdsIncludingSplitPartners(selectedIds: selectedIds)
        return normalTabs.filter { expandedIds.contains($0.guid) }
    }

    /// Tab ids represented by a multi-selection drag that starts from `tab`.
    /// Split panes expand to include their partner so drag/reorder never tears
    /// an active split apart. Returns `nil` when the drag should behave as a
    /// regular single-tab drag.
    @MainActor
    func multiSelectionDragTabIds(startingFrom tab: Tab) -> [Int]? {
        guard TabMultiSelection.isEnabled, multiSelection.isActive else { return nil }
        let orderedIds = orderedMultiSelectedTabsIncludingSplitPartners.map(\.guid)
        let bookmarkDragGuids = orderedMultiSelectedBookmarkRoots.map(\.guid)
        guard orderedIds.contains(tab.guid),
              orderedIds.count > 1 || !bookmarkDragGuids.isEmpty else {
            return nil
        }
        return orderedIds
    }

    @MainActor
    func multiSelectionDragTabIdsForBookmarkDrag() -> [Int]? {
        guard TabMultiSelection.isEnabled,
              multiSelection.isActive else {
            return nil
        }
        let orderedIds = orderedMultiSelectedTabsIncludingSplitPartners.map(\.guid)
        return orderedIds.isEmpty ? nil : orderedIds
    }

    @MainActor
    func multiSelectionDragBookmarkGuids(startingFrom bookmark: Bookmark? = nil) -> [String]? {
        guard TabMultiSelection.isEnabled, multiSelection.isActive else { return nil }
        let selectedBookmarkGuids = multiSelectionBookmarkGuidsIncludingImplicitActive
        if let bookmark,
           !selectedBookmarkGuids.contains(bookmark.guid) {
            return nil
        }
        let guids = orderedMultiSelectedBookmarkMoveGuids
        return guids.isEmpty ? nil : guids
    }

    private func multiSelectionTabIdsIncludingSplitPartners(selectedIds: Set<Int>) -> Set<Int> {
        guard !selectedIds.isEmpty else { return selectedIds }

        var expandedIds = selectedIds
        for tabId in selectedIds {
            guard let group = splitGroup(forTabId: tabId), !group.isPinned else {
                continue
            }
            expandedIds.formUnion(group.tabIds)
        }
        return expandedIds
    }

    func isBookmarkBackedTab(_ tab: Tab) -> Bool {
        bookmarkGuidBacking(tab) != nil
    }

    /// The bookmark `tab` is opened from: its own bookmark, or the split-view
    /// bookmark bound to its split.
    func bookmarkGuidBacking(_ tab: Tab) -> String? {
        guard !tab.isPinned else { return nil }
        if let guid = tab.guidInLocalDB, !guid.isEmpty,
           bookmarkManager.bookmark(withGuid: guid) != nil {
            return guid
        }
        guard let group = splitGroup(forTabId: tab.guid) else { return nil }
        return splitBookmarkBindings.first { entry in
            entry.value == group.id && bookmarkManager.bookmark(withGuid: entry.key) != nil
        }?.key
    }

    // MARK: - Multi-selection batch actions

    @MainActor
    func closeMultiSelectedTabs() {
        let tabs = orderedMultiSelectedTabsIncludingSplitPartners
        clearMultiSelection()
        closeTabs(tabs)
    }

    var hasTabsOutsideMultiSelection: Bool {
        let selectedTabIds = Set(orderedMultiSelectedTabs.map(\.guid))
        return !otherTabCloseCandidates(keeping: selectedTabIds).isEmpty
    }

    @MainActor
    func closeTabsOutsideMultiSelection() {
        let selectedTabIds = Set(orderedMultiSelectedTabs.map(\.guid))
        guard !selectedTabIds.isEmpty else { return }
        closeTabs(keeping: selectedTabIds)
    }

    var selectedTabCountForURLCopy: Int {
        urlsForCopyingSelectedURLs.count
    }

    var hasCopyableSelectedTabURLs: Bool {
        !urlsForCopyingSelectedURLs.isEmpty
    }

    @discardableResult
    func copySelectedTabURLs() -> [String]? {
        let shouldClearMultiSelection = multiSelection.isActive
        let urls = urlsForCopyingSelectedURLs
        if shouldClearMultiSelection {
            clearMultiSelection()
        }
        return copyURLsToPasteboard(urls) ? urls : nil
    }

    @MainActor
    func copyLinksOfMultiSelectedTabs() {
        let urls = copyableURLStringsForCurrentMultiSelection()
        clearMultiSelection()
        copyURLsToPasteboard(urls)
    }

    /// Copies links for an explicit bookmark selection without consulting or
    /// clearing the sidebar's multi-selection. Selected descendants of a
    /// selected folder are suppressed by the shared bookmark-root semantics.
    @discardableResult
    @MainActor
    func copyBookmarkLinks(bookmarkGuids: [String]) -> Bool {
        let bookmarks = bookmarkRoots(for: Set(bookmarkGuids))
        return copyURLsToPasteboard(copyableURLStrings(from: bookmarks))
    }

    private var urlsForCopyingSelectedURLs: [String] {
        if multiSelection.isActive {
            return copyableURLStringsForCurrentMultiSelection()
        }
        return pageCommandTarget.map { copyableURLStrings(from: [$0]) } ?? []
    }

    /// The string an address bar's Copy URL affordance puts on the clipboard
    /// for a bar describing `tab`: the page in front of that bar — a
    /// presented peek, resolved the way `pageCommandTarget(focusingTab:)`
    /// resolves it for the Copy URL command — rather than the opener hidden
    /// behind the panel. Keeps the button and the shortcut on one answer.
    func addressBarCopyURLString(for tab: Tab?) -> String? {
        Self.copyURLString(forAddressBarShowing: pageCommandTarget(focusingTab: tab))
    }

    /// `addressBarCopyURLString(for:)` without the peek resolution, for a bar
    /// that has no `BrowserState` to resolve one against.
    static func copyURLString(forAddressBarShowing tab: Tab?) -> String? {
        guard var urlString = tab?.url, !urlString.isEmpty else { return nil }
        // A reader page stands in for its article, as everywhere else a URL
        // is handed to the user.
        urlString = ReaderExtensionBridge.sourceURLString(fromReaderPageURL: urlString) ?? urlString
        return URLProcessor.phiBrandEnsuredUrlString(urlString)
    }

    private func copyableURLStrings(from tabs: [Tab]) -> [String] {
        tabs.compactMap { tab in
            guard let url = tab.url, !url.isEmpty else { return nil }
            return URLProcessor.phiBrandEnsuredUrlString(url)
        }
    }

    private func copyableURLStrings(from bookmarks: [Bookmark]) -> [String] {
        bookmarks.flatMap { bookmark -> [String] in
            guard !bookmark.isFolder else { return [] }
            var urls: [String] = []
            if let url = bookmark.url, !url.isEmpty {
                urls.append(URLProcessor.phiBrandEnsuredUrlString(url))
            }
            if let secondaryURL = bookmark.secondaryUrl, !secondaryURL.isEmpty {
                urls.append(URLProcessor.phiBrandEnsuredUrlString(secondaryURL))
                urls.append(contentsOf: bookmark.splitExtraPanes.map {
                    URLProcessor.phiBrandEnsuredUrlString($0.url)
                })
            }
            return urls
        }
    }

    private func copyableURLStringsForCurrentMultiSelection() -> [String] {
        copyableURLStrings(from: orderedMultiSelectedTabsIncludingSplitPartners)
            + copyableURLStrings(from: bookmarkRootsForCurrentMultiSelection())
    }

    private func bookmarkRootsForCurrentMultiSelection() -> [Bookmark] {
        let selectedGuids = multiSelectionBookmarkGuidsIncludingImplicitActive
        guard !selectedGuids.isEmpty else { return [] }
        let selectedBookmarks = bookmarkManager.getAllBookmarks().filter { selectedGuids.contains($0.guid) }
        return selectedBookmarks.filter { bookmark in
            var parent = bookmark.parent
            while let current = parent {
                if selectedGuids.contains(current.guid) {
                    return false
                }
                parent = current.parent
            }
            return true
        }
    }

    @MainActor
    func canMoveMultiSelection(toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            return false
        }
        return canMoveMultiSelection(to: targetSpace)
    }

    @MainActor
    private func canMoveMultiSelection(to targetSpace: Space) -> Bool {
        canMoveMultiSelection(to: targetSpace,
                              sourceHasSpaceSlot: SpaceManager.shared.slot(forWindowId: windowId) != nil)
    }

    @MainActor
    func canMoveMultiSelection(to targetSpace: Space,
                               sourceHasSpaceSlot: Bool) -> Bool {
        guard multiSelection.isActive,
              let plan = multiSelectionSpaceTransferPlan() else {
            return false
        }
        return canMoveSpaceTransfer(plan,
                                    to: targetSpace,
                                    sourceHasSpaceSlot: sourceHasSpaceSlot)
    }

    @MainActor
    func canMoveBookmark(_ bookmark: Bookmark, to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: [bookmark.guid]) else {
            return false
        }
        return canMoveSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false)
    }

    @MainActor
    func canMoveBookmarks(bookmarkGuids: [String], to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: Set(bookmarkGuids)) else {
            return false
        }
        return canMoveSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false)
    }

    private func canMoveSpaceTransfer(_ plan: MultiSelectionSpaceTransferPlan,
                                      to targetSpace: Space,
                                      sourceHasSpaceSlot: Bool) -> Bool {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              !isIncognito,
              targetSpace.spaceId != spaceId,
              !SpaceManager.isIncognitoSpaceId(targetSpace.spaceId) else {
            return false
        }
        guard !plan.tabs.isEmpty || !plan.bookmarkRoots.isEmpty else {
            return false
        }
        if !plan.tabs.isEmpty && !sourceHasSpaceSlot {
            return false
        }
        if targetSpace.profileId != profileId {
            return plan.tabs.allSatisfy { $0.url?.isEmpty == false }
        }
        return true
    }

    @discardableResult
    @MainActor
    func moveMultiSelection(toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }),
              canMoveMultiSelection(to: targetSpace),
              let plan = multiSelectionSpaceTransferPlan() else {
            return false
        }
        let tabsUndo = tabSpaceMoveUndo(plan.tabs, to: targetSpace.spaceId)
        let bookmarksUndo = plan.tabs.isEmpty || tabsUndo != nil
            ? bookmarkSpaceMoveUndo(roots: plan.bookmarkRoots, to: targetSpace.spaceId,
                                    switchesWindow: plan.tabs.isEmpty)
            : nil

        if !plan.tabs.isEmpty {
            return SpaceManager.shared.moveTabs(plan.tabs,
                                                from: self,
                                                toSpaceId: targetSpace.spaceId) { [weak self] didMove in
                guard didMove, let self else { return }
                self.recordSpaceMove([tabsUndo, bookmarksUndo], spaceId: targetSpace.spaceId)
                self.commitBookmarkSpaceMove(plan, to: targetSpace)
                self.clearMultiSelection()
            }
        }

        recordSpaceMove([bookmarksUndo], spaceId: targetSpace.spaceId)
        commitBookmarkSpaceMove(plan, to: targetSpace)
        clearMultiSelection()
        SpaceManager.shared.activateInFocusedWindow(spaceId: targetSpace.spaceId)
        return true
    }

    @discardableResult
    @MainActor
    func moveBookmark(_ bookmark: Bookmark, toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            return false
        }
        let undo = bookmarkSpaceMoveUndo(roots: [bookmark], to: targetSpaceId, switchesWindow: true)
        guard moveBookmark(bookmark, to: targetSpace) else { return false }

        recordSpaceMove([undo], spaceId: targetSpaceId)
        SpaceManager.shared.activateInFocusedWindow(spaceId: targetSpace.spaceId)
        return true
    }

    @discardableResult
    @MainActor
    func moveBookmark(_ bookmark: Bookmark, to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: [bookmark.guid]),
              canMoveSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false) else {
            return false
        }

        commitBookmarkSpaceMove(plan, to: targetSpace)
        return true
    }

    /// Moves an explicit bookmark selection without depending on sidebar
    /// selection state or activating the destination Space.
    @discardableResult
    @MainActor
    func moveBookmarks(bookmarkGuids: [String], toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }),
              let plan = spaceTransferPlan(tabs: [], bookmarkGuids: Set(bookmarkGuids)) else {
            return false
        }
        let undo = bookmarkSpaceMoveUndo(roots: plan.bookmarkRoots, to: targetSpaceId, switchesWindow: false)
        guard moveBookmarks(bookmarkGuids: bookmarkGuids, to: targetSpace) else { return false }
        recordSpaceMove([undo], spaceId: spaceId)
        return true
    }

    /// Moves an explicit bookmark selection while preserving live bookmark
    /// cleanup and the existing cross-Space persistence semantics.
    @discardableResult
    @MainActor
    func moveBookmarks(bookmarkGuids: [String], to targetSpace: Space,
                       targetParentId: String? = nil, destinationIndex: Int? = nil) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: Set(bookmarkGuids)),
              canMoveSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false) else {
            return false
        }

        commitBookmarkSpaceMove(plan, to: targetSpace, targetParentId: targetParentId, destinationIndex: destinationIndex)
        return true
    }

    @MainActor
    func canCloneMultiSelection(toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            return false
        }
        return canCloneMultiSelection(to: targetSpace,
                                      sourceHasSpaceSlot: SpaceManager.shared.slot(forWindowId: windowId) != nil)
    }

    @MainActor
    func canCloneMultiSelection(to targetSpace: Space,
                                sourceHasSpaceSlot: Bool) -> Bool {
        guard multiSelection.isActive,
              let plan = multiSelectionSpaceTransferPlan() else {
            return false
        }
        return canCloneSpaceTransfer(plan,
                                     to: targetSpace,
                                     sourceHasSpaceSlot: sourceHasSpaceSlot)
    }

    @MainActor
    func canCloneBookmark(_ bookmark: Bookmark, to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: [bookmark.guid]) else {
            return false
        }
        return canCloneSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false)
    }

    @MainActor
    func canCloneBookmarks(bookmarkGuids: [String], to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: Set(bookmarkGuids)) else {
            return false
        }
        return canCloneSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false)
    }

    private func canCloneSpaceTransfer(_ plan: MultiSelectionSpaceTransferPlan,
                                       to targetSpace: Space,
                                       sourceHasSpaceSlot: Bool) -> Bool {
        guard PhiPreferences.GeneralSettings.spacesFeatureEnabled.loadValue(),
              !isIncognito,
              targetSpace.spaceId != spaceId,
              !SpaceManager.isIncognitoSpaceId(targetSpace.spaceId),
              !plan.tabs.isEmpty || !plan.bookmarkRoots.isEmpty else {
            return false
        }
        if !plan.tabs.isEmpty && !sourceHasSpaceSlot {
            return false
        }
        return plan.tabs.allSatisfy { $0.url?.isEmpty == false }
    }

    @discardableResult
    @MainActor
    func cloneMultiSelection(toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }),
              canCloneMultiSelection(to: targetSpace,
                                     sourceHasSpaceSlot: SpaceManager.shared.slot(forWindowId: windowId) != nil),
              let plan = multiSelectionSpaceTransferPlan() else {
            return false
        }

        if !plan.tabs.isEmpty {
            return SpaceManager.shared.cloneTabs(plan.tabs,
                                                 from: self,
                                                 toSpaceId: targetSpace.spaceId) { [weak self] didClone in
                guard didClone, let self else { return }
                self.commitBookmarkSpaceClone(plan, to: targetSpace)
                self.clearMultiSelection()
            }
        }

        commitBookmarkSpaceClone(plan, to: targetSpace)
        clearMultiSelection()
        SpaceManager.shared.activateInFocusedWindow(spaceId: targetSpace.spaceId)
        return true
    }

    @discardableResult
    @MainActor
    func cloneBookmark(_ bookmark: Bookmark, toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }),
              cloneBookmark(bookmark, to: targetSpace) else {
            return false
        }

        SpaceManager.shared.activateInFocusedWindow(spaceId: targetSpace.spaceId)
        return true
    }

    @discardableResult
    @MainActor
    func cloneBookmark(_ bookmark: Bookmark, to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: [bookmark.guid]),
              canCloneSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false) else {
            return false
        }

        commitBookmarkSpaceClone(plan, to: targetSpace)
        return true
    }

    /// Clones an explicit bookmark selection without depending on sidebar
    /// selection state or activating the destination Space.
    @discardableResult
    @MainActor
    func cloneBookmarks(bookmarkGuids: [String], toSpaceId targetSpaceId: String) -> Bool {
        guard let targetSpace = SpaceManager.shared.spaces.first(where: { $0.spaceId == targetSpaceId }) else {
            return false
        }
        return cloneBookmarks(bookmarkGuids: bookmarkGuids, to: targetSpace)
    }

    /// Clones an explicit bookmark selection while preserving source bookmark
    /// bindings and the existing cross-Space persistence semantics.
    @discardableResult
    @MainActor
    func cloneBookmarks(bookmarkGuids: [String], to targetSpace: Space) -> Bool {
        guard let plan = spaceTransferPlan(tabs: [], bookmarkGuids: Set(bookmarkGuids)),
              canCloneSpaceTransfer(plan, to: targetSpace, sourceHasSpaceSlot: false) else {
            return false
        }

        commitBookmarkSpaceClone(plan, to: targetSpace)
        return true
    }

    struct MultiSelectionSpaceTransferPlan {
        let tabs: [Tab]
        let bookmarkGuids: [String]
        let bookmarkRoots: [Bookmark]
        let detachedBookmarkGuids: Set<String>
    }

    @MainActor
    private func commitBookmarkSpaceMove(_ plan: MultiSelectionSpaceTransferPlan,
                                         to targetSpace: Space, targetParentId: String? = nil,
                                         destinationIndex: Int? = nil) {
        if !plan.detachedBookmarkGuids.isEmpty {
            detachBookmarkTabsForComfortableLayout(bookmarkGuids: plan.detachedBookmarkGuids)
        }
        if !plan.bookmarkGuids.isEmpty {
            let target = BookmarkOwner(profileId: targetSpace.profileId, spaceId: targetSpace.spaceId)
            localStore.bookmarkStore.submit(.moveToSpace(
                ids: plan.bookmarkGuids, from: bookmarkOwner,
                to: BookmarkDestination(owner: target,
                                        parent: BookmarkParent.resolve(targetParentId, storeRootId: nil)),
                index: destinationIndex))
        }
    }

    @MainActor
    private func commitBookmarkSpaceClone(_ plan: MultiSelectionSpaceTransferPlan,
                                          to targetSpace: Space) {
        guard !plan.bookmarkGuids.isEmpty else { return }
        let ticket = localStore.bookmarkStore.submit(.clone(
            ids: plan.bookmarkGuids, from: bookmarkOwner,
            to: BookmarkOwner(profileId: targetSpace.profileId, spaceId: targetSpace.spaceId)))
        // Decision D (docs/phi-data-core.md, "The Bookmarks family"): one copy
        // takes at most 1,000 rows; a larger one is refused with an alert.
        Task { @MainActor [weak self] in
            guard case .refused(.tooManyRows(let limit)) = await ticket.answer().outcome else { return }
            self?.reportBookmarkCopyTooLarge(limit: limit)
        }
    }

    @MainActor
    private func reportBookmarkCopyTooLarge(limit: Int) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(
            "bookmarkSpaceCopy.tooManyAlert.title",
            value: "Couldn’t Copy Bookmarks",
            comment: "Copy bookmarks to another Space - Alert title when the selection holds too many bookmarks and folders to copy at once")
        alert.informativeText = String(format: NSLocalizedString(
            "bookmarkSpaceCopy.tooManyAlert.message",
            value: "A copy can hold at most %d bookmarks and folders. Select fewer and try again.",
            comment: "Copy bookmarks to another Space - Alert message when the selection is too large; %d is the largest number of bookmarks and folders that one copy takes"),
            limit)
        if let window = windowController?.window, window.isVisible {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    @MainActor
    func multiSelectionSpaceTransferPlan() -> MultiSelectionSpaceTransferPlan? {
        spaceTransferPlan(tabs: orderedMultiSelectedTabsIncludingSplitPartners,
                          bookmarkGuids: multiSelectionBookmarkGuidsIncludingImplicitActive)
    }

    private func spaceTransferPlan(tabs selectedTabs: [Tab],
                                   bookmarkGuids initialBookmarkGuids: Set<String>) -> MultiSelectionSpaceTransferPlan? {
        var bookmarkGuids = initialBookmarkGuids
        var movableTabs: [Tab] = []

        for tab in selectedTabs {
            if let bookmarkGuid = bookmarkGuidBacking(tab) {
                bookmarkGuids.insert(bookmarkGuid)
                continue
            }
            guard !tab.isPinned else {
                return nil
            }
            if let splitGroup = splitGroup(forTabId: tab.guid),
               splitGroup.isPinned {
                return nil
            }
            movableTabs.append(tab)
        }

        let orderedBookmarkGuids = bookmarkManager.getAllBookmarks()
            .filter { bookmarkGuids.contains($0.guid) }
            .map(\.guid)
        let bookmarkRoots = bookmarkRoots(for: bookmarkGuids)
        return MultiSelectionSpaceTransferPlan(tabs: movableTabs,
                                               bookmarkGuids: orderedBookmarkGuids,
                                               bookmarkRoots: bookmarkRoots,
                                               detachedBookmarkGuids: bookmarkLeafGuids(in: bookmarkRoots))
    }

    private func bookmarkLeafGuids(in bookmarks: [Bookmark]) -> Set<String> {
        var guids = Set<String>()
        func collect(_ bookmark: Bookmark) {
            if bookmark.isFolder {
                bookmark.children.forEach(collect)
            } else {
                guids.insert(bookmark.guid)
            }
        }
        bookmarks.forEach(collect)
        return guids
    }

    @discardableResult
    private func copyURLsToPasteboard(_ urls: [String]) -> Bool {
        guard !urls.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(urls.joined(separator: "\n"), forType: .string)
        return true
    }

    /// The selected live tabs that would form a split (two to four, in tab
    /// order), or nil when the selection holds anything else.
    @MainActor
    var multiSelectionSplitTabs: [Tab]? {
        let tabs = orderedMultiSelectedTabs
        guard tabs.count >= 2, tabs.count <= SplitGroup.maxPaneCount else { return nil }
        guard tabs.allSatisfy({ tab in
            !tab.isPinned &&
            !isBookmarkBackedTab(tab) &&
            splitGroup(forTabId: tab.guid) == nil
        }) else {
            return nil
        }
        return tabs
    }

    @MainActor
    func openMultiSelectedTabsAsSplit() {
        let candidates = multiSelectionSplitCandidates
        guard candidates.count >= 2, candidates.count <= SplitGroup.maxPaneCount else { return }
        let didOpen: Bool
        let liveTabs = candidates.compactMap(\.existingTab)
        if liveTabs.count == candidates.count,
           Set(liveTabs.map(\.guid)).count == liveTabs.count {
            // Every unit is a live tab: one split of them all, in selection
            // order.
            for tab in liveTabs {
                makeTabNormalOpened(tabId: tab.guid)
            }
            didOpen = createSplit(tabIds: liveTabs.map(\.guid), layout: .vertical) != nil
        } else if candidates.count != 2 {
            // A unit that still has to open a tab (a bookmark, a closed
            // pinned record) only pairs; the pending-split flows pair exactly
            // two tabs.
            return
        } else if let tab = candidates[0].existingTab,
                  let url = candidates[1].pendingURLString,
                  !url.isEmpty {
            makeTabNormalOpened(tabId: tab.guid)
            openNewTabAsSplit(partnerTabId: tab.guid,
                              newTabSlot: .right,
                              partnerNavigateURL: URLProcessor.processUserInput(url))
            didOpen = true
        } else if let url = candidates[0].pendingURLString,
                  let tab = candidates[1].existingTab,
                  !url.isEmpty {
            makeTabNormalOpened(tabId: tab.guid)
            openNewTabAsSplit(partnerTabId: tab.guid,
                              newTabSlot: .left,
                              partnerNavigateURL: URLProcessor.processUserInput(url))
            didOpen = true
        } else if let primaryURL = candidates[0].pendingURLString,
                  let secondaryURL = candidates[1].pendingURLString,
                  !primaryURL.isEmpty,
                  !secondaryURL.isEmpty {
            openURLsAsSplit([primaryURL, secondaryURL].map(URLProcessor.processUserInput))
            didOpen = true
        } else {
            return
        }
        if didOpen {
            clearMultiSelection()
        }
    }

    @MainActor
    func duplicateMultiSelectedTabs() {
        let tabs = orderedMultiSelectedTabsIncludingSplitPartners
        let bookmarks = orderedMultiSelectedBookmarkRoots
        clearMultiSelection()
        duplicateTabs(tabs)
        duplicateBookmarkRoots(bookmarks)
    }

    @MainActor
    func duplicateTabs(_ tabs: [Tab]) {
        guard !tabs.isEmpty,
              let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        guard bridge.responds(to: #selector(PhiChromiumBridgeProtocol.duplicateTabs(withWindowId:tabIds:))) else {
            AppLogWarn("[TabBatch] Duplicate requires a framework with batch tab commands")
            return
        }

        bridge.duplicateTabs(withWindowId: Int64(windowId),
                             tabIds: tabs.map { NSNumber(value: $0.guid) })
    }

    /// Opens fresh tabs for an explicit bookmark selection without reading
    /// the sidebar's multi-selection. Bookmark records remain unchanged.
    @discardableResult
    @MainActor
    func duplicateBookmarks(bookmarkGuids: [String]) -> Bool {
        duplicateBookmarkRoots(bookmarkRoots(for: Set(bookmarkGuids)))
    }

    @discardableResult
    @MainActor
    private func duplicateBookmarkRoots(_ bookmarks: [Bookmark]) -> Bool {
        var didRequestDuplicate = false
        for bookmark in bookmarks where !bookmark.isFolder {
            guard let url = bookmark.url, !url.isEmpty else { continue }
            if bookmark.secondaryUrl?.isEmpty == false {
                openURLsAsSplit(bookmark.splitPaneURLs.map(URLProcessor.processUserInput),
                                layout: bookmark.layout ?? .vertical)
            } else {
                createTab(URLProcessor.processUserInput(url),
                          customGuid: nil,
                          focusAfterCreate: true)
            }
            didRequestDuplicate = true
        }
        return didRequestDuplicate
    }

    private enum MultiSelectionTabUnit {
        case tab(Tab)
        /// A whole split, its panes in on-screen order (two to four).
        case split(panes: [Tab])
    }

    private enum MultiSelectionSplitCandidate {
        case tab(Tab)
        case bookmark(Bookmark, attachedTab: Tab?)

        var existingTab: Tab? {
            switch self {
            case .tab(let tab):
                return tab
            case .bookmark(_, let attachedTab):
                return attachedTab
            }
        }

        var pendingURLString: String? {
            switch self {
            case .tab:
                return nil
            case .bookmark(let bookmark, let attachedTab):
                guard attachedTab == nil else { return nil }
                return bookmark.url
            }
        }
    }

    private var multiSelectionTabUnits: [MultiSelectionTabUnit] {
        tabUnitsPreservingSplits(from: orderedMultiSelectedTabs)
    }

    @MainActor
    var orderedMultiSelectedBookmarks: [Bookmark] {
        let selectedGuids = multiSelectionBookmarkGuidsIncludingImplicitActive
        guard !selectedGuids.isEmpty else { return [] }
        return bookmarkManager.getAllBookmarks().filter { selectedGuids.contains($0.guid) }
    }

    private func bookmarkRoots(for selectedGuids: Set<String>) -> [Bookmark] {
        guard !selectedGuids.isEmpty else { return [] }
        let selectedBookmarks = bookmarkManager.getAllBookmarks().filter {
            selectedGuids.contains($0.guid)
        }
        return selectedBookmarks.filter { bookmark in
            var parent = bookmark.parent
            while let current = parent {
                if selectedGuids.contains(current.guid) {
                    return false
                }
                parent = current.parent
            }
            return true
        }
    }

    @MainActor
    var orderedMultiSelectedBookmarkRoots: [Bookmark] {
        bookmarkRoots(for: multiSelectionBookmarkGuidsIncludingImplicitActive)
    }

    @MainActor
    var orderedMultiSelectedBookmarkMoveGuids: [String] {
        orderedMultiSelectedBookmarks.map(\.guid)
    }

    @MainActor
    var multiSelectionBookmarkDeletionContext: MultiSelectionBookmarkDeletionContext? {
        bookmarkDeletionContext(for: orderedMultiSelectedBookmarks)
    }

    private func bookmarkDeletionContext(for bookmarks: [Bookmark]) -> MultiSelectionBookmarkDeletionContext? {
        let folderCount = bookmarks.filter(\.isFolder).count
        let bookmarkCount = bookmarks.count - folderCount
        guard folderCount + bookmarkCount > 0 else { return nil }
        return MultiSelectionBookmarkDeletionContext(folderCount: folderCount,
                                                     bookmarkCount: bookmarkCount)
    }

    @MainActor
    private var multiSelectionSplitCandidates: [MultiSelectionSplitCandidate] {
        let tabCandidates = orderedMultiSelectedTabs.compactMap { tab -> MultiSelectionSplitCandidate? in
            guard !tab.isPinned,
                  !isBookmarkBackedTab(tab),
                  splitGroup(forTabId: tab.guid) == nil else {
                return nil
            }
            return .tab(tab)
        }
        let bookmarkCandidates = orderedMultiSelectedBookmarkRoots.compactMap { bookmark -> MultiSelectionSplitCandidate? in
            guard !bookmark.isFolder,
                  bookmark.url?.isEmpty == false,
                  bookmark.secondaryUrl?.isEmpty != false else {
                return nil
            }
            let attachedTab = tabs.first { tab in
                tab.guidInLocalDB == bookmark.guid &&
                !tab.isPinned &&
                splitGroup(forTabId: tab.guid) == nil
            }
            return .bookmark(bookmark, attachedTab: attachedTab)
        }
        return tabCandidates + bookmarkCandidates
    }

    private func tabUnitsPreservingSplits(from selectedTabs: [Tab]) -> [MultiSelectionTabUnit] {
        let selectedIds = Set(selectedTabs.map(\.guid))
        let expandedIds = multiSelectionTabIdsIncludingSplitPartners(selectedIds: selectedIds)
        var units: [MultiSelectionTabUnit] = []
        var consumedSplitIds = Set<String>()

        for tab in normalTabs where expandedIds.contains(tab.guid) {
            guard let group = splitGroup(forTabId: tab.guid), !group.isPinned else {
                units.append(.tab(tab))
                continue
            }
            guard !consumedSplitIds.contains(group.id) else { continue }
            guard let membership = splitMembership(forCellTab: tab),
                  membership.liveGroup?.id == group.id,
                  !membership.isPinned else {
                units.append(.tab(tab))
                continue
            }

            consumedSplitIds.insert(group.id)
            units.append(.split(panes: membership.panes))
        }

        return units
    }

    private struct BookmarkCreationDraft {
        let title: String?
        let url: String
        let secondaryUrl: String?
        let secondaryTitle: String?
        var splitExtraPanes: [SplitBookmarkExtraPane] = []
        let favicon: Data?
        let layout: SplitLayout?
        let icons: BookmarkIcons
    }

    @MainActor
    func canBookmarkMultiSelection(into folder: Bookmark?) -> Bool {
        guard multiSelection.isActive else { return false }
        let bookmarkGuids = orderedMultiSelectedBookmarkMoveGuids
        guard !multiSelectionTabUnits.isEmpty || !bookmarkGuids.isEmpty else {
            return false
        }
        return canMoveSelectedBookmarks(bookmarkGuids: bookmarkGuids, to: folder)
    }

    @discardableResult
    @MainActor
    func bookmarkMultiSelectedTabs(into folder: Bookmark?) -> Bool {
        guard canBookmarkMultiSelection(into: folder) else { return false }
        let units = multiSelectionTabUnits
        let bookmarkGuids = orderedMultiSelectedBookmarkMoveGuids
        let targetFolder: Bookmark?
        if let folder {
            targetFolder = bookmarkManager.bookmark(withGuid: folder.guid)
        } else {
            targetFolder = nil
        }
        var didChange = false
        clearMultiSelection()
        undoGesture(TabMoveActionName.addBookmarks) {
            for unit in units {
                switch unit {
                case .tab(let tab):
                    guard let tabURL = tab.url, !tabURL.isEmpty else { continue }
                    bookmarkManager.addBookmark(title: tab.title,
                                                url: URLProcessor.processUserInput(tabURL),
                                                to: targetFolder,
                                                faviconData: tab.liveFaviconData ?? tab.cachedFaviconData,
                                                icon: tab.customIcon)
                    didChange = true
                case .split(let panes):
                    if let first = panes.first,
                       addSplitBookmarkFromTab(first, toFolder: targetFolder, bindLiveSplit: false) {
                        didChange = true
                    }
                }
            }
            if !bookmarkGuids.isEmpty,
               moveSelectedBookmarks(bookmarkGuids: bookmarkGuids, to: targetFolder) {
                didChange = true
            }
        }
        return didChange
    }

    @MainActor
    func canMoveSelectedBookmarks(bookmarkGuids: [String], to folder: Bookmark?) -> Bool {
        let bookmarks = uniqueBookmarks(for: bookmarkGuids)
        guard !bookmarks.isEmpty else { return true }
        guard let folder else { return true }
        guard let target = bookmarkManager.bookmark(withGuid: folder.guid),
              target.isFolder else {
            return false
        }
        let selectedGuids = Set(bookmarks.map(\.guid))
        guard !selectedGuids.contains(target.guid) else {
            return false
        }
        for bookmark in bookmarks where bookmark.isFolder {
            if isBookmark(target, descendantOf: bookmark) {
                return false
            }
        }
        return true
    }

    @discardableResult
    @MainActor
    func moveSelectedBookmarks(bookmarkGuids: [String],
                               to folder: Bookmark?,
                               index: Int? = nil,
                               recordingUndo: Bool = true) -> Bool {
        guard canMoveSelectedBookmarks(bookmarkGuids: bookmarkGuids, to: folder) else {
            return false
        }
        let bookmarks = uniqueBookmarks(for: bookmarkGuids)
        let guids = bookmarks.map(\.guid)
        guard !guids.isEmpty else { return false }
        if recordingUndo { bookmarkManager.recordMove(of: bookmarks) }
        localStore.bookmarkStore.submit(.moveSelection(ids: guids, owner: bookmarkOwner,
                                                       to: bookmarkManager.parent(forGuid: folder?.guid),
                                                       index: index))
        return true
    }

    func recordMoveOfSelectedBookmarks(bookmarkGuids: [String]) {
        bookmarkManager.recordMove(of: uniqueBookmarks(for: bookmarkGuids))
    }

    private func uniqueBookmarks(for guids: [String]) -> [Bookmark] {
        var seen = Set<String>()
        return guids.compactMap { guid -> Bookmark? in
            guard seen.insert(guid).inserted else { return nil }
            return bookmarkManager.bookmark(withGuid: guid)
        }
    }

    @discardableResult
    @MainActor
    func deleteMultiSelectedBookmarks() -> Bool {
        let bookmarks = orderedMultiSelectedBookmarkRoots
        guard !bookmarks.isEmpty else { return false }

        clearMultiSelection()
        var deletedGuids: [String] = []
        bookmarkManager.recordRemoval(of: bookmarks.compactMap { bookmarkManager.bookmark(withGuid: $0.guid) })
        for bookmark in bookmarks {
            guard let liveBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
                continue
            }
            closeOpenTabsForRemovedBookmark(liveBookmark)
            deletedGuids.append(liveBookmark.guid)
        }
        guard !deletedGuids.isEmpty else { return false }
        localStore.bookmarkStore.submit(.delete(ids: deletedGuids, owner: bookmarkOwner))
        return true
    }

    /// Bookmarks a pre-captured tab snapshot into a newly created folder.
    /// The caller must snapshot the selection before any async UI (e.g. the
    /// new-folder dialog) clears it; reading the live selection here would
    /// only see the implicit active tab.
    @MainActor
    func bookmarkTabs(_ tabs: [Tab], intoNewFolderNamed name: String) {
        bookmarkSelectionSnapshot(tabs: tabs, bookmarkGuids: [], intoNewFolderNamed: name)
    }

    /// Bookmarks a pre-captured mixed selection into a newly created root folder.
    @MainActor
    func bookmarkSelectionSnapshot(tabs: [Tab],
                                   bookmarkGuids: [String],
                                   intoNewFolderNamed name: String) {
        let units = tabUnitsPreservingSplits(from: tabs)
        let drafts = bookmarkCreationDrafts(from: units)
        let bookmarkMoveGuids = uniqueBookmarks(for: bookmarkGuids).map(\.guid)
        clearMultiSelection()
        guard !drafts.isEmpty || !bookmarkMoveGuids.isEmpty else { return }
        let store = localStore.bookmarkStore
        let owner = bookmarkOwner
        let ticket = store.submit(.createFolderWithBookmarks(
            title: name,
            at: BookmarkDestination(owner: owner, parent: .root),
            index: nil,
            bookmarks: drafts.map {
                BookmarkContent(url: $0.url, title: $0.title, secondaryUrl: $0.secondaryUrl,
                                secondaryTitle: $0.secondaryTitle, extraPanes: $0.splitExtraPanes,
                                layout: $0.layout?.rawValue, favicon: $0.favicon, icons: $0.icons)
            }
        ))
        // The selected bookmarks move into the new folder once its creation was taken.
        guard !bookmarkMoveGuids.isEmpty, let folderGuid = ticket.ids.first else { return }
        Task { @MainActor in
            guard await ticket.answer().isTaken else { return }
            store.submit(.moveSelection(ids: bookmarkMoveGuids, owner: owner, to: .folder(folderGuid), index: nil))
        }
    }

    private func isBookmark(_ bookmark: Bookmark, descendantOf ancestor: Bookmark) -> Bool {
        var parent = bookmark.parent
        while let current = parent {
            if current.guid == ancestor.guid {
                return true
            }
            parent = current.parent
        }
        return false
    }

    private func bookmarkCreationDrafts(from units: [MultiSelectionTabUnit]) -> [BookmarkCreationDraft] {
        units.compactMap { unit in
            switch unit {
            case .tab(let tab):
                guard let tabURL = tab.url, !tabURL.isEmpty else { return nil }
                return BookmarkCreationDraft(title: tab.title,
                                             url: URLProcessor.processUserInput(tabURL),
                                             secondaryUrl: nil,
                                             secondaryTitle: nil,
                                             favicon: tab.liveFaviconData ?? tab.cachedFaviconData,
                                             layout: nil,
                                             icons: BookmarkIcons(panes: [tab.customIcon]))
            case .split(let panes):
                guard let first = panes.first else { return nil }
                return splitBookmarkCreationDraft(from: first)
            }
        }
    }

    private func splitBookmarkCreationDraft(from tab: Tab) -> BookmarkCreationDraft? {
        guard let group = splitGroup(forTabId: tab.guid), !group.isPinned else {
            return nil
        }
        let panes = group.tabIds.compactMap { tabId in tabs.first(where: { $0.guid == tabId }) }
        guard panes.count == group.paneCount,
              let fields = SplitBookmarkFields(panes: panes.map { (url: $0.url, title: $0.title) }) else {
            return nil
        }
        return BookmarkCreationDraft(title: fields.title,
                                     url: fields.url,
                                     secondaryUrl: fields.secondaryUrl,
                                     secondaryTitle: fields.secondaryTitle,
                                     splitExtraPanes: fields.extraPanes,
                                     favicon: panes[0].liveFaviconData ?? panes[0].cachedFaviconData,
                                     layout: group.layout,
                                     icons: BookmarkIcons(panes: panes.map(\.customIcon), split: group.icon))
    }

    @MainActor
    func groupMultiSelectedTabs() {
        undoGesture(TabGroupActionName.groupTabs) { makeGroupFromMultiSelection() }
    }

    @MainActor
    private func makeGroupFromMultiSelection() {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              let preparation = prepareMultiSelectionForGrouping() else {
            return
        }
        let tabs = preparation.tabs
        guard !tabs.isEmpty else { return }
        let tabIds = tabs.map { NSNumber(value: Int64($0.guid)) }
        let regroup = tabReorderSnapshot(tabs.map(\.guid))
        let token = bridge.createGroupFromTabs(withWindowId: Int64(windowId),
                                               tabIds: tabIds,
                                               title: nil,
                                               color: nil)
        guard !token.isEmpty else { return }
        for tab in tabs {
            applyOptimisticGroupMembership(tabId: tab.guid, newToken: token)
        }
        recordTabReorder(since: regroup, actionName: TabGroupActionName.groupTabs)

        var groupIndex = tabs.count
        var normalTabsIndex = groupInsertionIndex(after: tabs)
        for bookmark in preparation.pendingBookmarks {
            if moveBookmarkIntoGroup(bookmark,
                                     toGroup: token,
                                     groupIndex: groupIndex,
                                     normalTabsIndex: normalTabsIndex,
                                     focusAfterCreate: false) {
                let representedTabCount = bookmark.representedTabCount
                groupIndex += representedTabCount
                normalTabsIndex += representedTabCount
            }
        }
        clearMultiSelection()
    }

    @MainActor
    func canCreateGroupFromBookmarks(bookmarkGuids: [String]) -> Bool {
        bookmarkRootsForGrouping(bookmarkGuids: bookmarkGuids) != nil
    }

    /// Creates a tab group from an explicit bookmark selection without using
    /// the sidebar's multi-selection. A transient unfocused NTP seeds the
    /// Chromium group; selected bookmarks are resolved and joined only after
    /// that group token has been created successfully.
    @discardableResult
    @MainActor
    func createGroupFromBookmarks(bookmarkGuids: [String]) -> Bool {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              let bookmarks = bookmarkRootsForGrouping(bookmarkGuids: bookmarkGuids) else {
            return false
        }

        let customGuid = "\(Self.bookmarkGroupSeedGuidPrefix)\(UUID().uuidString)"
        pendingBookmarkGroupCreations[customGuid] = PendingBookmarkGroupCreation(
            bookmarkGuids: bookmarks.map(\.guid)
        )
        let windowId = self.windowId.int64Value
        performWithBrowser {
            bridge.createNewTab(withUrl: "chrome://newtab/",
                                windowId: windowId,
                                customGuid: customGuid,
                                focusAfterCreate: false)
        }
        scheduleBookmarkGroupSeedTimeout(customGuid: customGuid)
        return true
    }

    private func consumeBookmarkGroupSeedRequest(
        for tab: Tab
    ) -> PendingBookmarkGroupCreation? {
        guard let customGuid = tab.guidInLocalDB,
              Self.isBookmarkGroupSeedGuid(customGuid) else {
            return nil
        }
        tab.guidInLocalDB = nil
        tab.webContentWrapper?.updateTabCustomValue("")
        return pendingBookmarkGroupCreations.removeValue(forKey: customGuid)
    }

    @MainActor
    private func finishBookmarkGroupCreation(
        _ pending: PendingBookmarkGroupCreation,
        seedTabId: Int
    ) {
        guard let seedTab = tabs.first(where: { $0.guid == seedTabId }) else { return }
        var shouldCloseSeed = true
        defer {
            if shouldCloseSeed {
                seedTab.webContentWrapper?.close()
            }
        }
        guard let bookmarks = bookmarkRootsForGrouping(bookmarkGuids: pending.bookmarkGuids),
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return
        }

        let token = bridge.createGroupFromTabs(
            withWindowId: Int64(windowId),
            tabIds: [NSNumber(value: Int64(seedTab.guid))],
            title: nil,
            color: nil
        )
        guard !token.isEmpty else { return }
        applyOptimisticGroupMembership(tabId: seedTab.guid, newToken: token)

        let seedBookmark = bookmarkGroupSeedReuseCandidate(in: bookmarks)
        if let seedBookmark {
            guard reuseBookmarkGroupSeed(seedTab, for: seedBookmark) else { return }
            // The seed is now real selected content. For a split bookmark it
            // remains the primary pane until the asynchronously-created
            // partner arrives and inherits the seed's group token.
            shouldCloseSeed = false
        }

        let seedRepresentedTabCount = seedBookmark?.representedTabCount ?? 1
        var groupIndex = seedRepresentedTabCount
        var normalTabsIndex = groupInsertionIndex(after: [seedTab])
        if seedRepresentedTabCount == 2 {
            normalTabsIndex += 1
        }
        var joinedLiveBookmarkSynchronously = false
        for bookmark in bookmarks {
            if bookmark.guid == seedBookmark?.guid { continue }
            let hadLiveRepresentation = bookmarkHasLiveRepresentation(bookmark)
            if moveBookmarkIntoGroup(bookmark,
                                     toGroup: token,
                                     groupIndex: groupIndex,
                                     normalTabsIndex: normalTabsIndex,
                                     focusAfterCreate: false) {
                let representedTabCount = bookmark.representedTabCount
                groupIndex += representedTabCount
                normalTabsIndex += representedTabCount
                joinedLiveBookmarkSynchronously =
                    joinedLiveBookmarkSynchronously || hadLiveRepresentation
            }
        }

        // When every selected bookmark was already live, the temporary seed
        // can leave only after at least one real member has synchronously
        // joined the group. Otherwise keep the failure path transactional by
        // closing the seed and allowing the empty group to disappear.
        if seedBookmark == nil, !joinedLiveBookmarkSynchronously {
            return
        }
        updateNormalTabs()
    }

    /// Returns the bookmark whose content should replace the transient group
    /// seed. Closed split bookmarks take priority so the seed can anchor the
    /// group while their partner pane is created asynchronously; otherwise a
    /// closed normal bookmark reuses it for the same empty-group protection.
    @MainActor
    func bookmarkGroupSeedReuseCandidateGuid(bookmarkGuids: [String]) -> String? {
        guard let bookmarks = bookmarkRootsForGrouping(bookmarkGuids: bookmarkGuids) else {
            return nil
        }
        return bookmarkGroupSeedReuseCandidate(in: bookmarks)?.guid
    }

    private func bookmarkGroupSeedReuseCandidate(in bookmarks: [Bookmark]) -> Bookmark? {
        bookmarks.first(where: {
            $0.secondaryUrl?.isEmpty == false && !bookmarkHasLiveRepresentation($0)
        }) ?? bookmarks.first(where: {
            $0.secondaryUrl?.isEmpty != false && !bookmarkHasLiveRepresentation($0)
        })
    }

    private func bookmarkHasLiveRepresentation(_ bookmark: Bookmark) -> Bool {
        if bookmark.secondaryUrl?.isEmpty == false {
            guard let splitId = splitBookmarkBindings[bookmark.guid],
                  let split = splits.first(where: { $0.id == splitId }) else {
                return false
            }
            return split.tabIds.allSatisfy { tabId in
                tabs.contains(where: { $0.guid == tabId })
            }
        }
        return tabs.contains(where: { $0.guidInLocalDB == bookmark.guid })
    }

    @MainActor
    private func reuseBookmarkGroupSeed(_ seedTab: Tab, for bookmark: Bookmark) -> Bool {
        guard let primaryURL = bookmark.url, !primaryURL.isEmpty,
              let wrapper = seedTab.webContentWrapper else {
            return false
        }
        let processedPrimaryURL = URLProcessor.processUserInput(primaryURL)
        seedTab.url = processedPrimaryURL
        wrapper.navigate(toURL: processedPrimaryURL)

        guard let secondaryURL = bookmark.secondaryUrl, !secondaryURL.isEmpty else {
            return true
        }
        return openNewTabAsSplit(
            partnerTabId: seedTab.guid,
            newTabSlot: .right,
            partnerNavigateURL: URLProcessor.processUserInput(secondaryURL),
            additionalPaneURLs: bookmark.splitExtraPanes.map { URLProcessor.processUserInput($0.url) },
            closePartnerOnTimeout: true
        )
    }

    private func scheduleBookmarkGroupSeedTimeout(customGuid: String) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.bookmarkGroupSeedTimeoutSeconds
        ) { [weak self] in
            self?.pendingBookmarkGroupCreations.removeValue(forKey: customGuid)
        }
    }

    /// Targets to add to an existing group, excluding tabs already in it.
    func multiSelectionTargets(forAddingToGroup token: String) -> [Tab] {
        orderedMultiSelectedTabs.filter { $0.groupToken != token }
    }

    @MainActor
    func addMultiSelectedTabs(toGroup token: String) {
        undoGesture(TabGroupActionName.addToGroup) { addMultiSelection(toGroup: token) }
    }

    @MainActor
    private func addMultiSelection(toGroup token: String) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              let preparation = prepareMultiSelectionForGrouping() else {
            return
        }
        let targets = preparation.tabs.filter { $0.groupToken != token }
        var didMove = false
        if !targets.isEmpty {
            let tabIds = targets.map { NSNumber(value: Int64($0.guid)) }
            let regroup = tabReorderSnapshot(targets.map(\.guid))
            bridge.addTabsToGroup(withWindowId: Int64(windowId),
                                  tabIds: tabIds,
                                  tokenHex: token)
            for tab in targets {
                applyOptimisticGroupMembership(tabId: tab.guid, newToken: token)
            }
            recordTabReorder(since: regroup, actionName: TabGroupActionName.addToGroup)
            didMove = true
        }

        var groupIndex = normalTabs.lazy.filter { $0.groupToken == token }.count
        var normalTabsIndex = groupInsertionIndex(forGroup: token)
        for bookmark in preparation.pendingBookmarks {
            if moveBookmarkIntoGroup(bookmark,
                                     toGroup: token,
                                     groupIndex: groupIndex,
                                     normalTabsIndex: normalTabsIndex,
                                     focusAfterCreate: false) {
                let representedTabCount = bookmark.representedTabCount
                groupIndex += representedTabCount
                normalTabsIndex += representedTabCount
                didMove = true
            }
        }
        if didMove {
            clearMultiSelection()
        }
    }

    /// Returns whether an existing group can accept at least one selected
    /// bookmark root that is not already represented by live content there.
    @MainActor
    func canAddBookmarks(bookmarkGuids: [String], toGroup token: String) -> Bool {
        guard !token.isEmpty,
              groups[token] != nil,
              let bookmarks = bookmarkRootsForGrouping(bookmarkGuids: bookmarkGuids) else {
            return false
        }
        return bookmarks.contains { !bookmarkIsLive($0, inGroup: token) }
    }

    /// Adds explicit bookmark roots to an existing tab group while keeping
    /// every bookmark record. Closed normal and split bookmarks are opened by
    /// the shared bookmark-to-group path.
    @discardableResult
    @MainActor
    func addBookmarks(bookmarkGuids: [String], toGroup token: String) -> Bool {
        guard canAddBookmarks(bookmarkGuids: bookmarkGuids, toGroup: token),
              let bookmarks = bookmarkRootsForGrouping(bookmarkGuids: bookmarkGuids) else {
            return false
        }

        var didAdd = false
        var groupIndex = normalTabs.lazy.filter { $0.groupToken == token }.count
        var normalTabsIndex = groupInsertionIndex(forGroup: token)
        for bookmark in bookmarks {
            if bookmarkIsLive(bookmark, inGroup: token) { continue }
            if moveBookmarkIntoGroup(bookmark,
                                     toGroup: token,
                                     groupIndex: groupIndex,
                                     normalTabsIndex: normalTabsIndex,
                                     focusAfterCreate: false) {
                let representedTabCount = bookmark.representedTabCount
                groupIndex += representedTabCount
                normalTabsIndex += representedTabCount
                didAdd = true
            }
        }
        return didAdd
    }

    private func bookmarkIsLive(_ bookmark: Bookmark, inGroup token: String) -> Bool {
        if tabs.contains(where: {
            $0.guidInLocalDB == bookmark.guid && $0.groupToken == token
        }) {
            return true
        }
        guard let splitId = splitBookmarkBindings[bookmark.guid],
              let split = splits.first(where: { $0.id == splitId }) else {
            return false
        }
        return split.tabIds.allSatisfy { tabId in
            tabs.first(where: { $0.guid == tabId })?.groupToken == token
        }
    }

    @MainActor
    private func bookmarkRootsForGrouping(bookmarkGuids: [String]) -> [Bookmark]? {
        let bookmarks = bookmarkRoots(for: Set(bookmarkGuids))
        guard !bookmarks.isEmpty,
              !bookmarks.contains(where: { $0.isFolder }) else {
            return nil
        }
        return bookmarks
    }

    private struct MultiSelectionGroupPreparation {
        let tabs: [Tab]
        let pendingBookmarks: [Bookmark]
    }

    /// Resolves the selected group members before issuing a Chromium group
    /// command. Open bookmark-backed tabs are graduated into ordinary tabs and
    /// can join the initial batch; unopened and split-view bookmarks are added
    /// after a group token exists through `moveBookmarkIntoGroup`.
    @MainActor
    private func prepareMultiSelectionForGrouping() -> MultiSelectionGroupPreparation? {
        let bookmarks = orderedMultiSelectedBookmarkRoots
        guard !bookmarks.contains(where: { $0.isFolder }) else { return nil }

        var liveTabs = orderedMultiSelectedTabs
        var pendingBookmarks: [Bookmark] = []
        for bookmark in bookmarks {
            if bookmark.secondaryUrl?.isEmpty == false {
                pendingBookmarks.append(bookmark)
                continue
            }
            if let attachedTab = tabs.first(where: { $0.guidInLocalDB == bookmark.guid }) {
                graduateBookmarkTabToPlainTab(attachedTab)
                if !liveTabs.contains(where: { $0.guid == attachedTab.guid }) {
                    liveTabs.append(attachedTab)
                }
            } else {
                pendingBookmarks.append(bookmark)
            }
        }

        let expandedIds = multiSelectionTabIdsIncludingSplitPartners(
            selectedIds: Set(liveTabs.map(\.guid))
        )
        let orderedTabs = normalTabs.filter { expandedIds.contains($0.guid) }
        return MultiSelectionGroupPreparation(tabs: orderedTabs,
                                              pendingBookmarks: pendingBookmarks)
    }

    private func groupInsertionIndex(after tabs: [Tab]) -> Int {
        let selectedIds = Set(tabs.map(\.guid))
        let lastSelectedIndex = normalTabs.indices.last { selectedIds.contains(normalTabs[$0].guid) }
        return lastSelectedIndex.map { $0 + 1 } ?? normalTabs.count
    }

    private func groupInsertionIndex(forGroup token: String) -> Int {
        let lastGroupIndex = normalTabs.indices.last { normalTabs[$0].groupToken == token }
        return lastGroupIndex.map { $0 + 1 } ?? normalTabs.count
    }
    
    /// Only layout and user operations use this filter. An authenticated
    /// agent still resolves an explicitly named tab in its original Space.
    func permitsUserTabOperation(_ ids: [Int]) -> Bool {
        windowController?.slot?.isAthenaSidebarHidden != true &&
            !tabs.contains { $0.isLentToAthena && ids.contains($0.guid) }
    }

    @MainActor
    func focusTabWithTabId(_ tabId: Int) {
        // AI Chat tabs redirect focus back to the associated content tab.
        for (identifier, aiTab) in aiChatTabs {
            if aiTab.guid == tabId {
                if let associatedTab = tab(forChatIdentifier: identifier) {
                    focuseTab(associatedTab)
                }
                return
            }
        }
        
        if let tab = tabs.first(where: { $0.guid == tabId }) {
            focuseTab(tab)
        }
    }

    @MainActor
    func handleChromiumActiveTabChanged(_ tabId: Int) {
        if let controller = windowController, controller.slot?.isAthenaSidebarHidden == true,
           let tab = tabs.first(where: { $0.guid == tabId }),
           AgentDirectChannelRegistry.shared.embeddedBrowser.divertUnexpectedFocus(tab, in: controller) {
            return
        }
        if let lent = tabs.first(where: { $0.guid == tabId && $0.isLentToAthena }) {
            if let owner = BrowserWindowControllersManager.shared.controller(for: windowId),
               owner.browserState === self {
                SidebarTab.selectLocalTab(in: owner, replacing: lent)
            }
            return
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        let previousActiveTabId = focusingTab?.guid
        let previousActiveText = previousActiveTabId.map(String.init) ?? "nil"
        let resetTabIds = Array(nativeRelationGraph.resetOnActiveChangeTabIds).sorted()
        AppLogDebug(
            "[NativeTab] handleChromiumActiveTabChanged new=\(tabId) " +
            "previous=\(previousActiveText) " +
            "graphBefore={openers=\(nativeRelationGraph.openerByTabId), reset=\(resetTabIds)}"
        )
        if let previousActiveTabId {
            nativeRelationGraph.forgetOpenerOnActiveTabChange(from: previousActiveTabId, to: tabId)
        }
        let resetTabIdsAfterForget = Array(nativeRelationGraph.resetOnActiveChangeTabIds).sorted()
        AppLogDebug(
            "[NativeTab] handleChromiumActiveTabChanged graphAfterForget={openers=\(nativeRelationGraph.openerByTabId), " +
            "reset=\(resetTabIdsAfterForget)}"
        )

        if let pendingSelectionOverride {
            let closingTabStillExists = tabs.contains(where: { $0.guid == pendingSelectionOverride.closingTabId })
            AppLogDebug(
                "[NativeTab] handleChromiumActiveTabChanged pendingOverride={closing=\(pendingSelectionOverride.closingTabId), " +
                "target=\(pendingSelectionOverride.targetTabId), version=\(pendingSelectionOverride.relationVersion)} " +
                "chromiumChose=\(tabId) closingTabStillExists=\(closingTabStillExists)"
            )

            if closingTabStillExists {
                AppLogDebug("[NativeTab] handleChromiumActiveTabChanged discarding stale override, closing tab not yet removed")
                self.pendingSelectionOverride = nil
            } else if pendingSelectionOverride.targetTabId == tabId {
                AppLogDebug("[NativeTab] handleChromiumActiveTabChanged override matches chromium choice")
                self.pendingSelectionOverride = nil
                focusTabWithTabId(tabId)
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                AppLogDebug("[NativeTab] ⏱ handleChromiumActiveTabChanged tabId=\(tabId) took \(String(format: "%.2f", elapsed))ms")
                return
            } else if let targetTab = tabs.first(where: { $0.guid == pendingSelectionOverride.targetTabId }),
                      let wrapper = targetTab.webContentWrapper {
                AppLogDebug("[NativeTab] handleChromiumActiveTabChanged overriding to target=\(pendingSelectionOverride.targetTabId)")
                self.pendingSelectionOverride = nil
                wrapper.setAsActiveTab()
                let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                AppLogDebug("[NativeTab] ⏱ handleChromiumActiveTabChanged tabId=\(tabId) took \(String(format: "%.2f", elapsed))ms")
                return
            } else {
                AppLogDebug("[NativeTab] handleChromiumActiveTabChanged override target not found, falling through")
                self.pendingSelectionOverride = nil
            }
        }

        // Chromium's own pick after a close can be a floating surface's tab:
        // nothing marks it unselectable in the strip, and no override is set
        // when no normal tab remains (a pinned or bookmark opener is not one).
        // It is not in `tabs` and has no view in the page area, so staying on
        // it would leave the page area blank.
        if let anchorTab = stripActiveTab(forSurfaceTabId: tabId),
           let wrapper = anchorTab.webContentWrapper {
            AppLogDebug("[NativeTab] handleChromiumActiveTabChanged surface tab=\(tabId) activating anchor=\(anchorTab.guid)")
            wrapper.setAsActiveTab()
            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            AppLogDebug("[NativeTab] ⏱ handleChromiumActiveTabChanged tabId=\(tabId) took \(String(format: "%.2f", elapsed))ms")
            return
        }

        focusTabWithTabId(tabId)
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        AppLogDebug("[NativeTab] ⏱ handleChromiumActiveTabChanged tabId=\(tabId) took \(String(format: "%.2f", elapsed))ms")
    }

    /// The strip tab holding strip-active for a floating surface: a peek's
    /// opener, a reader's origin, or for a reader over a peek, that peek's
    /// opener. nil when `tabId` is no presented surface (a candidate is not
    /// one yet) or the anchor tab is gone.
    private func stripActiveTab(forSurfaceTabId tabId: Int) -> Tab? {
        let readerOriginTabId = readerOverlayState.originTabId(forReaderTabId: tabId)
        let openerTabId = peekState.openerTabId(forPeekTabId: readerOriginTabId ?? tabId)
        guard let anchorTabId = openerTabId ?? readerOriginTabId else { return nil }
        return tabs.first(where: { $0.guid == anchorTabId })
    }

    /// Find a tab by its identifier (either guidInLocalDB or chromium guid as string)
    func tab(forChatIdentifier identifier: String) -> Tab? {
        if let tab = tabs.first(where: { $0.guidInLocalDB == identifier }) {
            return tab
        }
        if let guid = Int(identifier), let tab = tabs.first(where: { $0.guid == guid }) {
            return tab
        }
        return nil
    }

    /// Resolve a normal tab by its Chromium guid. Crash-page bridge events only
    /// target normal tabs: AI Chat tabs are blocked at the Chromium dispatch
    /// (`sad_tab_helper.cc`), so this intentionally does NOT search `aiChatTabs`.
    func resolveTab(_ tabId: Int) -> Tab? {
        tabs.first(where: { $0.guid == tabId })
    }
    
    /// The AI Chat panel page for the page tab `chromeTabId`, opened on
    /// `conversationId` when one is given.
    static func aiChatPanelURL(chromeTabId: Int, conversationId: String?) -> String {
        var url = "chrome-extension://fenmfiepnpdlhplemgijlimpbebebljo/index.html?is_sidebar=1&tabId=\(chromeTabId)"
        if let conversationId {
            url += "&conv_id=\(conversationId)"
        }
        return url
    }

    /// Create an AI Chat tab associated with the specified identifier
    /// - Parameters:
    ///   - identifier: The tab identifier to associate with
    ///   - chromeTabId: The Chromium tab ID (used by Chrome extension APIs) of the associated content tab
    func createAIChatTab(for identifier: String, chromeTabId: Int) {
        guard aiChatTabCreationGateOverrideForTesting ?? ApplicationState.shared.isAuthenticated else {
            return
        }
        // With the AI switch off the sidecar extension is disabled, so a panel
        // tab could only show a blocked page. Every rebuild path ends here.
        guard PhiPreferences.AISettings.phiAIEnabled.loadValue() else {
            AppLogInfo("🤖 [AIChat] skipped AI tab while AI is off windowId=\(windowId) identifier=\(identifier)")
            return
        }
        // The chat panes of a closed window can outlive it and ask again when
        // sign-in returns. Only a state that still backs a registered window
        // may create; Chromium no longer has the closed one.
        guard aiChatTabCreationGateOverrideForTesting
                ?? (BrowserWindowControllersManager.shared.getBrowserState(for: windowId) === self) else {
            AppLogInfo("🤖 [AIChat] skipped AI tab for a window this state no longer backs windowId=\(windowId) identifier=\(identifier)")
            return
        }
        if aiChatTabs[identifier] != nil {
            return
        }
        if !aiChatTabsBeingCreated.insert(identifier).inserted {
            return
        }
        let customGuid = Self.aiChatId(for: identifier)
        // A tab undo close brought back, or a notification card's conversation,
        // opens the panel on that conversation.
        let url = Self.aiChatPanelURL(chromeTabId: chromeTabId,
                                      conversationId: pendingAIChatConversations[identifier])
        AppLogDebug("🤖 [AIChat] createAIChatTab windowId=\(windowId) url=\(url) customGuid=\(customGuid)")
        let windowId = self.windowId
        performWithBrowser { [aiChatPanelBridge] in
            #if ATHENA_CANARY_TRIAL
            guard customGuid == Self.aiChatId(for: identifier) else { return }
            #endif
            aiChatPanelBridge.createAIChatPanelTab(url: url, customGuid: customGuid, windowId: windowId)
        }
    }
    
    /// Close the AI Chat tab associated with the specified identifier
    /// - Parameter identifier: The tab identifier whose AI Chat tab should be closed
    ///
    /// Goes straight through `WebContentWrapper.close()` instead of `Tab.close()` so we
    /// never accidentally enter the `IDC_CLOSE_TAB` branch (the AI tab is not active on
    /// the mac side, and that command would close whatever is active in Chromium, which
    /// is not necessarily the AI tab — especially with `UnclosableTabMarker` skewing
    /// Chromium's selection logic).
    func closeAIChatTab(for identifier: String) {
        guard let aiTab = aiChatTabs.removeValue(forKey: identifier) else { return }
        MainActor.assumeIsolated {
            SidecarAIOutputStateStore.shared.removeConversation(
                boundTo: identifier,
                in: self
            )
        }
        // Restore transaction: this can be reached from split replay
        // (`handleSplitCreated` → `reconcileSplitChatBinding`) while the
        // transaction is executing inside Chromium's replay stack — defer
        // the bridge close to the next turn (in-stack discipline). The
        // bookkeeping removal above stays synchronous either way.
        if restoreTransactionPendingGuids != nil {
            DispatchQueue.main.async { aiTab.webContentWrapper?.close() }
            return
        }
        aiTab.webContentWrapper?.close()
    }
    
    /// Close the normal tab associated with the specified identifier (called when AI Chat tab is closed)
    /// - Parameter identifier: The tab identifier of the normal tab to close
    private func closeAssociatedTab(for identifier: String) {
        guard let tab = tab(forChatIdentifier: identifier) else { return }
        tab.close(recordingUndo: false)
    }
    
    func handleNewTabFromChromium(_ tab: Tab, context: NativeTabCreationContext? = nil) {
        // AI Chat tabs never participate in the split/bookmark/pinned rebind
        // pipeline below — short-circuit before the defer so the split-pending
        // consumers don't fire for a tab that was never added to `tabs`.
        if let customGuid = tab.guidInLocalDB,
           Self.isAIChatId(customGuid) {
            guard let identifier = Self.associatedIdentifier(from: customGuid) else {
                tab.webContentWrapper?.close()
                return
            }
            aiChatTabsBeingCreated.remove(identifier)
            // Defensive: if Chromium produced more than one AI Chat tab for the
            // same identifier (e.g. two callers raced before our dedup landed,
            // or a previous build leaked one), keep the first arrival and close
            // the duplicate via Chromium so it doesn't outlive its associated
            // content tab and keep the window alive.
            if let existing = aiChatTabs[identifier] {
                AppLogWarn("🤖 [AIChat] duplicate AI tab for identifier=\(identifier) existing=\(existing.guid) duplicate=\(tab.guid); closing duplicate")
                tab.webContentWrapper?.close()
                return
            }
            aiChatTabs[identifier] = tab
            // AI Chat tabs never show a native crash page — discard any buffered
            // crash for this tab so it doesn't linger in the buffer.
            _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)
            return  // Don't add to regular tabs
        }

        let archiveMarker = MainActor.assumeIsolated { () -> String? in
            guard let marker = tab.guidInLocalDB, marker.hasPrefix(TabArchiveCoordinator.creationPrefix) else { return nil }
            tab.guidInLocalDB = nil
            DispatchQueue.main.async { tab.webContentWrapper?.updateTabCustomValue("") }
            return marker
        }
        defer {
            if let archiveMarker {
                MainActor.assumeIsolated { AppController.shared?.tabArchiveCoordinator.didCreate(tab, marker: archiveMarker) }
            }
        }
        let travelBackMarker = MainActor.assumeIsolated { consumeTravelBackTabMarker(tab) }
        defer {
            if let travelBackMarker {
                travelBackTabCreated.send((marker: travelBackMarker, tab: tab))
            }
        }

        // Strip the transient seed identity before persisted pinned/bookmark
        // reattachment runs below. A late arrival belongs to a request that
        // already failed, so close it instead of leaving a stray NTP behind.
        let isBookmarkGroupSeed = Self.isBookmarkGroupSeedGuid(tab.guidInLocalDB)
        let pendingBookmarkGroupCreation = consumeBookmarkGroupSeedRequest(for: tab)
        if isBookmarkGroupSeed, pendingBookmarkGroupCreation == nil {
            tab.webContentWrapper?.close()
            return
        }

        // A reopened peek tab (recently-closed restore, or a session restore
        // replayed per-tab by an older bridge) carries the restore-binding
        // marker: re-bind it to its opener when that tab is live, otherwise
        // strip the marker and let the page continue as a plain tab.
        if let customGuid = tab.guidInLocalDB, Self.isPeekTabGuid(customGuid) {
            let openerLocalGuid = Self.peekOpenerLocalGuid(fromPeekTabGuid: customGuid)
            if let opener = tabs.first(where: {
                !($0.guidInLocalDB ?? "").isEmpty && $0.guidInLocalDB == openerLocalGuid
            }) {
                AppLogInfo("👀 [Peek] reopened peek tabId=\(tab.guid) re-binding to opener=\(opener.guid)")
                let openerTabId = opener.guid
                // Deferred a turn (in-stack discipline); presentRestoredPeek
                // re-checks liveness and degrades to a plain adoption.
                DispatchQueue.main.async { [weak self] in
                    self?.presentRestoredPeek(tab, context: context, openerTabId: openerTabId)
                }
                return
            }
            AppLogInfo("👀 [Peek] reopened peek tabId=\(tab.guid) has no live opener — continuing as a normal tab")
            tab.guidInLocalDB = nil
            DispatchQueue.main.async { tab.webContentWrapper?.updateTabCustomValue("") }
        }

        // Peek: a foreground link child of a bookmark/pinned-bound opener is
        // held off-strip and, once its target URL is known, either shown in
        // the floating Peek panel (cross-site) or adopted as a normal tab
        // (same site). Runs before the `defer` below so the split-pending
        // consumers never fire for a tab that was never added to `tabs`
        // (same reasoning as the AI Chat short-circuit above).
        if maybeDivertPeekCandidate(tab, context: context) {
            return
        }

        // Reader View: the reader extension answers a reader-open request by
        // creating a tab on its reading surface; host it as a full-pane
        // overlay over the origin tab instead of a normal tab. The Library's
        // Folio pane tab takes the same divert, hosted by the Library. Same
        // before-the-defer reasoning as the peek divert above.
        if maybeDivertReaderOverlayTab(tab, context: context) {
            return
        }

        if let page = NativeTabPage(url: tab.url) {
            tab.title = page.tabTitle
        }

        defer {
            consumePendingSplitPartner(for: tab)
            consumePendingPrimarySplit(for: tab)
            consumePendingSplitSlotSwap(for: tab)
        }

        // A standalone incognito window's first tab is seeded by Chromium
        // (`NewEmptyWindow`) rather than `createQuickLookupTab`, so nothing
        // enqueued it.
        if consumePendingNativeNTP() || (isIncognito && tabs.isEmpty && tab.isNTP) {
            tab.usesNativeNTP = true
        }

        // Seed `cachedFaviconData` for cross-window / tear-off
        // arrivals from the shared cross-window favicon stash. Runs
        // BEFORE `tabs.append(tab)` so the first chip-mosaic layout
        // triggered by the `@Published tabs` sink reads populated
        // bytes instead of nil; otherwise the mosaic stays blank for
        // normal sites (NTP slots are unaffected — they go through
        // the URL classifier in `collectMosaicFaviconData`). See
        // `crossWindowFaviconStash` for the why.
        if let stashedFavicon = Self.consumeCrossWindowFavicon(for: tab.guid) {
            tab.updateCachedFaviconData(stashedFavicon)
        }

        let preseededHiddenOpenerTabIds = hiddenPinnedOrBookmarkTabIds()
        preseedHiddenOpenerInsertionIfNeeded(tab: tab,
                                             context: context,
                                             hiddenOpenerTabIds: preseededHiddenOpenerTabIds)

        // A tab entering an empty strip falsifies the tab-driven-close
        // prediction `Tab.close()` may have armed for this Space — the
        // window is provably staying alive — so drop the reservation and
        // its window snapshot before they can misclassify the user's next
        // genuine window close as a hand-off to a sibling Space. Judged
        // here, where the Mac-side list actually mutates, and not in the
        // bridge callback: inside Chromium's synchronous close→insert
        // turn the queued `.closeTab` event has not been applied yet, so
        // the coordinator would still see the closing tab and miss the
        // empty → non-empty transition. Idempotent for untagged Spaces.
        if tabs.isEmpty, let controller = windowController {
            controller.slot?.cancelTabDrivenClose(for: controller.spaceId)
        }
        // Before the tab is placed below: a pane of a split opening behind a
        // bookmark never enters the tab list. Read here because the pending
        // record is consumed in the `defer` above.
        if isPaneOpeningBehindBookmark(customGuid: tab.guidInLocalDB) {
            splitPaneIdsOpeningBehindBookmark.insert(tab.guid)
        }
        tabs.append(tab)
        // Cross-window drag: a crash event may have been buffered before this
        // tab existed on the Mac side (Coordinator.showCrashPage). Apply it now
        // that the tab is in `tabs` so the new window shows the crash page.
        if let bufferedCrash = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid) {
            tab.crashState = bufferedCrash
        }
        // If Chromium emitted a kCreated/kJoined for this tab while it was
        // still in flight, restore the group membership now that the Tab
        // exists. Sidebar reactivity comes through the group's
        // objectWillChange (signalled by drainPendingGroupClaim).
        drainPendingGroupClaim(for: tab)
        let creationKindText = context?.creationKind.rawValue ?? "nil"
        let t0 = CFAbsoluteTimeGetCurrent()
        let openerText = context?.openerTabId.map(String.init) ?? "nil"
        let insertAfterText = context?.insertAfterTabId.map(String.init) ?? "nil"
        let sourceText = context?.sourceTabId.map(String.init) ?? "nil"
        let resetOnActiveText = context?.resetOpenerOnActiveTabChange.description ?? "nil"
        let resetTabIds = Array(nativeRelationGraph.resetOnActiveChangeTabIds).sorted()
        AppLogDebug(
            "[NativeTab] handleNewTabFromChromium tabId=\(tab.guid) title=\(tab.title ?? "") " +
            "url=\(tab.url ?? "") normalOrderBefore=\(normalTabOrder) " +
            "context={kind=\(creationKindText), opener=\(openerText), insertAfter=\(insertAfterText), " +
            "source=\(sourceText), resetOnActive=\(resetOnActiveText)} " +
            "graphBefore={openers=\(nativeRelationGraph.openerByTabId), reset=\(resetTabIds)}"
        )
        nativeRelationGraph.applyOptimisticCreation(tabId: tab.guid, context: context)

        // Reattach to a pinned tab entry when the local guid matches.
        reattachToPinnedRecordIfNeeded(tab)

        // Reattach to a bookmark entry when the local guid matches.
        handleBookmarkTabOpened(tab)

        placeArrivedTabInNormalOrder(tab,
                                     context: context,
                                     hiddenOpenerTabIds: preseededHiddenOpenerTabIds,
                                     visibleNormalTabIds: normalTabs.map(\.guid))
        groupTabOpenedFromLinkIfNeeded(tab, context: context)
        if let context, context.creationKind == .linkBackground, !context.isActiveAtCreation {
            MainActor.assumeIsolated {
                tabSwitchManager.recordBackgroundTab(tab)
                OverlayToastCenter.shared.showBackgroundTabCreation(tab, in: self)
                backgroundTabOpened.send(tab)
            }
        }
        restoreAIChatPanel(of: tab, isActiveAtCreation: context?.isActiveAtCreation == true)
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        AppLogDebug("[NativeTab] ⏱ handleNewTabFromChromium tabId=\(tab.guid) took \(String(format: "%.2f", elapsed))ms")
        if let pendingBookmarkGroupCreation {
            let seedTabId = tab.guid
            DispatchQueue.main.async { [weak self] in
                self?.finishBookmarkGroupCreation(
                    pendingBookmarkGroupCreation,
                    seedTabId: seedTabId
                )
            }
        }
    }

    // MARK: - Tab groups from opened links

    /// Keyed by the live tab id of a pinned tab or Bookmark Tab: the token of
    /// the tab group its first link formed. Memory only, so after a relaunch
    /// the Opener's next link starts a new group.
    private var groupTokenByPinnedOrBookmarkOpenerTabId: [Int: String] = [:]

    /// "Group tabs opened from links": a link the user opened in a new tab on
    /// purpose, from a regular tab that is not in a tab group, forms a new
    /// tab group with that tab (its Opener). Runs once the arrival has its
    /// place in the tab order. Later links from the group's tabs join it
    /// through Chromium's own rule that a link-opened tab inherits its
    /// Opener's group. Links from a pinned tab or Bookmark Tab group without
    /// their Opener.
    private func groupTabOpenedFromLinkIfNeeded(_ tab: Tab, context: NativeTabCreationContext?) {
        // A tab that arrived in a group inherited its Opener's group.
        guard tab.groupToken == nil,
              let context, context.isUserOpenedNewTab,
              PhiPreferences.GeneralSettings.groupTabsOpenedFromLinks.loadValue(),
              windowAllowsGroupingTabsOpenedFromLinks,
              normalTabOrder.contains(tab.guid),
              let openerTabId = context.openerTabId,
              let opener = tabs.first(where: { $0.guid == openerTabId }) else {
            return
        }
        // Pinned tabs and Bookmark Tabs never join a tab group, so their
        // links form one without them.
        if isPinnedOrBookmarkTab(opener) {
            groupTabOpenedFromPinnedOrBookmarkOpener(tab, opener: opener, context: context)
            return
        }
        guard normalTabOrder.contains(opener.guid), opener.groupToken == nil else {
            return
        }
        // Chromium groups a split as a whole; mirror that here.
        let openerTabIds = splitGroup(forTabId: opener.guid)?.tabIds ?? [opener.guid]
        guard let token = tabGroupBridge.createGroup(tabIds: openerTabIds + [tab.guid],
                                                     title: Self.groupName(forOpener: opener,
                                                                           searchTerms: context.openerSearchTerms),
                                                     color: nil,
                                                     windowId: windowId) else {
            return
        }
        // Chromium stacks the new tab right after the Opener; tabs opened
        // from the Opener earlier stay where they are, outside the group.
        // Mac order only: Chromium has already moved it.
        normalTabOrder.removeAll { $0 == tab.guid }
        if let anchorIndex = openerTabIds.compactMap({ normalTabOrder.firstIndex(of: $0) }).max() {
            normalTabOrder.insert(tab.guid, at: anchorIndex + 1)
        }
        let updates = (openerTabIds + [tab.guid]).map { (tabId: $0, newToken: Optional(token)) }
        MainActor.assumeIsolated {
            applyOptimisticGroupMembership(updates: updates)
        }
    }

    /// A link from a pinned tab or Bookmark Tab forms a group on its own,
    /// where the tab already landed in the regular tabs; further links from
    /// the same Opener join that group.
    private func groupTabOpenedFromPinnedOrBookmarkOpener(_ tab: Tab,
                                                          opener: Tab,
                                                          context: NativeTabCreationContext) {
        // Forget groups that are gone and Openers whose live tab closed.
        // Pruning here rather than when the group closes is enough: Undo
        // Close reopens a group under a new token, so the Opener's next link
        // still starts a new group.
        groupTokenByPinnedOrBookmarkOpenerTabId = groupTokenByPinnedOrBookmarkOpenerTabId.filter { openerTabId, token in
            tabs.contains { $0.guid == openerTabId } && tabs.contains { $0.groupToken == token }
        }
        let token: String
        if let existingToken = groupTokenByPinnedOrBookmarkOpenerTabId[opener.guid] {
            tabGroupBridge.addTabs([tab.guid], toGroup: existingToken, windowId: windowId)
            token = existingToken
        } else {
            guard let newToken = tabGroupBridge.createGroup(tabIds: [tab.guid],
                                                            title: Self.groupName(forOpener: opener,
                                                                                  searchTerms: context.openerSearchTerms),
                                                            color: nil,
                                                            windowId: windowId) else {
                return
            }
            groupTokenByPinnedOrBookmarkOpenerTabId[opener.guid] = newToken
            token = newToken
        }
        MainActor.assumeIsolated {
            applyOptimisticGroupMembership(tabId: tab.guid, newToken: token)
        }
    }

    /// A pinned tab or a Bookmark Tab, the tabs Chromium never puts in a tab
    /// group. A regular tab that only carries a Peek marker is neither.
    private func isPinnedOrBookmarkTab(_ tab: Tab) -> Bool {
        if tab.isPinned || isBookmarkBackedTab(tab) { return true }
        guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty else { return false }
        return pinnedTabs.contains { $0.guidInLocalDB == localGuid }
    }

    /// Only a regular window's Space instance or an Incognito window groups
    /// tabs: never an Agent Space (even while the user has taken it over),
    /// a Kiosk window or a Shadow window. Popup and app windows have no
    /// `BrowserState`.
    private var windowAllowsGroupingTabsOpenedFromLinks: Bool {
        let isAgentSpaceWindow = isAgentSpace || MainActor.assumeIsolated {
            AgentSpaceManager.shared.isAgentSpace(spaceId)
        }
        return !isAgentSpaceWindow && !isKioskWindow
            && windowController?.browserType != .shadow
    }

    /// The Opener's search terms when it is a search results page, else its
    /// title, else its site. Set once when the group is created.
    private static func groupName(forOpener opener: Tab, searchTerms: String?) -> String? {
        if let searchTerms, !searchTerms.isEmpty { return searchTerms }
        let title = (opener.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let site = URLProcessor.displayName(for: opener.url ?? "")
        return site.isEmpty ? nil : site
    }

    // MARK: - Peek (bound-tab cross-site popups)

    /// In-flight Peek evaluation for a tab that arrived from a bound opener
    /// but whose target URL may not be known yet (renderer-initiated `_blank`
    /// children arrive before their first commit — the visible URL is
    /// spoof-guarded). The tab is kept out of `tabs` while pending;
    /// `resolvePeekCandidate` either presents it in the Peek panel or adopts
    /// it into the normal tab list.
    private struct PeekCandidate {
        let tab: Tab
        let context: NativeTabCreationContext?
        let openerTabId: Int
        /// Bound bookmark/pinned URL snapshotted at divert time (the opener
        /// may close or rebind while the decision is pending).
        let boundURLString: String
        /// Context-menu "Open Link in Peek View": present unconditionally,
        /// skipping the layout / binding / same-site rules.
        let forcePresent: Bool
        var urlCancellable: AnyCancellable?
        var timeoutWorkItem: DispatchWorkItem?
    }
    private var peekCandidate: PeekCandidate?

    /// Context-menu "Open Link in Peek View" request in flight: the next tab
    /// arrival matching `urlString` is presented as a peek on behalf of
    /// `openerTabId` — explicit user intent, from any (non-split) tab in the
    /// sidebar layouts.
    private struct PendingExplicitPeek {
        let urlString: String
        let openerTabId: Int
        let requestedAt: Date
    }
    private var pendingExplicitPeek: PendingExplicitPeek?

    /// Address-bar submission in flight from a bookmark/pinned-bound row.
    /// Older frameworks report omnibox-created tabs as link-foreground
    /// children, indistinguishable from real link clicks. Newer frameworks
    /// identify typed arrivals explicitly, but must still consume this claim.
    /// One-shot, consumed by the first arrival from that opener.
    private struct PendingAddressBarTab {
        let openerTabId: Int
        let requestedAt: Date
    }
    private var pendingAddressBarTab: PendingAddressBarTab?

    /// The omnibox is about to open a new foreground tab on behalf of
    /// `openerTabId`'s address bar. See `PendingAddressBarTab`.
    func noteAddressBarWillOpenNewTab(openerTabId: Int) {
        pendingAddressBarTab = PendingAddressBarTab(openerTabId: openerTabId,
                                                    requestedAt: Date())
    }

    /// Consumes the pending address-bar request when `openerTabId` matches.
    /// The arrival is immediate in practice; the window only bounds a request
    /// whose tab never showed up (navigation blocked, Space rule re-homed it).
    private func consumeAddressBarNewTab(openerTabId: Int) -> Bool {
        guard let pending = pendingAddressBarTab,
              pending.openerTabId == openerTabId else { return false }
        pendingAddressBarTab = nil
        return Date().timeIntervalSince(pending.requestedAt) < Self.addressBarNewTabWindowSeconds
    }

    private static let addressBarNewTabWindowSeconds: TimeInterval = 5

    /// Creation context of each presented peek tab (keyed by the peek tab's
    /// guid), kept so `expandPeekIntoTab` places the tab exactly where a
    /// normal arrival would have.
    private var presentedPeekContexts: [Int: NativeTabCreationContext] = [:]

    /// A `_blank` popup that never navigates (`window.open('')`) becomes a
    /// normal tab after this long.
    private static let peekDecisionTimeoutSeconds: TimeInterval = 3

    private static func isUsablePeekDecisionURL(_ url: String) -> Bool {
        !url.isEmpty && url != "about:blank"
    }

    /// Safety net behind the `closeTab` opener branch: whenever a peek's
    /// opener leaves `tabs` for ANY reason (close, tear-off to another
    /// window, cross-Space move), its peek must go with it — never leave an
    /// orphan panel behind. Subscribed once, lazily, on first peek present.
    private var peekOpenerWatch: AnyCancellable?
    private func installPeekOpenerWatchIfNeeded() {
        guard peekOpenerWatch == nil else { return }
        peekOpenerWatch = $tabs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabs in
                guard let self, !self.peekState.peeksByOpener.isEmpty else { return }
                let liveTabIds = Set(tabs.map(\.guid))
                for openerTabId in self.peekState.peeksByOpener.keys
                where !liveTabIds.contains(openerTabId) {
                    AppLogInfo("👀 [Peek] opener \(openerTabId) left the tab list — closing its peek")
                    self.closePeek(forOpener: openerTabId, reason: .openerClosed)
                }
            }
    }

    /// Whether a new foreground tab that `openerTabId` opens for `urlString`
    /// opens in the Peek panel on its own: the automatic path of
    /// `maybeDivertPeekCandidate` and `resolvePeekCandidate`, answered before
    /// the tab exists. Chromium asks as it creates such a tab and keeps its
    /// first load in this window when the answer is yes, because the Peek is
    /// marked only after that load has started. Keep in step with those two.
    func opensAutoPeek(forLinkFrom openerTabId: Int, urlString: String) -> Bool {
        let isAgentSpaceWindow = MainActor.assumeIsolated {
            AgentSpaceManager.shared.isAgentSpace(spaceId)
        }
        guard !isIncognito, !isAgentSpaceWindow, !layoutMode.isTraditional,
              PhiPreferences.GeneralSettings.peekViewEnabled.loadValue(),
              PhiPreferences.GeneralSettings.autoPeekViewEnabled.loadValue(),
              let boundURLString = boundURLStringForPeekOpener(openerTabId) else { return false }
        let scheme = URL(string: urlString)?.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return false }
        return autoPeeksLink(boundURLString: boundURLString, targetURLString: urlString)
    }

    /// The site rule of the automatic Peek: a link leaving the bound row's
    /// site peeks; one staying on it peeks only while the same-site option
    /// is on. Shared by `opensAutoPeek` and `resolvePeekCandidate`.
    private func autoPeeksLink(boundURLString: String, targetURLString: String) -> Bool {
        PhiPreferences.GeneralSettings.autoPeekSameSiteLinksEnabled.loadValue()
            || !peekIsSameSite(boundURLString, targetURLString)
    }

    /// Diverts a freshly arrived Chromium tab into the Peek pipeline when it
    /// is a foreground link child of a bookmark- or pinned-bound opener.
    /// Returns true when the tab was taken over (kept out of `tabs`).
    private func maybeDivertPeekCandidate(_ tab: Tab, context: NativeTabCreationContext?) -> Bool {
        // Consume before the kind and preference gates: a typed arrival must
        // not leave a stale claim that suppresses the next genuine link.
        let isAddressBarArrival = context?.openerTabId.map {
            consumeAddressBarNewTab(openerTabId: $0)
        } ?? false
        // Tab arrivals are delivered on the main queue by EventBus;
        // assumeIsolated mirrors the focuseTab pattern.
        let isAgentSpaceWindow = MainActor.assumeIsolated {
            AgentSpaceManager.shared.isAgentSpace(spaceId)
        }
        guard !isIncognito, !isAgentSpaceWindow,
              PhiPreferences.GeneralSettings.peekViewEnabled.loadValue() else { return false }
        if divertExplicitPeekIfRequested(tab, context: context) {
            return true
        }
        // Peek is a sidebar-layout feature: the traditional (Comfortable)
        // layout opens everything as normal tabs. The explicit context-menu
        // path above is likewise sidebar-only — Comfortable hides the menu
        // item, and openLinkAsPeek degrades to a plain new tab as backstop.
        guard !layoutMode.isTraditional else { return false }
        // The automatic bound-opener diversion has its own sub-toggle; the
        // explicit path above answers to the master gate alone.
        guard PhiPreferences.GeneralSettings.autoPeekViewEnabled.loadValue() else { return false }
        guard let context,
              context.creationKind == .linkForeground,
              let openerTabId = context.openerTabId else { return false }
        // A marker-carrying arrival (AI chat, group seed, bookmark/pinned
        // rebind) is never a peek candidate.
        if let customGuid = tab.guidInLocalDB, !customGuid.isEmpty { return false }
        // An address-bar submission from a bound row asked for a plain new
        // tab; Chromium just reports it like a link child. Never peek it.
        if isAddressBarArrival {
            AppLogInfo("👀 [Peek] tabId=\(tab.guid) is an address-bar new tab from opener=\(openerTabId) — not a candidate")
            return false
        }
        guard let boundURLString = boundURLStringForPeekOpener(openerTabId) else { return false }

        // A peek candidate never shows the native crash page (AI-chat rule).
        _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)

        // Two children arrived back-to-back: resolve the old candidate as a
        // normal tab, then track the new one.
        if peekCandidate != nil {
            finishPeekCandidate(adopt: true)
        }

        var candidate = PeekCandidate(tab: tab,
                                      context: context,
                                      openerTabId: openerTabId,
                                      boundURLString: boundURLString,
                                      forcePresent: false,
                                      urlCancellable: nil,
                                      timeoutWorkItem: nil)

        if let url = tab.url, Self.isUsablePeekDecisionURL(url) {
            // Browser-initiated arrivals (the cross-domain throttle's re-homed
            // tab) carry their URL at insert. Decide on the next main turn —
            // this path runs inside Chromium's tab-strip callback stack.
            peekCandidate = candidate
            AppLogInfo("👀 [Peek] candidate tabId=\(tab.guid) opener=\(openerTabId) url=\(url)")
            DispatchQueue.main.async { [weak self] in
                self?.resolvePeekCandidate(targetURLString: url)
            }
            return true
        }

        AppLogInfo("👀 [Peek] candidate tabId=\(tab.guid) opener=\(openerTabId) awaiting first URL")
        candidate.urlCancellable = tab.$url
            .receive(on: DispatchQueue.main)
            .compactMap { $0 }
            .filter { Self.isUsablePeekDecisionURL($0) }
            .first()
            .sink { [weak self] url in
                self?.resolvePeekCandidate(targetURLString: url)
            }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.peekCandidate?.tab.guid == tab.guid else { return }
            AppLogInfo("👀 [Peek] candidate tabId=\(tab.guid) produced no URL — adopting as a normal tab")
            self.finishPeekCandidate(adopt: true)
        }
        candidate.timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.peekDecisionTimeoutSeconds,
                                      execute: timeout)
        peekCandidate = candidate
        return true
    }

    /// Consumes a pending context-menu "Open Link in Peek View" request when
    /// `tab` is its echo (the tab we created for the requested URL). Explicit
    /// intent: no layout, binding, or same-site conditions apply.
    private func divertExplicitPeekIfRequested(_ tab: Tab,
                                               context: NativeTabCreationContext?) -> Bool {
        guard let pending = pendingExplicitPeek else { return false }
        guard Date().timeIntervalSince(pending.requestedAt) < 10 else {
            pendingExplicitPeek = nil
            return false
        }
        guard (tab.guidInLocalDB ?? "").isEmpty,
              let url = tab.url,
              Self.peekURLsMatch(url, pending.urlString) else { return false }
        pendingExplicitPeek = nil
        guard tabs.contains(where: { $0.guid == pending.openerTabId }) else {
            // Source tab vanished between request and echo — plain new tab.
            return false
        }
        _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)
        if peekCandidate != nil {
            finishPeekCandidate(adopt: true)
        }
        peekCandidate = PeekCandidate(tab: tab,
                                      context: context,
                                      openerTabId: pending.openerTabId,
                                      boundURLString: pending.urlString,
                                      forcePresent: true,
                                      urlCancellable: nil,
                                      timeoutWorkItem: nil)
        AppLogInfo("👀 [Peek] explicit candidate tabId=\(tab.guid) opener=\(pending.openerTabId) url=\(url)")
        DispatchQueue.main.async { [weak self] in
            self?.resolvePeekCandidate(targetURLString: url)
        }
        return true
    }

    /// Right-click "Open Link in Peek View" (from the Chromium context
    /// menu). Opens `urlString` in a peek bound to `sourceTabId` — any
    /// non-split tab, in the sidebar layouts, while the Peek feature toggle
    /// is on. Degrades to a plain new tab when the source is gone or
    /// unsupported. The traditional (Comfortable) layout and the disabled
    /// toggle both hide the menu item (Chromium asks via
    /// `isPeekLinkSurfaceEnabled`); the guards here are the skew backstop.
    func openLinkAsPeek(urlString: String, sourceTabId: Int) {
        // A link inside a peek peeks from that peek's opener: presentPeek's
        // one-peek-per-opener rule then replaces the current peek with it.
        // A split pane is an opener too — its peek covers the whole split.
        let openerTabId = peekState.openerTabId(forPeekTabId: sourceTabId) ?? sourceTabId
        guard !isIncognito, !layoutMode.isTraditional,
              PhiPreferences.GeneralSettings.peekViewEnabled.loadValue(),
              tabs.contains(where: { $0.guid == openerTabId }) else {
            createTab(urlString)
            return
        }
        pendingExplicitPeek = PendingExplicitPeek(urlString: urlString,
                                                  openerTabId: openerTabId,
                                                  requestedAt: Date())
        // Explicit "peek it HERE" intent outranks Space URL routing — use the
        // one-shot routing bypass so a rule-matching link is not re-homed to
        // its Space (automatic peeks keep normal routing precedence). The
        // foreground open mirrors the automatic flow: the tab arrives
        // Chromium-active (VISIBLE), presentPeek hands active back to the
        // opener under the pending-split-partner visibility exemption.
        ChromiumLauncher.sharedInstance().bridge?
            .openTabBypassingSpaceRouting(withUrl: urlString,
                                          windowId: Int64(windowId),
                                          activateWindow: true)
    }

    /// GURL-normalized specs compare equal in practice; tolerate a trailing
    /// slash difference as a cushion.
    private static func peekURLsMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let trim: (String) -> String = { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        return trim(a) == trim(b)
    }

    /// Resolves the bound URL of a peek-eligible opener: a live tab whose
    /// `guidInLocalDB` belongs to a bookmark or a pinned record. Returns nil
    /// when the opener is not bound that way (normal tab behavior applies).
    private func boundURLStringForPeekOpener(_ openerTabId: Int) -> String? {
        guard let opener = tabs.first(where: { $0.guid == openerTabId }) else { return nil }
        return boundRecordURLString(for: opener)
    }

    /// The stored URL of the sidebar record `tab` is bound to — a bookmark
    /// row or a pinned tab — or nil for a plain tab. Split panes and the
    /// marker namespaces (AI chat, group seed, peek) are never bound this
    /// way: they carry no record guid by the time they are live.
    func boundRecordURLString(for tab: Tab) -> String? {
        guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty,
              !Self.isAIChatId(localGuid),
              !Self.isBookmarkGroupSeedGuid(localGuid) else { return nil }
        if let bookmark = bookmarkManager.bookmark(withGuid: localGuid),
           !bookmark.isFolder,
           let url = bookmark.url, !url.isEmpty {
            return url
        }
        if let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == localGuid }),
           let url = pinnedTab.pinnedUrl ?? pinnedTab.url, !url.isEmpty {
            return url
        }
        return nil
    }

    /// Whether an address-bar submission made while `tab` is focused must
    /// open a NEW tab instead of navigating `tab` itself. True in the
    /// vertical layouts for the bound tabs. A bookmark's tab or pinned tab
    /// navigated in place would bounce the load into a Peek (bookmark) or
    /// re-point the pinned row and its icon at whatever was typed. A Split
    /// Bookmark pane would load the typed URL past Space URL rules; a pane
    /// counts when its mark was pushed to Chromium, so the two agree. The
    /// traditional (Comfortable) layout has no Bookmark Tab or Split
    /// Bookmark and keeps plain same-tab navigation, pinned tabs included.
    func addressBarNavigationOpensNewTab(for tab: Tab) -> Bool {
        guard !layoutMode.isTraditional else { return false }
        return boundRecordURLString(for: tab) != nil
            || markedSplitBookmarkPaneWrappers[tab.guid] != nil
    }

    /// Completes the pending candidate's decision: same site (unless the
    /// same-site option is on) or non-web target → adopt as a normal tab;
    /// otherwise → present the Peek panel.
    /// Always entered on a clean main turn.
    private func resolvePeekCandidate(targetURLString: String) {
        guard let candidate = peekCandidate else { return }
        // Candidate settlement falsifies the tab-driven-close prediction the
        // ✕ on a sole opener may have armed: whatever the outcome below
        // (present or adopt), the window provably survives that close. Must
        // run before `peekCandidate` is cleared and independent of event
        // order — the queued close event can apply after this resolve, where
        // the presented-peek cleanup branch in `closeTab` returns without
        // any other cancellation signal firing. Idempotent when nothing is
        // armed.
        if let controller = windowController {
            controller.slot?.cancelTabDrivenClose(for: controller.spaceId)
        }
        candidate.urlCancellable?.cancel()
        candidate.timeoutWorkItem?.cancel()
        peekCandidate = nil

        // Explicit context-menu request: present unconditionally.
        if candidate.forcePresent {
            AppLogInfo("👀 [Peek] tabId=\(candidate.tab.guid) url=\(targetURLString) explicit — presenting peek")
            presentPeek(candidate.tab,
                        context: candidate.context,
                        openerTabId: candidate.openerTabId,
                        entryPoint: .explicit)
            return
        }

        // Peek previews web pages only; anything else keeps stock behavior.
        // The layout and auto-toggle re-checks cover a switch to traditional
        // layout or a flipped setting while the candidate was waiting for its
        // first URL.
        let scheme = URL(string: targetURLString)?.scheme?.lowercased() ?? ""
        let isWebURL = scheme == "http" || scheme == "https"
        if !isWebURL || layoutMode.isTraditional
            || !PhiPreferences.GeneralSettings.autoPeekViewEnabled.loadValue()
            || !autoPeeksLink(boundURLString: candidate.boundURLString, targetURLString: targetURLString) {
            AppLogInfo("👀 [Peek] tabId=\(candidate.tab.guid) url=\(targetURLString) adopting as normal tab")
            adoptPeekTabIntoStrip(candidate.tab, context: candidate.context, activate: true)
            return
        }
        AppLogInfo("👀 [Peek] tabId=\(candidate.tab.guid) url=\(targetURLString) auto — presenting peek")
        presentPeek(candidate.tab,
                    context: candidate.context,
                    openerTabId: candidate.openerTabId,
                    entryPoint: .auto)
    }

    /// Ends the pending candidate: cancels observation and either adopts the
    /// tab into the strip UI or drops all bookkeeping (tab already closing).
    private func finishPeekCandidate(adopt: Bool) {
        guard let candidate = peekCandidate else { return }
        // Settlement cancels the tab-driven-close prediction regardless of
        // outcome — same reasoning as `resolvePeekCandidate`.
        if let controller = windowController {
            controller.slot?.cancelTabDrivenClose(for: controller.spaceId)
        }
        candidate.urlCancellable?.cancel()
        candidate.timeoutWorkItem?.cancel()
        peekCandidate = nil
        if adopt {
            adoptPeekTabIntoStrip(candidate.tab, context: candidate.context, activate: true)
        }
    }

    /// Same-site test (registrable domain, eTLD+1) matching the predicate of
    /// Chromium's CrossDomainNewTabNavigationThrottle. Falls back to a host
    /// suffix comparison when the framework predates `isSameSiteForURL:url:`.
    private func peekIsSameSite(_ urlA: String, _ urlB: String) -> Bool {
        if let bridge = ChromiumLauncher.sharedInstance().bridge,
           bridge.responds(to: #selector(PhiChromiumBridgeProtocol.isSameSite(forURL:url:))) {
            return bridge.isSameSite(forURL: urlA, url: urlB)
        }
        guard let hostA = URL(string: urlA)?.host?.lowercased(),
              let hostB = URL(string: urlB)?.host?.lowercased() else { return false }
        return hostA == hostB
            || hostA.hasSuffix("." + hostB)
            || hostB.hasSuffix("." + hostA)
    }

    /// Presents `tab` in the Peek panel (the window controller observes
    /// `peekState`). One peek per opener tab: the same opener's previous
    /// peek tab is closed; other openers' peeks are untouched.
    /// `activatesOpener` is false only on the session-restore re-bind, where
    /// the snapshot's `activeTabId` is the focus authority.
    private func presentPeek(_ tab: Tab,
                             context: NativeTabCreationContext?,
                             openerTabId: Int,
                             activatesOpener: Bool = true,
                             entryPoint: PeekViewAnalytics.EntryPoint) {
        if let previous = peekState.peek(forOpener: openerTabId), previous.guid != tab.guid {
            MainActor.assumeIsolated {
                PeekViewAnalytics.ended(peekTabId: previous.guid, reason: .replaced)
            }
            presentedPeekContexts[previous.guid] = nil
            // Straight WebContentWrapper.close(), never Tab.close(): the peek
            // tab is not active on the Mac side and IDC_CLOSE_TAB would close
            // whatever Chromium considers active (see closeAIChatTab).
            DispatchQueue.main.async { previous.webContentWrapper?.close() }
        }
        presentedPeekContexts[tab.guid] = context
        // Keep the peek tab's WebContents painting while strip-active goes
        // back to the opener: TabsProxy's active-tab visibility path flips
        // the deactivated contents to OCCLUDED/HIDDEN, which would blank the
        // panel. The pending-split-partner marker is the existing "surfaced
        // outside the active slot" exemption that skips those flips. Cleared
        // in expandPeekIntoTab; tab close / window close auto-clear it.
        ChromiumLauncher.sharedInstance().bridge?
            .markPendingSplitPartner(withTabId: Int64(tab.guid),
                                     windowId: Int64(windowId))
        // Chromium-side marker: page commands (Reload, DevTools, find)
        // target the peeked page, and its link surfaces route back here
        // (nested Peek replaces this one; split view adopts it as a tab).
        if let wrapper = tab.webContentWrapper,
           wrapper.responds(to: #selector(WebContentWrapper.updateIsPeekSurface(_:))) {
            wrapper.updateIsPeekSurface(true)
        }
        stampPeekRestoreBinding(on: tab, openerTabId: openerTabId)
        installPeekOpenerWatchIfNeeded()
        peekState.present(tab, openerTabId: openerTabId)
        MainActor.assumeIsolated {
            PeekViewAnalytics.opened(peekTabId: tab.guid,
                                     entryPoint: entryPoint,
                                     openerKind: peekOpenerKind(openerTabId: openerTabId))
        }
        // Chromium foregrounded the new tab on insert; hand strip-active back
        // to the opener so tab-scoped commands keep targeting the visible
        // page. Deferred a turn (in-stack discipline).
        if activatesOpener, let opener = tabs.first(where: { $0.guid == openerTabId }) {
            DispatchQueue.main.async { opener.webContentWrapper?.setAsActiveTab() }
        }
    }

    /// Persists the opener binding of the peek `tab` for session restore:
    /// the markers ride Chromium's session commands and come back as the
    /// restored tabs' customGuid (see peekTabGuidPrefix). Bookmark/pinned
    /// openers are addressed by their stable record guid; an unbound opener
    /// — a normal tab, or a pane of a split that is not pinned — gets a
    /// paired one-shot marker of its own, reused across peek replacements.
    func stampPeekRestoreBinding(on tab: Tab, openerTabId: Int) {
        guard let opener = tabs.first(where: { $0.guid == openerTabId }) else { return }
        var openerKey: String?
        if let localGuid = opener.guidInLocalDB, !localGuid.isEmpty {
            if !Self.isAIChatId(localGuid) {
                openerKey = localGuid
            }
        } else {
            let pairKey = Self.peekOpenerGuidPrefix + UUID().uuidString
            opener.guidInLocalDB = pairKey
            opener.webContentWrapper?.updateTabCustomValue(pairKey)
            openerKey = pairKey
        }
        guard let openerKey else { return }
        let marker = Self.peekTabGuidPrefix + openerKey
        if tab.guidInLocalDB != marker {
            tab.guidInLocalDB = marker
            tab.webContentWrapper?.updateTabCustomValue(marker)
        }
        AppLogInfo("👀 [Peek] restore binding stamped: peek=\(tab.guid) openerKey=\(openerKey)")
    }

    /// Re-binds a restored peek tab (identified by its `peekTabGuidPrefix`
    /// customGuid) to its live opener, a split pane included: the split is
    /// replayed before this runs. Entered deferred, on a clean main turn —
    /// never from the restore replay stack (presentPeek reaches the bridge
    /// synchronously). Falls back to adopting the page as a plain tab when
    /// the opener is gone, already carrying a peek, or Peek is unavailable
    /// — the restored page must never die with its marker. The snapshot's
    /// `activeTabId` stays the focus authority (`activatesOpener: false`).
    private func presentRestoredPeek(_ tab: Tab,
                                     context: NativeTabCreationContext?,
                                     openerTabId: Int) {
        guard PhiPreferences.GeneralSettings.peekViewEnabled.loadValue(),
              !layoutMode.isTraditional,
              tabs.contains(where: { $0.guid == openerTabId }),
              peekState.peek(forOpener: openerTabId) == nil else {
            AppLogInfo("👀 [Peek] restored peek tabId=\(tab.guid) cannot re-bind to opener=\(openerTabId) — adopting as a normal tab")
            if peekState.peek(forOpener: openerTabId) == nil {
                // Not stripped when another live peek still claims the
                // opener — the marker is that peek's restore binding.
                clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
            }
            adoptPeekTabIntoStrip(tab, context: context, activate: false)
            return
        }
        presentPeek(tab,
                    context: context,
                    openerTabId: openerTabId,
                    activatesOpener: false,
                    entryPoint: .restored)
    }

    /// Adopts an off-strip peek/candidate tab into the regular tab list —
    /// the same sequence `handleNewTabFromChromium` runs for a normal
    /// arrival (the tab is already a live Chromium strip tab).
    /// `atNewTabPosition` places it where new tabs open instead of by its
    /// link placement.
    private func adoptPeekTabIntoStrip(_ tab: Tab,
                                       context: NativeTabCreationContext?,
                                       activate: Bool,
                                       atNewTabPosition: Bool = false) {
        guard !tabs.contains(where: { $0.guid == tab.guid }) else { return }
        // Backstop for titles emitted before the peek routing above existed
        // in updateTabTitle: seed from the wrapper so the adopted tab never
        // shows an empty name.
        if tab.title.isEmpty,
           let wrapperTitle = tab.webContentWrapper?.title, !wrapperTitle.isEmpty {
            tab.title = wrapperTitle
        }
        // Leaving the peek surface: restore the normal link-open surfaces
        // (split / peek context items, Option-click split) for this tab.
        if let wrapper = tab.webContentWrapper,
           wrapper.responds(to: #selector(WebContentWrapper.updateIsPeekSurface(_:))) {
            wrapper.updateIsPeekSurface(false)
        }
        // Drop the restore-binding marker: an adopted tab is a plain tab on
        // the next restore (and the cross-domain throttle must not treat it
        // as bound).
        if Self.isPeekTabGuid(tab.guidInLocalDB) {
            tab.guidInLocalDB = nil
            tab.webContentWrapper?.updateTabCustomValue("")
        }
        let hiddenOpenerTabIds = hiddenPinnedOrBookmarkTabIds()
        if !atNewTabPosition {
            preseedHiddenOpenerInsertionIfNeeded(tab: tab,
                                                 context: context,
                                                 hiddenOpenerTabIds: hiddenOpenerTabIds)
        }
        // Any adoption falsifies the tab-driven-close prediction: a tab is
        // joining the strip, so the window provably survives the close that
        // armed it. Deliberately unconditional, unlike the emptied-strip
        // check in `handleNewTabFromChromium`: the closing opener may still
        // sit in `tabs` here — synchronous adoption inside `closeTab`, or an
        // async candidate resolve (URL arrival, decision timeout) landing
        // between the ✕ arming the marker and the close event applying — so
        // an empty-list check would miss exactly the orderings that need
        // cancelling. Idempotent when nothing is armed.
        if let controller = windowController {
            controller.slot?.cancelTabDrivenClose(for: controller.spaceId)
        }
        tabs.append(tab)
        if let bufferedCrash = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid) {
            tab.crashState = bufferedCrash
        }
        drainPendingGroupClaim(for: tab)
        nativeRelationGraph.applyOptimisticCreation(tabId: tab.guid, context: context)
        if atNewTabPosition {
            placeAtNewTabPosition(tab)
        } else {
            placeArrivedTabInNormalOrder(tab,
                                         context: context,
                                         hiddenOpenerTabIds: hiddenOpenerTabIds,
                                         visibleNormalTabIds: normalTabs.map(\.guid))
        }
        if activate {
            MainActor.assumeIsolated { focuseTab(tab) }
            DispatchQueue.main.async { tab.webContentWrapper?.setAsActiveTab() }
        }
    }

    /// Analytics classification of a peek's opener. A normal opener carrying
    /// its restore-pair marker still reads as `normal` — the marker matches
    /// no bookmark or pinned record.
    private func peekOpenerKind(openerTabId: Int) -> PeekViewAnalytics.OpenerKind {
        guard let localGuid = tabs.first(where: { $0.guid == openerTabId })?.guidInLocalDB,
              !localGuid.isEmpty else { return .normal }
        if pinnedTabs.contains(where: { $0.guidInLocalDB == localGuid }) { return .pinned }
        if bookmarkManager.bookmark(withGuid: localGuid) != nil { return .bookmark }
        return .normal
    }

    /// Strips a normal opener's paired restore-binding marker once its peek
    /// is gone. Record-guid openers (bookmark/pinned) keep their guid — it
    /// belongs to the record, not the peek.
    private func clearPeekOpenerMarkerIfNeeded(openerTabId: Int) {
        guard let opener = tabs.first(where: { $0.guid == openerTabId }),
              Self.isPeekOpenerGuid(opener.guidInLocalDB) else { return }
        opener.guidInLocalDB = nil
        opener.webContentWrapper?.updateTabCustomValue("")
    }

    /// Closes one opener's peek: the panel (if showing it) and the
    /// underlying tab. `reason` is the analytics attribution — `.closed` is
    /// user intent (X button, Esc, Cmd-W, Back/Forward, click outside,
    /// sidebar badge/indicator); the opener-lifecycle paths pass
    /// `.openerClosed`.
    func closePeek(forOpener openerTabId: Int,
                   reason: PeekViewAnalytics.EndReason = .closed) {
        guard let tab = peekState.peek(forOpener: openerTabId) else { return }
        sessionWindowController?.peekPanelControllerIfLoaded?.prepareToClose(tabId: tab.guid)
        MainActor.assumeIsolated {
            PeekViewAnalytics.ended(peekTabId: tab.guid, reason: reason)
        }
        presentedPeekContexts[tab.guid] = nil
        peekState.removePeek(forOpener: openerTabId)
        clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
        // A reader over the peek covers a card that is going away.
        closeReaderOverlay(forOrigin: tab.guid)
        cancelPendingReaderOverlay(forOrigin: tab.guid)
        // User-initiated AppKit context — safe to close synchronously; same
        // WebContentWrapper.close() rule as presentPeek.
        tab.webContentWrapper?.close()
    }

    /// `closePeek(forOpener:)` addressed by the peek tab itself (the panel
    /// knows its hosted tab, not the opener).
    func closePeek(peekTabId: Int) {
        guard let openerTabId = peekState.openerTabId(forPeekTabId: peekTabId) else { return }
        closePeek(forOpener: openerTabId)
    }

    /// Address-bar navigation targeting `openerTabId` while it carries a
    /// peek: the typed URL replaces the opener's page, never the peek's.
    /// The panel focuses the peek's WebContents on present, so a
    /// `.currentTab` omnibox disposition would land the navigation in the
    /// peek — re-assert the opener as Chromium-active first, then close the
    /// peek while it is no longer active (same rule as presentPeek).
    func closePeekForAddressBarNavigation(openerTabId: Int) {
        guard peekState.peek(forOpener: openerTabId) != nil else { return }
        AppLogInfo("👀 [Peek] address-bar navigation on opener=\(openerTabId) — closing its peek")
        tabs.first(where: { $0.guid == openerTabId })?.webContentWrapper?.setAsActiveTab()
        closePeek(forOpener: openerTabId)
    }

    /// Back/Forward (toolbar buttons, menu items, shortcuts) while the
    /// focused tab carries a peek: the command reads as "leave the preview",
    /// so the peek closes and the navigation is consumed — never applied to
    /// the opener's history invisibly beneath the panel. Returns true when a
    /// peek was closed and the caller must skip the navigation.
    func closePeekForBackForwardNavigation() -> Bool {
        guard let openerTabId = visiblePeek(focusingTab: focusingTab)?.openerTabId else { return false }
        AppLogInfo("👀 [Peek] back/forward on opener=\(openerTabId) — closing its peek")
        closePeek(forOpener: openerTabId)
        return true
    }

    /// Converts a presented peek into a regular tab ("Open as Tab").
    func expandPeekIntoTab(peekTabId: Int) {
        guard let openerTabId = peekState.openerTabId(forPeekTabId: peekTabId),
              let tab = peekState.peek(forOpener: openerTabId) else { return }
        sessionWindowController?.peekPanelControllerIfLoaded?.prepareToExpand(tabId: tab.guid)
        MainActor.assumeIsolated {
            PeekViewAnalytics.ended(peekTabId: tab.guid, reason: .openedAsTab)
        }
        let context = presentedPeekContexts.removeValue(forKey: tab.guid)
        peekState.removePeek(forOpener: openerTabId)
        clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
        // Hand visibility management back to the normal active-tab path —
        // the marker never auto-clears for a tab that stays in the strip.
        ChromiumLauncher.sharedInstance().bridge?
            .clearPendingSplitPartner(withTabId: Int64(tab.guid),
                                      windowId: Int64(windowId))
        adoptPeekTabIntoStrip(tab, context: context, activate: true, atNewTabPosition: true)
    }

    /// Forms a vertical split between a presented peek and its bound
    /// opener (opener left, peek right), mirroring formSplitFromBookmark's
    /// attached-and-distinct path: both tabs are normalized into plain tabs
    /// first so the split inherits no bookmark/pinned binding. An opener
    /// already in a split is duplicated instead (see below). Falls back to a
    /// plain expansion when the opener is gone.
    func openPeekAsSplitWithOpener(peekTabId: Int) {
        guard let openerTabId = peekState.openerTabId(forPeekTabId: peekTabId),
              let peekTab = peekState.peek(forOpener: openerTabId) else { return }
        guard let opener = tabs.first(where: { $0.guid == openerTabId }) else {
            expandPeekIntoTab(peekTabId: peekTabId)
            return
        }
        // An opener already in a split stays there: a duplicate of it (a
        // fresh tab on its URL, as "Duplicate Tab" does) pairs with the peek
        // page instead, as a new split tab.
        if splitGroup(forTabId: openerTabId) != nil {
            var paired = false
            if let openerURL = opener.url, !openerURL.isEmpty {
                paired = MainActor.assumeIsolated {
                    openOverlaySurfaceAsSplit(surfaceTabId: peekTabId,
                                              partnerURL: openerURL,
                                              newTabSlot: .left)
                }
            }
            if !paired {
                expandPeekIntoTab(peekTabId: peekTabId)
            }
            return
        }
        MainActor.assumeIsolated {
            PeekViewAnalytics.ended(peekTabId: peekTab.guid, reason: .openedAsSplit)
        }
        let context = presentedPeekContexts.removeValue(forKey: peekTab.guid)
        peekState.removePeek(forOpener: openerTabId)  // Panel dismisses via the window-controller sink.
        clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
        // No manual clearPendingSplitPartner here: TabsProxy::CreateSplit
        // consumes the visibility marker and flips both panes VISIBLE.
        adoptPeekTabIntoStrip(peekTab, context: context, activate: false)
        makeTabNormalOpened(tabId: openerTabId)
        createSplit(leftTabId: openerTabId, rightTabId: peekTab.guid, layout: .vertical)
    }

    /// Turns a floating surface — a peek, or a reader overlay — into a
    /// regular tab paired with a new tab on `partnerURL` as a split, through
    /// the same new-tab-as-split path a strip tab uses. Serves "Open Link in
    /// Split View" (context menu or Option-click) from inside the surface,
    /// and the peek's "Open as Split View" when its opener is already in a
    /// split (the partner is then a duplicate of the opener, on the left).
    /// Returns false when `surfaceTabId` is no presented surface.
    @MainActor
    func openOverlaySurfaceAsSplit(surfaceTabId: Int,
                                   partnerURL: String,
                                   newTabSlot: SplitSlot = .right) -> Bool {
        let surface: Tab
        let context: NativeTabCreationContext?
        if let openerTabId = peekState.openerTabId(forPeekTabId: surfaceTabId),
           let peekTab = peekState.peek(forOpener: openerTabId) {
            PeekViewAnalytics.ended(peekTabId: peekTab.guid, reason: .openedAsSplit)
            context = presentedPeekContexts.removeValue(forKey: peekTab.guid)
            peekState.removePeek(forOpener: openerTabId)  // Panel dismisses via the window-controller sink.
            clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
            surface = peekTab
        } else if let originTabId = readerOverlayState.originTabId(forReaderTabId: surfaceTabId),
                  let readerTab = readerOverlayState.reader(forOrigin: originTabId) {
            context = presentedReaderOverlayContexts.removeValue(forKey: readerTab.guid)
            readerOverlayNavigationWatches[readerTab.guid] = nil
            readerOverlayState.removeReader(forOrigin: originTabId)
            surface = readerTab
        } else {
            return false
        }
        AppLogInfo("👀 [Peek] surface tabId=\(surface.guid) opened as split with \(partnerURL)")
        // The surface keeps its pending-split-partner mark: it must keep
        // painting until the split forms, and openNewTabAsSplit re-arms the
        // mark with its own timeout. Not activated — the link's new tab
        // takes focus and the split forms around it.
        adoptPeekTabIntoStrip(surface, context: context, activate: false)
        if !openNewTabAsSplit(partnerTabId: surface.guid,
                              newTabSlot: newTabSlot,
                              partnerNavigateURL: partnerURL) {
            // No split coming: the adopted tab is plain now — hand its
            // visibility back to the active-tab path and show it.
            ChromiumLauncher.sharedInstance().bridge?
                .clearPendingSplitPartner(withTabId: Int64(surface.guid),
                                          windowId: Int64(windowId))
            focuseTab(surface)
            DispatchQueue.main.async { surface.webContentWrapper?.setAsActiveTab() }
        }
        return true
    }

    /// Peek exists only in the sidebar layouts: entering the traditional
    /// (horizontal-tab) layout converts every live peek into a regular tab
    /// and resolves a pending candidate the same way.
    func adoptPeekOnTraditionalLayoutIfNeeded() {
        guard layoutMode.isTraditional else { return }
        adoptAllPeeksIntoTabs()
    }

    /// The Peek feature toggle (Settings › General): turning it off converts
    /// every live peek into a regular tab and resolves a pending candidate
    /// the same way, so no orphan panel outlives the setting.
    func adoptPeeksOnFeatureDisabledIfNeeded() {
        guard !PhiPreferences.GeneralSettings.peekViewEnabled.loadValue() else { return }
        adoptAllPeeksIntoTabs()
    }

    private func adoptAllPeeksIntoTabs() {
        finishPeekCandidate(adopt: true)
        for tab in Array(peekState.peeksByOpener.values) {
            expandPeekIntoTab(peekTabId: tab.guid)
        }
    }

    /// Window teardown: drop all peek bookkeeping without closing wrappers —
    /// Chromium tears the strip down with the window.
    func teardownPeekForWindowClose() {
        finishPeekCandidate(adopt: false)
        pendingExplicitPeek = nil
        pendingAddressBarTab = nil
        presentedPeekContexts.removeAll()
        peekState.clear()
    }

    // MARK: - Reader View overlay

    /// Reader-open requests relayed to the reader extension and not yet
    /// answered, keyed by the origin tab id. The extension answers by
    /// creating a tab on its reading surface; the arrival is diverted into
    /// the overlay only when its `tab=` fragment names a pending origin, so
    /// a session-restored reader page (whose stale tab id could collide with
    /// a live one) can never hijack an unrelated tab. Entries die with the
    /// TTL below, a refusal report, or the origin closing.
    private var pendingReaderOverlayOrigins: [Int: Date] = [:]

    /// A reader-open answer arriving later than this belongs to a request
    /// the user has forgotten about (extraction budgets are a few seconds).
    private static let readerOverlayOpenTTLSeconds: TimeInterval = 30

    /// The "preparing" toast standing in for each in-flight reader-open,
    /// keyed by the origin tab id, so settling the request can take it
    /// down. Shown the moment the request goes out: the reader surface or
    /// the refusal toast is what replaces it.
    private var pendingReaderOverlayToasts: [Int: UUID] = [:]

    /// Creation context of each presented reader-surface tab (keyed by the
    /// surface tab's guid), kept so adopting it into the strip (link click
    /// inside the reader) places the tab where a normal arrival would have.
    private var presentedReaderOverlayContexts: [Int: NativeTabCreationContext] = [:]

    /// Per-surface-tab URL watch: the reader page's links are plain links,
    /// so a click navigates the surface tab away from `reader.html` — the
    /// overlay then adopts it into the strip as a normal tab instead of
    /// showing an arbitrary site inside the reader panel.
    private var readerOverlayNavigationWatches: [Int: AnyCancellable] = [:]

    /// Safety net mirroring `installPeekOpenerWatchIfNeeded`: whenever an
    /// origin leaves `tabs` for ANY reason (close, tear-off, cross-Space
    /// move) — or, for a peek origin, stops being a presented peek — its
    /// reader overlay must go with it.
    private var readerOverlayOriginWatch: AnyCancellable?
    private func installReaderOverlayOriginWatchIfNeeded() {
        guard readerOverlayOriginWatch == nil else { return }
        // Judged against current state on the main turn, not the emitted
        // values: "Open as Tab" removes the peek before adopting it into
        // `tabs`, and the reader must survive that hand-over.
        readerOverlayOriginWatch = $tabs.map { _ in () }
            .merge(with: peekState.$peeksByOpener.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, !self.readerOverlayState.readersByOrigin.isEmpty else { return }
                for originTabId in self.readerOverlayState.readersByOrigin.keys
                where !self.isLiveReaderOverlayOrigin(originTabId) {
                    AppLogInfo("📖 [ReaderOverlay] origin \(originTabId) left the tab list — closing its reader")
                    self.closeReaderOverlay(forOrigin: originTabId)
                }
            }
    }

    /// A reader overlay's origin is a strip tab, or the page a presented
    /// peek is showing — the reader then covers the peek card.
    func isLiveReaderOverlayOrigin(_ originTabId: Int) -> Bool {
        tabs.contains(where: { $0.guid == originTabId })
            || peekState.peekTab(withId: originTabId) != nil
    }

    /// The page that page-scoped commands act on — Reload, Bookmark, Share,
    /// Save to Folio, Copy URL, full-page screenshot, and the address-bar
    /// omnibox (Cmd+L prefills, selects and navigates this page's URL): the
    /// peek on screen in front of `focusingTab`, else `focusingTab` itself.
    /// A peek's tab is never the focused strip tab (its opener stays focused
    /// beneath the panel), so a command that reads `focusingTab` directly
    /// acts on the page hidden behind the panel. Every native handler of
    /// such a command resolves its tab here; Chromium's own page commands
    /// (Reload, Stop, Zoom, Print, Save Page, View Source, DevTools, Find)
    /// get the same answer from the presented-peek marker the panel keeps
    /// for them (`WebContentWrapper.updateIsPeekPresented`). Toolbar
    /// controls that describe the strip tab (the address bar's reload
    /// button) are not page commands and keep acting on `focusingTab`.
    var pageCommandTarget: Tab? {
        pageCommandTarget(focusingTab: focusingTab)
    }

    func pageCommandTarget(focusingTab: Tab?) -> Tab? {
        visiblePeek(focusingTab: focusingTab)?.tab ?? focusingTab
    }

    /// The tab Reader View commands (shortcut, View menu) act on: the page
    /// command target — unless the opener's own reader is up, which covers
    /// the peek and is what a toggle must close.
    func readerViewTarget(focusingTab: Tab?) -> Tab? {
        guard let focusingTab else { return nil }
        if readerOverlayState.reader(forOrigin: focusingTab.guid) != nil {
            return focusingTab
        }
        return pageCommandTarget(focusingTab: focusingTab)
    }

    /// The peek on screen for `focusingTab`: its own, else its split
    /// partner's — a peek covers its opener's whole split, so it stays up
    /// whichever pane is focused. The focused pane's own peek wins.
    func visiblePeek(focusingTab: Tab?) -> (openerTabId: Int, tab: Tab)? {
        Self.visiblePeek(focusingTab: focusingTab,
                         peeksByOpener: peekState.peeksByOpener,
                         splits: splits)
    }

    /// Value form for publisher pipelines (see `visibleReaderOverlays`).
    static func visiblePeek(focusingTab: Tab?,
                            peeksByOpener: [Int: Tab],
                            splits: [SplitGroup]) -> (openerTabId: Int, tab: Tab)? {
        guard let focusingTab else { return nil }
        if let tab = peeksByOpener[focusingTab.guid] {
            return (focusingTab.guid, tab)
        }
        guard let group = splits.first(where: { $0.contains(tabId: focusingTab.guid) }) else {
            return nil
        }
        for partnerTabId in group.otherTabIds(of: focusingTab.guid) {
            if let tab = peeksByOpener[partnerTabId] {
                return (partnerTabId, tab)
            }
        }
        return nil
    }

    /// The reader overlays on screen for `focusingTab`. A reader covers its
    /// origin's page: in a split, each pane's reader covers that pane and
    /// stays up whichever pane is focused. A peek sits in front of the whole
    /// page card, so while one is up only a reader over the peek shows —
    /// or, for a single tab, the opener's own reader, which covers the card
    /// peek included.
    func visibleReaderOverlays(focusingTab: Tab?) -> [Tab] {
        Self.visibleReaderOverlays(focusingTab: focusingTab,
                                   readersByOrigin: readerOverlayState.readersByOrigin,
                                   peeksByOpener: peekState.peeksByOpener,
                                   splits: splits)
    }

    /// Value form for publisher pipelines: `@Published` emits before the new
    /// value is stored, so a sink must judge the values it was handed, not
    /// read them back from the state.
    static func visibleReaderOverlays(focusingTab: Tab?,
                                      readersByOrigin: [Int: Tab],
                                      peeksByOpener: [Int: Tab],
                                      splits: [SplitGroup]) -> [Tab] {
        guard let focusingTab else { return [] }
        let group = splits.first(where: { $0.contains(tabId: focusingTab.guid) })
        if let peek = visiblePeek(focusingTab: focusingTab,
                                  peeksByOpener: peeksByOpener,
                                  splits: splits)?.tab {
            if group == nil, let reader = readersByOrigin[focusingTab.guid] {
                return [reader]
            }
            return readersByOrigin[peek.guid].map { [$0] } ?? []
        }
        guard let group else {
            return readersByOrigin[focusingTab.guid].map { [$0] } ?? []
        }
        return group.tabIds.compactMap { readersByOrigin[$0] }
    }

    /// Whether `readerTab`'s overlay should take keyboard focus when shown:
    /// it stands over the focused tab, or over the peek in front of it.
    func readerOverlayTakesFocus(_ readerTab: Tab) -> Bool {
        guard let originTabId = readerOverlayState.originTabId(forReaderTabId: readerTab.guid) else {
            return false
        }
        return originTabId == focusingTab?.guid
            || originTabId == visiblePeek(focusingTab: focusingTab)?.tab.guid
    }

    /// Records that a reader-open for `originTabId` is on its way to the
    /// extension, arming the arrival divert below and the "preparing"
    /// toast that covers the wait.
    func noteReaderOverlayRequested(forOrigin originTabId: Int) {
        pendingReaderOverlayOrigins[originTabId] = Date()
        showReaderOverlayPreparingToast(forOrigin: originTabId)
    }

    /// The origin tab a page-overlay surface URL is bound to: a reader
    /// surface (`reader.html#tab=`), the Mirage page the reader overlay
    /// hosts over that tab; nil for every other URL.
    static func pageOverlaySurfaceOriginTabId(_ urlString: String) -> Int? {
        ReaderExtensionBridge.originTabId(fromReaderPageURL: urlString)
    }

    private func showReaderOverlayPreparingToast(forOrigin originTabId: Int) {
        dismissReaderOverlayPreparingToast(forOrigin: originTabId)
        // Lives as long as the request itself: an open the extension never
        // answers expires with the TTL, and the toast with it.
        let toastId = showReaderToast(
            title: NSLocalizedString(
                "browser.readerView.preparing",
                value: "Preparing Reader View…",
                comment: "Reader View - Toast shown while the article is being extracted after the user asked to open Reader View"),
            duration: Self.readerOverlayOpenTTLSeconds,
            forOrigin: originTabId)
        pendingReaderOverlayToasts[originTabId] = toastId
    }

    /// Shows a Reader View toast about `originTabId`'s page. For a peek's
    /// page it goes to the peek panel: the window's own toasts sit beneath
    /// the peek card, out of sight.
    @discardableResult
    func showReaderToast(title: String,
                         duration: TimeInterval = OverlayToastCenter.defaultDuration,
                         forOrigin originTabId: Int) -> UUID? {
        let id = UUID()
        if peekState.peekTab(withId: originTabId) != nil,
           sessionWindowController?.peekPanelControllerIfLoaded?.showToast(
               id: id, message: title, shareURLs: [], duration: duration,
               tabId: originTabId) == true {
            return id
        }
        return OverlayToastCenter.shared.show(
            title: title, duration: duration, in: .windowId(windowId), id: id)
    }

    /// The request settled (answered, refused, expired, or its origin
    /// closed): the toast has nothing left to cover.
    private func dismissReaderOverlayPreparingToast(forOrigin originTabId: Int) {
        guard let toastId = pendingReaderOverlayToasts.removeValue(forKey: originTabId) else { return }
        OverlayToastCenter.shared.dismiss(id: toastId)
        sessionWindowController?.peekPanelControllerIfLoaded?.dismissToast(id: toastId)
    }

    /// Whether a reader-open for `originTabId` is still in flight — lets the
    /// entry points swallow a second press while extraction runs, instead of
    /// asking the extension for a duplicate surface.
    func hasPendingReaderOverlayRequest(forOrigin originTabId: Int) -> Bool {
        guard let requestedAt = pendingReaderOverlayOrigins[originTabId] else { return false }
        return Date().timeIntervalSince(requestedAt) < Self.readerOverlayOpenTTLSeconds
    }

    /// A refused open (`reader.state` inactive with an error) never creates
    /// a surface tab — disarm the divert.
    func cancelPendingReaderOverlay(forOrigin originTabId: Int) {
        pendingReaderOverlayOrigins.removeValue(forKey: originTabId)
        dismissReaderOverlayPreparingToast(forOrigin: originTabId)
    }

    /// A tab that arrived while a reader-open or a Library pane request was
    /// in flight but before its first URL was known. The reading surface
    /// tab is browser-initiated (`chrome.tabs.create`) and should carry its
    /// URL at insert, as the pane's tab does, but the divert must not
    /// silently degrade if it ever does not — the tab is held out of `tabs`
    /// until its first URL decides overlay, pane or normal tab (the peek
    /// candidate pattern).
    private struct ReaderOverlayCandidate {
        let tab: Tab
        let context: NativeTabCreationContext?
        var urlCancellable: AnyCancellable?
        var timeoutWorkItem: DispatchWorkItem?
    }
    private var readerOverlayCandidate: ReaderOverlayCandidate?

    /// Diverts a freshly arrived Chromium tab into the reader overlay when
    /// it is the reading surface the extension created for a pending
    /// reader-open, or into the Library's Folio pane when it is the library
    /// page the Library asked for. Returns true when the tab was taken over
    /// (kept out of `tabs`). A surface with no pending request (a
    /// session-restored surface tab) is closed by the resolve step;
    /// anything else continues as a normal tab.
    private func maybeDivertReaderOverlayTab(_ tab: Tab,
                                             context: NativeTabCreationContext?) -> Bool {
        if let url = tab.url, Self.isUsablePeekDecisionURL(url) {
            guard Self.pageOverlaySurfaceOriginTabId(url) != nil
                    || SaveForLaterService.libraryPaneToken(fromLibraryPageURL: url) != nil else {
                return false
            }
            _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)
            // Decide on the next main turn — this path runs inside
            // Chromium's tab-strip callback stack (peek rule).
            readerOverlayCandidate = ReaderOverlayCandidate(tab: tab,
                                                            context: context,
                                                            urlCancellable: nil,
                                                            timeoutWorkItem: nil)
            AppLogInfo("📖 [ReaderOverlay] candidate tabId=\(tab.guid) url=\(url)")
            DispatchQueue.main.async { [weak self] in
                self?.resolveReaderOverlayCandidate(urlString: url)
            }
            return true
        }

        // No URL yet: only hold the tab when a reader-open or a Library pane
        // request is actually in flight — everything else keeps stock
        // new-tab behavior.
        guard pendingReaderOverlayOrigins.contains(where: {
            Date().timeIntervalSince($0.value) < Self.readerOverlayOpenTTLSeconds
        }) || hasPendingLibraryPaneRequest else { return false }
        _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)
        if readerOverlayCandidate != nil {
            finishReaderOverlayCandidate(adopt: true)
        }
        var candidate = ReaderOverlayCandidate(tab: tab,
                                               context: context,
                                               urlCancellable: nil,
                                               timeoutWorkItem: nil)
        AppLogInfo("📖 [ReaderOverlay] candidate tabId=\(tab.guid) awaiting first URL")
        candidate.urlCancellable = tab.$url
            .receive(on: DispatchQueue.main)
            .compactMap { $0 }
            .filter { Self.isUsablePeekDecisionURL($0) }
            .first()
            .sink { [weak self] url in
                self?.resolveReaderOverlayCandidate(urlString: url)
            }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.readerOverlayCandidate?.tab.guid == tab.guid else { return }
            AppLogInfo("📖 [ReaderOverlay] candidate tabId=\(tab.guid) produced no URL — adopting as a normal tab")
            self.finishReaderOverlayCandidate(adopt: true)
        }
        candidate.timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.peekDecisionTimeoutSeconds,
                                      execute: timeout)
        readerOverlayCandidate = candidate
        return true
    }

    /// Completes the pending candidate's decision: the reading surface of a
    /// pending open → present the overlay; the library page of a pending
    /// Library pane request → the pane's tab; a surface with no request in
    /// flight → close it (a restored surface tab); anything else → adopt as
    /// a normal tab. Always entered on a clean main turn.
    private func resolveReaderOverlayCandidate(urlString: String) {
        guard let candidate = readerOverlayCandidate else { return }
        candidate.urlCancellable?.cancel()
        candidate.timeoutWorkItem?.cancel()
        readerOverlayCandidate = nil

        if let token = SaveForLaterService.libraryPaneToken(fromLibraryPageURL: urlString) {
            resolveLibraryPaneCandidate(candidate.tab, context: candidate.context, token: token)
            return
        }
        guard let originTabId = Self.pageOverlaySurfaceOriginTabId(urlString) else {
            // The held tab turned out not to be an overlay surface at all —
            // continue as a normal arrival.
            adoptPeekTabIntoStrip(candidate.tab, context: candidate.context, activate: true)
            return
        }
        dismissReaderOverlayPreparingToast(forOrigin: originTabId)
        guard let requestedAt = pendingReaderOverlayOrigins.removeValue(forKey: originTabId),
              Date().timeIntervalSince(requestedAt) < Self.readerOverlayOpenTTLSeconds,
              isLiveReaderOverlayOrigin(originTabId) else {
            // A reader surface with no open in flight: a session-restored or
            // reopened surface tab. The surface is transient — its article
            // cache died with the extension's session storage, and the
            // article page is restored as its own tab — so close it rather
            // than leaving a husk in the strip.
            AppLogInfo("📖 [ReaderOverlay] reader page tabId=\(candidate.tab.guid) has no pending open — closing restored surface tab")
            candidate.tab.webContentWrapper?.close()
            return
        }
        AppLogInfo("📖 [ReaderOverlay] tabId=\(candidate.tab.guid) presenting over origin=\(originTabId)")
        presentReaderOverlay(candidate.tab, context: candidate.context, originTabId: originTabId)
    }

    /// Ends the pending candidate: cancels observation and either adopts the
    /// tab into the strip UI or drops all bookkeeping (tab already closing).
    private func finishReaderOverlayCandidate(adopt: Bool) {
        guard let candidate = readerOverlayCandidate else { return }
        candidate.urlCancellable?.cancel()
        candidate.timeoutWorkItem?.cancel()
        readerOverlayCandidate = nil
        if adopt {
            adoptPeekTabIntoStrip(candidate.tab, context: candidate.context, activate: true)
        }
    }

    /// Presents `tab` in the reader overlay panel (the window controller
    /// observes `readerOverlayState`). One reader per origin tab: the same
    /// origin's previous surface is closed; other origins' are untouched.
    private func presentReaderOverlay(_ tab: Tab,
                                      context: NativeTabCreationContext?,
                                      originTabId: Int) {
        if let previous = readerOverlayState.reader(forOrigin: originTabId),
           previous.guid != tab.guid {
            presentedReaderOverlayContexts[previous.guid] = nil
            readerOverlayNavigationWatches[previous.guid] = nil
            // Straight WebContentWrapper.close(), never Tab.close(): the
            // surface tab is not active on the Mac side and IDC_CLOSE_TAB
            // would close whatever Chromium considers active (peek rule).
            DispatchQueue.main.async { previous.webContentWrapper?.close() }
        }
        presentedReaderOverlayContexts[tab.guid] = context
        // Keep the surface tab's WebContents painting while strip-active
        // goes back to the origin — same visibility exemption the peek
        // panel uses (see presentPeek).
        ChromiumLauncher.sharedInstance().bridge?
            .markPendingSplitPartner(withTabId: Int64(tab.guid),
                                     windowId: Int64(windowId))
        // Same Chromium-side marker as a peeked page: page commands target
        // the reader page, and split view adopts it as a tab. A nested Peek
        // from here has no strip opener and opens as a new tab instead.
        if let wrapper = tab.webContentWrapper,
           wrapper.responds(to: #selector(WebContentWrapper.updateIsPeekSurface(_:))) {
            wrapper.updateIsPeekSurface(true)
        }
        installReaderOverlayOriginWatchIfNeeded()
        installReaderOverlayNavigationWatch(for: tab)
        readerOverlayState.present(tab, originTabId: originTabId)
        // Chromium foregrounded the new tab on insert; hand strip-active
        // back to the origin so tab-scoped commands keep targeting it — for
        // a peek origin, to its opener, which holds strip-active while the
        // peek is up. Deferred a turn (in-stack discipline).
        let stripOriginTabId = peekState.openerTabId(forPeekTabId: originTabId) ?? originTabId
        if let origin = tabs.first(where: { $0.guid == stripOriginTabId }) {
            DispatchQueue.main.async { origin.webContentWrapper?.setAsActiveTab() }
        }
    }

    private func installReaderOverlayNavigationWatch(for tab: Tab) {
        let readerTabId = tab.guid
        readerOverlayNavigationWatches[readerTabId] = tab.$url
            .receive(on: DispatchQueue.main)
            .compactMap { $0 }
            .filter { url in
                !url.isEmpty && url != "about:blank"
                    && Self.pageOverlaySurfaceOriginTabId(url) == nil
            }
            .first()
            .sink { [weak self] _ in
                AppLogInfo("📖 [ReaderOverlay] surface tabId=\(readerTabId) navigated away — adopting as a normal tab")
                self?.expandReaderOverlayIntoTab(readerTabId: readerTabId)
            }
    }

    /// Converts a presented reader surface into a regular tab (a link
    /// clicked inside the reader page navigated the surface tab).
    func expandReaderOverlayIntoTab(readerTabId: Int) {
        guard let originTabId = readerOverlayState.originTabId(forReaderTabId: readerTabId),
              let tab = readerOverlayState.reader(forOrigin: originTabId) else { return }
        let context = presentedReaderOverlayContexts.removeValue(forKey: readerTabId)
        readerOverlayNavigationWatches[readerTabId] = nil
        readerOverlayState.removeReader(forOrigin: originTabId)
        // Hand visibility management back to the normal active-tab path —
        // the marker never auto-clears for a tab that stays in the strip.
        ChromiumLauncher.sharedInstance().bridge?
            .clearPendingSplitPartner(withTabId: Int64(tab.guid),
                                      windowId: Int64(windowId))
        adoptPeekTabIntoStrip(tab, context: context, activate: true)
    }

    /// Closes one origin's reader overlay: the panel (via the state sink)
    /// and the underlying surface tab.
    func closeReaderOverlay(forOrigin originTabId: Int) {
        guard let tab = readerOverlayState.reader(forOrigin: originTabId) else { return }
        presentedReaderOverlayContexts[tab.guid] = nil
        readerOverlayNavigationWatches[tab.guid] = nil
        readerOverlayState.removeReader(forOrigin: originTabId)
        // Same WebContentWrapper.close() rule as presentReaderOverlay.
        tab.webContentWrapper?.close()
    }

    /// `closeReaderOverlay(forOrigin:)` addressed by the surface tab itself
    /// (the panel knows its hosted tab, not the origin).
    func closeReaderOverlay(readerTabId: Int) {
        guard let originTabId = readerOverlayState.originTabId(forReaderTabId: readerTabId) else { return }
        closeReaderOverlay(forOrigin: originTabId)
    }

    /// Address-bar navigation targeting `originTabId` while it carries a
    /// reader overlay: the typed URL replaces the origin's page, never the
    /// reader's. The panel focuses the surface's WebContents on present, so
    /// a `.currentTab` omnibox disposition would land the navigation in the
    /// reader — re-assert the origin as Chromium-active first (peek rule).
    func closeReaderOverlayForAddressBarNavigation(originTabId: Int) {
        guard readerOverlayState.reader(forOrigin: originTabId) != nil else { return }
        AppLogInfo("📖 [ReaderOverlay] address-bar navigation on origin=\(originTabId) — closing its reader")
        tabs.first(where: { $0.guid == originTabId })?.webContentWrapper?.setAsActiveTab()
        closeReaderOverlay(forOrigin: originTabId)
    }

    /// Back/Forward while the focused tab carries a reader overlay: the
    /// command reads as "leave the reader" — matching the in-place reader,
    /// where back left the reading surface. Returns true when an overlay
    /// was closed and the caller must skip the navigation.
    func closeReaderOverlayForBackForwardNavigation() -> Bool {
        guard let originTabId = focusingTab?.guid,
              readerOverlayState.reader(forOrigin: originTabId) != nil else { return false }
        AppLogInfo("📖 [ReaderOverlay] back/forward on origin=\(originTabId) — closing its reader")
        closeReaderOverlay(forOrigin: originTabId)
        return true
    }

    /// Window teardown: drop all reader-overlay bookkeeping without closing
    /// wrappers — Chromium tears the strip down with the window.
    func teardownReaderOverlayForWindowClose() {
        finishReaderOverlayCandidate(adopt: false)
        for originTabId in Array(pendingReaderOverlayToasts.keys) {
            dismissReaderOverlayPreparingToast(forOrigin: originTabId)
        }
        pendingReaderOverlayOrigins.removeAll()
        presentedReaderOverlayContexts.removeAll()
        readerOverlayNavigationWatches.removeAll()
        readerOverlayState.clear()
    }

    // MARK: - Library pane (Folio)

    /// Mirage's Folio library page hosted inside the Library — the in-window
    /// overlay or the standalone Library window — as its Folio pane. A live
    /// strip tab of this window kept out of `tabs`, the off-strip pattern of
    /// a reader surface: Chromium owns its WebContents and the extension
    /// sees an ordinary tab (its broker calls name it, links open from it),
    /// while the pane mounts its native view in whichever window the
    /// Library is in. A web view mounted outside the page container draws
    /// itself, as Peek's and Reader's do. One per window: the pane closes it
    /// when it leaves its window, and a link followed inside it adopts the
    /// tab into the strip (`libraryPaneTabAdopted`).
    @Published private(set) var libraryPaneTab: Tab?

    /// The pane's tab navigated away from the library page and joined the
    /// strip as a normal tab (its guid): the Library yields to the browser
    /// window, which now shows that page.
    let libraryPaneTabAdopted = PassthroughSubject<Int, Never>()

    /// The request the next library-page arrival must answer (the token
    /// `SaveForLaterService.libraryPaneURL(token:)` carries), armed by
    /// `requestLibraryPaneTab` and consumed by the arrival; dies with the
    /// reader-open TTL.
    private var pendingLibraryPaneRequest: (token: String, requestedAt: Date)?
    /// Creation context of the pane's tab, kept so adopting it into the
    /// strip places the tab where a normal arrival would have.
    private var libraryPaneContext: NativeTabCreationContext?
    /// The library page's links are plain links, so a click navigates the
    /// pane's tab away from `library.html` — it is then adopted into the
    /// strip instead of showing an arbitrary site inside the Library.
    private var libraryPaneNavigationWatch: AnyCancellable?

    private var hasPendingLibraryPaneRequest: Bool {
        guard let pending = pendingLibraryPaneRequest else { return false }
        return Date().timeIntervalSince(pending.requestedAt) < Self.readerOverlayOpenTTLSeconds
    }

    /// Asks Chromium for the Library's Folio pane tab; `libraryPaneTab`
    /// publishes it once it arrives. Nothing happens while one is up or on
    /// its way.
    func requestLibraryPaneTab() {
        guard SaveForLaterService.isAvailable(in: self), libraryPaneTab == nil,
              !hasPendingLibraryPaneRequest else { return }
        let token = UUID().uuidString
        pendingLibraryPaneRequest = (token, Date())
        AppLogInfo("📚 [LibraryPane] requesting the library page windowId=\(windowId)")
        // In the background: a foreground insert activates the tab, and in
        // hosted mode that raises the shell window and takes key status
        // from the Library window or panel the pane sits in. The exemption
        // set on arrival keeps the inactive tab painting.
        createTab(SaveForLaterService.libraryPaneURL(token: token),
                  customGuid: nil, focusAfterCreate: false)
    }

    /// Settles a held library-page arrival (`resolveReaderOverlayCandidate`):
    /// the answer to the pending request becomes the pane's tab; any other
    /// (a session-restored pane surface, or one answering a request the
    /// pane has since withdrawn) is closed rather than left in the strip.
    private func resolveLibraryPaneCandidate(_ tab: Tab,
                                             context: NativeTabCreationContext?,
                                             token: String) {
        guard let pending = pendingLibraryPaneRequest, pending.token == token,
              hasPendingLibraryPaneRequest, libraryPaneTab == nil else {
            AppLogInfo("📚 [LibraryPane] library page tabId=\(tab.guid) answers no pending request — closing it")
            tab.webContentWrapper?.close()
            return
        }
        pendingLibraryPaneRequest = nil
        libraryPaneContext = context
        // Keep the pane's WebContents painting while strip-active goes back
        // to the focused tab — the visibility exemption the peek panel and
        // the reader overlay use (see presentReaderOverlay).
        ChromiumLauncher.sharedInstance().bridge?
            .markPendingSplitPartner(withTabId: Int64(tab.guid),
                                     windowId: Int64(windowId))
        // Same Chromium-side marker as a peeked page: a link from here has
        // no strip opener, so it opens as a new tab rather than a split or
        // peek surface.
        if let wrapper = tab.webContentWrapper,
           wrapper.responds(to: #selector(WebContentWrapper.updateIsPeekSurface(_:))) {
            wrapper.updateIsPeekSurface(true)
        }
        installLibraryPaneNavigationWatch(for: tab)
        AppLogInfo("📚 [LibraryPane] tabId=\(tab.guid) presenting in the Library")
        // The tab was inserted in the background, so strip-active stays with
        // the focused tab and nothing is handed back: re-activating it would
        // pull focus into the browser window, out of the Library.
        libraryPaneTab = tab
    }

    private func installLibraryPaneNavigationWatch(for tab: Tab) {
        let paneTabId = tab.guid
        libraryPaneNavigationWatch = tab.$url
            .receive(on: DispatchQueue.main)
            .compactMap { $0 }
            .filter { url in
                Self.isUsablePeekDecisionURL(url)
                    && SaveForLaterService.libraryPaneToken(fromLibraryPageURL: url) == nil
            }
            .first()
            .sink { [weak self] _ in
                AppLogInfo("📚 [LibraryPane] tabId=\(paneTabId) navigated away — adopting as a normal tab")
                self?.expandLibraryPaneIntoTab()
            }
    }

    /// The pane's tab left the library page (a link followed inside it): it
    /// joins the strip as a normal, focused tab, and the Library yields.
    func expandLibraryPaneIntoTab() {
        guard let tab = libraryPaneTab else { return }
        let context = libraryPaneContext
        libraryPaneContext = nil
        libraryPaneNavigationWatch = nil
        libraryPaneTab = nil
        // Hand visibility management back to the normal active-tab path —
        // the marker never auto-clears for a tab that stays in the strip.
        ChromiumLauncher.sharedInstance().bridge?
            .clearPendingSplitPartner(withTabId: Int64(tab.guid),
                                      windowId: Int64(windowId))
        adoptPeekTabIntoStrip(tab, context: context, activate: true)
        libraryPaneTabAdopted.send(tab.guid)
    }

    /// Closes the pane's tab (the pane left its window) and withdraws a
    /// request still in flight, whose answer is then closed on arrival.
    func closeLibraryPane() {
        pendingLibraryPaneRequest = nil
        guard let tab = libraryPaneTab else { return }
        libraryPaneContext = nil
        libraryPaneNavigationWatch = nil
        libraryPaneTab = nil
        // Straight WebContentWrapper.close(), never Tab.close(): the tab is
        // not active on the Mac side and IDC_CLOSE_TAB would close whatever
        // Chromium considers active (peek rule).
        tab.webContentWrapper?.close()
    }

    /// `tabWillBeRemove` for the pane's tab: drop it now, while the
    /// WebContents is still alive, so the pane detaches its native view
    /// before Chromium destroys it (the Peek and Reader detach rule).
    func libraryPaneTabWillBeRemoved(_ tabId: Int) {
        guard libraryPaneTab?.guid == tabId else { return }
        libraryPaneContext = nil
        libraryPaneNavigationWatch = nil
        libraryPaneTab = nil
    }

    /// Window teardown: drop the pane bookkeeping without closing the
    /// wrapper — Chromium tears the strip down with the window.
    func teardownLibraryPaneForWindowClose() {
        pendingLibraryPaneRequest = nil
        libraryPaneContext = nil
        libraryPaneNavigationWatch = nil
        libraryPaneTab = nil
    }

    /// Reattaches an arriving live tab to its pinned record when the local
    /// guid matches: marks the record opened, rebinds wrapper/guid, and
    /// drains persisted pinned-split intents. Shared by
    /// `handleNewTabFromChromium` and the restored-window transaction. The
    /// Chromium-reaching follow-ups (`createSplit` inside the recreate
    /// helper, `openNewTabAsSplit`) are deferred a runloop tick, keeping
    /// both entry points free of synchronous bridge calls.
    private func reattachToPinnedRecordIfNeeded(_ tab: Tab) {
        guard let localGuid = tab.guidInLocalDB,
              let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == localGuid }) else {
            return
        }
        pinStore.submit(.markSeen(id: localGuid, at: Date()))
        pinnedTab.isOpenned = true
        pinnedTab.setWebContentsWrapper(wrapper: tab.webContentWrapper)
        pinnedTab.guid = tab.guid
        tab.customIcon = pinnedTab.customIcon
        pinnedTab.hasPairedChat = tab.hasPairedChat
        pinnedTab.hasStartedChatGeneration = tab.hasStartedChatGeneration
        pinnedTab.isPairedChatGenerating = tab.isPairedChatGenerating
        // If this pinned tab was part of a pinned-split before the last
        // shutdown and its partner is also live now, re-create the split
        // so the pair shows as one again. Skipped when a `SplitGroup`
        // already covers the pair (e.g. Chromium's own session restore).
        maybeRecreatePersistedPinnedSplit(forJustOpenedPinnedTab: pinnedTab)
        // Drain a pending "Open as Split" intent recorded against this
        // pinned guid. Deferred one runloop tick so the surrounding
        // new-tab event finishes unwinding before `openNewTabAsSplit`
        // calls back into Chromium (matches the same defer used by the
        // pinned-split recreate path for the same reason).
        if pendingSplitAfterPinnedOpen.remove(localGuid) != nil {
            let liveTabId = tab.guid
            DispatchQueue.main.async { [weak self] in
                self?.openNewTabAsSplit(partnerTabId: liveTabId)
            }
        }
    }

    /// Replays the per-arrival normal-order decision chain for one tab:
    /// cross-window group insertion → pending normal-tab insertion →
    /// decision engine placement → projection fallback. Shared by
    /// `handleNewTabFromChromium` and the restored-window transaction
    /// (which passes `normalTabOrder` as the visible ids while its publish
    /// is deferred) so the two entry points cannot drift; they must never
    /// call each other.
    private func placeArrivedTabInNormalOrder(
        _ tab: Tab,
        context: NativeTabCreationContext?,
        hiddenOpenerTabIds: Set<Int>,
        visibleNormalTabIds: [Int]
    ) {
        MainActor.assumeIsolated { recordClosedPinUnpin(ifOpenedAs: tab) }
        // Honor cross-window group arrival first (priority over single-
        // tab pending). Each of the N members lands at
        // `atIndex + arrivedCount`; arrival order should match
        // Chromium's group order but the index formula tolerates skew.
        if let pending = pendingGroupInsertion {
            let isStale = pending.requestedAt.timeIntervalSinceNow
                < -Self.pendingGroupInsertionTimeoutSeconds
            if isStale {
                AppLogWarn(
                    "[TabGroupDrag] pendingGroupInsertion timed out (members=" +
                    "\(pending.memberGuids), arrived=\(pending.arrivedCount)) — dropping"
                )
                pendingGroupInsertion = nil
                // Fall through to single-tab pending / default flow.
            } else if pending.memberGuids.contains(tab.guid) {
                let insertIndex = pending.atIndex + pending.arrivedCount
                AppLogDebug(
                    "[TabGroupDrag] pendingGroupInsertion match tabId=\(tab.guid) " +
                    "insertIndex=\(insertIndex) arrived=\(pending.arrivedCount + 1)/" +
                    "\(pending.memberGuids.count)"
                )
                insertIntoNormalTabOrder(
                    tabGuid: tab.guid,
                    at: insertIndex,
                    syncChromiumOrder: false
                )
                let newCount = pending.arrivedCount + 1
                if newCount >= pending.memberGuids.count {
                    pendingGroupInsertion = nil
                } else {
                    var updated = pending
                    updated.arrivedCount = newCount
                    pendingGroupInsertion = updated
                }
                return
            }
        }

        // Honor any pending insertion target for tabs promoted into the normal tab list.
        if consumePendingGroupedTabInsertion(for: tab) {
            return
        }
        if consumePendingNormalTabInsertion(for: tab) {
            return
        }

        let isPlainArrival = restoreTransactionPendingGuids == nil
            && (tab.guidInLocalDB?.isEmpty ?? true)
            && tab.groupToken == nil
            && splitGroup(forTabId: tab.guid) == nil
        let isOrdinaryCreation = context?.creationKind == .typedNewTab
            || context?.creationKind == .typedNavigation
        if isPlainArrival, isOrdinaryCreation {
            placeNewTabAtNewTabPosition(tab)
            return
        }
        if isPlainArrival, let claim = consumeNewTabPositionClaim(context: context) {
            placeNewTabAtNewTabPosition(tab, offset: claim.offset)
            return
        }
        // Typed tabs with structural ownership (for example a split seed)
        // retain their Chromium placement rather than inheriting the default.
        var placementContext = context
        if placementContext?.creationKind == .typedNewTab
            || placementContext?.creationKind == .typedNavigation {
            placementContext?.creationKind = .explicitInsert
        }

        let shouldSyncHiddenOpenerOrder: Bool = {
            guard let context,
                  let openerTabId = context.openerTabId,
                  hiddenOpenerTabIds.contains(openerTabId) else {
                return false
            }
            return context.creationKind == .linkForeground || context.creationKind == .linkBackground
        }()

        if let insertionIndex = NativeTabDecisionEngine.insertionIndex(
            visibleNormalTabIds: visibleNormalTabIds,
            context: placementContext,
            relationGraph: nativeRelationGraph,
            splitLastTabIdByMember: splitLastTabIdByMemberMap(),
            hiddenOpenerTabIds: hiddenOpenerTabIds
        ) {
            AppLogDebug("[NativeTab] handleNewTabFromChromium inserting tabId=\(tab.guid) at index=\(insertionIndex)")
            insertIntoNormalTabOrder(tabGuid: tab.guid,
                                     at: insertionIndex,
                                     syncChromiumOrder: shouldSyncHiddenOpenerOrder)
            return
        }

        AppLogDebug("[NativeTab] handleNewTabFromChromium falling back to updateNormalTabs for tabId=\(tab.guid)")
        updateNormalTabs()
    }

    // =========================================================================
    // New-tab position
    // =========================================================================
    //
    // Tabs the user opens in, or brings into, this Space land where new tabs
    // open (`opensNewTabsAtTop`). Link children keep opener placement and
    // explicit drop targets keep their index; every other entry goes through
    // the helpers below.

    /// Normal-list index where new tabs open.
    var newTabPositionIndex: Int {
        opensNewTabsAtTop ? 0 : normalTabOrder.count
    }

    /// The new-tab position for live tabs moved in from another window: the
    /// normal-list index and the matching Chromium strip index. Pinned and
    /// bookmark tabs can precede the first normal tab in the strip.
    var newTabPositionSlot: (normalIndex: Int, stripIndex: Int) {
        if opensNewTabsAtTop, let first = normalTabs.first {
            return (0, first.index)
        }
        return (normalTabs.count, tabs.count)
    }

    /// Moves a live tab of this window into the normal list at the new-tab
    /// position, syncing Chromium's strip order.
    func placeAtNewTabPosition(_ tab: Tab) {
        insertIntoNormalTabOrder(tabGuid: tab.guid, at: newTabPositionIndex, syncChromiumOrder: true)
    }

    /// Opens `url` as a plain tab at the new-tab position. `offset` keeps a
    /// batch in order: the n-th tab of a batch passes n.
    func createTabAtNewTabPosition(_ url: String, focusAfterCreate: Bool = true, offset: Int = 0) {
        let windowId = self.windowId.int64Value
        performWithBrowser { [weak self] in
            self?.claimNextCreatedTabForNewTabPosition(offset: offset)
            ChromiumLauncher.sharedInstance().bridge?.createNewTab(withUrl: url,
                                                                   windowId: windowId,
                                                                   customGuid: nil,
                                                                   focusAfterCreate: focusAfterCreate)
        }
    }

    /// Places the next client-created (`bridgeCreate`) tab arriving in this
    /// window at the new-tab position. Call right before the bridge call that
    /// creates it; an unconsumed claim expires.
    func claimNextCreatedTabForNewTabPosition(offset: Int = 0) {
        dropExpiredNewTabPositionClaims()
        newTabPositionClaims.append(NewTabPositionClaim(claimedAt: Date(), offset: offset))
    }

    private func consumeNewTabPositionClaim(context: NativeTabCreationContext?) -> NewTabPositionClaim? {
        dropExpiredNewTabPositionClaims()
        guard context?.creationKind == .bridgeCreate, !newTabPositionClaims.isEmpty else { return nil }
        return newTabPositionClaims.removeFirst()
    }

    private func dropExpiredNewTabPositionClaims() {
        let now = Date()
        newTabPositionClaims.removeAll {
            now.timeIntervalSince($0.claimedAt) > Self.newTabPositionClaimTimeoutSeconds
        }
    }

    /// Places a tab Chromium just created and appended to the strip.
    private func placeNewTabAtNewTabPosition(_ tab: Tab, offset: Int = 0) {
        if opensNewTabsAtTop {
            placeOrdinaryNewTab(tab, at: offset)
        } else {
            // Already appended in Chromium. Do not issue a manual move: it can
            // rewrite opener children.
            insertIntoNormalTabOrder(tabGuid: tab.guid, at: normalTabOrder.count)
        }
    }

    private func placeOrdinaryNewTab(_ tab: Tab, at index: Int) {
        let bridge = ChromiumLauncher.sharedInstance().bridge
        if let bridge,
           !bridge.responds(to: #selector(PhiChromiumBridgeProtocol.placeNewTab(withWindowId:tabId:beforeTabId:))) {
            AppLogWarn("[NativeTab] new-tab placement requires the matching Chromium framework")
            updateNormalTabs()
            return
        }
        insertIntoNormalTabOrder(tabGuid: tab.guid, at: index)
        guard let bridge,
              normalTabOrder.contains(tab.guid),
              let move = normalTabRelativeOrderSyncMove(tabId: tab.guid),
              case .before(let anchorTabId) = move.anchor else { return }
        let token = newTabPlacementReconciler.begin(tabId: tab.guid)
        bridge.placeNewTab(withWindowId: windowId.int64Value,
                          tabId: tab.guid.int64Value,
                          beforeTabId: anchorTabId.int64Value)
        // The bridge emits its final full-strip snapshot synchronously, even
        // for a rejected/no-op move. EventBus and this completion use the same
        // FIFO main queue, outside Chromium's mutation stack.
        EventBus.shared.enqueue { [weak self] in
            guard let self,
                  let indices = self.newTabPlacementReconciler.finish(tabId: tab.guid, token: token) else { return }
            self.reorderTabs(indices)
        }
    }

    /// Applies one restored-window snapshot as a single transaction (T3B):
    /// one `tabs` append, per-tab arrival side effects with the projection
    /// publish deferred, split replay, final active tab, then exactly one
    /// `normalTabs` publish followed by the synchronous UI transaction
    /// signal. The contract (tabs in final strip order, split replay after
    /// tabs, active tab last) is owned by the bridge and does not change.
    ///
    /// Runs SYNCHRONOUSLY inside Chromium's session-restore replay stack —
    /// nothing in here may call back into Chromium synchronously; every
    /// bridge-touching side effect is dispatched after the stack unwinds.
    @MainActor
    func handleRestoredWindowSnapshot(_ snapshot: RestoredWindowSnapshot) {
        applyInsertionSnapshot(snapshot, isRestore: true)
    }

    /// Explicit native duplication uses the same insertion transaction as restore,
    /// with final full-strip indices and without the synchronous restore UI signal.
    @MainActor
    func handleInsertedTabsSnapshot(_ snapshot: RestoredWindowSnapshot) {
        applyInsertionSnapshot(snapshot, isRestore: false)
    }

    @MainActor
    private func applyInsertionSnapshot(_ snapshot: RestoredWindowSnapshot, isRestore: Bool) {
        // Validation & filtering. AI Chat payloads keep their bookkeeping
        // path and never join `tabs` (mirrors the per-tab handler's early
        // return); duplicate Chromium guids fail closed — the duplicate
        // payload is dropped, the rest of the batch proceeds.
        var batch: [(tab: Tab, context: NativeTabCreationContext)] = []
        batch.reserveCapacity(snapshot.tabs.count)
        var seenGuids = Set<Int>()
        var restoredPeeks: [(tab: Tab, context: NativeTabCreationContext, openerTabId: Int)] = []
        for item in snapshot.tabs {
            let tab = item.tab
            if let customGuid = tab.guidInLocalDB,
               Self.isAIChatId(customGuid) {
                guard let identifier = Self.associatedIdentifier(from: customGuid) else {
                    DispatchQueue.main.async { tab.webContentWrapper?.close() }
                    continue
                }
                aiChatTabsBeingCreated.remove(identifier)
                if let existing = aiChatTabs[identifier] {
                    AppLogWarn("🤖 [AIChat] duplicate AI tab for identifier=\(identifier) existing=\(existing.guid) duplicate=\(tab.guid); closing duplicate")
                    // In-stack discipline: close via the next turn, never
                    // synchronously from the replay stack.
                    DispatchQueue.main.async { tab.webContentWrapper?.close() }
                    continue
                }
                aiChatTabs[identifier] = tab
                _ = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid)
                continue
            }
            if Self.isBookmarkGroupSeedGuid(tab.guidInLocalDB) {
                tab.guidInLocalDB = nil
                DispatchQueue.main.async {
                    tab.webContentWrapper?.updateTabCustomValue("")
                    tab.webContentWrapper?.close()
                }
                continue
            }
            // Reader-surface tabs never survive a restore: the surface is
            // transient — its article cache died with the extension's
            // session storage, and the article page restores as its own tab
            // — so close it instead of restoring a husk. Mirrors the
            // per-tab arrival path (`resolveReaderOverlayCandidate`'s
            // no-pending branch); in-stack discipline for the close, like
            // the AI Chat duplicate above.
            if let url = tab.url,
               ReaderExtensionBridge.originTabId(fromReaderPageURL: url) != nil {
                AppLogInfo("📖 [ReaderOverlay] restored reader page tabId=\(tab.guid) — closing instead of restoring")
                DispatchQueue.main.async { tab.webContentWrapper?.close() }
                continue
            }
            // Peek restore-binding marker: divert the tab back into the Peek
            // pipeline when its opener is part of the same restored window
            // (the re-bind runs deferred, once the batch is applied). No
            // opener in the snapshot → strip the marker and let the page
            // continue below as a plain restored tab.
            if let customGuid = tab.guidInLocalDB, Self.isPeekTabGuid(customGuid) {
                let openerLocalGuid = Self.peekOpenerLocalGuid(fromPeekTabGuid: customGuid)
                if let opener = snapshot.tabs.first(where: {
                    $0.tab.guid != tab.guid && $0.tab.guidInLocalDB == openerLocalGuid
                })?.tab {
                    AppLogInfo("👀 [Peek] restored peek tabId=\(tab.guid) re-binding to opener=\(opener.guid)")
                    restoredPeeks.append((tab: tab, context: item.context, openerTabId: opener.guid))
                    continue
                }
                AppLogInfo("👀 [Peek] restored peek tabId=\(tab.guid) has no opener in the snapshot — adopting as a normal tab")
                tab.guidInLocalDB = nil
                DispatchQueue.main.async { tab.webContentWrapper?.updateTabCustomValue("") }
            }
            // A stale opener-pair marker (its peek did not survive into this
            // session) must not outlive the restore: strip it so the tab
            // continues below as a plain tab.
            if let customGuid = tab.guidInLocalDB, Self.isPeekOpenerGuid(customGuid),
               !snapshot.tabs.contains(where: {
                   $0.tab.guidInLocalDB == Self.peekTabGuidPrefix + customGuid
               }) {
                AppLogInfo("👀 [Peek] restored opener tabId=\(tab.guid) has no surviving peek — stripping its pair marker")
                tab.guidInLocalDB = nil
                DispatchQueue.main.async { tab.webContentWrapper?.updateTabCustomValue("") }
            }
            guard seenGuids.insert(tab.guid).inserted,
                  !tabs.contains(where: { $0.guid == tab.guid }) else {
                AppLogError("[NativeTab] restored snapshot: duplicate tabId=\(tab.guid); dropping payload")
                continue
            }
            batch.append(item)
        }
        // Deferred past the whole synchronous transaction: presentPeek
        // reaches the bridge, and the openers must be in `tabs` first.
        if !restoredPeeks.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for pending in restoredPeeks {
                    self.presentRestoredPeek(pending.tab,
                                             context: pending.context,
                                             openerTabId: pending.openerTabId)
                }
            }
        }
        guard !batch.isEmpty else { return }

        // Per-tab object preparation; published state untouched. The
        // hidden-opener preseed is skipped: its guard only admits link
        // creations, and restored payloads carry `.restore`.
        for (tab, _) in batch {
            if consumePendingNativeNTP() {
                tab.usesNativeNTP = true
            }
            if let stashedFavicon = Self.consumeCrossWindowFavicon(for: tab.guid) {
                tab.updateCachedFaviconData(stashedFavicon)
            }
        }

        // Transaction scope: exactly one `tabs` mutation, and
        // `updateNormalTabs()` runs in order-maintenance-only mode until the
        // epilogue. The defer guarantees the transaction cannot stay latched
        // no matter how this unwinds.
        restoreTransactionPendingGuids = Set(batch.map { $0.tab.guid })
        defer { restoreTransactionPendingGuids = nil }
        if isRestore { takeSplitBookmarkBindingsFromPreviousRunIfNeeded() }

        if let indices = snapshot.indices {
            let combined = tabs + batch.map { $0.tab }
            for tab in combined {
                if let index = indices[tab.guid] { tab.setIndex(index) }
            }
            tabs = combined.sorted { $0.index < $1.index }
        } else {
            tabs.append(contentsOf: batch.map { $0.tab })
        }

        for (tab, context) in batch {
            restoreTransactionPendingGuids?.remove(tab.guid)
            if let bufferedCrash = PhiChromiumCoordinator.shared.drainPendingCrash(tabId: tab.guid) {
                tab.crashState = bufferedCrash
            }
            drainPendingGroupClaim(for: tab)
            nativeRelationGraph.applyOptimisticCreation(tabId: tab.guid, context: context)

            // Reattach to a pinned tab entry when the local guid matches
            // (shared with the per-tab handler).
            reattachToPinnedRecordIfNeeded(tab)

            // Reattach to a bookmark entry when the local guid matches.
            handleBookmarkTabOpened(tab)

            placeArrivedTabInNormalOrder(tab,
                                         context: context,
                                         hiddenOpenerTabIds: hiddenPinnedOrBookmarkTabIds(),
                                         visibleNormalTabIds: normalTabOrder)
        }

        // Mirrors EventBus.handleSplitEvent's dispatch. The bridge buffers a
        // restored window's split events into the snapshot because the split
        // pane wiring silently skips (with no replay) when a split arrives
        // before its tabs exist. Interior `updateNormalTabs()` calls stay in
        // order-maintenance mode.
        for action in snapshot.splitActions {
            switch action {
            case let .created(splitId, tabIds, layout, fractions, title, icon):
                // Before the split lands, so it hides its panes behind the
                // bookmark in this same transaction.
                if isRestore { bindRestoredSplitToItsBookmark(splitId: splitId) }
                handleSplitCreated(splitId: splitId,
                                   tabIds: tabIds,
                                   layout: layout,
                                   fractions: fractions,
                                   title: title,
                                   icon: icon)
            case let .visualsChanged(splitId, layout, fractions, title, icon):
                handleSplitVisualsChanged(splitId: splitId,
                                          layout: layout,
                                          fractions: fractions,
                                          title: title,
                                          icon: icon)
            case let .contentsChanged(splitId, tabIds):
                handleSplitContentsChanged(splitId: splitId, tabIds: tabIds)
            case .removed(let splitId):
                handleSplitRemoved(splitId: splitId)
            case let .openLinkAsSplitPartner(partnerTabId, url):
                // Never buffered by the bridge (a request, not window state);
                // handled for switch exhaustiveness only.
                handleOpenLinkAsSplitPartner(partnerTabId: partnerTabId, url: url)
            }
        }

        if let indices = snapshot.indices { reorderTabs(indices) }
        if let relationships = snapshot.relationships { applyRelationshipSnapshot(relationships) }

        if pendingSelectionOverride != nil {
            // A leftover close-time override could route the active-tab
            // application into a synchronous `setAsActiveTab` bridge call
            // mid-replay. Any pre-restore override is stale against a
            // full-window snapshot — drop it (the per-tab path likewise
            // discards stale overrides).
            AppLogWarn("[NativeTab] restored snapshot: dropping stale pendingSelectionOverride")
            pendingSelectionOverride = nil
        }
        if let activeTabId = snapshot.activeTabId {
            handleChromiumActiveTabChanged(activeTabId)
        }

        // Epilogue: one projection, one `normalTabs` publish, then the
        // synchronous UI signal so the sidebar's single root snapshot lands
        // in this same main-thread turn.
        restoreTransactionPendingGuids = nil
        updateNormalTabs()
        if isRestore { restoredWindowTransactionSignal.send() }

        // Split-pending consumers run in the per-tab handler's defer; they
        // can synchronously reach the bridge (marker clearing via
        // `updateTabCustomValue`), so from the replay stack they wait for
        // the unwind. No-ops unless a stale split-pending marker survived
        // into the session snapshot.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The marks the transaction changed (a restored split bound to
            // its bookmark), held back from the replay stack.
            self.syncSplitBookmarkPaneMarks()
            for (tab, _) in batch {
                self.consumePendingSplitPartner(for: tab)
                self.consumePendingPrimarySplit(for: tab)
                self.consumePendingSplitSlotSwap(for: tab)
            }
        }
    }

    // MARK: - Split Bookmark pane marks

    /// Tells Chromium which tabs are Split Bookmark panes, so Space URL rules
    /// leave every navigation inside them in place, as they do for a pinned
    /// tab or Bookmark Tab (whose custom value already says so; a pane has
    /// none). The marked tabs are the live panes of every split bound to a
    /// Split Bookmark, plus the panes on their way into or through one, so a
    /// pane stays marked while the binding is briefly missing:
    /// - a pane opening behind its bookmark is marked as it arrives, in the
    ///   same turn its split-pending marker is cleared;
    ///   `consumePendingPrimarySplit` clears the first pane's before the
    ///   split even exists;
    /// - a bound split replacing a pane keeps its panes and the incoming tab
    ///   marked while Chromium removes the split and creates it again under
    ///   its id (`swapTabInSplit`); the incoming tab may have just lost its
    ///   own marker (`consumePendingSplitSlotSwap`).
    ///
    /// Runs whenever these inputs or the tab list change, and pushes only the
    /// difference. A restore transaction runs in Chromium's replay stack, so
    /// it pushes nothing; its epilogue syncs on the next turn. A restored pane
    /// does not load until it is shown, and that load is a restore, which the
    /// rules leave alone.
    private func syncSplitBookmarkPaneMarks() {
        if restoreTransactionPendingGuids != nil { return }
        var paneIds = splitPaneIdsOpeningBehindBookmark
        for splitId in splitBookmarkBindings.values {
            paneIds.formUnion(splitGroup(forId: splitId)?.tabIds ?? [])
        }
        for swap in pendingBoundSplitPaneSwaps.values {
            paneIds.formUnion(swap.tabIds + [swap.incomingTabId])
        }
        var marked: [Int: WebContentWrapper & NSObject] = [:]
        for tab in tabs where paneIds.contains(tab.guid) {
            marked[tab.guid] = tab.webContentWrapper
        }
        for (tabId, wrapper) in markedSplitBookmarkPaneWrappers where marked[tabId] !== wrapper {
            wrapper.setPhiBoundTab?(false)
        }
        for (tabId, wrapper) in marked where markedSplitBookmarkPaneWrappers[tabId] !== wrapper {
            wrapper.setPhiBoundTab?(true)
        }
        markedSplitBookmarkPaneWrappers = marked
    }

    private func preseedHiddenOpenerInsertionIfNeeded(
        tab: Tab,
        context: NativeTabCreationContext?,
        hiddenOpenerTabIds: Set<Int>
    ) {
        guard pendingGroupInsertion?.memberGuids.contains(tab.guid) != true,
              !pendingNormalTabInsertions.contains(where: { $0.matches(tab: tab) }),
              let context,
              let openerTabId = context.openerTabId,
              hiddenOpenerTabIds.contains(openerTabId),
              context.creationKind == .linkForeground || context.creationKind == .linkBackground,
              let insertionIndex = NativeTabDecisionEngine.insertionIndex(
                visibleNormalTabIds: normalTabs.map(\.guid),
                context: context,
                relationGraph: nativeRelationGraph,
                splitLastTabIdByMember: splitLastTabIdByMemberMap(),
                hiddenOpenerTabIds: hiddenOpenerTabIds
              ) else {
            return
        }

        normalTabOrder.removeAll { $0 == tab.guid }
        let insertIndex = min(max(0, insertionIndex), normalTabOrder.count)
        normalTabOrder.insert(tab.guid, at: insertIndex)
        nativeOrderProtectedTabIds.insert(tab.guid)
        AppLogDebug(
            "[NativeTab] preseed hidden opener insertion tabId=\(tab.guid) " +
            "opener=\(openerTabId) index=\(insertIndex)"
        )
    }

    private func hiddenPinnedOrBookmarkTabIds() -> Set<Int> {
        guard !isIncognito else { return [] }

        let openedPinnedGuids = Set(
            pinnedTabs.filter { $0.isOpenned }.compactMap { $0.guidInLocalDB }
        )
        let openedBookmarkGuids = Set(
            bookmarkManager.getAllBookmarks().filter { $0.isOpened }.map { $0.guid }
        )
        var result: Set<Int> = []

        for tab in tabs where !normalTabOrder.contains(tab.guid) {
            if tab.isPinned {
                result.insert(tab.guid)
                continue
            }
            guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty else {
                continue
            }
            if openedPinnedGuids.contains(localGuid) || openedBookmarkGuids.contains(localGuid) {
                result.insert(tab.guid)
            }
        }

        for splitId in splitBookmarkBindings.values {
            guard let group = splits.first(where: { $0.id == splitId }) else { continue }
            for tabId in group.tabIds where !normalTabOrder.contains(tabId) {
                result.insert(tabId)
            }
        }

        return result
    }

    func applyRelationshipSnapshot(_ snapshot: NativeTabRelationshipSnapshot) {
        guard snapshot.windowId == windowId else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let snapshotResetTabIds = Array(snapshot.resetOnActiveChangeTabIds).sorted()
        let knownTabIds = Array(nativeRelationGraph.knownTabIds).sorted()
        let graphResetTabIds = Array(nativeRelationGraph.resetOnActiveChangeTabIds).sorted()
        let localFixBefore = nativeRelationGraph.locallyFixedOpenerTabIds
        AppLogDebug(
            "[NativeTab] applyRelationshipSnapshot version=\(snapshot.version) " +
            "snapshotOpeners=\(snapshot.openerByTabId) " +
            "snapshotReset=\(snapshotResetTabIds) " +
            "graphBefore={known=\(knownTabIds), openers=\(nativeRelationGraph.openerByTabId), " +
            "reset=\(graphResetTabIds), localFix=\(localFixBefore)}"
        )
        nativeRelationGraph.apply(snapshot: snapshot)
        let knownTabIdsAfterApply = Array(nativeRelationGraph.knownTabIds).sorted()
        let graphResetTabIdsAfterApply = Array(nativeRelationGraph.resetOnActiveChangeTabIds).sorted()
        AppLogDebug(
            "[NativeTab] applyRelationshipSnapshot graphAfter={known=\(knownTabIdsAfterApply), " +
            "openers=\(nativeRelationGraph.openerByTabId), reset=\(graphResetTabIdsAfterApply), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds), version=\(nativeRelationGraph.version)}"
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        AppLogDebug("[NativeTab] ⏱ applyRelationshipSnapshot version=\(snapshot.version) took \(String(format: "%.2f", elapsed))ms")
    }

    func prepareForActiveTabClose(tabId: Int) {
        guard focusingTab?.guid == tabId else { return }
        guard normalTabs.contains(where: { $0.guid == tabId }) else { return }
        let visibleIds = normalTabs.map(\.guid).filter {
            $0 == tabId || applyingRemovalIDs?.contains($0) != true
        }
        AppLogDebug(
            "[NativeTab] prepareForActiveTabClose tabId=\(tabId) " +
            "visibleIds=\(visibleIds) " +
            "graph={openers=\(nativeRelationGraph.openerByTabId), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds)}"
        )
        // A pane closing out of a split that stays up hands focus to another
        // of its panes, ahead of every opener and neighbor rule: the split,
        // not the tab after it, stays the active tab. By the time Chromium
        // reports the removal it has already taken the pane out of the split,
        // so the split it just left counts too.
        let splitPaneTarget = (splitGroup(forTabId: tabId)?.tabIds ?? splitPaneTabIdsJustLeft[tabId]).flatMap {
            NativeTabDecisionEngine.splitPaneSelectionTarget(
                splitPaneTabIds: $0,
                closingTabId: tabId,
                visibleNormalTabIds: visibleIds
            )
        }
        var targetTabId = splitPaneTarget ?? NativeTabDecisionEngine.selectionTarget(
            visibleNormalTabIds: visibleIds,
            closingTabId: tabId,
            relationGraph: nativeRelationGraph
        )

        if splitPaneTarget == nil,
           let target = targetTabId,
           nativeRelationGraph.openerByTabId[tabId] != nil,
           !isOpenerRelated(target: target, closingTabId: tabId) {
            if let pinnedTarget = findPinnedOrBookmarkAncestor(of: tabId),
               applyingRemovalIDs?.contains(pinnedTarget) != true {
                AppLogDebug("[NativeTab] prepareForActiveTabClose redirecting to pinned/bookmark ancestor \(pinnedTarget)")
                targetTabId = pinnedTarget
            }
        }

        guard let finalTarget = targetTabId else {
            AppLogDebug("[NativeTab] prepareForActiveTabClose no selectionTarget found, clearing override")
            pendingSelectionOverride = nil
            return
        }

        pendingSelectionOverride = NativePendingSelectionOverride(
            closingTabId: tabId,
            targetTabId: finalTarget,
            relationVersion: nativeRelationGraph.version
        )
        AppLogDebug(
            "[NativeTab] prepareForActiveTabClose override={closing=\(tabId), " +
            "target=\(finalTarget), version=\(nativeRelationGraph.version)}"
        )
    }

    /// Walk the opener chain upward to find a pinned or bookmark content tab.
    private func findPinnedOrBookmarkAncestor(of tabId: Int) -> Int? {
        guard !isIncognito else { return nil }
        let openedPinnedGuids = Set(pinnedTabs.filter { $0.isOpenned }.compactMap { $0.guidInLocalDB })
        let openedBookmarkGuids = Set(bookmarkManager.getAllBookmarks().filter { $0.isOpened }.map { $0.guid })

        var current: Int? = nativeRelationGraph.openerByTabId[tabId]
        var visited = Set<Int>()
        while let cid = current, !visited.contains(cid) {
            visited.insert(cid)
            if let tab = tabs.first(where: { $0.guid == cid }),
               let localGuid = tab.guidInLocalDB, !localGuid.isEmpty {
                if openedPinnedGuids.contains(localGuid) || openedBookmarkGuids.contains(localGuid) {
                    return cid
                }
            }
            current = nativeRelationGraph.openerByTabId[cid]
        }
        return nil
    }

    /// Check if `target` was selected via direct opener relationship (child, sibling, or opener).
    /// Remote ancestors don't count — they indicate a neighbor fallback, not opener-based selection.
    private func isOpenerRelated(target: Int, closingTabId: Int) -> Bool {
        let closingOpener = nativeRelationGraph.openerByTabId[closingTabId]
        let targetOpener = nativeRelationGraph.openerByTabId[target]
        if targetOpener == closingTabId { return true }
        if let co = closingOpener, targetOpener == co { return true }
        if let co = closingOpener, target == co { return true }
        return false
    }
    
    @MainActor
    func closeTab(_ tabId: Int) {
        applyTabsRemoved([tabId])
    }

    /// Cleans up each removed tab, then publishes the surviving list once.
    /// Native view detachment and recently-closed metadata were handled synchronously.
    @MainActor
    func applyTabsRemoved(_ tabIds: [Int], indices: [Int: Int]? = nil,
                          activeTabId: Int? = nil, restoreEntryIds: [Int: Int] = [:],
                          movedIds: Set<Int> = []) {
        let removalIDs = Set(tabIds)
        recordClosedTabs(removalIDs, restoreEntryIds: restoreEntryIds, movedIds: movedIds)
        guard !removalIDs.isEmpty else { return }

        precondition(applyingRemovalIDs == nil)
        applyingRemovalIDs = removalIDs
        splitPaneIdsBeingRemoved.formUnion(removalIDs)
        splitPaneIdsOpeningBehindBookmark.subtract(removalIDs)
        splitPaneIdsClosingBehindBookmark.subtract(removalIDs)
        defer {
            applyingRemovalIDs = nil
            splitPaneIdsBeingRemoved.subtract(removalIDs)
        }
        // Determine the override against the pre-removal graph, excluding all
        // other tabs in this batch as possible destinations.
        if let focusedID = focusingTab?.guid, removalIDs.contains(focusedID) {
            prepareForActiveTabClose(tabId: focusedID)
        }
        var handled = Set<Int>()
        for tabId in tabIds where handled.insert(tabId).inserted {
            cleanUpRemovedTab(tabId)
        }
        var survivors = tabs.filter { !removalIDs.contains($0.guid) }
        if let indices {
            for tab in survivors {
                if let index = indices[tab.guid] { tab.setIndex(index) }
            }
            survivors.sort { $0.index < $1.index }
        }
        if tabs.count != survivors.count || !zip(tabs, survivors).allSatisfy({ $0 === $1 }) {
            tabs = survivors
        }
        if let indices { reorderTabs(indices) }
        applyingRemovalIDs = nil
        updateNormalTabs()
        if let activeTabId { handleChromiumActiveTabChanged(activeTabId) }
        validateActiveGroupOverview()
    }

    @MainActor
    private func cleanUpRemovedTab(_ tabId: Int) {
        let t0 = CFAbsoluteTimeGetCurrent()
        // When an AI Chat tab closes, also clear its association and close the linked content tab.
        for (identifier, aiTab) in aiChatTabs {
            if aiTab.guid == tabId {
                aiChatTabs.removeValue(forKey: identifier)
                SidecarAIOutputStateStore.shared.removeConversation(
                    boundTo: identifier,
                    in: self
                )
                if let associated = tab(forChatIdentifier: identifier),
                   applyingRemovalIDs?.contains(associated.guid) != true {
                    closeAssociatedTab(for: identifier)
                }
                return
            }
        }

        // Peek tab closed by Chromium (page JS window.close(), teardown, or
        // our own closePeek round-trip): clear the panel state. The panel
        // controller already detached the native view in tabWillBeRemove.
        if let openerTabId = peekState.openerTabId(forPeekTabId: tabId) {
            PeekViewAnalytics.ended(peekTabId: tabId, reason: .pageClosed)
            presentedPeekContexts[tabId] = nil
            peekState.removePeek(forOpener: openerTabId)
            clearPeekOpenerMarkerIfNeeded(openerTabId: openerTabId)
            closeReaderOverlay(forOrigin: tabId)
            cancelPendingReaderOverlay(forOrigin: tabId)
            return
        }
        if peekCandidate?.tab.guid == tabId {
            // Settlement inside cancels the tab-driven-close prediction
            // (see finishPeekCandidate).
            finishPeekCandidate(adopt: false)
            return
        }

        // Reader-surface tab closed by Chromium (the reader page's own close
        // control via the extension, teardown, or our closeReaderOverlay
        // round-trip): clear the panel state. The panel controller already
        // detached the native view in tabWillBeRemove.
        if let originTabId = readerOverlayState.originTabId(forReaderTabId: tabId) {
            presentedReaderOverlayContexts[tabId] = nil
            readerOverlayNavigationWatches[tabId] = nil
            readerOverlayState.removeReader(forOrigin: originTabId)
            return
        }
        if readerOverlayCandidate?.tab.guid == tabId {
            finishReaderOverlayCandidate(adopt: false)
            return
        }
        // The Library's Folio pane tab closed by Chromium (teardown, or our
        // closeLibraryPane round-trip): the pane already detached the native
        // view in tabWillBeRemove; this is the backstop for its bookkeeping.
        if libraryPaneTab?.guid == tabId {
            libraryPaneTabWillBeRemoved(tabId)
            return
        }

        // Resolve the normal tab after AI Chat-tab handling has been ruled out.
        guard let closedTab = tabs.first(where: { $0.guid == tabId }) else { return }

        // A peek belongs to its opener: when the bound tab closes, its peek
        // loses its anchor and closes with it. A still-pending candidate
        // keeps its page as a normal tab instead (stock new-tab behavior).
        if peekState.peek(forOpener: tabId) != nil {
            closePeek(forOpener: tabId, reason: .openerClosed)
        }
        if peekCandidate?.openerTabId == tabId {
            // Settlement inside cancels the tab-driven-close prediction
            // (see finishPeekCandidate).
            finishPeekCandidate(adopt: true)
        }

        // A reader overlay belongs to its origin: when the origin closes,
        // its reading surface loses its anchor and closes with it.
        if readerOverlayState.reader(forOrigin: tabId) != nil {
            closeReaderOverlay(forOrigin: tabId)
        }
        cancelPendingReaderOverlay(forOrigin: tabId)

        NotificationCenter.default.post(
            name: .browserTabDidClose,
            object: self,
            userInfo: [
                BrowserTabCloseInfoKey.tabId: closedTab.guid,
                BrowserTabCloseInfoKey.windowId: windowId,
                BrowserTabCloseInfoKey.url: closedTab.url as Any,
                BrowserTabCloseInfoKey.localGuid: closedTab.guidInLocalDB as Any,
            ]
        )

        // Usually pushed already from the removal callback; nothing is resent.
        handOffAIChatPanelRecord(of: closedTab)

        // Close the linked AI Chat synchronously. EventBus already hops through a
        // `Task @MainActor`, so we are no longer inside Chromium's tab strip
        // change callback and can call `WebContentWrapper.close()` directly.
        let identifier = getTabIdentifier(for: closedTab)
        var migratedConversationTabId: Int?
        if let group = splitGroup(forTabId: closedTab.guid),
           let partnerId = group.otherTabIds(of: closedTab.guid)
               .first(where: { applyingRemovalIDs?.contains($0) != true }),
           let survivor = tabs.first(where: { $0.guid == partnerId }),
           aiChatTabs[identifier] != nil {
            // Closing pane owns the split's shared chat tab → hand it to the
            // surviving pane instead of closing it (follow survivor).
            migrateAIChatTab(fromIdentifier: identifier,
                             toIdentifier: getTabIdentifier(for: survivor))
            migratedConversationTabId = survivor.guid
        } else {
            closeAIChatTab(for: identifier)
        }
        SidecarAIOutputStateStore.shared.contentTabDidClose(
            tabId,
            in: self,
            migratingConversationTo: migratedConversationTabId
        )
        
        // Remove the tab from pinned state if it was mirrored there.
        if let localGuid = closedTab.guidInLocalDB,
           let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == localGuid }) {
            pinnedTab.isOpenned = false
            pinnedTab.guid = -1
            pinnedTab.setWebContentsWrapper(wrapper: nil)
            if let originalUrl = pinnedTab.pinnedUrl {
                pinnedTab.url = originalUrl
            }
        }
        
        // Clear bookmark open-state linkage if this tab came from a bookmark.
        handleBookmarkTabClosed(closedTab)

        tabSwitchManager.removeTab(tabID: tabId)

        // Remove the tab from the in-memory list after linked state is updated.
        let closedChildren = nativeRelationGraph.directChildren(of: tabId)
        AppLogDebug(
            "[NativeTab] closeTab tabId=\(tabId) children=\(closedChildren) " +
            "graphBefore={openers=\(nativeRelationGraph.openerByTabId), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds)}"
        )
        nativeRelationGraph.fixOpenersAfterMovingTab(tabId)
        for childId in closedChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }
        nativeRelationGraph.removeTab(tabId)
        AppLogDebug(
            "[NativeTab] closeTab graphAfter={openers=\(nativeRelationGraph.openerByTabId), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds)}"
        )
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        AppLogDebug("[NativeTab] ⏱ closeTab tabId=\(tabId) took \(String(format: "%.2f", elapsed))ms")
    }
    
    // =========================================================================
    // Tab groups (Chromium → Mac state)
    //
    // Routed in via `EventBus.handleTabGroupEvent`. Source of truth lives in
    // Chromium; these handlers only mirror the visible state used by the
    // sidebar UI.
    // =========================================================================

    @MainActor
    func handleTabGroupCreated(token: String,
                               title: String,
                               color: GroupColor,
                               isCollapsed: Bool,
                               initialTabIds: [Int]) {
        AppLogDebug(
            "[TAB_GROUPS] groupCreated windowId=\(windowId) token=\(token) " +
            "title=\"\(title)\" color=\(color.rawValue) isCollapsed=\(isCollapsed) " +
            "initialTabIds=\(initialTabIds)"
        )
        let info = WebContentGroupInfo(token: token,
                                       title: title,
                                       color: color,
                                       isCollapsed: isCollapsed)
        groups[token] = info

        // Sync membership on each initial tab. Chromium fires kCreated before
        // any kJoined for the seed tabs, so this is where they first learn
        // their group token. Tabs that haven't arrived via
        // `handleNewTabFromChromium` yet are stashed in `pendingGroupClaims`
        // for backfill on arrival.
        for tabId in initialTabIds {
            if let tab = tabs.first(where: { $0.guid == tabId }) {
                tab.groupToken = token
                _ = consumePendingGroupedTabInsertion(for: tab)
            } else {
                pendingGroupClaims[tabId] = token
            }
        }
    }

    @MainActor
    func handleTabGroupVisualDataChanged(token: String,
                                         title: String,
                                         color: GroupColor,
                                         isCollapsed: Bool) {
        guard let info = groups[token] else {
            AppLogWarn(
                "[TAB_GROUPS] visualDataChanged for unknown token=\(token) " +
                "windowId=\(windowId); ignoring"
            )
            return
        }
        AppLogDebug(
            "[TAB_GROUPS] visualDataChanged windowId=\(windowId) token=\(token) " +
            "title=\"\(title)\" color=\(color.rawValue) isCollapsed=\(isCollapsed)"
        )
        if info.title != title { info.title = title }
        if info.color != color { info.color = color }
        if info.isCollapsed != isCollapsed { info.isCollapsed = isCollapsed }
    }

    @MainActor
    func handleTabGroupClosed(token: String) {
        AppLogDebug("[TAB_GROUPS] groupClosed windowId=\(windowId) token=\(token)")
        clearGroupOverview(ifToken: token)
        groups.removeValue(forKey: token)
        // Removal snapshots own departing tabs; Chromium skips their per-tab
        // membership events. Clear claims once when the whole group closes.
        for tab in tabs where tab.groupToken == token {
            tab.groupToken = nil
        }
        // Drop any stashed claims that would resurrect membership for a
        // late-arriving tab once the group is gone.
        pendingGroupClaims = pendingGroupClaims.filter { $0.value != token }
    }

    @MainActor
    func handleTabJoinedGroup(tabId: Int, token: String) {
        AppLogDebug(
            "[TAB_GROUPS] tabJoinedGroup windowId=\(windowId) tabId=\(tabId) token=\(token)"
        )
        guard let info = groups[token] else {
            // kCreated raced behind kJoined (rare). Stash so the new-tab
            // handler or a later kCreated can backfill.
            pendingGroupClaims[tabId] = token
            AppLogWarn(
                "[TAB_GROUPS] tabJoinedGroup before group exists " +
                "windowId=\(windowId) tabId=\(tabId) token=\(token); stashed"
            )
            return
        }
        if let tab = tabs.first(where: { $0.guid == tabId }) {
            tab.groupToken = token
            let consumedGroupedInsertion = consumePendingGroupedTabInsertion(for: tab)
            if !consumedGroupedInsertion {
                _ = consumePendingNormalTabInsertion(for: tab)
                relocateJoinerIntoGroupRun(tabId: tabId, token: token)
            }
            // Tab.groupToken is @Published but the sidebar's
            // TabSectionController doesn't subscribe per-tab; nudge the
            // group's objectWillChange so the wrapper re-resolves children
            // / count.
            info.objectWillChange.send()
        } else {
            pendingGroupClaims[tabId] = token
        }
    }

    /// Keeps a group's members contiguous in `normalTabOrder` after a
    /// tab joins. New tabs created via Chromium's
    /// `createTabInGroup` (and the join flow generally) are appended
    /// to `normalTabOrder` by `updateNormalTabs`, so a group whose
    /// other members already sit elsewhere in the strip ends up
    /// non-contiguous (e.g. [grey, blue, newGrey]). The horizontal
    /// strip's `currentGroupRuns` then produces multiple runs for the
    /// same token, the layout engine reserves a chip slot at every
    /// run start, but `chipFrames[token]` only carries the last
    /// run's frame — the earlier slot ends up as empty padding and
    /// the first member appears "orphaned" without a chip in front.
    /// Move the joiner so its index sits immediately after the
    /// existing last member.
    private func relocateJoinerIntoGroupRun(tabId: Int, token: String) {
        guard let currentIdx = normalTabOrder.firstIndex(of: tabId) else { return }
        // If the joiner is already next to an existing member of the
        // same group, the run is contiguous as-is — preserve the
        // joiner's current position. Important for the drag-drop
        // auto-join path, where the user just chose where to insert
        // the tab (e.g. on the group's leading edge); forcing it to
        // the trailing edge would override that choice.
        let leftIsMember = currentIdx > 0
            && tabs.first(where: { $0.guid == normalTabOrder[currentIdx - 1] })?.groupToken == token
        let rightIsMember = currentIdx + 1 < normalTabOrder.count
            && tabs.first(where: { $0.guid == normalTabOrder[currentIdx + 1] })?.groupToken == token
        if leftIsMember || rightIsMember { return }

        var lastOtherIdx: Int?
        for (idx, guid) in normalTabOrder.enumerated() where idx != currentIdx {
            guard let other = tabs.first(where: { $0.guid == guid }),
                  other.groupToken == token else { continue }
            if lastOtherIdx == nil || idx > lastOtherIdx! {
                lastOtherIdx = idx
            }
        }
        guard let lastOther = lastOtherIdx else { return }
        // Post-removal indexing: removing currentIdx shifts everything
        // after it down by one, so when the joiner was *after* the
        // last member we re-insert at lastOther+1, otherwise at
        // lastOther (which used to be lastOther but the removal moves
        // it to lastOther-1, so +1 lands right after it).
        let targetIdx = (currentIdx < lastOther) ? lastOther : (lastOther + 1)
        normalTabOrder.remove(at: currentIdx)
        normalTabOrder.insert(tabId, at: targetIdx)
        AppLogDebug(
            "[TAB_GROUPS] relocated joiner tabId=\(tabId) " +
            "from=\(currentIdx) to=\(targetIdx) token=\(token)"
        )
        normalTabs = normalTabOrder.compactMap { guid in
            tabs.first { $0.guid == guid && !$0.isLentToAthena }
        }
    }

    @MainActor
    func handleTabLeftGroup(tabId: Int, token: String) {
        AppLogDebug(
            "[TAB_GROUPS] tabLeftGroup windowId=\(windowId) tabId=\(tabId) token=\(token)"
        )
        if let tab = tabs.first(where: { $0.guid == tabId }),
           tab.groupToken == token {
            tab.groupToken = nil
            // The tab just dropped its membership but its position
            // in normalTabOrder is unchanged. If it was a *middle*
            // member, the remaining members on either side now
            // straddle a non-member, splitting the group's
            // contiguous run. `currentGroupRuns` would emit two
            // runs sharing the same token, and
            // `layoutNormalWithGroups` would render two chip slots
            // for one chip view — leaving an empty slot at the
            // first run and visually orphaning the early member.
            //
            // Mirror of the inserted-non-member fix: treat the
            // freshly-detached tab as an interloper and slide it
            // past the group's last remaining member so the run
            // stays unbroken.
            relocateInterloperOutOfGroupRun(tabGuid: tabId)
            updateNormalTabs()
        }
        // Drop any stale claim for this tab so a future arrival doesn't
        // resurrect the membership.
        if pendingGroupClaims[tabId] == token {
            pendingGroupClaims.removeValue(forKey: tabId)
        }
        guard let info = groups[token] else { return }
        // If the last member left and Chromium hasn't (yet) fired kClosed,
        // drop the entry so the sidebar doesn't carry an empty header.
        // Membership is now derived from `tab.groupToken`, so check the
        // live tab list.
        let stillHasMember = tabs.contains { $0.groupToken == token }
        if !stillHasMember {
            groups.removeValue(forKey: token)
        } else {
            info.objectWillChange.send()
        }
        validateActiveGroupOverview()
    }

    /// Drains any pending group claim for `tab.guid` left by a kCreated /
    /// kJoined that arrived before the tab itself. Call from
    /// `handleNewTabFromChromium` after the tab is appended to `tabs`.
    private func drainPendingGroupClaim(for tab: Tab) {
        guard let token = pendingGroupClaims.removeValue(forKey: tab.guid) else { return }
        guard let info = groups[token] else {
            AppLogWarn(
                "[TAB_GROUPS] pending claim drained for tabId=\(tab.guid) " +
                "but group token=\(token) no longer exists; ignoring"
            )
            return
        }
        AppLogDebug(
            "[TAB_GROUPS] backfill from pending claim windowId=\(windowId) " +
            "tabId=\(tab.guid) token=\(token)"
        )
        tab.groupToken = token
        relocateJoinerIntoGroupRun(tabId: tab.guid, token: token)
        info.objectWillChange.send()
    }

    enum TabCloseDirection: Int, CaseIterable {
        case before
        case after
    }

    /// Only ordinary strip entries participate in range/other-tab closing.
    /// The batch bridge includes split partners, so protect an entire split
    /// when either pane belongs to a persistent surface outside this strip.
    var ordinaryTabCloseCandidates: [Tab] {
        let pinnedGuids = Set(pinnedTabs.compactMap(\.guidInLocalDB))
        let eligible = normalTabs.filter { tab in
            !tab.isPinned
                && !pinnedGuids.contains(tab.guidInLocalDB ?? "")
                && (layoutMode.isTraditional || !isBookmarkBackedTab(tab))
        }
        let eligibleIds = Set(eligible.map(\.guid))
        return eligible.filter { tab in
            guard let split = splitGroup(forTabId: tab.guid) else { return true }
            return !split.isPinned
                && split.tabIds.allSatisfy { eligibleIds.contains($0) }
        }
    }

    func tabCloseUnits(containing tabIds: Set<Int>) -> Set<Int> {
        var expanded = tabIds
        for tabId in tabIds {
            if let group = splitGroup(forTabId: tabId) {
                expanded.formUnion(group.tabIds)
            }
        }
        return expanded
    }

    func isCurrentTabCloseAnchor(_ tab: Tab) -> Bool {
        tabs.contains { $0 === tab } || pinnedTabs.contains { $0 === tab }
    }

    func otherTabCloseCandidates(keeping: Set<Int>) -> [Tab] {
        guard !keeping.isEmpty else { return [] }
        let keep = tabCloseUnits(containing: keeping)
        return ordinaryTabCloseCandidates.filter { !keep.contains($0.guid) }
    }

    /// Uses native strip order, including collapsed group members. A group
    /// anchor supplies every member, protecting the entire group's range.
    func directionalTabCloseCandidates(anchoredAt tabIds: Set<Int>,
                                       direction: TabCloseDirection) -> [Tab] {
        guard PhiPreferences.GeneralSettings.directionalTabClosingEnabled.loadValue(),
              !tabIds.isEmpty else { return [] }
        let candidates = ordinaryTabCloseCandidates
        let eligibleIds = Set(candidates.map(\.guid))
        guard tabIds.isSubset(of: eligibleIds) else { return [] }
        let anchor = tabCloseUnits(containing: tabIds)
        let positions = normalTabs.indices.filter { anchor.contains(normalTabs[$0].guid) }
        guard let first = positions.first, let last = positions.last else { return [] }
        let rangeIds: Set<Int>
        switch direction {
        case .before:
            rangeIds = Set(normalTabs.prefix(first).map(\.guid))
        case .after:
            rangeIds = Set(normalTabs.dropFirst(last + 1).map(\.guid))
        }
        // Expand before submitting so menu validation and invocation agree
        // with the framework's split-aware batch behavior.
        let closing = tabCloseUnits(containing: rangeIds).subtracting(anchor)
        return candidates.filter { closing.contains($0.guid) }
    }

    var normalTabOrderCount: Int { normalTabOrder.count }

    func closeTabs(keeping: Set<Int>) {
        closeTabs(otherTabCloseCandidates(keeping: keeping))
    }

    /// `recordsUndo` makes the close one entry in the Space's Undo history.
    func closeTabs(_ tabsToClose: [Tab], recordsUndo: Bool = true) {
        guard !tabsToClose.isEmpty, permitsUserTabOperation(tabsToClose.map(\.guid)),
              let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        guard bridge.responds(to: #selector(PhiChromiumBridgeProtocol.closeTabs(withWindowId:tabIds:))) else {
            AppLogWarn("[TabBatch] Close requires a framework with batch tab commands")
            return
        }
        MainActor.assumeIsolated {
            guard !AgentSpaceManager.shared.isAgentOwned(spaceId) else { return }
            let closingIds = Set(tabsToClose.map(\.guid))
            if tabs.allSatisfy({ closingIds.contains($0.guid) }),
               let controller = BrowserWindowControllersManager.shared.controller(for: windowId) {
                if isIncognitoSpace {
                    SpaceManager.shared.requestCloseIncognitoSpace(spaceId: controller.spaceId)
                    return
                }
                controller.slot?.markTabDrivenClose(for: controller.spaceId)
            }

            if recordsUndo { expectUndoableClose(of: tabsToClose) }
            bridge.closeTabs(withWindowId: Int64(windowId),
                             tabIds: tabsToClose.map { NSNumber(value: $0.guid) })
        }
    }

    /// Restores pages as unloaded background tabs in one Chromium batch.
    /// See `restoreTabs(withWindowId:order:groups:splits:)` for the entry keys.
    /// Returns the new tab id for each restored key.
    /// With `loadInBackground`, Chromium then loads the restored tabs in order, a few at a time.
    func restoreTabs(order: [[AnyHashable: Any]],
                     groups: [[AnyHashable: Any]],
                     splits: [[AnyHashable: Any]],
                     loadInBackground: Bool = false) -> [String: Int] {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return [:] }
        if loadInBackground {
            guard bridge.responds(to: #selector(PhiChromiumBridgeProtocol.restoreTabs(withWindowId:order:groups:splits:loadInBackground:))) else {
                AppLogWarn("[TabBatch] Background loading requires a framework with batch tab loading")
                return [:]
            }
            return bridge.restoreTabs(withWindowId: Int64(windowId), order: order, groups: groups,
                                      splits: splits, loadInBackground: true)
                .mapValues(\.intValue)
        }
        guard bridge.responds(to: #selector(PhiChromiumBridgeProtocol.restoreTabs(withWindowId:order:groups:splits:))) else {
            AppLogWarn("[TabBatch] Restore requires a framework with batch tab restore")
            return [:]
        }
        return bridge.restoreTabs(withWindowId: Int64(windowId), order: order, groups: groups, splits: splits)
            .mapValues(\.intValue)
    }

    /// The closed tabs among `tabIds` that Reopen Closed Tab or History opened
    /// again in any window of this profile, with the id each has now. An id
    /// that is itself open maps to itself.
    func reopenedTabs(closedTabIds tabIds: [Int]) -> [Int: Int] {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              bridge.responds(to: #selector(PhiChromiumBridgeProtocol.reopenedTabs(withWindowId:closedTabIds:))) else { return [:] }
        let open = bridge.reopenedTabs(withWindowId: Int64(windowId), closedTabIds: tabIds.map { NSNumber(value: $0) })
        return Dictionary(uniqueKeysWithValues: open.map { ($0.key.intValue, $0.value.intValue) })
    }

    /// Opens `pages` as one Chromium batch where the new-tab preference places
    /// new tabs, and loads them a few at a time. Returns the indices of the
    /// pages that opened.
    @discardableResult
    func openTabs(_ pages: [(url: String, title: String)], activateFirst: Bool) -> Set<Int> {
        var order: [[AnyHashable: Any]] = pages.enumerated().map { index, page in
            ["key": String(index), "url": page.url, "title": page.title]
        }
        if opensNewTabsAtTop, let firstTab = normalTabs.first {
            order.append(["tabId": firstTab.guid])
        }
        let restored = restoreTabs(order: order, groups: [], splits: [], loadInBackground: true)
        let opened = Set(restored.keys.compactMap { Int($0) })
        if activateFirst, let first = opened.min(), let tabId = restored[String(first)] {
            // The inserted-tabs snapshot is already queued; the tab exists once it lands.
            EventBus.shared.enqueue { [weak self] in
                self?.tabs.first { $0.guid == tabId }?.makeSelfActive()
            }
        }
        return opened
    }

    // =========================================================================
    // Tab first paint
    // =========================================================================

    /// Called when a tab has completed its first visually non-empty paint.
    func handleTabReadyToDisplay(tabId: Int) {
        windowController?.handleTabReadyToDisplay(tabId: tabId)
        NotificationCenter.default.post(name: .browserTabReadyToDisplay, object: self, userInfo: ["tabId": tabId])
    }

    /// Called when a tab enters/exits HTML5 content fullscreen. Writes the
    /// new state onto the Tab so the owning WebContentViewController can
    /// observe and re-parent its hostView.
    func handleTabContentFullscreen(tabId: Int, isFullscreen: Bool) {
        guard let tab = tabs.first(where: { $0.guid == tabId }) else {
            return
        }
        if tab.isInContentFullscreen != isFullscreen {
            tab.isInContentFullscreen = isFullscreen
        }
        windowController?.handleTabContentFullscreen(isFullscreen: isFullscreen)
    }
    
    func toggleTabPinStatus(_ tabId: Int, guidInDB: String?) {
        if let opennedTab = tabs.first(where: { $0.guid == tabId }) {
            // The live tab of a pinned record is not always flagged
            // `isPinned`, so a binding to a current pinned record counts too.
            // Any other binding does not, and the tab is pinned as a new
            // record: a bookmark's guid (the bookmark stays in place), a Peek
            // opener marker, or the guid of a record from before a pinned tab
            // scope change, which unpinning would resolve through its lineage
            // to the current record and delete.
            if opennedTab.isPinned
                || pinnedTabs.contains(where: { $0.guidInLocalDB == opennedTab.guidInLocalDB }) {
                if let pinnedGuid = opennedTab.guidInLocalDB,
                   let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }),
                   pinnedSplitDBGuids(forPinnedTab: pinnedTab) != nil {
                    movePinnedTabOut(pinnedGuid: pinnedGuid,
                                     to: newTabPositionIndex,
                                     selectAfterMove: opennedTab.isActive)
                    return
                }

                let record = pinnedTabs.first { $0.guidInLocalDB == opennedTab.guidInLocalDB }
                MainActor.assumeIsolated {
                    recordUnpin(of: opennedTab, record: record, normalIndex: normalTabOrder.count)
                }
                if let record {
                    opennedTab.adoptNameAndIcon(ofPinnedRecord: record)
                }
                // One row: the pane alone, the rest of a split stays split
                // (this path has no split; the split path returned above).
                if let pinnedGuid = opennedTab.guidInLocalDB {
                    clearPinnedSplitPartnerReference(forPinnedGuid: pinnedGuid)
                    pinStore.submit(.deletePanes(ids: [pinnedGuid], at: pinPlace))
                }
                setBinding(nil, for: opennedTab)
                opennedTab.isPinned = false
                placeAtNewTabPosition(opennedTab)
            } else {
                // create Local tab
                // Note: moveNormalTab already handles AI Chat tab migration
                moveNormalTab(tabId: opennedTab.guid, toPinnd: -1, selectAfterMove: opennedTab.isActive)
                opennedTab.isPinned = true
                updateNormalTabs()
            }
        } else if let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == guidInDB }) {
            // Unopened pinned split: the record being unpinned belongs to a
            // split in `pinnedTabs`. Route through the persistence-aware path
            // so every pane is removed and reopened together as a split
            // instead of orphaning the others and creating a single tab.
            if let dbGuids = pinnedSplitDBGuids(forPinnedTab: pinnedTab) {
                MainActor.assumeIsolated {
                    unpinClosedPinnedSplit(dbGuids: dbGuids, insertionIndex: newTabPositionIndex)
                }
                return
            }
            MainActor.assumeIsolated { expectClosedPinUnpin(pinnedTab, normalIndex: normalTabOrder.count) }
            if let pinnedGuid = pinnedTab.guidInLocalDB {
                clearPinnedSplitPartnerReference(forPinnedGuid: pinnedGuid)
                pinStore.submit(.deletePanes(ids: [pinnedGuid], at: pinPlace))
            }
            createTabAtNewTabPosition(pinnedTab.url ?? "", focusAfterCreate: false)
        }
    }

    /// When a pinned tab is about to be removed, clear the split link it
    /// shares in the records' in-memory copies so the sidebar drops the
    /// merged-cell rendering immediately. Removing a pane of a wider split
    /// keeps the rest split. The store's half is the pane deletion
    /// (`PinWrite.deletePanes`), which relinks the rest of the unit.
    private func clearPinnedSplitPartnerReference(forPinnedGuid pinnedGuid: String?) {
        guard let pinnedGuid,
              let owner = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }),
              let dbGuids = pinnedSplitDBGuids(forPinnedTab: owner) else {
            return
        }
        let remaining = dbGuids.filter { $0 != pinnedGuid }
        if remaining.count >= 2 {
            let layout = pinnedSplitLayout(dbGuids: dbGuids)
            let icon = pinnedSplitIcon(dbGuids: dbGuids)
            clearPinnedSplitInMemory(dbGuids: [pinnedGuid])
            patchPinnedSplitInMemory(dbGuids: remaining, layout: layout, icon: icon)
        } else {
            clearPinnedSplitInMemory(dbGuids: dbGuids)
        }
    }

    /// `fromPinOrBookmark`: the user opened a pin or bookmark. Chromium then
    /// counts the load as a visit to a known destination (most visited sites).
    func createTab(_ url: String?, customGuid: String? = nil, focusAfterCreate: Bool = true,
                   fromPinOrBookmark: Bool = false) {
        AppLogDebug("🪟 [Restore] createTab request windowId=\(windowId) focus=\(focusAfterCreate) url=\(url ?? "") customGuid=\(customGuid ?? "nil")")
        let focusingTabText = focusingTab?.guid ?? -1
        AppLogDebug(
            "[NativeTab] mac createTab " +
            "windowId=\(windowId) url=\(url ?? "") focusAfterCreate=\(focusAfterCreate) " +
            "focusingTab=\(focusingTabText) normalOrder=\(normalTabOrder)"
        )
        let windowId = self.windowId.int64Value
        performWithBrowser {
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
            if fromPinOrBookmark,
               bridge.responds(to: #selector(PhiChromiumBridgeProtocol.createNewTab(withUrl:windowId:customGuid:focusAfterCreate:fromPinOrBookmark:))) {
                bridge.createNewTab(withUrl: url ?? "", windowId: windowId, customGuid: customGuid,
                                    focusAfterCreate: focusAfterCreate, fromPinOrBookmark: true)
            } else {
                bridge.createNewTab(withUrl: url ?? "", windowId: windowId, customGuid: customGuid,
                                    focusAfterCreate: focusAfterCreate)
            }
        }
    }

    func createOrdinaryTab(_ url: String) {
        let windowId = self.windowId.int64Value
        performWithBrowser {
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
            if bridge.responds(to: #selector(PhiChromiumBridgeProtocol.createOrdinaryTab(withUrl:windowId:activateWindow:bypassSpaceRouting:))) {
                if !bridge.createOrdinaryTab(withUrl: url, windowId: windowId,
                                             activateWindow: true, bypassSpaceRouting: false) {
                    Self.reportOrdinaryTabOpenFailure()
                }
            } else {
                bridge.createNewTab(withUrl: url, windowId: windowId,
                                    customGuid: nil, focusAfterCreate: true)
            }
        }
    }

    /// Opens `url` as a background tab that Chromium treats as a ⌘-clicked
    /// link's: its load, the load's redirects and the page's own redirects
    /// without a user gesture stay in this window even when a URL rule
    /// matches them. The first other navigation in the tab is routed.
    func openBackgroundTabBypassingSpaceRouting(_ url: String) {
        let windowId = self.windowId.int64Value
        performWithBrowser {
            guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
            if bridge.responds(to: #selector(PhiChromiumBridgeProtocol.openBackgroundTabBypassingSpaceRouting(withUrl:windowId:))) {
                bridge.openBackgroundTabBypassingSpaceRouting?(withUrl: url, windowId: windowId)
            } else {
                // An older framework: an ordinary background tab, which is routed.
                bridge.createNewTab(withUrl: url, windowId: windowId,
                                    customGuid: nil, focusAfterCreate: false)
            }
        }
    }

    /// Do not reopen a failed destination in an unrelated profile. Defer UI
    /// until after the Chromium call unwinds; alerts must not nest its run loop.
    static func reportOrdinaryTabOpenFailure() {
        DispatchQueue.main.async {
            let title = NSLocalizedString("tabs.openFailed.title", value: "Couldn’t open tab", comment: "Tab open failure title")
            let message = NSLocalizedString("tabs.openFailed.message", value: "The destination window is no longer available. Open a window in the intended Space and try again.", comment: "Tab open failure recovery")
            if OverlayToastCenter.shared.show(title: title, message: message, in: .activeWindow) != nil {
                return
            }
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            if let window = NSApp.keyWindow, window.isVisible {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    func createQuickLookupTab(customGuid: String? = nil) {
        let focusingTabText = focusingTab?.guid ?? -1
        AppLogDebug(
            "[NativeTab] mac createQuickLookupTab " +
            "windowId=\(windowId) focusingTab=\(focusingTabText) normalOrder=\(normalTabOrder)"
        )
        ChromiumLauncher.sharedInstance().bridge?.createQuickLookupTab(withWindowId: windowId.int64Value,
                                                                       customGuid: customGuid)
    }
    
    func openTab(_ url: String?) {
        let windowId = self.windowId.int64Value
        performWithBrowser {
            ChromiumLauncher.sharedInstance().bridge?.openTab(withUrl: url ?? "", windowId: windowId)
        }
    }

    /// Tab-opening bridge calls wait for a dormant session's Browser (see
    /// `BrowserWindowController.performWithBrowser`).
    private func performWithBrowser(_ call: @escaping () -> Void) {
        if let windowController {
            windowController.performWithBrowser(call)
        } else {
            call()
        }
    }
    
    /// `sentAt`: when Chromium sent the title (uptime nanoseconds); the
    /// default never counts as older than the wrapper's title.
    func updateTabTitle(tabId: Int, newTitle: String, sentAt: UInt64 = .max) {
        guard let tab = tabs.first(where: { $0.guid == tabId }) else {
            // Off-strip peek tabs still take titles: the panel header shows
            // them live, and the title must already be current when the tab
            // is later adopted (expand / split).
            if let peekTab = peekState.peekTab(withId: tabId) {
                peekTab.takePageTitle(newTitle, sentAt: sentAt)
            } else if let candidateTab = peekCandidate?.tab, candidateTab.guid == tabId {
                candidateTab.takePageTitle(newTitle, sentAt: sentAt)
            } else if let readerTab = readerOverlayState.readerTab(withId: tabId) {
                // Off-strip reader-surface tabs take titles too: the title
                // must already be current when the tab is later adopted
                // (link click inside the reader).
                readerTab.takePageTitle(newTitle, sentAt: sentAt)
            } else if let candidateTab = readerOverlayCandidate?.tab, candidateTab.guid == tabId {
                candidateTab.takePageTitle(newTitle, sentAt: sentAt)
            } else if let paneTab = libraryPaneTab, paneTab.guid == tabId {
                // The Library's Folio pane tab too: current when adopted
                // (link click inside the library page).
                paneTab.takePageTitle(newTitle, sentAt: sentAt)
            } else {
                AppLogWarn("tab not found for id: \(tabId)")
            }
            return
        }
        let displayTitle = NativeTabPage(url: tab.url)?.tabTitle ?? newTitle
        if tab.title != displayTitle {
            // `tab.title` is @Published on the Tab itself and every title
            // renderer (sidebar cells, pinned items, TabViewModel, group
            // overview) subscribes to `tab.$title` directly, so this alone
            // updates the UI.
            //
            // Deliberately NOT followed by `self.tabs = tabs`: the array's
            // contents and order are unchanged, so republishing it says
            // nothing new, but it wakes every `$tabs` subscriber — most
            // expensively `WebContentContainerViewController`'s tab-CLOSURE
            // detector, which builds two Sets over all tabs and rescans every
            // web-content controller. That turned a title change into O(tabs)
            // main-thread work. A page that retitles itself on a timer does
            // that continuously, and the browser main thread is also
            // Chromium's UI thread — so with enough continuously-active
            // renderers the queue behind it grew until `agentSpace.*` calls
            // (and CDP) blew past their client timeouts.
            tab.takePageTitle(displayTitle, sentAt: sentAt)
        }
    }
    
    func reorderTabs(_ indexesMap: [Int: Int]) {
        newTabPlacementReconciler.record(indices: indexesMap)
        tabs.forEach { tab in
            if let index = indexesMap[tab.guid] {
                tab.setIndex(index)
            }
        }
        let sorted = tabs.sorted { $0.index < $1.index }
        if sorted != tabs {
            tabs = sorted
        }
        // updateNormalTabs() is sticky-by-design (only appends new guids,
        // only removes vanished ones) so local drag reorders survive an
        // in-flight tabIndicesUpdated. But Chromium-initiated reorders that
        // touch only existing tabs — e.g. ReverseTabsInSplit swapping the
        // two members of a split — would otherwise never reach the sidebar
        // or tab strip: the panes swap visually via splitContentsChanged,
        // but normalTabOrder keeps the pre-reverse sequence. Re-sequence
        // existing entries to match Chromium's authoritative order here.
        let cachedSet = Set(normalTabOrder)
        let resequenced = tabs.compactMap { cachedSet.contains($0.guid) ? $0.guid : nil }
        let protectedTabIds = nativeOrderProtectedTabIds.intersection(cachedSet)
        normalTabOrder = newTabPlacementReconciler.reconcile(
            localOrder: normalTabOrder,
            physicalOrder: resequenced,
            additionallyProtected: protectedTabIds
        )
        nativeOrderProtectedTabIds.subtract(protectedTabIds)
        updateNormalTabs()
    }
    
    func move(tab: Tab, to newIndex: Int, selectAfterMove: Bool) {
        guard let wrapper = tab.webContentWrapper else {
            return
        }
        wrapper.moveSelf(to: newIndex, selectAfterMove: selectAfterMove)
    }
    
    /// Reorders all members of a tab group as a contiguous block inside
    /// `normalTabs`. Mirrors `moveNormalTabLocally`'s splice + opener-graph
    /// hygiene, then notifies Chromium so its TabGroupModel stays aligned.
    ///
    /// - Parameters:
    ///   - token: Hex token of the group to move.
    ///   - toIndex: Destination insertion index inside `normalTabs`,
    ///     interpreted in the *pre-move* coordinate system (NSOutlineView
    ///     convention; same semantics as `moveNormalTabLocally`'s `toIndex`).
    @MainActor
    func moveGroupBlock(token: String, to toIndex: Int) {
        let toIndex = normalOrderInsertionIndex(toIndex)
        // Members carry their order through their position in normalTabOrder;
        // the resolver guarantees membership is contiguous, but we don't rely
        // on that here — gather positions and splice the block as-is.
        let memberPositions: [Int] = normalTabOrder.enumerated().compactMap { idx, guid in
            guard let tab = tabs.first(where: { $0.guid == guid }),
                  tab.groupToken == token else { return nil }
            return idx
        }
        guard let blockStart = memberPositions.first else {
            AppLogDebug(
                "[TAB_GROUPS] moveGroupBlock no members for token=\(token); skipping"
            )
            return
        }
        let blockSize = memberPositions.count
        let memberGuids = memberPositions.map { normalTabOrder[$0] }

        // Mirror moveNormalTabLocally's `from < to` adjustment: when the
        // block moves forward, removing it shifts later indices down by
        // blockSize. When it moves backward (or stays), no adjustment.
        var insertIndex = toIndex
        if blockStart < toIndex {
            insertIndex = max(0, toIndex - blockSize)
        }
        let postRemovalCount = normalTabOrder.count - blockSize
        insertIndex = min(max(0, insertIndex), postRemovalCount)
        guard insertIndex != blockStart else { return }

        AppLogDebug(
            "[TAB_GROUPS] moveGroupBlock token=\(token) blockStart=\(blockStart) " +
            "blockSize=\(blockSize) toIndex=\(toIndex) insertIndex=\(insertIndex) " +
            "members=\(memberGuids)"
        )

        // Remove members in descending order so earlier positions remain valid.
        for pos in memberPositions.reversed() {
            normalTabOrder.remove(at: pos)
        }
        for (offset, guid) in memberGuids.enumerated() {
            normalTabOrder.insert(guid, at: insertIndex + offset)
        }

        // Opener-graph hygiene: the block as a whole crossed positions, so
        // each member's opener relationship may need re-resolution. Mirrors
        // the per-member call in moveNormalTabLocally.
        for guid in memberGuids {
            nativeRelationGraph.fixOpenersAfterMovingTab(guid)
        }

        normalTabs = normalTabOrder.compactMap { guid in
            tabs.first { $0.guid == guid && !$0.isLentToAthena }
        }

        // TODO(P5): verify the strip vs. normal-tabs index conversion. The
        // bridge expects a tab-strip index (pinned tabs occupy the front of
        // the strip), but there is no precedent in this file for the
        // translation; passing `toIndex` straight through and revisiting
        // when the drop wiring lands.
        ChromiumLauncher.sharedInstance().bridge?.moveGroup(
            withWindowId: Int64(windowId),
            tokenHex: token,
            to: NSInteger(toIndex)
        )
    }

    // The strip omits loans while the model keeps their original order.
    // Translate a drop by its visible neighbor before editing the model.
    private func normalOrderInsertionIndex(_ index: Int) -> Int {
        guard normalTabs.count != normalTabOrder.count, index > 0 else { return index }
        guard normalTabs.indices.contains(index) else { return normalTabOrder.count }
        return normalTabOrder.firstIndex(of: normalTabs[index].guid) ?? normalTabOrder.count
    }

    /// Reorders normal tabs locally and mirrors their relative order to Chromium.
    /// - Parameters:
    ///   - fromIndex: Source index inside `normalTabs`.
    ///   - toIndex: Destination insertion index inside `normalTabs`.
    ///   - syncChromiumOrder: When false, updates Mac order only so callers
    ///     can change Chromium group membership before mirroring the move.
    func moveNormalTabLocally(from fromIndex: Int,
                              to toIndex: Int,
                              syncChromiumOrder: Bool = true) {
        guard normalTabs.indices.contains(fromIndex),
              let fromIndex = normalTabOrder.firstIndex(of: normalTabs[fromIndex].guid) else { return }
        let toIndex = normalOrderInsertionIndex(toIndex)

        // Split tabs travel as a unit. If the dragged tab is in a split, move
        // both pair members together via Chromium's MoveSplit so the split
        // collection itself relocates (instead of accidentally tearing the
        // partner away from the pair).
        let draggedGuid = normalTabOrder[fromIndex]
        if let group = splitGroup(forTabId: draggedGuid) {
            moveSplitOrderLocally(group: group, to: toIndex)
            return
        }

        // Refuse drops that would land strictly between the panes of a
        // split. Snap past the split on whichever side matches the drag
        // direction so it stays contiguous.
        let snappedToIndex = snapDropOutsideSplit(toIndex: toIndex, fromIndex: fromIndex)
        var insertIndex = snappedToIndex
        if fromIndex < snappedToIndex {
            insertIndex = max(0, snappedToIndex - 1)
        }
        insertIndex = min(insertIndex, normalTabOrder.count)
        guard insertIndex != fromIndex else { return }

        let guid = normalTabOrder.remove(at: fromIndex)
        let affectedChildren = nativeRelationGraph.directChildren(of: guid)
        AppLogDebug(
            "[NativeTab] moveNormalTabLocally tabId=\(guid) from=\(fromIndex) to=\(insertIndex) " +
            "children=\(affectedChildren) " +
            "graphBefore={openers=\(nativeRelationGraph.openerByTabId), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds)}"
        )
        nativeRelationGraph.fixOpenersAfterMovingTab(guid)
        for childId in affectedChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }
        AppLogDebug(
            "[NativeTab] moveNormalTabLocally graphAfter={openers=\(nativeRelationGraph.openerByTabId), " +
            "localFix=\(nativeRelationGraph.locallyFixedOpenerTabIds)}"
        )

        normalTabOrder.insert(guid, at: insertIndex)

        normalTabs = normalTabOrder.compactMap { guid in
            tabs.first { $0.guid == guid && !$0.isLentToAthena }
        }

        if syncChromiumOrder {
            syncNormalTabRelativeOrderToChromium(tabId: guid)
        }
    }

    /// Reorders an arbitrary set of normal tabs as a stable block. Used by
    /// temporary multi-selection drag: selected ids are ordered by
    /// `normalTabOrder`, removed from their original positions, then inserted
    /// together at the requested pre-removal destination.
    func moveNormalTabsLocally(tabIds: [Int],
                               to toIndex: Int,
                               syncChromiumOrder: Bool = true) {
        var seen = Set<Int>()
        guard permitsUserTabOperation(tabIds) else { return }
        let requestedIds = tabIds.filter { seen.insert($0).inserted }
        guard requestedIds.count > 1 else {
            if let id = requestedIds.first,
               let fromIndex = normalTabs.firstIndex(where: { $0.guid == id }) {
                moveNormalTabLocally(from: fromIndex,
                                     to: toIndex,
                                     syncChromiumOrder: syncChromiumOrder)
            }
            return
        }

        let requestedSet = Set(requestedIds)
        let movingIds = normalTabOrder.filter { requestedSet.contains($0) }
        guard movingIds.count > 1,
              let firstSourceIndex = normalTabOrder.firstIndex(of: movingIds[0]) else {
            return
        }

        let beforeOrder = normalTabOrder
        let snappedToIndex = snapDropOutsideSplit(toIndex: normalOrderInsertionIndex(toIndex),
                                                  fromIndex: firstSourceIndex)
        let clampedToIndex = min(max(0, snappedToIndex), normalTabOrder.count)
        let removedBeforeTarget = normalTabOrder
            .prefix(clampedToIndex)
            .filter { requestedSet.contains($0) }
            .count
        var insertIndex = clampedToIndex - removedBeforeTarget

        var newOrder = normalTabOrder.filter { !requestedSet.contains($0) }
        insertIndex = min(max(0, insertIndex), newOrder.count)
        newOrder.insert(contentsOf: movingIds, at: insertIndex)
        guard newOrder != normalTabOrder else { return }

        let movingSet = Set(movingIds)
        var externalChildren: Set<Int> = []
        for tabId in movingIds {
            for childId in nativeRelationGraph.directChildren(of: tabId)
            where !movingSet.contains(childId) {
                externalChildren.insert(childId)
            }
        }

        nativeRelationGraph.fixOpenersAfterMovingSlice(movingSet)
        for childId in externalChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }

        normalTabOrder = newOrder
        updateNormalTabs()
        AppLogDebug(
            "[SidebarMultiDrag] local reorder windowId=\(windowId) " +
            "requestedIds=\(requestedIds) movingIds=\(movingIds) " +
            "toIndex=\(toIndex) snappedToIndex=\(snappedToIndex) " +
            "insertIndex=\(insertIndex) before=\(beforeOrder) after=\(normalTabOrder)"
        )

        if syncChromiumOrder {
            syncNormalTabsRelativeOrderToChromium(tabIds: movingIds)
        }
    }

    /// Reorders a contiguous slice of group members in `normalTabOrder`
    /// as a single atomic operation. The slice's group membership is
    /// invariant; only its position changes.
    ///
    /// - Parameters:
    ///   - memberIds: Member guids in source order. **Must** be
    ///     contiguous in `normalTabOrder`; otherwise the call asserts
    ///     in debug and bails out in release.
    ///   - to: Destination insertion index in `normalTabOrder`. Drops
    ///     in `[s, s+N]` (the slice's own range, inclusive of its
    ///     right edge) are no-ops — callers should already filter
    ///     these via `TabGroupDragContext.hasPositionChanged`, but the
    ///     method double-checks.
    @MainActor
    func moveNormalTabSlice(memberIds: [Int], to: Int) {
        let to = normalOrderInsertionIndex(to)
        guard !memberIds.isEmpty,
              let firstIdx = normalTabOrder.firstIndex(of: memberIds[0]) else {
            AppLogWarn("[TabGroupDrag] moveNormalTabSlice: empty or unknown members=\(memberIds)")
            return
        }
        let n = memberIds.count
        let sourceRange = firstIdx..<(firstIdx + n)
        // Safety clamp — protects against out-of-bounds callers. Valid
        // pre-removal insertions are in [0, normalTabOrder.count].
        let clampedTo = min(max(0, to), normalTabOrder.count)
        if clampedTo != to {
            AppLogWarn("[TabGroupDrag] moveNormalTabSlice clamped to=\(to)→\(clampedTo)")
        }

        // Contiguity check: each subsequent member must sit at firstIdx + offset.
        for offset in 0..<n {
            let expectedIdx = firstIdx + offset
            guard expectedIdx < normalTabOrder.count,
                  normalTabOrder[expectedIdx] == memberIds[offset] else {
                assertionFailure(
                    "[TabGroupDrag] moveNormalTabSlice non-contiguous members=\(memberIds) firstIdx=\(firstIdx)"
                )
                AppLogWarn("[TabGroupDrag] moveNormalTabSlice non-contiguous bail members=\(memberIds)")
                return
            }
        }

        // No-op for drops anywhere inside the source range (inclusive
        // of the right edge — t == s+N inserts immediately past the
        // slice's own right edge, same physical slot).
        guard clampedTo < sourceRange.lowerBound || clampedTo > sourceRange.upperBound else {
            AppLogDebug("[TabGroupDrag] moveNormalTabSlice no-op to=\(clampedTo) source=\(sourceRange)")
            return
        }

        let adjustedTo = clampedTo > sourceRange.upperBound ? clampedTo - n : clampedTo
        let undoBefore = normalTabIdsForUndo
        AppLogDebug(
            "[TabGroupDrag] moveNormalTabSlice members=\(memberIds) " +
            "source=\(sourceRange) to=\(clampedTo) adjustedTo=\(adjustedTo)"
        )

        // 1. Capture cross-slice external children — needed for
        //    locallyFixedOpenerTabIds tracking after the graph fix.
        let memberSet = Set(memberIds)
        var externalChildren: Set<Int> = []
        for m in memberIds {
            for c in nativeRelationGraph.directChildren(of: m)
            where !memberSet.contains(c) {
                externalChildren.insert(c)
            }
        }

        // 2. Mutate normalTabOrder — atomic slice remove + insert.
        normalTabOrder.removeSubrange(sourceRange)
        normalTabOrder.insert(contentsOf: memberIds, at: adjustedTo)

        // 3. Fix opener graph for cross-slice edges only; track in
        //    locallyFixedOpenerTabIds so a subsequent Chromium snapshot
        //    won't revert the local fix-up.
        nativeRelationGraph.fixOpenersAfterMovingSlice(memberSet)
        for childId in externalChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }

        // 4. Re-derive normalTabs from the new normalTabOrder.
        updateNormalTabs()
        recordTabGroupMove(memberIds, before: undoBefore)

        // 5. Mirror the slice's new position to Chromium via an
        //    anchor-based batch call (`moveGroupWithWindowId:tokenHex:
        //    beforeTabId:` or `afterTabId:`). Mirrors the single-tab
        //    path's `syncNormalTabRelativeOrderToChromium`: pick the
        //    right neighbor of the slice's new range for the
        //    beforeTabId form; fall back to the left neighbor for
        //    afterTabId. Anchors are guids in `normalTabOrder`, so
        //    Chromium converts to its own TabStripModel index space
        //    server-side — Mac's `pinnedTabs.count` is intentionally
        //    not used here because it does NOT map 1:1 to Chromium's
        //    pinned region.
        guard let firstMember = tabs.first(where: { $0.guid == memberIds[0] }),
              let token = firstMember.groupToken else {
            AppLogWarn(
                "[TabGroupDrag] moveNormalTabSlice: first member has no groupToken " +
                "id=\(memberIds[0]); skipping Chromium sync"
            )
            return
        }
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        let firstNewIdx = adjustedTo
        let lastNewIdx = adjustedTo + n - 1
        if lastNewIdx + 1 < normalTabOrder.count {
            let anchorTabId = normalTabOrder[lastNewIdx + 1]
            AppLogDebug(
                "[TabGroupDrag] bridge.moveGroup token=\(token) " +
                "beforeTabId=\(anchorTabId)"
            )
            bridge.moveGroup(
                withWindowId: windowId.int64Value,
                tokenHex: token,
                beforeTabId: anchorTabId.int64Value
            )
        } else if firstNewIdx > 0 {
            let anchorTabId = normalTabOrder[firstNewIdx - 1]
            AppLogDebug(
                "[TabGroupDrag] bridge.moveGroup token=\(token) " +
                "afterTabId=\(anchorTabId)"
            )
            bridge.moveGroup(
                withWindowId: windowId.int64Value,
                tokenHex: token,
                afterTabId: anchorTabId.int64Value
            )
        } else {
            AppLogDebug(
                "[TabGroupDrag] moveNormalTabSlice: slice covers entire normal " +
                "zone — no anchor available, skipping Chromium sync"
            )
        }
    }

    /// Cross-window companion to `moveNormalTabSlice`: relocates a
    /// contiguous group slice from THIS window's normal-tab list into
    /// `targetState`'s normal-tab list at `atIndex`.
    ///
    /// Unlike `moveNormalTabSlice`, this method does NOT pre-mutate
    /// this window's `normalTabOrder` — Chromium's atomic detach +
    /// insert (driven via the anchor-based bridge) fires
    /// `TabStripModelChange::kRemoved` on the source and a batched
    /// `TabStripModelChange::kInserted` on the target. The existing
    /// observers in `PhiChromiumCoordinator` propagate those events to
    /// each BrowserState's `tabs` / `normalTabOrder`; we only need to
    /// pre-stage:
    ///   (1) source-side opener-graph cleanup for cross-slice externals
    ///       (because the moved members are leaving this window
    ///       entirely — children that pointed to them must reattach to
    ///       an ancestor that stays);
    ///   (2) a `PendingGroupInsertion` on the target so its observer
    ///       can normalize `normalTabOrder` at the requested position
    ///       when the batched kInserted event arrives.
    ///
    /// WebContents transfer is owned by Chromium. Mac does NOT call
    /// `wrapper.moveSelf(toWindow:)` here — the bridge
    /// `moveGroupWithWindowId:tokenHex:toWindowId:beforeTabId:`/
    /// `afterTabId:` (Task 1's anchor-based methods) drives the
    /// detach + insert + active-tab restore atomically on Chromium's
    /// side (see `tab_groups_proxy.cc` `MoveGroupAcrossStripsImpl`).
    ///
    /// Anchor resolution mirrors `moveNormalTabSlice`'s Chromium-sync
    /// step: pick the **right neighbor** of the destination slot in
    /// target's `normalTabs` for the `beforeTabId` form; fall back to
    /// the **left neighbor** for `afterTabId`. The anchor must be a
    /// guid that lives in the TARGET strip (not the source). Target
    /// normalTabs being empty is treated as a known limitation —
    /// would require a separate "cross-window MoveGroupTo end" bridge
    /// (skipped per plan v1; tear-off to a brand-new window has its
    /// own Task 5 path).
    func moveGroupSliceToWindow(memberIds: [Int], targetState: BrowserState, atIndex: Int) {
        let clampedAtIndex = min(max(0, atIndex), targetState.normalTabs.count)
        if clampedAtIndex != atIndex {
            AppLogWarn(
                "[TabGroupDrag] moveGroupSliceToWindow clamped atIndex=\(atIndex)→" +
                "\(clampedAtIndex) targetCount=\(targetState.normalTabs.count)"
            )
        }
        guard let token = prepareGroupSliceForWindowMove(memberIds: memberIds,
                                                         logContext: "moveGroupSliceToWindow") else {
            return
        }

        // Schedule target-side insertion. The batched kInserted event
        // observed by `targetState`'s observer matches against this
        // pending entry and lands the members at `clampedAtIndex` in
        // target's `normalTabOrder`.
        targetState.scheduleGroupInsertion(memberGuids: memberIds, atIndex: clampedAtIndex)

        // Resolve anchor in target. Prefer right-neighbor (beforeTabId);
        // fall back to left-neighbor (afterTabId). Target normalTabs
        // being empty is a known v1 limitation — see method doc.
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        let srcWindowId = windowId.int64Value
        let dstWindowId = targetState.windowId.int64Value

        if clampedAtIndex < targetState.normalTabs.count {
            let anchorGuid = targetState.normalTabs[clampedAtIndex].guid
            AppLogDebug(
                "[TabGroupDrag] bridge.moveGroup src=\(srcWindowId) dst=\(dstWindowId) " +
                "token=\(token) beforeTabId=\(anchorGuid)"
            )
            bridge.moveGroup(
                withWindowId: srcWindowId,
                tokenHex: token,
                toWindowId: dstWindowId,
                beforeTabId: Int64(anchorGuid)
            )
        } else if clampedAtIndex > 0,
                  clampedAtIndex - 1 < targetState.normalTabs.count {
            let anchorGuid = targetState.normalTabs[clampedAtIndex - 1].guid
            AppLogDebug(
                "[TabGroupDrag] bridge.moveGroup src=\(srcWindowId) dst=\(dstWindowId) " +
                "token=\(token) afterTabId=\(anchorGuid)"
            )
            bridge.moveGroup(
                withWindowId: srcWindowId,
                tokenHex: token,
                toWindowId: dstWindowId,
                afterTabId: Int64(anchorGuid)
            )
        } else {
            AppLogWarn(
                "[TabGroupDrag] moveGroupSliceToWindow: target normalTabs empty " +
                "(clampedAtIndex=\(clampedAtIndex)) — no anchor available, " +
                "skipping bridge call. Source members will stay put."
            )
            // Roll back the target-side schedule so we don't leave a
            // dangling expectation if no bridge call fires.
            targetState.cancelPendingGroupInsertion()
        }
    }

    /// Tear-off variant of `moveGroupSliceToWindow`: detaches the
    /// group identified by `memberIds` from THIS window's strip into a
    /// brand-new Browser window. Chromium owns the new-window creation
    /// (`chrome::MoveGroupToNewWindow`) so Mac does not have to wait
    /// for a target `BrowserState` to be ready — the new window will
    /// appear via the existing `.mainBrowserWindowCreated` notification
    /// flow.
    ///
    /// Window placement (frame around `dropScreenLocation`) is recorded
    /// on `tabDraggingSession`'s pending-placement queue. Even though
    /// whole-group drag does NOT route through `tabDraggingSession`
    /// for its lifecycle (see plan §Task 4.4), reusing the session's
    /// placement queue avoids duplicating the
    /// `.mainBrowserWindowCreated` observer + frame-resolution logic.
    /// The session's observer was registered at app init; it picks up
    /// the next eligible new window and applies the frame.
    ///
    /// As with `moveGroupSliceToWindow`, source-side `normalTabOrder`
    /// is left alone — Chromium's kRemoved events fire and the
    /// existing source observer drops the members from `tabs` /
    /// `normalTabOrder` naturally. We do source-side opener-graph
    /// fixup eagerly because the opener graph is Mac-only state that
    /// Chromium's snapshot won't reconstitute.
    ///
    /// `@MainActor` because `tabDraggingSession` is main-actor
    /// isolated. Callers (chip drag end on the source TabStrip) are
    /// always main-actor anyway.
    @MainActor
    func moveGroupSliceToNewWindow(memberIds: [Int], dropScreenLocation: CGPoint) {
        guard let token = prepareGroupSliceForWindowMove(memberIds: memberIds,
                                                         logContext: "moveGroupSliceToNewWindow") else {
            return
        }

        // Record placement so the upcoming `.mainBrowserWindowCreated`
        // observer (registered at session init) can frame the new
        // window around the drop point. Provide the source NSWindow so
        // the matcher in `handleMainBrowserWindowCreated` skips the
        // source window (defensive — Chromium creates a brand-new
        // window so the source NSWindow shouldn't fire that event, but
        // belt-and-suspenders).
        let sourceWindow = windowController?.window
        tabDraggingSession.recordPendingTearOffWindowPlacement(
            screenLocation: dropScreenLocation,
            sourceWindow: sourceWindow
        )

        // Fire Chromium-side atomic "create new Browser + detach group +
        // insert at index 0 + show window". The new Browser inherits
        // this profile; window placement is applied by the session
        // observer when `.mainBrowserWindowCreated` fires.
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else { return }
        AppLogDebug(
            "[TabGroupDrag] bridge.moveGroupToNewWindow src=\(windowId) " +
            "token=\(token) members=\(memberIds) dropScreen=\(dropScreenLocation)"
        )
        bridge.moveGroupToNewWindow(
            withWindowId: windowId.int64Value,
            tokenHex: token
        )
    }

    /// Moves the group `token` whole into `targetState`'s window, another
    /// Space of this profile, at its new-tab position. Chromium keeps the
    /// group's token, member order and active member.
    @discardableResult
    func moveGroup(_ token: String, toSpaceWindow targetState: BrowserState) -> Bool {
        let memberIds = normalTabs.filter { $0.groupToken == token }.map(\.guid)
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              prepareGroupSliceForWindowMove(memberIds: memberIds, logContext: "moveGroupToSpace") != nil else {
            return false
        }
        let slot = targetState.newTabPositionSlot
        targetState.scheduleGroupInsertion(memberGuids: memberIds, atIndex: slot.normalIndex)
        AppLogDebug(
            "[TabGroupSpaceMove] bridge.moveGroup src=\(windowId) dst=\(targetState.windowId) " +
            "token=\(token) toIndex=\(slot.stripIndex)"
        )
        bridge.moveGroup(withWindowId: windowId.int64Value,
                         tokenHex: token,
                         toWindowId: targetState.windowId.int64Value,
                         to: slot.stripIndex)
        return true
    }

    /// Opens copies of another profile's `tabs` in this window at the new-tab
    /// position, with their `splits` and, when given, as a new `group` with
    /// the same title and color. The pages load in the background;
    /// `activeTabId`'s copy is selected. Space Undo follows the originals'
    /// ids and group token to the copies. Returns false when nothing opened.
    @MainActor
    func openCopies(of tabs: [Tab], group: WebContentGroupInfo? = nil, splits: [SplitGroup] = [],
                    activeTabId: Int?) -> Bool {
        var order: [[AnyHashable: Any]] = tabs.map { tab in
            var entry: [AnyHashable: Any] = ["key": String(tab.guid), "url": tab.url ?? "", "title": tab.title]
            if let customTitle = tab.storedTitle, !customTitle.isEmpty {
                entry["customTitle"] = customTitle
            }
            if let customIcon = tab.customIcon {
                entry["customIcon"] = customIcon
            }
            return entry
        }
        if opensNewTabsAtTop, let firstTab = normalTabs.first {
            order.append(["tabId": firstTab.guid])
        }
        let groups: [[AnyHashable: Any]] = group.map { group in
            [["keys": tabs.map { String($0.guid) },
              "title": group.title,
              "color": group.color.rawValue,
              "collapsed": group.isCollapsed]]
        } ?? []
        let splitEntries: [[AnyHashable: Any]] = splits.map { split in
            ["keys": split.tabIds.map { String($0) },
             "layout": split.layout.rawValue, "fractions": split.fractions,
             "title": split.title ?? "", "icon": split.icon ?? ""]
        }
        let restored = restoreTabs(order: order, groups: groups, splits: splitEntries, loadInBackground: true)
        guard !restored.isEmpty else {
            AppLogWarn("[SpaceMove] openCopies: Chromium restored nothing windowId=\(windowId)")
            return false
        }
        for (key, tabId) in restored {
            SpaceUndoCenter.shared.ids.alias(key, to: String(tabId))
        }
        // The inserted-tabs snapshot is already queued; the copies exist once it lands.
        EventBus.shared.enqueue { [weak self] in
            guard let self else { return }
            if let group, let copyToken = restored.values.lazy
                .compactMap({ id in self.tabs.first { $0.guid == id }?.groupToken }).first {
                SpaceUndoCenter.shared.ids.alias(group.token, to: copyToken)
            }
            if let activeTabId, let tabId = restored[String(activeTabId)] {
                self.tabs.first { $0.guid == tabId }?.makeSelfActive()
            }
        }
        return true
    }

    /// Source-side bookkeeping before a group slice leaves this window:
    /// checks the members are contiguous, re-parents openers that point into
    /// the slice and stashes the members' favicons for the target. Chromium's
    /// removal events then take the members out of `tabs` / `normalTabOrder`.
    /// Returns the group token, or nil when the slice cannot move.
    private func prepareGroupSliceForWindowMove(memberIds: [Int], logContext: String) -> String? {
        guard !memberIds.isEmpty,
              let firstIdx = normalTabOrder.firstIndex(of: memberIds[0]) else {
            AppLogWarn("[TabGroupDrag] \(logContext) empty/unknown members=\(memberIds)")
            return nil
        }
        for offset in memberIds.indices {
            let expectedIdx = firstIdx + offset
            guard expectedIdx < normalTabOrder.count,
                  normalTabOrder[expectedIdx] == memberIds[offset] else {
                assertionFailure(
                    "[TabGroupDrag] \(logContext) non-contiguous members=\(memberIds) firstIdx=\(firstIdx)"
                )
                AppLogWarn("[TabGroupDrag] \(logContext) non-contiguous bail members=\(memberIds)")
                return nil
            }
        }
        guard let firstMember = tabs.first(where: { $0.guid == memberIds[0] }),
              let token = firstMember.groupToken else {
            AppLogWarn("[TabGroupDrag] \(logContext): first member has no groupToken id=\(memberIds[0])")
            return nil
        }

        // Capture cross-slice children before the fix-up, and mark them so
        // a later Chromium snapshot does not revert it.
        let memberSet = Set(memberIds)
        var externalChildren: Set<Int> = []
        for memberId in memberIds {
            for childId in nativeRelationGraph.directChildren(of: memberId)
            where !memberSet.contains(childId) {
                externalChildren.insert(childId)
            }
        }
        nativeRelationGraph.fixOpenersAfterMovingSlice(memberSet)
        for childId in externalChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }

        // The target's `handleNewTabFromChromium` seeds each arriving Tab's
        // `cachedFaviconData` from this stash before its first layout.
        Self.stashCrossWindowFavicons(forMemberIds: memberIds, in: tabs)
        return token
    }

    /// Tear off an ordered batch of normal tabs into a brand-new Browser
    /// window. The caller supplies the selected tab ids, but this method
    /// re-resolves the final member list from `normalTabs` so the destination
    /// order matches the source window's visible order. Split partners are
    /// included defensively so Chromium receives complete split collections
    /// and can move them atomically.
    @MainActor
    @discardableResult
    func moveNormalTabsToNewWindow(tabIds: [Int],
                                   dropScreenLocation: CGPoint) -> Bool {
        let requestedSet = Set(tabIds)
        let expandedSet = multiSelectionTabIdsIncludingSplitPartners(selectedIds: requestedSet)
        let memberIds = normalTabs.map(\.guid).filter { expandedSet.contains($0) }

        guard memberIds.count > 1 else {
            AppLogWarn("[MultiTabDrag] moveNormalTabsToNewWindow needs batch ids=\(tabIds)")
            return false
        }

        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            AppLogWarn("[MultiTabDrag] moveNormalTabsToNewWindow missing bridge")
            return false
        }

        let memberSet = Set(memberIds)
        var externalChildren: Set<Int> = []
        for memberId in memberIds {
            for childId in nativeRelationGraph.directChildren(of: memberId)
            where !memberSet.contains(childId) {
                externalChildren.insert(childId)
            }
        }
        nativeRelationGraph.fixOpenersAfterMovingSlice(memberSet)
        for childId in externalChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }

        let sourceWindow = windowController?.window
        tabDraggingSession.recordPendingTearOffWindowPlacement(
            screenLocation: dropScreenLocation,
            sourceWindow: sourceWindow
        )

        Self.stashCrossWindowFavicons(forMemberIds: memberIds, in: tabs)

        for tab in tabs where memberSet.contains(tab.guid) {
            tab.webContentWrapper?.updateTabCustomValue("")
        }

        AppLogDebug(
            "[MultiTabDrag] moveNormalTabsToNewWindow windowId=\(windowId) " +
            "requestedIds=\(tabIds) memberIds=\(memberIds) dropScreen=\(dropScreenLocation)"
        )
        bridge.moveTabsToNewWindow(
            withWindowId: windowId.int64Value,
            tabIds: memberIds.map { NSNumber(value: Int64($0)) }
        )
        clearMultiSelection()
        return true
    }

    /// Reorder a split pair as a unit. Called from `moveNormalTabLocally` when
    /// the dragged tab is part of a split — both members travel together so
    /// the split collection stays intact, and Chromium's `MoveSplit` is used
    /// instead of per-tab `moveTab` (which would otherwise tear the pair).
    ///
    /// `toIndex` is the destination index the drop layer requested for the
    /// dragged tab; drop positions that fall on or between the two pair
    /// members are treated as no-ops since "between" would mean splitting.
    func moveSplitOrderLocally(group: SplitGroup, to toIndex: Int) {
        var memberIndices: [Int] = []
        for tabId in group.tabIds {
            guard let index = normalTabOrder.firstIndex(of: tabId) else { return }
            memberIndices.append(index)
        }
        guard let runMin = memberIndices.min(), let runMax = memberIndices.max() else { return }
        // Slot order is strip order; a transiently separated split still
        // moves as one block in slot order.
        let memberGuidsInOrder = group.tabIds

        // Snap drops that would land strictly between the panes of *another*
        // split. The per-tab path does this via `snapDropOutsideSplit` from
        // `moveNormalTabLocally`, but the split-as-a-unit branch took an
        // early `return` before that snap ran — so a drag-out-of-group that
        // happened to release on an unrelated adjacent split sent an
        // unsnapped index to the bridge, and Chromium's
        // `TabStripModel::MoveSplitTo` aborted on
        // `CHECK(!destination_split.has_value())` (the contiguity guard in
        // `MoveBreaksSplitContiguity`). Passing `runMin` as `fromIndex` is
        // safe: splits cannot overlap, so this split sits entirely on one
        // side of any other split, and the snap picks the side that matches
        // the drag direction.
        let snappedToIndex = snapDropOutsideSplit(toIndex: toIndex, fromIndex: runMin)

        // Drop on or inside the split's current span → nothing to do.
        if snappedToIndex >= runMin && snappedToIndex <= runMax + 1 {
            return
        }

        // Remove every pane; insert them adjacent at the adjusted index.
        var newOrder = normalTabOrder
        newOrder.removeAll { group.contains(tabId: $0) }

        var insertIndex: Int
        if snappedToIndex > runMax {
            insertIndex = snappedToIndex - group.paneCount
        } else {
            insertIndex = snappedToIndex
        }
        insertIndex = max(0, min(insertIndex, newOrder.count))

        // `insertIndex` is a `normalTabOrder` index, which excludes pinned
        // and bookmark-bound tabs even though those still occupy Chromium
        // strip slots. `moveSplit` → `TabStripModel::MoveSplitTo` expects a
        // full strip index (the block's final post-removal position), so the
        // two spaces diverge whenever such tabs exist — passing the normal
        // index straight through lands the split too far left (or, once
        // `ConstrainMoveIndex` clamps it past the pinned region, at the start
        // of the normal section). Translate via the anchor tab's
        // authoritative Chromium index (`tab.index`, maintained by
        // `UpdateTabIndices` over the entire strip). Resolving from a real
        // tab is robust to whatever is hidden ahead of *or interspersed
        // within* the normal section; a flat pinned-count offset would miss
        // bookmark tabs sitting between visible normal tabs. The split's own
        // strip indices are subtracted when they sit left of the anchor
        // because Chromium reports the destination after the panes are removed.
        func stripIndexOf(_ guid: Int) -> Int? {
            tabs.first(where: { $0.guid == guid })?.index
        }
        let memberStrips = memberGuidsInOrder.compactMap { stripIndexOf($0) }
        func removedLeftOf(_ stripIndex: Int) -> Int {
            memberStrips.filter { $0 < stripIndex }.count
        }
        let stripToIndex: Int?
        if insertIndex < newOrder.count, let anchor = stripIndexOf(newOrder[insertIndex]) {
            stripToIndex = anchor - removedLeftOf(anchor)
        } else if let last = newOrder.last, let anchor = stripIndexOf(last) {
            stripToIndex = anchor - removedLeftOf(anchor) + 1
        } else {
            stripToIndex = nil
        }
        guard let stripToIndex else { return }

        newOrder.insert(contentsOf: memberGuidsInOrder, at: insertIndex)
        normalTabOrder = newOrder
        normalTabs = normalTabOrder.compactMap { guid in
            tabs.first { $0.guid == guid && !$0.isLentToAthena }
        }

        ChromiumLauncher.sharedInstance().bridge?.moveSplit(
            group.id,
            to: Int32(stripToIndex),
            windowId: windowId.int64Value)
    }

    func syncNormalTabsRelativeOrderToChromium(tabIds: [Int]) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            AppLogDebug(
                "[SidebarMultiDrag] Chromium sync skipped: no bridge " +
                "windowId=\(windowId) tabIds=\(tabIds) order=\(normalTabOrder)"
            )
            return
        }
        let operations = normalTabRelativeOrderSyncOperations(tabIds: tabIds)
        AppLogDebug(
            "[SidebarMultiDrag] Chromium sync plan windowId=\(windowId) " +
            "tabIds=\(tabIds) order=\(normalTabOrder) operations=\(operations)"
        )
        for operation in operations {
            switch operation {
            case .tab(let move):
                syncNormalTabRelativeOrderToChromium(move, bridge: bridge)
            case .split(let splitId, let splitTabIds, let toIndex):
                AppLogDebug(
                    "[SidebarMultiDrag] bridge.moveSplit splitId=\(splitId) " +
                    "tabIds=\(splitTabIds) toIndex=\(toIndex)"
                )
                bridge.moveSplit(splitId,
                                 to: Int32(toIndex),
                                 windowId: windowId.int64Value)
            }
        }
    }

    func normalTabRelativeOrderSyncOperations(tabIds: [Int]) -> [NormalTabRelativeOrderSyncOperation] {
        let movingIds = normalTabRelativeOrderMovingIds(tabIds: tabIds)
        guard !movingIds.isEmpty else { return [] }
        let units = normalTabRelativeOrderSyncUnits(movingIds: movingIds)
        guard units.contains(where: \.isSplit) else {
            return normalTabRelativeOrderTabSyncMoves(tabIds: tabIds).map {
                .tab($0)
            }
        }
        guard movingIds.count > 1 else {
            return units.flatMap { unit -> [NormalTabRelativeOrderSyncOperation] in
                if let splitId = unit.splitId {
                    guard let toIndex = splitInsertionIndex(for: unit.tabIds) else { return [] }
                    return [.split(splitId: splitId, tabIds: unit.tabIds, toIndex: toIndex)]
                }
                return normalTabRelativeOrderSyncMove(tabId: unit.firstTabId).map {
                    [.tab($0)]
                } ?? []
            }
        }
        guard let firstIndex = normalTabOrder.firstIndex(of: movingIds[0]),
              let lastIndex = normalTabOrder.firstIndex(of: movingIds[movingIds.count - 1]),
              lastIndex - firstIndex + 1 == movingIds.count else {
            return units.flatMap { unit -> [NormalTabRelativeOrderSyncOperation] in
                if let splitId = unit.splitId {
                    guard let toIndex = splitInsertionIndex(for: unit.tabIds) else { return [] }
                    return [.split(splitId: splitId, tabIds: unit.tabIds, toIndex: toIndex)]
                }
                return normalTabRelativeOrderSyncMove(tabId: unit.firstTabId).map {
                    [.tab($0)]
                } ?? []
            }
        }

        var simulatedStripOrder = chromiumStripOrderForRelativeSync()
        var operations: [NormalTabRelativeOrderSyncOperation] = []

        if lastIndex + 1 < normalTabOrder.count {
            var anchorTabId = splitSafeBeforeAnchorTabId(normalTabOrder[lastIndex + 1])
            for unit in units.reversed() {
                if let splitId = unit.splitId {
                    guard let toIndex = moveTabIdsInSimulatedStrip(unit.tabIds,
                                                                   before: anchorTabId,
                                                                   order: &simulatedStripOrder) else {
                        continue
                    }
                    operations.append(.split(splitId: splitId,
                                             tabIds: unit.tabIds,
                                             toIndex: toIndex))
                } else {
                    let move = NormalTabRelativeOrderMove(tabId: unit.firstTabId,
                                                          anchor: .before(anchorTabId))
                    _ = moveTabIdsInSimulatedStrip(unit.tabIds,
                                                   before: anchorTabId,
                                                   order: &simulatedStripOrder)
                    operations.append(.tab(move))
                }
                anchorTabId = unit.firstTabId
            }
            return operations
        }

        if firstIndex > 0 {
            var anchorTabId = splitSafeAfterAnchorTabId(normalTabOrder[firstIndex - 1])
            for unit in units {
                if let splitId = unit.splitId {
                    guard let toIndex = moveTabIdsInSimulatedStrip(unit.tabIds,
                                                                   after: anchorTabId,
                                                                   order: &simulatedStripOrder) else {
                        continue
                    }
                    operations.append(.split(splitId: splitId,
                                             tabIds: unit.tabIds,
                                             toIndex: toIndex))
                } else {
                    let move = NormalTabRelativeOrderMove(tabId: unit.firstTabId,
                                                          anchor: .after(anchorTabId))
                    _ = moveTabIdsInSimulatedStrip(unit.tabIds,
                                                   after: anchorTabId,
                                                   order: &simulatedStripOrder)
                    operations.append(.tab(move))
                }
                anchorTabId = unit.lastTabId
            }
            return operations
        }

        return []
    }

    private func syncNormalTabRelativeOrderToChromium(_ move: NormalTabRelativeOrderMove,
                                                      bridge: PhiChromiumBridgeProtocol) {
        switch move.anchor {
        case .before(let anchorTabId):
            AppLogDebug(
                "[SidebarMultiDrag] bridge.moveTab tabId=\(move.tabId) " +
                "beforeTabId=\(anchorTabId)"
            )
            bridge.moveTab(withWindowId: windowId.int64Value,
                           tabId: move.tabId.int64Value,
                           beforeTabId: anchorTabId.int64Value)
        case .after(let anchorTabId):
            AppLogDebug(
                "[SidebarMultiDrag] bridge.moveTab tabId=\(move.tabId) " +
                "afterTabId=\(anchorTabId)"
            )
            bridge.moveTab(withWindowId: windowId.int64Value,
                           tabId: move.tabId.int64Value,
                           afterTabId: anchorTabId.int64Value)
        }
    }

    func normalTabRelativeOrderSyncMoves(tabIds: [Int]) -> [NormalTabRelativeOrderMove] {
        normalTabRelativeOrderTabSyncMoves(tabIds: tabIds)
    }

    /// Builds a post-membership move whose anchor stays inside the target group.
    /// A Chromium tab hidden from `normalTabOrder` can otherwise turn an
    /// external visible anchor into a move that removes the tab from the group.
    func normalTabRelativeOrderSyncMove(
        tabId: Int,
        withinGroupToken groupToken: String
    ) -> NormalTabRelativeOrderMove? {
        guard let movedIndex = normalTabOrder.firstIndex(of: tabId),
              tabs.first(where: { $0.guid == tabId })?.groupToken == groupToken else {
            return nil
        }

        if movedIndex + 1 < normalTabOrder.count {
            let rightTabId = normalTabOrder[movedIndex + 1]
            if tabs.first(where: { $0.guid == rightTabId })?.groupToken == groupToken {
                let anchorTabId = splitSafeBeforeAnchorTabId(rightTabId)
                if tabs.first(where: { $0.guid == anchorTabId })?.groupToken == groupToken {
                    return NormalTabRelativeOrderMove(
                        tabId: tabId,
                        anchor: .before(anchorTabId)
                    )
                }
            }
        }

        if movedIndex > 0 {
            let leftTabId = normalTabOrder[movedIndex - 1]
            if tabs.first(where: { $0.guid == leftTabId })?.groupToken == groupToken {
                let anchorTabId = splitSafeAfterAnchorTabId(leftTabId)
                if tabs.first(where: { $0.guid == anchorTabId })?.groupToken == groupToken {
                    return NormalTabRelativeOrderMove(
                        tabId: tabId,
                        anchor: .after(anchorTabId)
                    )
                }
            }
        }

        return nil
    }

    func syncNormalTabRelativeOrderToChromium(
        tabId: Int,
        withinGroupToken groupToken: String
    ) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return
        }
        guard let move = normalTabRelativeOrderSyncMove(
            tabId: tabId,
            withinGroupToken: groupToken
        ) else {
            AppLogWarn(
                "[TAB_GROUPS][SIDEBAR_DRAG] group-relative Chromium sync skipped " +
                "windowId=\(windowId) tabId=\(tabId) token=\(groupToken) " +
                "order=\(normalTabOrder)"
            )
            return
        }
        syncNormalTabRelativeOrderToChromium(move, bridge: bridge)
    }

    private func normalTabRelativeOrderTabSyncMoves(tabIds: [Int]) -> [NormalTabRelativeOrderMove] {
        let movingIds = normalTabRelativeOrderMovingIds(tabIds: tabIds)
        guard !movingIds.isEmpty else { return [] }
        guard movingIds.count > 1 else {
            return movingIds.compactMap { normalTabRelativeOrderSyncMove(tabId: $0) }
        }
        guard let firstIndex = normalTabOrder.firstIndex(of: movingIds[0]),
              let lastIndex = normalTabOrder.firstIndex(of: movingIds[movingIds.count - 1]),
              lastIndex - firstIndex + 1 == movingIds.count else {
            return movingIds.compactMap { normalTabRelativeOrderSyncMove(tabId: $0) }
        }

        if lastIndex + 1 < normalTabOrder.count {
            var anchorTabId = splitSafeBeforeAnchorTabId(normalTabOrder[lastIndex + 1])
            return movingIds.reversed().map { tabId in
                defer { anchorTabId = tabId }
                return NormalTabRelativeOrderMove(tabId: tabId, anchor: .before(anchorTabId))
            }
        }

        if firstIndex > 0 {
            var anchorTabId = splitSafeAfterAnchorTabId(normalTabOrder[firstIndex - 1])
            return movingIds.map { tabId in
                defer { anchorTabId = tabId }
                return NormalTabRelativeOrderMove(tabId: tabId, anchor: .after(anchorTabId))
            }
        }

        return []
    }

    private func normalTabRelativeOrderMovingIds(tabIds: [Int]) -> [Int] {
        var seen = Set<Int>()
        let requestedIds = tabIds.filter { seen.insert($0).inserted }
        let requestedSet = Set(requestedIds)
        return normalTabOrder.filter { requestedSet.contains($0) }
    }

    private func normalTabRelativeOrderSyncUnits(movingIds: [Int]) -> [NormalTabRelativeOrderSyncUnit] {
        var units: [NormalTabRelativeOrderSyncUnit] = []
        var consumed = Set<Int>()
        let movingSet = Set(movingIds)
        for tabId in movingIds {
            if consumed.contains(tabId) { continue }
            if let group = splitGroup(forTabId: tabId),
               !group.isPinned,
               group.tabIds.allSatisfy({ movingSet.contains($0) }) {
                let pairIds = movingIds.filter { group.contains(tabId: $0) }
                if pairIds.count == group.paneCount {
                    units.append(NormalTabRelativeOrderSyncUnit(tabIds: pairIds,
                                                                splitId: group.id))
                    consumed.formUnion(pairIds)
                    continue
                }
            }
            units.append(NormalTabRelativeOrderSyncUnit(tabIds: [tabId],
                                                        splitId: nil))
            consumed.insert(tabId)
        }
        return units
    }

    private func chromiumStripOrderForRelativeSync() -> [Int] {
        let ordered = tabs.sorted { lhs, rhs in
            if lhs.index == rhs.index { return lhs.guid < rhs.guid }
            return lhs.index < rhs.index
        }.map(\.guid)
        return ordered.isEmpty ? normalTabOrder : ordered
    }

    private func moveTabIdsInSimulatedStrip(_ tabIds: [Int],
                                            before anchorTabId: Int,
                                            order: inout [Int]) -> Int? {
        moveTabIdsInSimulatedStrip(tabIds,
                                   insertionIndex: { $0.firstIndex(of: anchorTabId) },
                                   order: &order)
    }

    private func moveTabIdsInSimulatedStrip(_ tabIds: [Int],
                                            after anchorTabId: Int,
                                            order: inout [Int]) -> Int? {
        moveTabIdsInSimulatedStrip(tabIds,
                                   insertionIndex: { currentOrder in
                                       currentOrder.firstIndex(of: anchorTabId).map { $0 + 1 }
                                   },
                                   order: &order)
    }

    private func moveTabIdsInSimulatedStrip(_ tabIds: [Int],
                                            insertionIndex: ([Int]) -> Int?,
                                            order: inout [Int]) -> Int? {
        let movingSet = Set(tabIds)
        guard order.contains(where: { movingSet.contains($0) }) else { return nil }
        order.removeAll { movingSet.contains($0) }
        let insertIndex = min(max(0, insertionIndex(order) ?? order.count), order.count)
        order.insert(contentsOf: tabIds, at: insertIndex)
        return insertIndex
    }

    private func splitInsertionIndex(for tabIds: [Int]) -> Int? {
        var order = chromiumStripOrderForRelativeSync()
        guard let firstTabId = tabIds.first,
              let currentIndex = order.firstIndex(of: firstTabId) else {
            return nil
        }
        return moveTabIdsInSimulatedStrip(tabIds,
                                          insertionIndex: { _ in currentIndex },
                                          order: &order)
    }

    private func syncNormalTabRelativeOrderToChromium(tabId: Int) {
        guard let bridge = ChromiumLauncher.sharedInstance().bridge,
              let move = normalTabRelativeOrderSyncMove(tabId: tabId) else {
            return
        }
        switch move.anchor {
        case .before(let anchorTabId):
            bridge.moveTab(withWindowId: windowId.int64Value,
                           tabId: move.tabId.int64Value,
                           beforeTabId: anchorTabId.int64Value)
        case .after(let anchorTabId):
            bridge.moveTab(withWindowId: windowId.int64Value,
                           tabId: move.tabId.int64Value,
                           afterTabId: anchorTabId.int64Value)
        }
    }

    private func normalTabRelativeOrderSyncMove(tabId: Int) -> NormalTabRelativeOrderMove? {
        guard let movedIndex = normalTabOrder.firstIndex(of: tabId) else {
            return nil
        }

        if movedIndex + 1 < normalTabOrder.count {
            let anchorTabId = splitSafeBeforeAnchorTabId(
                normalTabOrder[movedIndex + 1])
            return NormalTabRelativeOrderMove(tabId: tabId, anchor: .before(anchorTabId))
        }

        if movedIndex > 0 {
            let anchorTabId = splitSafeAfterAnchorTabId(
                normalTabOrder[movedIndex - 1])
            return NormalTabRelativeOrderMove(tabId: tabId, anchor: .after(anchorTabId))
        }

        return nil
    }

    /// The first pane of `anchorTabId`'s split when the split is contiguous
    /// in `normalTabOrder`, so an insertion "before" lands before the whole
    /// split; the tab itself otherwise.
    private func splitSafeBeforeAnchorTabId(_ anchorTabId: Int) -> Int {
        guard let group = splitGroup(forTabId: anchorTabId),
              isSplitContiguousInNormalOrder(group) else {
            return anchorTabId
        }
        return group.firstTabId
    }

    /// The last pane of `anchorTabId`'s split when the split is contiguous
    /// in `normalTabOrder`, so an insertion "after" lands after the whole
    /// split; the tab itself otherwise.
    private func splitSafeAfterAnchorTabId(_ anchorTabId: Int) -> Int {
        guard let group = splitGroup(forTabId: anchorTabId),
              isSplitContiguousInNormalOrder(group) else {
            return anchorTabId
        }
        return group.lastTabId
    }

    private func isSplitContiguousInNormalOrder(_ group: SplitGroup) -> Bool {
        var indices: [Int] = []
        for tabId in group.tabIds {
            guard let index = normalTabOrder.firstIndex(of: tabId) else { return false }
            indices.append(index)
        }
        return indices.enumerated().allSatisfy { $0.element == indices[0] + $0.offset }
    }
    
    /// Reserve the new-tab position for a live Space transfer and return the
    /// matching Chromium strip index.
    func scheduleSpaceTabMove(tabGuid: Int) -> Int {
        let slot = newTabPositionSlot
        scheduleNormalTabInsertion(tabGuid: tabGuid, at: slot.normalIndex)
        return slot.stripIndex
    }

    func scheduleNormalTabInsertion(tabGuid: Int, at index: Int) {
        pendingNormalTabInsertions = [PendingNormalTabInsertion(url: nil,
                                                                guid: tabGuid,
                                                                expectedGroupToken: nil,
                                                                index: index,
                                                                syncChromiumOrder: true)]
    }

    func scheduleNextNormalTabInsertion(at index: Int,
                                        syncChromiumOrder: Bool,
                                        expectedGroupToken: String? = nil) {
        if !pendingNormalTabInsertions.isEmpty {
            AppLogWarn("[NativeTab] overriding pending normal tab insertion windowId=\(windowId)")
        }
        pendingNormalTabInsertions = [PendingNormalTabInsertion(url: "",
                                                                guid: nil,
                                                                expectedGroupToken: expectedGroupToken,
                                                                index: index,
                                                                syncChromiumOrder: syncChromiumOrder)]
    }

    @discardableResult
    private func consumePendingNormalTabInsertion(for tab: Tab) -> Bool {
        guard let position = pendingNormalTabInsertions.firstIndex(where: { $0.matches(tab: tab) }) else {
            return false
        }
        let pending = pendingNormalTabInsertions.remove(at: position)
        insertIntoNormalTabOrder(tabGuid: tab.guid,
                                 at: pending.index,
                                 syncChromiumOrder: pending.syncChromiumOrder)
        if let icon = pending.icon { tab.customIcon = icon }
        return true
    }

    private func scheduleGroupedTabInsertion(at index: Int, groupToken: String, url: String, icon: String?) {
        let pending = PendingGroupedTabInsertion(
            id: UUID(),
            groupToken: groupToken,
            url: url,
            index: index,
            existingTabGuids: Set(tabs.map(\.guid)),
            icon: icon
        )
        pendingGroupedTabInsertions.append(pending)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.pendingGroupedTabInsertionTimeoutSeconds
        ) { [weak self] in
            self?.pendingGroupedTabInsertions.removeAll { $0.id == pending.id }
        }
    }

    @discardableResult
    private func consumePendingGroupedTabInsertion(for tab: Tab) -> Bool {
        guard let groupToken = tab.groupToken, let tabURL = tab.url else {
            return false
        }
        let pendingIndex = pendingGroupedTabInsertions.firstIndex(where: { pending in
            !pending.existingTabGuids.contains(tab.guid)
                && pending.groupToken == groupToken
                && URLProcessor.areEquivalentForOriginNavigation(tabURL, pending.url)
        })
        guard let pendingIndex else { return false }
        let pending = pendingGroupedTabInsertions.remove(at: pendingIndex)
        if let icon = pending.icon { tab.customIcon = icon }
        insertIntoNormalTabOrder(
            tabGuid: tab.guid,
            at: pending.index,
            syncChromiumOrder: false
        )
        return true
    }

    /// Source-driven companion: called by another window's
    /// `moveGroupSliceToWindow` before firing Chromium's atomic
    /// detach + insert. This (target) state's
    /// `handleNewTabFromChromium` consumes the pending entry as
    /// member tabs arrive, landing them at the requested base index.
    /// See `PendingGroupInsertion` doc for details.
    func scheduleGroupInsertion(memberGuids: [Int], atIndex: Int) {
        let atIndex = normalOrderInsertionIndex(atIndex)
        pendingGroupInsertion = PendingGroupInsertion(
            memberGuids: Set(memberGuids),
            atIndex: atIndex,
            arrivedCount: 0,
            requestedAt: Date()
        )
        AppLogDebug(
            "[TabGroupDrag] scheduleGroupInsertion windowId=\(windowId) " +
            "members=\(memberGuids) atIndex=\(atIndex)"
        )
    }

    /// Drop the pending group insertion. Used when the source side
    /// decides not to fire the bridge after all (e.g. no anchor
    /// available in target). Leaving a dangling entry would interfere
    /// with subsequent legitimate insertions in this target.
    func cancelPendingGroupInsertion() {
        if pendingGroupInsertion != nil {
            AppLogDebug("[TabGroupDrag] cancelPendingGroupInsertion windowId=\(windowId)")
            pendingGroupInsertion = nil
        }
    }

    // MARK: - Cross-window favicon stash

    /// Shared cross-window favicon stash, keyed by Chromium tab guid.
    /// Written by the source-side cross-window / tear-off paths just
    /// before firing the Chromium bridge call; read and consumed by
    /// ANY BrowserState's `handleNewTabFromChromium` when the
    /// corresponding kInserted lands the tab on the destination side.
    ///
    /// Why a global static rather than per-BrowserState state: the
    /// tear-off path creates a brand-new BrowserState that doesn't
    /// exist when the source fires the bridge, so the per-target
    /// `pendingGroupInsertion` channel isn't reachable. Tab guids are
    /// stable across cross-window moves (WebContents identity, not
    /// TabStripModel slot), so a guid-keyed global lookup serves both
    /// cross-window-into-existing AND tear-off without forking the
    /// mechanism.
    ///
    /// Why the destination wrapper can't supply the favicon itself:
    /// the bridge wrapper on the destination side is a fresh ObjC
    /// instance whose `favIconData` starts at nil, and Chromium fires
    /// favicon KVO only on actual favicon changes — cross-window
    /// WebContents transfer is not such a change. Without this seed
    /// the chip mosaic stays blank for normal sites until the user
    /// re-navigates a member. NTP / `phi://` / `chrome://` slots are
    /// unaffected because their URL classifier in
    /// `collectMosaicFaviconData` returns the shared default bytes
    /// regardless of Tab favicon state.
    ///
    /// Stale entries (>`crossWindowFaviconStashTimeoutSeconds`) are
    /// evicted lazily on the next consume — defensive against drag
    /// paths where Chromium rejects or never fires the move.
    ///
    /// Concurrency: all callers (drag-end on the source strip, EventBus
    /// dispatch on the destination) run on the main thread by the
    /// project-wide convention shared with the rest of `BrowserState`.
    /// We don't mark these `@MainActor` because peer instance methods
    /// (`handleNewTabFromChromium`, `moveGroupSliceToWindow`,
    /// `moveTabToWindowJoiningGroup`) are nonisolated and would
    /// otherwise need to await, which the existing call chains don't
    /// support.
    private static var crossWindowFaviconStash: [Int: (data: Data, requestedAt: Date)] = [:]
    private static let crossWindowFaviconStashTimeoutSeconds: TimeInterval = 4.0

    /// Capture `liveFaviconData ?? cachedFaviconData` for each of
    /// `memberIds` from `sourceTabs` and write the non-nil bytes into
    /// the shared cross-window favicon stash. Called by both
    /// `moveGroupSliceToWindow` and `moveGroupSliceToNewWindow`
    /// immediately before firing their respective bridge calls.
    static func stashCrossWindowFavicons(forMemberIds memberIds: [Int], in sourceTabs: [Tab]) {
        let now = Date()
        var stashed = 0
        for memberId in memberIds {
            guard let member = sourceTabs.first(where: { $0.guid == memberId }),
                  let data = member.liveFaviconData ?? member.cachedFaviconData else {
                continue
            }
            crossWindowFaviconStash[memberId] = (data, now)
            stashed += 1
        }
        AppLogDebug(
            "[TabGroupDrag] stashCrossWindowFavicons captured=\(stashed)/\(memberIds.count)"
        )
    }

    /// Consume the stashed favicon bytes for `tabGuid`, if any.
    /// Returns nil when no entry exists or the entry is stale (older
    /// than `crossWindowFaviconStashTimeoutSeconds`). Stale entries
    /// are evicted opportunistically on every consume to keep the
    /// dict from leaking in pathological drag paths.
    static func consumeCrossWindowFavicon(for tabGuid: Int) -> Data? {
        let now = Date()
        crossWindowFaviconStash = crossWindowFaviconStash.filter { _, entry in
            now.timeIntervalSince(entry.requestedAt) <= crossWindowFaviconStashTimeoutSeconds
        }
        return crossWindowFaviconStash.removeValue(forKey: tabGuid)?.data
    }

    /// Moves an existing normal tab immediately to one side of `anchorTabId`
    /// in both the Swift `normalTabOrder` and the Chromium tab strip.
    /// Used by split creation: bridge-created tabs that arrive without an
    /// `insertAfterTabId` hint are appended at the end of the strip, so the
    /// new pane would otherwise sit far from its partner instead of next to
    /// it before `createSplit` is sent.
    func placeTabAdjacent(tabId: Int, to anchorTabId: Int, on slot: SplitSlot) {
        guard tabId != anchorTabId,
              let anchorIdx = normalTabOrder.firstIndex(of: anchorTabId) else { return }
        let currentIdx = normalTabOrder.firstIndex(of: tabId)
        // Account for the upcoming removal of `tabId` if it currently sits
        // at or before the anchor, so the post-removal index for the anchor
        // shifts down by one.
        let adjustedAnchorIdx: Int
        if let currentIdx, currentIdx <= anchorIdx {
            adjustedAnchorIdx = anchorIdx - 1
        } else {
            adjustedAnchorIdx = anchorIdx
        }
        let targetIdx: Int
        switch slot {
        case .right: targetIdx = adjustedAnchorIdx + 1
        case .left:  targetIdx = adjustedAnchorIdx
        }
        if currentIdx == targetIdx {
            // The Swift order may already show the tab adjacent (the decision
            // engine inserts an opener's child next to it with
            // syncChromiumOrder: false), while the Chromium strip still has the
            // bridge-created pane at the append slot. Push the relative order to
            // Chromium so the imminent createSplit pivots on the pane in place
            // instead of relocating the whole split to the strip's end.
            syncNormalTabRelativeOrderToChromium(tabId: tabId)
            return
        }
        insertIntoNormalTabOrder(tabGuid: tabId, at: targetIdx, syncChromiumOrder: true)
    }
    
    /// Inserts a tab guid into `normalTabOrder` at the requested index.
    /// - Parameters:
    ///   - tabGuid: Chromium tab guid.
    ///   - index: Destination index relative to `normalTabs`.
    /// Where a tab sits among the tabs the tab list shows, not counting tabs
    /// the same gesture already moved out of it.
    func tabListIndexForUndo(of tabId: Int) -> Int {
        let traditionalLayout = PhiPreferences.GeneralSettings.loadLayoutMode().isTraditional
        return normalTabOrder.prefix { $0 != tabId }.filter { id in
            guard let tab = tabs.first(where: { $0.guid == id }), !tab.isPinned else { return false }
            let isUnbound = tab.guidInLocalDB?.isEmpty != false || Self.isPeekOpenerGuid(tab.guidInLocalDB)
            return isUnbound || (traditionalLayout && bookmarkGuidBacking(tab) != nil)
        }.count
    }

    /// Moves a live tab for Space Undo into the tab list, or onto a pinned
    /// record or a bookmark whose write may still be queued.
    func rebindTabForUndo(_ tab: Tab, to place: TabBindingUndoCommand.Place) {
        switch place {
        case .tabList(let index):
            setBinding(nil, for: tab)
            tab.isPinned = false
            insertIntoNormalTabOrder(tabGuid: tab.guid, at: index, syncChromiumOrder: true)
        case .pinned(let guid):
            detachNormalTabFromGroupForPinning(tab)
            setBinding(guid, for: tab)
            tab.isPinned = true
            updateNormalTabs()
        case .bookmark(let guid):
            prepareNormalTabForBookmark(tab, bookmarkGuid: guid)
            tab.isPinned = false
            updateNormalTabs()
        }
    }

    func insertIntoNormalTabOrder(tabGuid: Int, at index: Int, syncChromiumOrder: Bool = false) {
        normalTabOrder.removeAll { $0 == tabGuid }

        let insertIndex = min(max(0, index), normalTabOrder.count)
        normalTabOrder.insert(tabGuid, at: insertIndex)
        // Preserve group contiguity: if the newly placed tab is a
        // non-member of the surrounding group (e.g. a bookmark
        // opened while the active tab sits inside a group), shove
        // it out past the group's last member so the strip's
        // currentGroupRuns doesn't split into two runs of the same
        // token (which trips the empty-chip-slot artifact in
        // layoutNormalWithGroups).
        relocateInterloperOutOfGroupRun(tabGuid: tabGuid)
        updateNormalTabs()
        if syncChromiumOrder {
            syncNormalTabRelativeOrderToChromium(tabId: tabGuid)
        }
    }

    /// Mirror of `relocateJoinerIntoGroupRun`: handles the case where
    /// a tab that is *not* a member of a group lands between two of
    /// that group's members in `normalTabOrder`. Moves it to just
    /// after the group's last member. No-op when the tab is at the
    /// strip's edge or when its neighbors don't share a group token.
    private func relocateInterloperOutOfGroupRun(tabGuid: Int) {
        guard let tab = tabs.first(where: { $0.guid == tabGuid }) else { return }
        guard let currentIdx = normalTabOrder.firstIndex(of: tabGuid) else { return }
        let interloperToken = tab.groupToken
        let leftIdx = currentIdx - 1
        let rightIdx = currentIdx + 1
        guard leftIdx >= 0, rightIdx < normalTabOrder.count else { return }
        let leftToken = tabs.first(where: { $0.guid == normalTabOrder[leftIdx] })?.groupToken
        let rightToken = tabs.first(where: { $0.guid == normalTabOrder[rightIdx] })?.groupToken
        guard let splittingToken = leftToken,
              splittingToken == rightToken,
              splittingToken != interloperToken else { return }

        var lastMemberIdx: Int?
        for (idx, guid) in normalTabOrder.enumerated() where idx != currentIdx {
            if tabs.first(where: { $0.guid == guid })?.groupToken == splittingToken {
                if lastMemberIdx == nil || idx > lastMemberIdx! {
                    lastMemberIdx = idx
                }
            }
        }
        guard let last = lastMemberIdx else { return }

        normalTabOrder.remove(at: currentIdx)
        // Post-removal indexing: when the interloper was *before*
        // the last member, removing it shifts the last member down
        // by one and we re-insert at that shifted index +1 = `last`;
        // when it was *after*, `last` is unchanged and we insert at
        // `last + 1`.
        let targetIdx = (currentIdx < last) ? last : (last + 1)
        let safeIdx = min(targetIdx, normalTabOrder.count)
        normalTabOrder.insert(tabGuid, at: safeIdx)
        AppLogDebug(
            "[TAB_GROUPS] relocated interloper tabId=\(tabGuid) " +
            "from=\(currentIdx) to=\(safeIdx) splittingToken=\(splittingToken)"
        )
    }

    /// Synchronous companion to `handleTabJoinedGroup` /
    /// `handleTabLeftGroup`: applies a group-membership change on the Mac
    /// side immediately, instead of waiting for Chromium's `kJoined` /
    /// `kLeft` to round-trip back through the async `EventBus` hop.
    ///
    /// Why this exists: `bridge.addTabsToGroup` /
    /// `bridge.removeTabsFromGroup` / `bridge.createGroupFromTabs` all
    /// return synchronously, but the corresponding
    /// `TabGroupEvent.tabJoinedGroup` / `tabLeftGroup` ride the
    /// `EventBus.send` FIFO main queue and don't land until
    /// at least the next runloop tick. If the caller also synchronously
    /// repositioned the tab (e.g. sidebar drag dropped it inside a
    /// group's child range via `moveNormalTabLocally`), the strip ends
    /// up in a `[member, non-member(stale), member]` state for that
    /// window — `TabStrip.currentGroupRuns()`'s contiguity assertion
    /// fires if a layout pass lands during the gap (most reliably when
    /// the user switches to Comfortable and the horizontal strip mounts
    /// for the first time).
    ///
    /// The authoritative async event handler is a no-op when the state
    /// it would set already matches: `handleTabJoinedGroup` early-
    /// returns inside `relocateJoinerIntoGroupRun` once the joiner is
    /// adjacent, and `handleTabLeftGroup`'s `tab.groupToken == token`
    /// guard skips the body entirely.
    @MainActor
    func applyOptimisticGroupMembership(tabId: Int, newToken: String?) {
        applyOptimisticGroupMembership(updates: [(tabId, newToken)])
    }

    /// Batched variant of `applyOptimisticGroupMembership(tabId:newToken:)`.
    /// All token mutations land first, then the relocates run, then a
    /// single `updateNormalTabs()` publishes the result — so a split pair
    /// leaving / joining a group together never goes through the transient
    /// `[member, non-member(stale), member]` state that trips
    /// `TabStrip.currentGroupRuns()`'s contiguity assertion.
    @MainActor
    func applyOptimisticGroupMembership(updates: [(tabId: Int, newToken: String?)]) {
        var effective: [(tab: Tab, newToken: String?)] = []
        for (tabId, newToken) in updates {
            guard let tab = tabs.first(where: { $0.guid == tabId }),
                  tab.groupToken != newToken else { continue }
            effective.append((tab, newToken))
        }
        guard !effective.isEmpty else { return }
        for (tab, newToken) in effective {
            tab.groupToken = newToken
        }
        for (tab, newToken) in effective {
            if let newToken {
                relocateJoinerIntoGroupRun(tabId: tab.guid, token: newToken)
            }
            // Always run the interloper relocate: when leaving a group (or
            // moving between groups), the tab's old position may still sit
            // mid-run of the old group's members, which would split that
            // group as soon as `tab.groupToken` no longer matches them.
            relocateInterloperOutOfGroupRun(tabGuid: tab.guid)
        }
        updateNormalTabs()
    }

    /// Clamps a pinned insert index so it never lands between the two
    /// records of a pinned split pair. The strip and the sidebar both pair
    /// by partner guid and render the pair as one merged cell wherever its
    /// records sit, so an interior index would silently persist a record
    /// order that diverges from every visible order. Snapping past the
    /// pair matches the reachable producers (drops on the pair's right).
    /// Live-only splits whose membership hasn't persisted yet are not
    /// detected — the drop-index tail fix upstream covers those.
    static func pinnedInsertIndexOutsideSplit(_ index: Int, pinnedTabs: [Tab]) -> Int {
        guard index > 0, index < pinnedTabs.count else { return index }
        func sharesSplit(_ first: Tab, _ second: Tab) -> Bool {
            guard let secondGuid = second.guidInLocalDB, !secondGuid.isEmpty else { return false }
            return first.splitPartnerGuid == secondGuid || first.splitPaneGuids.contains(secondGuid)
        }
        var snapped = index
        while snapped > 0, snapped < pinnedTabs.count,
              sharesSplit(pinnedTabs[snapped - 1], pinnedTabs[snapped]) {
            snapped += 1
        }
        return snapped
    }

    /// Reorder pinned  tab
    func movePinnedTab(tab: Tab, to newIndex: Int, selectAfterMove: Bool) {
        // Split-aware: use the same resolver as pinned-split rendering so
        // live, persisted, and half-persisted splits all move as one unit.
        if let dbGuids = pinnedSplitDBGuids(forPinnedTab: tab) {
            let panes = dbGuids.compactMap { db in pinnedTabs.first(where: { $0.guidInLocalDB == db }) }
            guard panes.count == dbGuids.count else { return }
            movePinnedSplit(panes: panes, to: newIndex)
            return
        }

        let insertIndex = Self.pinnedInsertIndexOutsideSplit(newIndex, pinnedTabs: pinnedTabs)
        if let guid = tab.guidInLocalDB,
           let from = pinnedTabs.firstIndex(where: { $0.guidInLocalDB == guid }),
           (insertIndex > from ? insertIndex - 1 : insertIndex) != from {
            MainActor.assumeIsolated { recordPinnedMove(pinnedGuid: guid, from: from) }
        }
        var after: String?
        if insertIndex > 0, !pinnedTabs.isEmpty {
            let tab = pinnedTabs[insertIndex - 1]
            after = tab.guidInLocalDB
        }

        guard let guid = tab.guidInLocalDB else { return }
        pinStore.submit(.move(ids: [guid], at: pinPlace, position: .after(after)))
//        if !tab.isOpenned {
//            openOrFocusPinnedTab(tab)
//        }
    }

    /// Reorders a pinned split so its panes land adjacent at the requested
    /// visual index. `panes` is in `pinnedTabs` order, which is kept so the
    /// merged cell's favicon order is preserved.
    private func movePinnedSplit(panes: [Tab], to newIndex: Int) {
        let paneGuids = Set(panes.compactMap(\.guidInLocalDB))
        let rest = pinnedTabs.filter { tab in
            guard let guid = tab.guidInLocalDB else { return true }
            return !paneGuids.contains(guid)
        }
        // `newIndex` is computed from the full `pinnedTabs` count; convert
        // it to an index in the list with the panes removed so the "after"
        // anchor is unambiguous.
        let panesBeforeIndex = pinnedTabs.prefix(max(0, newIndex)).filter { tab in
            tab.guidInLocalDB.map(paneGuids.contains) ?? false
        }.count
        let restIndex = max(0, min(newIndex - panesBeforeIndex, rest.count))

        if let first = panes.first?.guidInLocalDB,
           let from = pinnedTabs.firstIndex(where: { $0.guidInLocalDB == first }), from != restIndex {
            MainActor.assumeIsolated { recordPinnedMove(pinnedGuid: first, from: from) }
        }
        let anchor: String? = restIndex > 0
            ? rest[restIndex - 1].guidInLocalDB
            : nil
        // One move of the unit, its panes in this order after the anchor.
        pinStore.submit(.move(ids: panes.compactMap(\.guidInLocalDB), at: pinPlace, position: .after(anchor)))
    }
    
    private func normalTabTransferUnits(tabIds: [Int]) -> [Tab] {
        var seen = Set<Int>()
        let requestedIds = Set(tabIds.filter { seen.insert($0).inserted })
        guard !requestedIds.isEmpty else { return [] }

        var consumedIds = Set<Int>()
        var units: [Tab] = []
        for tab in normalTabs where requestedIds.contains(tab.guid) {
            guard !consumedIds.contains(tab.guid) else { continue }
            units.append(tab)
            consumedIds.insert(tab.guid)
            if let group = splitGroup(forTabId: tab.guid), !group.isPinned {
                consumedIds.formUnion(group.tabIds)
            }
        }
        return units
    }

    func detachNormalTabFromGroupForPinning(_ tab: Tab) {
        // Phi-side pinning bypasses Chromium's TabStripModel (it stores
        // the tab as a bookmark-backed local entry instead), so the
        // automatic "pinning detaches from group" behavior in
        // `TabStripModel::SetTabPinned` doesn't fire. Detach explicitly
        // so all paths into pinning keep Chromium's group state and Phi's
        // `tab.groupToken` consistent.
        if tab.groupToken != nil,
           let bridge = ChromiumLauncher.sharedInstance().bridge {
            bridge.removeTabsFromGroup(withWindowId: windowId.int64Value,
                                        tabIds: [NSNumber(value: Int64(tab.guid))])
            tab.groupToken = nil
        }
    }

    @discardableResult
    @MainActor
    func moveNormalTabs(tabIds: [Int], toPinnedTabs pinnedIndex: Int) -> Bool {
        undoGesture(TabMoveActionName.pinTabs) { moveNormalTabsToPinned(tabIds: tabIds, pinnedIndex: pinnedIndex) }
    }

    @MainActor
    private func moveNormalTabsToPinned(tabIds: [Int], pinnedIndex: Int) -> Bool {
        let units = normalTabTransferUnits(tabIds: tabIds)
        guard !units.isEmpty else { return false }

        let clampedIndex = max(0, min(pinnedIndex, pinnedTabs.count))
        let snappedIndex = Self.pinnedInsertIndexOutsideSplit(
            clampedIndex,
            pinnedTabs: pinnedTabs)
        var afterGuid: String?
        if snappedIndex > 0, !pinnedTabs.isEmpty {
            let anchorIndex = min(snappedIndex - 1, pinnedTabs.count - 1)
            afterGuid = pinnedTabs[anchorIndex].guidInLocalDB
        }

        var didMove = false
        for tab in units {
            if let splitGroup = splitGroup(forTabId: tab.guid), !splitGroup.isPinned {
                if let dbGuids = pinSplit(splitGroup.id, afterPinnedGuid: afterGuid) {
                    afterGuid = dbGuids.last
                    didMove = true
                }
                continue
            }

            detachNormalTabFromGroupForPinning(tab)
            if let newGuid = moveNormalTabToPinned(tab,
                                                   after: afterGuid,
                                                   selectAfterMove: tab.isActive) {
                afterGuid = newGuid
                didMove = true
            }
        }

        if didMove {
            clearMultiSelection()
        }
        return didMove
    }

    @discardableResult
    @MainActor
    func moveItemsToPinnedTabs(tabIds: [Int],
                               bookmarks: [Bookmark],
                               toPinnedTabs pinnedIndex: Int) -> Bool {
        undoGesture(bookmarks.isEmpty ? TabMoveActionName.pinTabs : TabMoveActionName.moveToPinnedTabs) {
            moveItemsToPinned(tabIds: tabIds, bookmarks: bookmarks, pinnedIndex: pinnedIndex)
        }
    }

    @MainActor
    private func moveItemsToPinned(tabIds: [Int], bookmarks: [Bookmark], pinnedIndex: Int) -> Bool {
        let tabUnits = normalTabTransferUnits(tabIds: tabIds)
        let bookmarkUnits = bookmarks.filter { bookmark in
            !bookmark.isFolder && bookmark.url?.isEmpty == false
        }
        guard !tabUnits.isEmpty || !bookmarkUnits.isEmpty else { return false }

        let clampedIndex = max(0, min(pinnedIndex, pinnedTabs.count))
        let snappedIndex = Self.pinnedInsertIndexOutsideSplit(
            clampedIndex,
            pinnedTabs: pinnedTabs)
        var afterGuid: String?
        if snappedIndex > 0, !pinnedTabs.isEmpty {
            let anchorIndex = min(snappedIndex - 1, pinnedTabs.count - 1)
            afterGuid = pinnedTabs[anchorIndex].guidInLocalDB
        }

        var didMove = false
        for tab in tabUnits {
            if let splitGroup = splitGroup(forTabId: tab.guid), !splitGroup.isPinned {
                if let dbGuids = pinSplit(splitGroup.id, afterPinnedGuid: afterGuid) {
                    afterGuid = dbGuids.last
                    didMove = true
                }
                continue
            }

            detachNormalTabFromGroupForPinning(tab)
            if let newGuid = moveNormalTabToPinned(tab,
                                                   after: afterGuid,
                                                   selectAfterMove: tab.isActive) {
                afterGuid = newGuid
                didMove = true
            }
        }

        for bookmark in bookmarkUnits {
            if let newGuid = moveBookmarkOut(bookmark, afterPinnedGuid: afterGuid) {
                afterGuid = newGuid
                didMove = true
            }
        }

        if didMove {
            clearMultiSelection()
        }
        return didMove
    }

    @discardableResult
    /// `record` restores a pin's saved address and title (undoing an unpin)
    /// instead of taking the page's current ones.
    func moveNormalTab(tabId: Int, toPinnd pinnedIndex: Int, selectAfterMove: Bool = false,
                       record: PinnedRecordFields? = nil) -> String? {
        guard let tab = tabs.first(where: { $0.guid == tabId }) else {
            return nil
        }
        detachNormalTabFromGroupForPinning(tab)
        var afterGuid: String?
        if pinnedIndex > 0, !pinnedTabs.isEmpty {
            let snappedIndex = Self.pinnedInsertIndexOutsideSplit(pinnedIndex, pinnedTabs: pinnedTabs)
            let clampedIdx = min(snappedIndex - 1, pinnedTabs.count - 1)
            afterGuid = pinnedTabs[clampedIdx].guidInLocalDB
        } else if pinnedIndex == -1, !pinnedTabs.isEmpty {
            afterGuid = pinnedTabs.last!.guidInLocalDB
        }
        return moveNormalTabToPinned(tab,
                                     after: afterGuid,
                                     selectAfterMove: selectAfterMove,
                                     record: record)
    }

    /// Pin a normal tab using an explicit "after" anchor guid instead of an
    /// index. Lets callers chain multiple inserts in one runloop turn — the
    /// `pinnedTabs` publisher is async (background SwiftData write + main-queue
    /// hop), so an index computed against the post-first-insert state is not
    /// observable yet when a second insert runs synchronously after the first.
    @discardableResult
    func moveNormalTabToPinned(_ tab: Tab,
                               after afterGuid: String?,
                               selectAfterMove: Bool = false,
                               record: PinnedRecordFields? = nil) -> String? {
        // The store answers the new Pin's ID at once; the tab binds it in the
        // same turn. A re-pin of an Undo keeps the Pin's saved address and
        // title (`record`).
        let content = PinContent(url: record?.url ?? tab.url ?? "", title: record?.title ?? tab.title,
                                 icon: tab.customIcon)
        let ticket = pinStore.submit(.create(PinUnitContent([content]), at: pinPlace, position: .after(afterGuid)))
        guard let newGuid = ticket.ids.first else { return nil }
        MainActor.assumeIsolated { recordPin(of: tab, as: newGuid, after: afterGuid) }
        bindNewPinIdentifier(newGuid, to: tab)
        return newGuid
    }

    /// Binds a live normal tab to the Pin just created for it: opener repair,
    /// the AI chat's identifier, the record's ID and the Chromium custom value.
    func bindNewPinIdentifier(_ newGuid: String, to tab: Tab) {
        let tabId = tab.guid
        let affectedChildren = nativeRelationGraph.directChildren(of: tabId)
        nativeRelationGraph.fixOpenersAfterMovingTab(tabId)
        for childId in affectedChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }
        // A tab unpinned earlier in this session still carries its old pin's
        // lineage. Pinning a normal tab is always a new pin (the facade's
        // `create` makes a new row from the tab's content, never from its
        // binding), so drop the residue: the new record has its own lineage.
        tab.pinnedLineageId = nil
        tab.pinnedCreatedDate = nil
        setBinding(newGuid, for: tab)
    }

    /// Applies identifiers that were already committed by the target owner's
    /// atomic cross-window pin transaction. Keeping this preparation beside the
    /// ordinary pin path preserves opener repair, tab-group detachment, and the
    /// existing AI-chat identifier migration without publishing a guid that
    /// does not exist in storage yet.
    @MainActor
    func applyCrossWindowPinnedIdentifiers(
        _ guidByTabId: [Int: String],
        splitId: String?
    ) {
        for tab in tabs where guidByTabId[tab.guid] != nil {
            guard let newGuid = guidByTabId[tab.guid] else { continue }
            detachNormalTabFromGroupForPinning(tab)
            let affectedChildren = nativeRelationGraph.directChildren(of: tab.guid)
            nativeRelationGraph.fixOpenersAfterMovingTab(tab.guid)
            for childId in affectedChildren {
                nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
            }
            setBinding(newGuid, for: tab)
            // Same residue as `moveNormalTabToPinned`: the new row has its own lineage.
            tab.pinnedLineageId = nil
            tab.pinnedCreatedDate = nil
            if splitId != nil {
                tab.isPinned = true
            }
        }
        if let splitId,
           let splitIndex = splits.firstIndex(where: { $0.id == splitId }) {
            splits[splitIndex].isPinned = true
            updateNormalTabs()
        }
    }
    
    /// A storage-only management operation removed these records. Keep any live
    /// pages accessible as normal tabs without reopening closed pins or moving windows.
    @MainActor
    func detachLiveTabsFromRemovedPins(_ guids: Set<String>) {
        let affected = tabs.filter { $0.guidInLocalDB.map(guids.contains) == true }
        guard !affected.isEmpty else { return }
        let tabIDs = Set(affected.map(\.guid))
        for tab in affected {
            setBinding(nil, for: tab)
            tab.isPinned = false
            insertIntoNormalTabOrder(tabGuid: tab.guid, at: normalTabOrder.count, syncChromiumOrder: false)
        }
        for index in splits.indices where splits[index].tabIds.contains(where: { tabIDs.contains($0) }) {
            splits[index].isPinned = false
        }
        updateNormalTabs()
    }

    func movePinnedTabOut(pinnedGuid: String, to normalIndex: Int, selectAfterMove: Bool = false) {
        guard let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }) else {
            return
        }
        // Split-aware: resolve the partner pane through the same resolver the
        // merged pinned-split cell renders from — live `isPinned` SplitGroup
        // first, persisted `splitPartnerGuid` as fallback. Keying off the raw
        // `splitPartnerGuid` field plus a both-panes-live requirement left two
        // gaps that stranded the partner record in the pinned list while only
        // the dragged pane moved: a partially-live split (one pane closed after
        // the pair was opened), and a freshly-pinned split whose
        // `splitPartnerGuid` had not been persisted yet but whose live
        // `SplitGroup` already paired the panes.
        if let dbGuids = pinnedSplitDBGuids(forPinnedTab: pinnedTab) {
            let live = dbGuids.compactMap { db in tabs.first(where: { $0.guidInLocalDB == db }) }
            if live.count == dbGuids.count {
                // Every pane live: carry the existing SplitGroup over so the
                // split lands in the tab list as one merged split cell.
                if let split = splitGroup(forTabId: live[0].guid), split.isPinned {
                    MainActor.assumeIsolated { recordSplitUnpin(split, normalIndex: normalIndex) }
                }
                unpinSplitPanesIntoNormalList(dbGuids: dbGuids, insertIndex: normalIndex)
                return
            }
            // A pane is closed. Close whichever panes are still live so the
            // reopen below doesn't leave a duplicate tab backed by the
            // now-deleted pinned record, then drop the pinned records and
            // reopen the panes as a fresh split at the drop site.
            MainActor.assumeIsolated {
                live.forEach { closeTab($0.guid) }
                unpinClosedPinnedSplit(dbGuids: dbGuids, insertionIndex: normalIndex)
            }
            return
        }
        if let normalTab = tabs.first(where: { $0.guidInLocalDB == pinnedGuid }) {
            MainActor.assumeIsolated { recordUnpin(of: normalTab, record: pinnedTab, normalIndex: normalIndex) }
            setBinding(nil, for: normalTab)
            normalTab.isPinned = false
            normalTab.adoptNameAndIcon(ofPinnedRecord: pinnedTab)

            insertIntoNormalTabOrder(tabGuid: normalTab.guid,
                                     at: normalIndex,
                                     syncChromiumOrder: true)
        } else {
            MainActor.assumeIsolated { expectClosedPinUnpin(pinnedTab, normalIndex: normalIndex) }
            // New tabs are appended first, so record the intended insertion index up front.
            pendingNormalTabInsertions = [PendingNormalTabInsertion(url: pinnedTab.url ?? "",
                                                                    guid: nil,
                                                                    expectedGroupToken: nil,
                                                                    index: normalIndex,
                                                                    syncChromiumOrder: true)]
            let url = pinnedTab.url ?? ""
            let windowId = self.windowId
            performWithBrowser {
                ChromiumLauncher.sharedInstance().bridge?.createNewTab(withUrl: url, at: -1, windowId: windowId, customGuid: nil)
            }
        }

        // One row: this pin has no split (the split path returned above).
        pinStore.submit(.deletePanes(ids: [pinnedGuid], at: pinPlace))
    }

    /// Unpins both panes of a live pinned split into the normal tab list,
    /// preserving the existing `SplitGroup` so the pair keeps rendering as a
    /// merged split cell. Insertion order follows the group's primary →
    /// secondary so `splitPanePosition` resolves the same orientation in the
    /// tab list as it had while pinned. If no `SplitGroup` currently covers
    /// the panes (e.g. session restore hasn't paired them yet) the helper
    /// recreates the split after the unpin.
    func unpinSplitPanesIntoNormalList(dbGuids: [String], insertIndex: Int) {
        let panes = dbGuids.compactMap { db -> (live: Tab, pinned: Tab)? in
            guard let live = tabs.first(where: { $0.guidInLocalDB == db }),
                  let pinned = pinnedTabs.first(where: { $0.guidInLocalDB == db }) else { return nil }
            return (live, pinned)
        }
        guard panes.count == dbGuids.count, let firstPane = panes.first else { return }
        let layout = pinnedSplitLayout(dbGuids: dbGuids)

        // Order by the live SplitGroup's slots so insertion order matches the
        // existing split orientation.
        let existingGroup = splitGroup(forTabId: firstPane.live.guid)
        let ordered = panes.sorted { first, second in
            (existingGroup?.slot(of: first.live.guid) ?? 0) < (existingGroup?.slot(of: second.live.guid) ?? 0)
        }

        for pane in ordered {
            setBinding(nil, for: pane.live)
            pane.live.isPinned = false
            pane.live.adoptNameAndIcon(ofPinnedRecord: pane.pinned)
        }

        // Clear the pinned flag on the live split so its toolbar/sidebar
        // affordances stop showing the pinned-split state.
        if let group = existingGroup,
           let splitIdx = splits.firstIndex(where: { $0.id == group.id }) {
            splits[splitIdx].isPinned = false
        }

        // When a live SplitGroup already covers the panes, the per-tab
        // `syncChromiumOrder` path would call `bridge.moveTab` for each
        // pane in turn. Chromium's `MaybeRemoveSplitsForMove` then trips
        // on the first move — relocating one split member outside its
        // adjacency dissolves the SplitTabId — and the user is left
        // with standalone tabs at the drop site. Defer the
        // Chromium-side reorder to a single `moveSplit` below so the
        // split travels as a unit. When no live group exists yet the
        // per-tab sync is safe (nothing to tear) and we fall through to
        // `createSplit` after the inserts.
        let preserveLiveSplit = existingGroup != nil
        for (offset, pane) in ordered.enumerated() {
            insertIntoNormalTabOrder(tabGuid: pane.live.guid,
                                     at: insertIndex + offset,
                                     syncChromiumOrder: !preserveLiveSplit)
        }

        // Drop the split links on the in-memory pinned records *before*
        // removing them. The store delete is async; any synchronous code
        // between here and the publisher round-trip that scans `pinnedTabs`
        // for a matching link (e.g. `clearPinnedSplitPartnerReference`)
        // would otherwise see soon-to-be-deleted records still pointing
        // at each other and write the stale ref onto an unrelated tab.
        for pane in ordered {
            pane.pinned.splitPartnerGuid = nil
            pane.pinned.splitPaneGuids = []
        }
        // The whole unit, in one write.
        pinStore.submit(.delete(ids: dbGuids, at: pinPlace))

        if let group = existingGroup {
            moveSplit(group.id, toIndex: insertIndex)
        } else {
            // Chromium hadn't yet joined the live tabs into a split, recreate
            // one now so the unpinned panes render as a merged cell.
            createSplit(tabIds: ordered.map(\.live.guid), layout: layout)
        }
    }

    /// Moves a normal tab into bookmarks.
    /// - Parameters:
    ///   - tabId: Chromium guid of the tab to move.
    ///   - parentGuid: Destination bookmark folder guid, or nil for the root.
    ///   - index: Destination insertion index inside the parent folder, or nil to append.
    ///   - selectAfterMove: Whether the moved tab should remain selected.
    @discardableResult
    func moveNormalTabs(tabIds: [Int],
                        toBookmark parentGuid: String?,
                        index: Int?) -> Bool {
        moveNormalTabsToBookmarks(tabIds: tabIds,
                                  parentGuid: parentGuid,
                                  index: index) > 0
    }

    /// Moves normal-tab transfer units into bookmarks and returns the number of
    /// bookmark records created. A live split has two tab ids but becomes one
    /// split-view bookmark, so callers must advance bookmark insertion indices
    /// by this result rather than by the raw tab-id count.
    @discardableResult
    func moveNormalTabsToBookmarks(tabIds: [Int],
                                   parentGuid: String?,
                                   index: Int?) -> Int {
        undoGesture(TabMoveActionName.moveToBookmarks) {
            moveNormalTabUnitsToBookmarks(tabIds: tabIds, parentGuid: parentGuid, index: index)
        }
    }

    private func moveNormalTabUnitsToBookmarks(tabIds: [Int], parentGuid: String?, index: Int?) -> Int {
        let units = normalTabTransferUnits(tabIds: tabIds)
        guard !units.isEmpty else { return 0 }

        var insertedCount = 0
        for tab in units {
            let targetIndex = index.map { $0 + insertedCount }
            if let splitGroup = splitGroup(forTabId: tab.guid), !splitGroup.isPinned {
                if addSplitBookmarkFromTab(tab,
                                           toFolderGuid: parentGuid,
                                           targetIndex: targetIndex) {
                    insertedCount += 1
                }
                continue
            }

            if moveNormalTab(tabId: tab.guid,
                             toBookmark: parentGuid,
                             index: targetIndex) {
                insertedCount += 1
            }
        }

        if insertedCount > 0 {
            clearMultiSelection()
        }
        return insertedCount
    }

    /// Moves a normal tab into bookmarks.
    /// - Parameters:
    ///   - tabId: Chromium guid of the tab to move.
    ///   - parentGuid: Destination bookmark folder guid, or nil for the root.
    ///   - index: Destination insertion index inside the parent folder, or nil to append.
    ///   - selectAfterMove: Whether the moved tab should remain selected.
    @discardableResult
    func moveNormalTab(tabId: Int, toBookmark parentGuid: String?, index: Int?, selectAfterMove: Bool = false) -> Bool {
        guard let tab = tabs.first(where: { $0.guid == tabId }),
              let url = tab.url, !url.isEmpty else {
            return false
        }
        // The tab binds the ID the store answers, in the same turn as the submission.
        let ticket = localStore.bookmarkStore.submit(.createBookmark(
            BookmarkContent(url: url, title: tab.title, favicon: tab.liveFaviconData ?? tab.cachedFaviconData,
                            icons: BookmarkIcons(panes: [tab.customIcon])),
            at: bookmarkDestination(forParentGuid: parentGuid), index: index))
        guard let newBookmarkGuid = ticket.ids.first else { return false }
        undoGesture(TabMoveActionName.moveToBookmarks) {
            bookmarkManager.recordAddition(guid: newBookmarkGuid, parentGuid: parentGuid, index: index, isFolder: false)
            MainActor.assumeIsolated {
                recordTabBinding(tab, from: .tabList(index: tabListIndexForUndo(of: tab.guid)),
                                 to: .bookmark(guid: newBookmarkGuid))
            }
        }
        prepareNormalTabForBookmark(tab, bookmarkGuid: newBookmarkGuid)

        updateNormalTabs()
        return true
    }

    /// Takes every pane of a split out of its tab group in one Chromium call,
    /// so the split leaves the group whole. The panes keep no bookmark guid
    /// of their own: the split-view bookmark binds to the live split.
    private func detachSplitFromGroupForBookmark(_ panes: [Tab]) {
        let grouped = panes.filter { $0.groupToken != nil }
        guard let token = grouped.first?.groupToken else { return }
        ChromiumLauncher.sharedInstance().bridge?.removeTabsFromGroup(
            withWindowId: windowId.int64Value,
            tabIds: grouped.map { NSNumber(value: Int64($0.guid)) }
        )
        for pane in grouped {
            pane.groupToken = nil
        }
        if tabs.contains(where: { $0.groupToken == token }) {
            groups[token]?.objectWillChange.send()
        } else {
            groups.removeValue(forKey: token)
        }
    }

    func prepareNormalTabForBookmark(_ tab: Tab, bookmarkGuid: String) {
        // Symmetric to the detach in `moveNormalTab(toPinnd:)`. Phi's
        // bookmark-backed tab is a Mac-only concept layered on top of
        // Chromium's normal tab, so Chromium's GroupModel doesn't learn
        // that a grouped tab has been "converted" until we explicitly
        // tell it.
        if let token = tab.groupToken {
            ChromiumLauncher.sharedInstance().bridge?.removeTabsFromGroup(
                withWindowId: windowId.int64Value,
                tabIds: [NSNumber(value: Int64(tab.guid))]
            )
            tab.groupToken = nil
            if tabs.contains(where: { $0.groupToken == token }) {
                groups[token]?.objectWillChange.send()
            } else {
                groups.removeValue(forKey: token)
            }
        }

        let affectedChildren = nativeRelationGraph.directChildren(of: tab.guid)
        nativeRelationGraph.fixOpenersAfterMovingTab(tab.guid)
        for childId in affectedChildren {
            nativeRelationGraph.locallyFixedOpenerTabIds.insert(childId)
        }

        setBinding(bookmarkGuid, for: tab)
    }
    
    /// Converts every member of a tab group into a bookmark folder,
    /// dissolving the group on Chromium's side. Members are NOT closed:
    /// each one is detached from the group and rewired to a fresh bookmark
    /// record inside the new folder, preserving the in-group order. A split
    /// in the group becomes one split-view bookmark bound to the live split.
    /// - Parameters:
    ///   - token: Hex token of the group to dissolve.
    ///   - parentFolder: Destination bookmark folder, or nil for the root.
    ///   - index: Destination starting index inside the parent folder; nil
    ///     appends at the front (i.e. starting at 0).
    @MainActor
    func convertGroupToBookmarks(token: String,
                                  parentFolder: Bookmark?,
                                  at index: Int?) {
        let members = normalTabs.filter { $0.groupToken == token }
        guard !members.isEmpty else {
            AppLogDebug(
                "[TAB_GROUPS] convertGroupToBookmarks no members for token=\(token); skipping"
            )
            return
        }
        let folderTitle = groups[token]?.displayTitle(memberCount: members.count)
            ?? NSLocalizedString("app.tabGroups.fallbackTitle", value: "Tab Group",
                comment: "Tab Groups - Fallback bookmark folder title when converting a tab group")
        let memberGuids = members.map { $0.guid }
        let startIndex = index ?? 0
        AppLogDebug(
            "[TAB_GROUPS] convertGroupToBookmarks token=\(token) " +
            "members=\(memberGuids) parent=\(parentFolder?.guid ?? "<root>") " +
            "startIndex=\(startIndex)"
        )

        // A split in the group is saved as one split-view bookmark, bound to
        // the live split as dragging a split onto bookmarks does; any other
        // member is saved as a bookmark of its own.
        var bookmarkDrafts: [(tab: Tab, title: String?, url: String,
                              split: (group: SplitGroup, panes: [Tab], fields: SplitBookmarkFields)?)] = []
        for unit in normalTabTransferUnits(tabIds: memberGuids) {
            if let group = splitGroup(forTabId: unit.guid), !group.isPinned {
                let panes = group.tabIds.compactMap { id in tabs.first { $0.guid == id } }
                guard panes.count == group.paneCount,
                      let fields = SplitBookmarkFields(panes: panes.map { (url: $0.url, title: $0.title) }) else {
                    AppLogWarn(
                        "[TAB_GROUPS] convertGroupToBookmarks split has a pane without url " +
                        "token=\(token) splitId=\(group.id); skipping conversion"
                    )
                    return
                }
                bookmarkDrafts.append((tab: panes[0], title: fields.title, url: fields.url,
                                       split: (group, panes, fields)))
                continue
            }
            guard let url = unit.url, !url.isEmpty else {
                AppLogWarn(
                    "[TAB_GROUPS] convertGroupToBookmarks member has empty url " +
                    "token=\(token) tabId=\(unit.guid); skipping conversion"
                )
                return
            }
            bookmarkDrafts.append((tab: unit, title: unit.title, url: url, split: nil))
        }

        // The members bind the IDs the store answers, in the same turn as the
        // submission and before any delivery of the new rows.
        let ticket = localStore.bookmarkStore.submit(.createFolderWithBookmarks(
            title: folderTitle,
            at: bookmarkDestination(forParentGuid: parentFolder?.guid),
            index: startIndex,
            bookmarks: bookmarkDrafts.map {
                BookmarkContent(url: $0.url, title: $0.title,
                                secondaryUrl: $0.split?.fields.secondaryUrl,
                                secondaryTitle: $0.split?.fields.secondaryTitle,
                                extraPanes: $0.split?.fields.extraPanes ?? [],
                                layout: $0.split?.group.layout.rawValue,
                                favicon: $0.tab.liveFaviconData ?? $0.tab.cachedFaviconData,
                                icons: BookmarkIcons(panes: ($0.split?.panes ?? [$0.tab]).map(\.customIcon),
                                                     split: $0.split?.group.icon))
            }
        ))
        guard ticket.ids.count == bookmarkDrafts.count + 1 else {
            AppLogError("[TAB_GROUPS] convertGroupToBookmarks: the bookmark store answered no IDs; skipping conversion")
            return
        }
        let folderGuid = ticket.ids[0]
        let bookmarkGuids = Array(ticket.ids.dropFirst())
        AppLogDebug("[TAB_GROUPS] convertGroupToBookmarks token=\(token) folderGuid=\(folderGuid)")

        // A split binds to its bookmark through the live split, which Undo
        // does not take back, so a group holding one is not recorded.
        let recordsUndo = bookmarkDrafts.allSatisfy { $0.split == nil }
        undoGesture(TabMoveActionName.moveToBookmarks) {
            if recordsUndo {
                bookmarkManager.recordAddition(guid: folderGuid, parentGuid: parentFolder?.guid, index: startIndex,
                                               isFolder: true, childCount: bookmarkDrafts.count)
            }
            for (draft, bookmarkGuid) in zip(bookmarkDrafts, bookmarkGuids) {
                if let split = draft.split {
                    detachSplitFromGroupForBookmark(split.panes)
                } else {
                    if recordsUndo {
                        recordTabBinding(draft.tab, from: .tabList(index: tabListIndexForUndo(of: draft.tab.guid)),
                                         to: .bookmark(guid: bookmarkGuid))
                    }
                    prepareNormalTabForBookmark(draft.tab, bookmarkGuid: bookmarkGuid)
                }
            }
        }
        // The live split becomes the bookmark's opened state, so its panes
        // hide behind the bookmark cell instead of listing as separate tabs.
        for (draft, bookmarkGuid) in zip(bookmarkDrafts, bookmarkGuids) {
            if let split = draft.split {
                splitBookmarkBindings[bookmarkGuid] = split.group.id
            }
        }
        updateNormalTabs()
        groups.removeValue(forKey: token)
        pendingGroupClaims = pendingGroupClaims.filter { $0.value != token }

        // Chromium fires kClosed when the last member leaves the group, but
        // wire-order is async; ask Chromium to close the group explicitly so
        // the sidebar header drops without waiting on the echo. Idempotent
        // in the steady state.
        ChromiumLauncher.sharedInstance().bridge?.closeGroup(
            withWindowId: Int64(windowId),
            tokenHex: token
        )
    }

    /// Moves a pinned tab into bookmarks.
    /// - Parameters:
    ///   - pinnedGuid: Local database guid of the pinned tab.
    ///   - parentGuid: Destination bookmark folder guid, or nil for the root.
    ///   - index: Destination insertion index inside the parent folder.
    ///   - selectAfterMove: Whether the moved tab should remain selected.
    func movePinnedTabOut(pinnedGuid: String, toBookmark parentGuid: String?, index: Int, selectAfterMove: Bool = false) {
        guard let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }),
              let url = pinnedTab.url, !url.isEmpty else {
            return
        }

        // Split-aware: resolve the panes via the shared resolver (live
        // `isPinned` SplitGroup first, persisted link fallback) so a split
        // known only by its live group — membership not yet persisted — is
        // still saved as one split-view bookmark instead of a single bookmark
        // that strands the other panes in the pinned list.
        if let dbGuids = pinnedSplitDBGuids(forPinnedTab: pinnedTab) {
            let records = dbGuids.compactMap { db in pinnedTabs.first(where: { $0.guidInLocalDB == db }) }
            if records.count == dbGuids.count,
               records.allSatisfy({ $0.url?.isEmpty == false }) {
                savePinnedSplitAsBookmark(records: records,
                                          parentGuid: parentGuid,
                                          index: index)
                return
            }
        }

        let liveTab = pinnedTab.isOpenned ? tabs.first(where: { $0.guidInLocalDB == pinnedGuid }) : nil
        // Prefer the persisted title over the KVO-driven display title.
        let titleForBookmark = pinnedTab.storedTitle ?? pinnedTab.title

        // One conversion that names both families: the bookmark, then the
        // Pin's removal (this pin has no split; the split path returned above).
        let ticket = pinStore.submit(.saveAsBookmark(
            pinIds: [pinnedGuid], at: pinPlace,
            BookmarkContent(url: url, title: titleForBookmark,
                            favicon: pinnedTab.liveFaviconData ?? pinnedTab.cachedFaviconData),
            to: bookmarkDestination(forParentGuid: parentGuid), index: index))
        guard let newBookmarkGuid = ticket.ids.first else { return }
        undoGesture(TabMoveActionName.moveToBookmarks) {
            bookmarkManager.recordAddition(guid: newBookmarkGuid, parentGuid: parentGuid, index: index, isFolder: false)
            MainActor.assumeIsolated {
                if let liveTab {
                    recordTabBinding(liveTab, from: .pinned(guid: pinnedGuid), to: .bookmark(guid: newBookmarkGuid))
                }
                recordPinnedRemoval(of: pinnedTab)
            }
        }

        if let chromiumTab = liveTab {
            setBinding(newBookmarkGuid, for: chromiumTab)
            chromiumTab.isPinned = false
        }

        // Rebuild normal tabs after the move completes.
        updateNormalTabs()
    }

    /// Saves both panes of a pinned split as a single split-view bookmark.
    /// Mirrors `addSplitBookmarkFromTab`: when both panes are currently live
    /// Chromium tabs, the live split is bound to the new bookmark via
    /// `splitBookmarkBindings` so the bookmark cell becomes the visible
    /// representation (matches single-tab pinned→bookmark, where the live
    /// Chromium tab is rebound to the new bookmark guid). Both panes are
    /// unpinned so they fall out of the pinned section. If one or both
    /// panes are already closed, only the persisted pinned records are
    /// removed.
    private func savePinnedSplitAsBookmark(records: [Tab],
                                            parentGuid: String?,
                                            index: Int) {
        let live = records.compactMap { record in
            tabs.first(where: { $0.guidInLocalDB == record.guidInLocalDB })
        }
        let allLive = live.count == records.count
        let liveGroup = live.first.flatMap { splitGroup(forTabId: $0.guid) }
        let splitLayout = liveGroup?.layout
            ?? records.lazy.compactMap(\.splitLayout).first
            ?? .vertical

        // Order by the live SplitGroup's slots so the saved bookmark mirrors
        // the on-screen orientation.
        let ordered: [Tab]
        if allLive, let liveGroup {
            ordered = records.sorted { first, second in
                let firstLive = live.first(where: { $0.guidInLocalDB == first.guidInLocalDB })
                let secondLive = live.first(where: { $0.guidInLocalDB == second.guidInLocalDB })
                return (firstLive.flatMap { liveGroup.slot(of: $0.guid) } ?? 0)
                    < (secondLive.flatMap { liveGroup.slot(of: $0.guid) } ?? 0)
            }
        } else {
            ordered = records
        }

        guard let fields = SplitBookmarkFields(panes: ordered.map {
            (url: $0.url, title: $0.storedTitle ?? $0.title)
        }) else {
            return
        }

        // The store answers the bookmark's ID at once, so the live split binds
        // to it in the same tick. One conversion that names both families: the
        // bookmark, then every pane's Pin.
        let ticket = pinStore.submit(.saveAsBookmark(
            pinIds: records.compactMap(\.guidInLocalDB), at: pinPlace,
            BookmarkContent(url: fields.url, title: fields.title, secondaryUrl: fields.secondaryUrl,
                            secondaryTitle: fields.secondaryTitle, extraPanes: fields.extraPanes,
                            layout: splitLayout.rawValue,
                            favicon: ordered[0].liveFaviconData ?? ordered[0].cachedFaviconData),
            to: bookmarkDestination(forParentGuid: parentGuid), index: index))
        guard let newBookmarkGuid = ticket.ids.first else { return }

        // If every pane is live, unpin them and register the bookmark→split
        // binding so the live split becomes the bookmark's opened state.
        // Closed panes have nothing to unpin — only the persisted pinned
        // records are removed below.
        if allLive {
            for (livePane, record) in zip(live, records) {
                setBinding(nil, for: livePane)
                livePane.isPinned = false
                livePane.adoptSavedTitle(record.customTitle)
            }
            // Resolve a SplitGroup to bind under the new bookmark. The live
            // SplitGroup is the common case; if none exists (the pinned
            // split was just opened and `tryRecreatePendingPinnedSplit`'s
            // deferred `createSplit` has not run yet, or Chromium tore the
            // split down independently while the persisted link still
            // joins the records) recreate one now so the running panes
            // stay merged as the bookmark's opened representation instead
            // of falling apart into independent normal tabs.
            let resolvedSplitId: String?
            if let splitId = liveGroup?.id,
               let splitIdx = splits.firstIndex(where: { $0.id == splitId }) {
                splits[splitIdx].isPinned = false
                resolvedSplitId = splitId
            } else {
                resolvedSplitId = createSplit(tabIds: live.map(\.guid), layout: splitLayout)
            }
            if let resolvedSplitId {
                splitBookmarkBindings[newBookmarkGuid] = resolvedSplitId
            }
        }

        updateNormalTabs()
    }
    
    /// Moves a bookmark into the pinned tab section.
    /// - Parameters:
    ///   - bookmark: Bookmark to move.
    ///   - index: Destination index inside `pinnedTabs`.
    ///   - selectAfterMove: Whether the moved tab should be selected.
    func moveBookmarkOut(_ bookmark: Bookmark, toPinnedTabs index: Int, selectAfterMove: Bool = false) {
        var afterGuid: String?
        if index > 0, !pinnedTabs.isEmpty {
            let snappedIndex = Self.pinnedInsertIndexOutsideSplit(index, pinnedTabs: pinnedTabs)
            let anchorIndex = min(snappedIndex - 1, pinnedTabs.count - 1)
            afterGuid = pinnedTabs[anchorIndex].guidInLocalDB
        }
        moveBookmarkOut(bookmark, afterPinnedGuid: afterGuid, selectAfterMove: selectAfterMove)
    }

    @discardableResult
    func moveBookmarkOut(_ bookmark: Bookmark,
                         afterPinnedGuid afterGuid: String?,
                         selectAfterMove: Bool = false) -> String? {
        guard !bookmark.isFolder, let url = bookmark.url, !url.isEmpty else {
            return nil
        }

        // Resolve against the current bookmark tree before mutating local state.
        guard let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            return nil
        }

        // Split-aware: a split-view bookmark carries two URLs; pin both as
        // a paired pinned-split so the merged-cell rendering survives the
        // move (otherwise only the primary URL would be pinned and the
        // split semantics would be lost).
        if let secondaryURL = realBookmark.secondaryUrl, !secondaryURL.isEmpty {
            return savePinnedSplitFromBookmark(bookmark: realBookmark,
                                               afterPinnedGuid: afterGuid)
        }
        
        // One conversion that names both families: the new Pin, then the
        // bookmark's removal. The store answers the Pin's ID at once.
        let ticket = pinStore.submit(.pinBookmark(
            id: realBookmark.guid, owner: bookmarkOwner,
            PinUnitContent([PinContent(url: url, title: bookmark.title)]),
            at: pinPlace, position: .after(afterGuid)))
        guard let newPinnedGuid = ticket.ids.first else { return nil }
        let liveTab = realBookmark.isOpened ? tabs.first(where: { $0.guidInLocalDB == bookmark.guid }) : nil
        undoGesture(TabMoveActionName.moveToPinnedTabs) {
            MainActor.assumeIsolated {
                recordPinnedAddition(guid: newPinnedGuid, after: afterGuid)
                if let liveTab {
                    recordTabBinding(liveTab, from: .bookmark(guid: bookmark.guid), to: .pinned(guid: newPinnedGuid))
                }
            }
            // The conversion removes the bookmark's row; Undo brings it back.
            bookmarkManager.recordRemoval(of: [realBookmark])
        }
        
        // If the bookmark is already open, retarget the live Chromium tab as well.
        if let chromiumTab = liveTab {
            // Point the live tab at the new pinned-tab identifier.
            setBinding(newPinnedGuid, for: chromiumTab)
            chromiumTab.isPinned = true
            chromiumTab.title = bookmark.title
        }
        
        // The bookmark's row goes with the conversion; its tabs close as
        // `BookmarkManager.removeBookmark` closed them.
        closeOpenTabsForRemovedBookmark(realBookmark)

        // Rebuild normal tabs after the move completes.
        updateNormalTabs()
        return newPinnedGuid
    }
    
    /// Moves a bookmark into the normal tab strip.
    /// - Parameters:
    ///   - bookmark: Bookmark to move.
    ///   - index: Destination index inside `normalTabs`.
    ///   - selectAfterMove: Whether the moved tab should be selected.
    func moveBookmarkOut(_ bookmark: Bookmark, toNormalTabs index: Int, selectAfterMove: Bool = false) {
        guard !bookmark.isFolder, let url = bookmark.url, !url.isEmpty else {
            return
        }

        // Resolve against the current bookmark tree before mutating local state.
        guard let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            return
        }

        // Split-aware: a split-view bookmark needs both URLs to land in the
        // tab list as a split pair. The single-URL path below would only
        // place the primary pane and lose the split.
        if let secondaryURL = realBookmark.secondaryUrl, !secondaryURL.isEmpty {
            openSplitBookmarkAsTabs(bookmark: realBookmark, atIndex: index)
            return
        }

        if realBookmark.isOpened, let chromiumTab = tabs.first(where: { $0.guidInLocalDB == bookmark.guid }) {
            undoGesture(TabMoveActionName.moveToTabs) {
                MainActor.assumeIsolated {
                    recordTabBinding(chromiumTab, from: .bookmark(guid: bookmark.guid), to: .tabList(index: index))
                }
                bookmarkManager.recordRemoval(of: [realBookmark])
            }
            // Reuse the open Chromium tab and detach it from bookmark storage.
            setBinding(nil, for: chromiumTab)
            chromiumTab.adoptSavedTitle(bookmark.title)

            // Insert the existing tab into the desired normal-tab position.
            insertIntoNormalTabOrder(tabGuid: chromiumTab.guid,
                                     at: index,
                                     syncChromiumOrder: true)
        } else {
            // Create a new Chromium tab and let `newTab()` apply the pending insertion point.
            pendingNormalTabInsertions.append(PendingNormalTabInsertion(url: url,
                                                                        guid: nil,
                                                                        expectedGroupToken: nil,
                                                                        index: index,
                                                                        syncChromiumOrder: true,
                                                                        icon: realBookmark.icons.pane(0)))
            let windowId = self.windowId
            performWithBrowser {
                ChromiumLauncher.sharedInstance().bridge?.createNewTab(withUrl: url,
                                                                       at: -1,
                                                                       windowId: windowId,
                                                                       customGuid: nil)
            }
        }
        
        // Remove the old bookmark entry after migration.
        bookmarkManager.removeBookmark(realBookmark, recordingUndo: false)
    }

    @discardableResult
    @MainActor
    func moveBookmarkOut(_ bookmark: Bookmark,
                         toGroup tokenHex: String,
                         groupIndex: Int,
                         normalTabsIndex: Int,
                         focusAfterCreate: Bool = false) -> Bool {
        guard let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid) else {
            return false
        }
        let moved = moveBookmarkIntoGroup(bookmark,
                                          toGroup: tokenHex,
                                          groupIndex: groupIndex,
                                          normalTabsIndex: normalTabsIndex,
                                          focusAfterCreate: focusAfterCreate)
        if moved {
            bookmarkManager.removeBookmark(realBookmark, recordingUndo: false)
        }
        return moved
    }

    /// Joins a bookmark into a tab group **keeping the bookmark entry**.
    /// An already-open bookmark tab is graduated into a plain tab (custom
    /// guid + Chromium custom value cleared) and added to the group; a
    /// closed bookmark opens a fresh tab inside the group. Use this when a
    /// tab that was merely *opened from* a bookmark joins a group — the
    /// bookmark stays in the bar. `moveBookmarkOut` wraps this and also
    /// removes the bookmark (the move-out semantics for sidebar drags). The
    /// detached tab keeps a live title (it follows the page), matching the
    /// closed-bookmark `createTabInGroup` path.
    @discardableResult
    @MainActor
    func moveBookmarkIntoGroup(_ bookmark: Bookmark,
                               toGroup tokenHex: String,
                               groupIndex: Int,
                               normalTabsIndex: Int,
                               focusAfterCreate: Bool = false) -> Bool {
        guard !bookmark.isFolder,
              let url = bookmark.url, !url.isEmpty,
              let realBookmark = bookmarkManager.bookmark(withGuid: bookmark.guid),
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return false
        }

        if realBookmark.secondaryUrl?.isEmpty == false {
            return moveSplitBookmarkIntoGroup(realBookmark,
                                              toGroup: tokenHex,
                                              normalTabsIndex: normalTabsIndex)
        }

        if let chromiumTab = tabs.first(where: { $0.guidInLocalDB == realBookmark.guid }) {
            setBinding(nil, for: chromiumTab)
            clearBookmarkOpenedStateForComfortableLayout(realBookmark)
            applyOptimisticGroupMembership(tabId: chromiumTab.guid, newToken: tokenHex)
            insertIntoNormalTabOrder(tabGuid: chromiumTab.guid,
                                     at: normalTabsIndex,
                                     syncChromiumOrder: true)

            let tabIds = [NSNumber(value: Int64(chromiumTab.guid))]
            bridge.addTabsToGroup(withWindowId: windowId.int64Value,
                                  tabIds: tabIds,
                                  tokenHex: tokenHex)
        } else {
            scheduleGroupedTabInsertion(
                at: normalTabsIndex,
                groupToken: tokenHex,
                url: url,
                icon: realBookmark.icons.pane(0)
            )
            bridge.createTabInGroup(withWindowId: windowId.int64Value,
                                    tokenHex: tokenHex,
                                    url: url,
                                    groupIndex: groupIndex,
                                    focusAfterCreate: focusAfterCreate)
        }

        return true
    }

    /// Graduates a bookmark-opened tab into a plain, groupable tab by shedding
    /// its bookmark identity: clears the `Tab.guidInLocalDB` and the Chromium
    /// `custom_value` (synchronously) and migrates any AI-chat association. The
    /// bookmark itself stays in the bar — only the live tab's binding is
    /// dropped. No-op for tabs not currently bound to a bookmark. Mirrors the
    /// graduation `moveBookmarkIntoGroup` performs for the drag-into-group
    /// path, so the right-click "New Tab Group" / "Add to Group" actions can
    /// put a bookmark-opened tab into a group: Chromium's `createGroupFromTabs`
    /// / `addTabsToGroup` reject any batch that still contains a Phi-managed
    /// (non-empty `custom_value`) tab, and an ungraduated bookmark tab would be
    /// silently dropped.
    @MainActor
    func graduateBookmarkTabToPlainTab(_ tab: Tab) {
        guard let localGuid = tab.guidInLocalDB, !localGuid.isEmpty,
              let bookmark = bookmarkManager.bookmark(withGuid: localGuid) else {
            return
        }
        setBinding(nil, for: tab)
        clearBookmarkOpenedStateForComfortableLayout(bookmark)
        updateNormalTabs()
    }

    /// Joins a split-view bookmark to a tab group while keeping the bookmark
    /// entry. A live-bound split sheds its bookmark binding and folds its two
    /// existing panes into the group as a unit; a closed bookmark opens both
    /// URLs as a fresh split. `moveBookmarkOut` removes the bookmark afterward
    /// for drag operations whose semantics explicitly move it out.
    @discardableResult
    @MainActor
    private func moveSplitBookmarkIntoGroup(_ bookmark: Bookmark,
                                            toGroup tokenHex: String,
                                            normalTabsIndex: Int) -> Bool {
        if let splitId = splitBookmarkBindings[bookmark.guid],
           let group = splits.first(where: { $0.id == splitId }),
           let bridge = ChromiumLauncher.sharedInstance().bridge {
            let panes = group.tabIds.compactMap { tabId in tabs.first(where: { $0.guid == tabId }) }
            if panes.count == group.paneCount {
                // Drop the binding so the panes stop hiding behind the bookmark
                // cell, then re-seat them in the visible order. Per-tab Chromium
                // sync would tear the live SplitTabId, so insert without syncing
                // and let `addTabsToGroup` perform the strip move as a unit.
                splitBookmarkBindings.removeValue(forKey: bookmark.guid)
                syncSplitBookmarkOpenedState(bookmarkGuid: bookmark.guid)
                applyOptimisticGroupMembership(updates: panes.map { ($0.guid, tokenHex) })
                for (offset, pane) in panes.enumerated() {
                    insertIntoNormalTabOrder(tabGuid: pane.guid,
                                             at: normalTabsIndex + offset,
                                             syncChromiumOrder: false)
                }
                bridge.addTabsToGroup(withWindowId: windowId.int64Value,
                                      tabIds: panes.map { NSNumber(value: Int64($0.guid)) },
                                      tokenHex: tokenHex)
                return true
            }
        }

        // `addTabsToGroup` parks the joining panes at the group's trailing
        // edge, so pass the drop position through: `handleSplitCreated`
        // relocates the finished split to it (still inside the group, since
        // the index falls within the group's run).
        openURLsAsSplit(bookmark.splitPaneURLs,
                        groupToken: tokenHex,
                        insertionIndex: normalTabsIndex,
                        layout: bookmark.layout ?? .vertical,
                        paneIcons: bookmark.splitPanes.indices.map(bookmark.icons.pane),
                        splitIcon: bookmark.icons.split)
        return true
    }

    @discardableResult
    @MainActor
    func movePinnedTabOut(pinnedGuid: String,
                          toGroup tokenHex: String,
                          groupIndex: Int,
                          normalTabsIndex: Int,
                          focusAfterCreate: Bool = false) -> Bool {
        guard let pinnedTab = pinnedTabs.first(where: { $0.guidInLocalDB == pinnedGuid }),
              let url = pinnedTab.url, !url.isEmpty,
              let bridge = ChromiumLauncher.sharedInstance().bridge else {
            return false
        }

        if let dbGuids = pinnedSplitDBGuids(forPinnedTab: pinnedTab) {
            let records = dbGuids.compactMap { db in pinnedTabs.first(where: { $0.guidInLocalDB == db }) }
            guard records.count == dbGuids.count else {
                return false
            }
            let live = dbGuids.compactMap { db in tabs.first(where: { $0.guidInLocalDB == db }) }

            if live.count == dbGuids.count {
                applyOptimisticGroupMembership(updates: live.map { ($0.guid, tokenHex) })
                unpinSplitPanesIntoNormalList(dbGuids: dbGuids, insertIndex: normalTabsIndex)
                bridge.addTabsToGroup(withWindowId: windowId.int64Value,
                                      tabIds: live.map { NSNumber(value: Int64($0.guid)) },
                                      tokenHex: tokenHex)
                return true
            }

            // A pane is closed: materialize every URL as a fresh split that
            // joins the group when Chromium echoes the panes back, then drop
            // the pinned records. Mirrors `unpinClosedPinnedSplit`. Close any
            // still-live pane first so the reopen doesn't leave a duplicate
            // tab backed by the now-deleted pinned record.
            let urls = records.compactMap(\.url).filter { !$0.isEmpty }
            guard urls.count == dbGuids.count else {
                return false
            }
            let layout = pinnedSplitLayout(dbGuids: dbGuids)
            let splitIcon = pinnedSplitIcon(dbGuids: dbGuids)
            live.forEach { closeTab($0.guid) }
            clearPinnedSplitInMemory(dbGuids: dbGuids)
            pinStore.submit(.delete(ids: dbGuids, at: pinPlace))
            openURLsAsSplit(urls,
                            groupToken: tokenHex,
                            insertionIndex: normalTabsIndex,
                            layout: layout,
                            paneIcons: records.map(\.customIcon),
                            splitIcon: splitIcon)
            return true
        }

        if let normalTab = tabs.first(where: { $0.guidInLocalDB == pinnedGuid }) {
            MainActor.assumeIsolated { recordUnpin(of: normalTab, record: pinnedTab, normalIndex: normalTabsIndex) }
            setBinding(nil, for: normalTab)
            normalTab.isPinned = false
            normalTab.adoptNameAndIcon(ofPinnedRecord: pinnedTab)
            applyOptimisticGroupMembership(tabId: normalTab.guid, newToken: tokenHex)
            insertIntoNormalTabOrder(tabGuid: normalTab.guid,
                                     at: normalTabsIndex,
                                     syncChromiumOrder: true)
            pinStore.submit(.deletePanes(ids: [pinnedGuid], at: pinPlace))

            let tabIds = [NSNumber(value: Int64(normalTab.guid))]
            bridge.addTabsToGroup(withWindowId: windowId.int64Value,
                                  tabIds: tabIds,
                                  tokenHex: tokenHex)
        } else {
            MainActor.assumeIsolated { expectClosedPinUnpin(pinnedTab, normalIndex: normalTabsIndex) }
            scheduleGroupedTabInsertion(
                at: normalTabsIndex,
                groupToken: tokenHex,
                url: url,
                icon: pinnedTab.customIcon
            )
            bridge.createTabInGroup(withWindowId: windowId.int64Value,
                                    tokenHex: tokenHex,
                                    url: url,
                                    groupIndex: groupIndex,
                                    focusAfterCreate: focusAfterCreate)
            pinStore.submit(.deletePanes(ids: [pinnedGuid], at: pinPlace))
        }

        return true
    }

    /// Closes any live Chromium tab still backed by a bookmark that is about
    /// to be deleted. The bookmark custom value is cleared before close so
    /// Chromium does not keep a stale bookmark identity while tearing the tab
    /// down. Split-backed bookmarks first remove the split through Chromium as
    /// a unit. For a folder, all descendant bookmarks are processed.
    func closeOpenTabsForRemovedBookmark(_ bookmark: Bookmark) {
        var guids: [String] = []
        func collect(_ node: Bookmark) {
            if node.isFolder {
                node.children.forEach(collect)
            } else {
                guids.append(node.guid)
            }
        }
        collect(bookmark)

        var tabIdsToClose = Set<Int>()
        var tabsToClose: [Tab] = []
        var splitIdsToRemove = Set<String>()
        var orderedSplitIdsToRemove: [String] = []
        func appendTabToClose(_ tab: Tab) {
            guard tabIdsToClose.insert(tab.guid).inserted else { return }
            tabsToClose.append(tab)
        }
        func appendSplitToRemove(_ splitId: String) {
            guard splitIdsToRemove.insert(splitId).inserted else { return }
            orderedSplitIdsToRemove.append(splitId)
        }

        for guid in guids {
            if let splitId = splitBookmarkBindings[guid] {
                splitBookmarkBindings.removeValue(forKey: guid)
                appendSplitToRemove(splitId)
                if let group = splits.first(where: { $0.id == splitId }) {
                    for tabId in group.tabIds {
                        if let tab = tabs.first(where: { $0.guid == tabId }) {
                            appendTabToClose(tab)
                        }
                    }
                }
                continue
            }

            if let chromiumTab = tabs.first(where: { $0.guidInLocalDB == guid }) {
                appendTabToClose(chromiumTab)
            }
        }

        for tab in tabsToClose {
            setBinding(nil, for: tab)
        }

        for splitId in orderedSplitIdsToRemove {
            removeSplit(splitId)
        }

        for tab in tabsToClose {
            tab.close(recordingUndo: false)
        }
    }

    @discardableResult
    private func savePinnedSplitFromBookmark(bookmark: Bookmark,
                                             afterPinnedGuid afterGuid: String?) -> String? {
        let paneFields = bookmark.splitPanes
        guard paneFields.count >= 2 else {
            return nil
        }

        let bookmarkGuid = bookmark.guid
        let layout = splitBookmarkBindings[bookmarkGuid]
            .flatMap { splitId in splits.first(where: { $0.id == splitId })?.layout }
            ?? bookmark.layout
            ?? .vertical

        // One conversion that names both families: the split unit with its
        // layout, then the bookmark's removal. The store answers every pane's
        // ID at once.
        let ticket = pinStore.submit(.pinBookmark(
            id: bookmarkGuid, owner: bookmarkOwner,
            PinUnitContent(paneFields.map { PinContent(url: $0.url, title: $0.title) }, layout: layout.rawValue),
            at: pinPlace, position: .after(afterGuid)))
        let dbGuids = ticket.ids
        patchPinnedSplitInMemory(dbGuids: dbGuids, layout: layout, icon: bookmark.icons.split)

        // If the bookmark is open as a live split, rebind the live panes to
        // the new pinned guids so the running split carries over as a pinned
        // split (matching how a single open bookmark → pinned retargets its
        // Chromium tab).
        if let splitId = splitBookmarkBindings[bookmarkGuid],
           let groupIdx = splits.firstIndex(where: { $0.id == splitId }) {
            for (tabId, db) in zip(splits[groupIdx].tabIds, dbGuids) {
                guard let live = tabs.first(where: { $0.guid == tabId }) else { continue }
                // A split saved as a bookmark while in a tab group is still in it.
                detachNormalTabFromGroupForPinning(live)
                setBinding(db, for: live)
                live.isPinned = true
            }
            splits[groupIdx].isPinned = true
            splitBookmarkBindings.removeValue(forKey: bookmarkGuid)
        }

        // The bookmark's row goes with the conversion; its tabs close as
        // `BookmarkManager.removeBookmark` closed them.
        closeOpenTabsForRemovedBookmark(bookmark)
        updateNormalTabs()
        return dbGuids.last
    }

    /// Opens a split-view bookmark as a split in the normal tab list.
    /// When the bookmark was already open as a live split, the live panes
    /// are unbound from `splitBookmarkBindings` and inserted adjacent at
    /// the drop index so the merged split cell carries over. Otherwise a
    /// fresh split is opened via `openURLsAsSplit` (which appends at
    /// the end of the strip — Chromium's new-tab path doesn't honor a
    /// specific tab-list index here).
    private func openSplitBookmarkAsTabs(bookmark: Bookmark, atIndex index: Int) {
        guard bookmark.splitPaneURLs.count >= 2 else {
            return
        }
        let bookmarkGuid = bookmark.guid

        if let splitId = splitBookmarkBindings[bookmarkGuid],
           let group = splits.first(where: { $0.id == splitId }) {
            // Clearing the binding first lets `updateNormalTabs` stop
            // filtering these tab guids out of the visible list (the
            // filter keyed off `splitBookmarkBoundTabIds`).
            undoGesture(TabMoveActionName.moveToTabs) {
                MainActor.assumeIsolated {
                    recordSplitBinding(group, from: .bookmark(guid: bookmarkGuid), to: .tabList(index: index))
                }
                bookmarkManager.recordRemoval(of: [bookmark])
            }
            splitBookmarkBindings.removeValue(forKey: bookmarkGuid)

            // Per-tab `syncChromiumOrder` calls would relocate one pane
            // through Chromium's `moveTab`, tripping
            // `MaybeRemoveSplitsForMove` and dissolving the SplitTabId.
            // Insert locally without syncing, then move the whole split
            // as a unit via `moveSplit`. Mirrors `unpinSplitPanesIntoNormalList`
            // and `moveSplitOrderLocally`.
            for (offset, tabId) in group.tabIds.enumerated() {
                insertIntoNormalTabOrder(tabGuid: tabId,
                                         at: index + offset,
                                         syncChromiumOrder: false)
            }
            moveSplit(splitId, toIndex: index)

            bookmarkManager.removeBookmark(bookmark, recordingUndo: false)
            return
        }

        // Closed split bookmark: open the URLs as a fresh split. The panes
        // are materialized asynchronously and land at the end of the
        // strip, so pass the drop index through — `handleSplitCreated`
        // relocates the finished split to it.
        openURLsAsSplit(bookmark.splitPaneURLs,
                        insertionIndex: index,
                        layout: bookmark.layout ?? .vertical,
                        paneIcons: bookmark.splitPanes.indices.map(bookmark.icons.pane),
                        splitIcon: bookmark.icons.split)
        bookmarkManager.removeBookmark(bookmark, recordingUndo: false)
    }

    func updateFavoriteTabs(_ newFavoriteTabs: [Tab]) {
        guard !isIncognito else {
            pinnedTabs = []
            return
        }
        pinnedTabs = newFavoriteTabs
    }

    func addToFavorites(_ tab: Tab) {
        guard !isIncognito else { return }
        if !pinnedTabs.contains(where: { $0.guid == tab.guid }) {
            pinnedTabs.append(tab)
        }
    }

    func removeFromFavorites(_ tab: Tab) {
        guard !isIncognito else { return }
        pinnedTabs.removeAll { $0.guid == tab.guid }
    }
    
//    - (void)addBookmarkWithURL:(NSString *)urlString title:(NSString *)title parent:(NSInteger)parentId windowId:(int64_t)windowId;
   
    
    func stopAutoCompletion() {
        ChromiumLauncher.sharedInstance().bridge?.stopAutoCompleteSuggestions(windowId.int64Value)
    }
    
}

extension BrowserState {
    static func currentState() -> BrowserState? {
        BrowserWindowControllersManager.shared.activeWindowController?.browserState
    }
}

extension Notification.Name {
    static let browserTabDidClose = Notification.Name("BrowserStateTabDidClose")
    /// A tab's current page made its first visually non-empty paint. userInfo: `tabId` (Int).
    static let browserTabReadyToDisplay = Notification.Name("BrowserStateTabReadyToDisplay")
}

enum BrowserTabCloseInfoKey {
    static let tabId = "tabId"
    static let windowId = "windowId"
    static let url = "url"
    static let localGuid = "localGuid"
}

extension BrowserState {
    @MainActor
    static func buildLayoutMode() -> LayoutMode {
        PhiPreferences.GeneralSettings.loadLayoutMode()
    }
}

protocol BrowserWindowAware: AnyObject {
    var unsafeBrowserWindowId: Int? { get }
    var unsafeBrowserState: BrowserState? { get }
    var unsafeBrowserWindowController: BrowserWindowController? { get }
}

extension NSViewController: BrowserWindowAware {
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    var unsafeBrowserWindowId: Int? { view.unsafeBrowserWindowId }
    
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    weak var unsafeBrowserState: BrowserState? { view.unsafeBrowserState }
    
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    weak var unsafeBrowserWindowController: BrowserWindowController? { view.unsafeBrowserWindowController }
}

extension NSView: BrowserWindowAware {
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    var unsafeBrowserWindowId: Int? { unsafeBrowserWindowController?.windowId }
    
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    weak var unsafeBrowserState: BrowserState? { unsafeBrowserWindowController?.browserState }
    
    @available(*, deprecated, message: "Not Safe, should avoid using it")
    weak var unsafeBrowserWindowController: BrowserWindowController? { window?.windowController as? BrowserWindowController }

    @available(*, deprecated, message: "Not Safe, should avoid using it")
    weak var unsafeSessionWindowController: SpaceSessionWindowController? {
        window?.windowController as? SpaceSessionWindowController
    }
}
