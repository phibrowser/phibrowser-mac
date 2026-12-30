// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

#import <Cocoa/Cocoa.h>
#include <objc/objc.h>
#ifndef PhiChromiumBridgeHeader_h
#define PhiChromiumBridgeHeader_h
NS_ASSUME_NONNULL_BEGIN
/// Result of Chromium's first-pass handling before the shell's responder chain.
typedef NS_ENUM(NSInteger, PhiKeyEquivalentHandling) {
  PhiKeyEquivalentHandlingUnhandled,
  PhiKeyEquivalentHandlingHandled,
  PhiKeyEquivalentHandlingPassToMainMenu,
};

@protocol WebContentWrapper;
@protocol BookmarkWrapper;
@protocol DownloadItemWrapper;
@class ASWebAuthenticationSessionRequest;

// ==========================================================================
// Content blocking (Privacy pane)
// ==========================================================================

/// The three Privacy pane toggles.
typedef NS_ENUM(NSInteger, PhiContentBlockingCategory) {
  PhiContentBlockingCategoryAds = 0,
  PhiContentBlockingCategoryCookieBanners = 1,
  PhiContentBlockingCategoryTrackers = 2,
};

/// One catalog filter list as shown in the Advanced sheet. Titles and
/// descriptions are Mac-side strings keyed by `listId`. A protocol, like
/// WebContentWrapper: the framework does not export class symbols.
@protocol PhiContentBlockingListInfo <NSObject>
@property (nonatomic, copy, readonly) NSString *listId;
/// One of @"ads", @"trackers", @"cookies", @"regional", @"phi".
@property (nonatomic, copy, readonly) NSString *category;
@property (nonatomic, copy, readonly) NSString *homepage;
@property (nonatomic, copy, readonly) NSString *license;
/// BCP 47 primary subtags that switch a regional list on by default.
@property (nonatomic, copy, readonly) NSArray<NSString *> *langs;
/// The checkbox state (user override, else catalog/language default).
@property (nonatomic, assign, readonly) BOOL checked;
@property (nonatomic, assign, readonly) BOOL defaultChecked;
/// Custom lists (`category` @"custom"): the user's name and, when the list
/// is downloaded, its URL (empty for pasted rules).
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, assign, readonly) BOOL custom;
@property (nonatomic, copy, readonly) NSString *sourceURL;
/// Whether the list's text is on disk. Downloaded lists start unavailable
/// until the first fetch completes; `fetchedAt` is Unix seconds (0 while
/// never fetched) and `lastError` the last download failure, if any.
@property (nonatomic, assign, readonly) BOOL available;
/// A download the user asked for is in progress; `downloadedBytes` of
/// `totalBytes` received so far (`totalBytes` is -1 when the server did not
/// announce a size). `contentBlockingStatusChanged:` fires as they change.
@property (nonatomic, assign, readonly) BOOL downloading;
@property (nonatomic, assign, readonly) int64_t downloadedBytes;
@property (nonatomic, assign, readonly) int64_t totalBytes;
@property (nonatomic, assign, readonly) NSTimeInterval fetchedAt;
@property (nonatomic, copy, readonly) NSString *lastError;
@end

/// A snapshot of one profile's content blocking state.
@protocol PhiContentBlockingSettings <NSObject>
@property (nonatomic, assign, readonly) BOOL blockAds;
@property (nonatomic, assign, readonly) BOOL blockCookieBanners;
@property (nonatomic, assign, readonly) BOOL blockTrackers;
@property (nonatomic, copy, readonly) NSArray<id<PhiContentBlockingListInfo>> *lists;
/// Registrable domains where blocking is off.
@property (nonatomic, copy, readonly) NSArray<NSString *> *siteExceptions;
/// One of @"active", @"building", @"degraded", @"disabled", @"no_lists"
/// (a toggle is on but none of its lists is downloaded; `statusDetail` has
/// the last download error, if any).
@property (nonatomic, copy, readonly) NSString *status;
/// Human-readable reason when `status` is @"degraded"; empty otherwise.
@property (nonatomic, copy, readonly) NSString *statusDetail;
/// 0 while no generation is published.
@property (nonatomic, assign, readonly) int64_t generationId;
/// Unix seconds; 0 while no generation is published.
@property (nonatomic, assign, readonly) NSTimeInterval builtAt;
/// Requests blocked for the profile since it was loaded. Session-only,
/// never persisted.
@property (nonatomic, assign, readonly) uint64_t sessionBlockedCount;
/// One line about the published rule set (rule counts, list ids) for the
/// Privacy pane's diagnostics; empty while none is published.
@property (nonatomic, copy, readonly) NSString *lastBuildLog;
@end

// ==========================================================================
// Native History (visits of one regular Profile)
// ==========================================================================

typedef NS_ENUM(NSInteger, PhiHistoryStatus) {
  PhiHistoryStatusOK = 0,
  /// Empty, unknown or unloaded profileId, or not a regular Profile.
  PhiHistoryStatusInvalidProfile = 1,
  /// Bad host, time range, day starts, group id or duplicate requestId.
  PhiHistoryStatusInvalidQuery = 2,
  /// The cursor belongs to another query, history was deleted since it was
  /// issued, or it comes from an earlier browser session. Refresh.
  PhiHistoryStatusInvalidCursor = 3,
  /// The context anchor visit no longer exists.
  PhiHistoryStatusMissingAnchor = 4,
  /// More than 500 visit IDs.
  PhiHistoryStatusTooMany = 5,
  /// The history service is not available or is shutting down.
  PhiHistoryStatusUnavailable = 6,
  PhiHistoryStatusCancelled = 7,
  /// The AllowDeletingBrowserHistory policy forbids deleting history.
  PhiHistoryStatusDisallowed = 8,
};

/// Values match browsing_data::TimePeriod.
typedef NS_ENUM(NSInteger, PhiClearTimePeriod) {
  PhiClearTimePeriodLastHour = 0,
  PhiClearTimePeriodLastDay = 1,
  PhiClearTimePeriodLastWeek = 2,
  PhiClearTimePeriodFourWeeks = 3,
  PhiClearTimePeriodAllTime = 4,
};

typedef NS_ENUM(NSInteger, PhiHistoryChange) {
  PhiHistoryChangeVisitAdded = 0,
  /// Also invalidates every outstanding cursor of the Profile.
  PhiHistoryChangeVisitsDeleted = 1,
};

/// One visible top-level visit. A URL visited three times is three visits.
@protocol PhiHistoryVisit <NSObject>
/// Opaque and only valid for the Profile that returned it.
@property (nonatomic, copy, readonly) NSString *visitId;
@property (nonatomic, copy, readonly) NSString *url;
/// The URL's current title, not necessarily the title at visit time; may be
/// empty.
@property (nonatomic, copy, readonly) NSString *title;
/// Seconds since 1970.
@property (nonatomic, assign, readonly) NSTimeInterval visitTime;
@end

/// The matching visits of one full URL on one day.
@protocol PhiHistoryGroup <NSObject>
@property (nonatomic, copy, readonly) NSString *groupId;
/// The most recent matching visit.
@property (nonatomic, strong, readonly) id<PhiHistoryVisit> latestVisit;
/// The entry of the request's dayStarts the group belongs to.
@property (nonatomic, assign, readonly) NSTimeInterval dayStart;
/// All matching visits of the group, counted in Chromium.
@property (nonatomic, assign, readonly) NSInteger visitCount;
@end
// Window types reported by Chromium bridge.
// Note: ChromiumBrowserTypeIncognito means TYPE_NORMAL + incognito profile.
// Non-normal incognito windows (e.g. DevTools, Popup opened from incognito)
// are reported as their actual type (DevTools, Popup, etc.), not as Incognito.
// ChromiumBrowserTypeIncognitoSpace means TYPE_NORMAL + the Incognito
// Space's dedicated off-the-record profile (separate from the incognito
// primary OTR, so the two sessions never mix). A global singleton: profileId
// is ignored on creation and reported as the synthetic wire id
// "PhiIncognitoSpace" (the OTR's real basename is its parent's, which would
// collide with regular Spaces).
// ChromiumBrowserTypeShadowIncognito means a shadow browser (is_shadow, see
// ChromiumBrowserTypeShadow) on a unique off-the-record profile derived from
// the requested profile — one fresh session per window, isolated from both
// the incognito primary OTR and the Incognito Space, destroyed when the
// window closes. Chromium reports such windows as ChromiumBrowserTypeShadow
// (is_shadow takes precedence in type resolution); this value exists as a
// creation request, not a reported type.
// ChromiumBrowserTypeKiosk is a popup-backed, single-WebContents browser
// owned by Phi's minimal Kiosk controller. KioskIncognito reports the same
// surface when its inherited profile is off the record.
typedef NS_ENUM(NSUInteger, ChromiumBrowserType) {
    ChromiumBrowserTypeNormal = 0,
    ChromiumBrowserTypePopup,
    ChromiumBrowserTypeAppPopup,
    ChromiumBrowserTypePIP,
    ChromiumBrowserTypeIncognito,  // TYPE_NORMAL + incognito profile
    ChromiumBrowserTypeApp,
    ChromiumBrowserTypeDevTools,
    ChromiumBrowserTypeShadow,
    ChromiumBrowserTypeIncognitoSpace,  // TYPE_NORMAL + Incognito Space OTR profile
    ChromiumBrowserTypeAgentSpace,
    ChromiumBrowserTypeShadowIncognito,  // is_shadow + unique per-window OTR profile
    ChromiumBrowserTypeKiosk,
    ChromiumBrowserTypeKioskIncognito
};

typedef NS_ENUM(NSUInteger, BrowserType) {
    BrowserTypeSafari = 0,
    BrowserTypeChrome,
    BrowserTypeArc,
    // Not a browser: import from a user-picked file (e.g. a bookmarks HTML file).
    // The downward call carries a file path; Chromium sniffs the type and parses.
    BrowserTypeFile,
    // Zen (Firefox-based). The profile argument is the profile directory's
    // basename under Zen's Profiles folder; Chromium imports its history only.
    BrowserTypeZen,
    // Dia (Chromium-based). The profile argument is the profile directory's
    // basename under Dia's User Data, as for Chrome and Arc.
    BrowserTypeDia
};

typedef NS_ENUM(NSInteger, PhiAuthenticationKioskDecision) {
    PhiAuthenticationKioskDecisionProceed,
    PhiAuthenticationKioskDecisionCanceled,
    PhiAuthenticationKioskDecisionUnavailable,
};

/// Loading state mapped from Chromium TabNetworkState.
typedef NS_ENUM(NSInteger, PhiTabLoadingState) {
    PhiTabLoadingStateNone = 0,
    PhiTabLoadingStateWaiting = 1,
    PhiTabLoadingStateLoading = 2,
    PhiTabLoadingStateError = 3
};

/// Download event types for notifications from Chromium to Phi
typedef NS_ENUM(NSUInteger, DownloadEventType) {
    DownloadEventTypeCreated = 0,
    DownloadEventTypeUpdated,
    DownloadEventTypeCompleted,
    DownloadEventTypeCancelled,
    DownloadEventTypeInterrupted,
    DownloadEventTypePaused,
    DownloadEventTypeResumed,
    DownloadEventTypeRemoved,
    DownloadEventTypeDestroyed,
    DownloadEventTypeOpened
};

typedef NS_ENUM(NSUInteger, PhiOmniboxSuggestionDisposition) {
    PhiOmniboxSuggestionDispositionDefault = 0,
    PhiOmniboxSuggestionDispositionCurrentTab,
    PhiOmniboxSuggestionDispositionNewForegroundTab,
    PhiOmniboxSuggestionDispositionNewBackgroundTab,
    PhiOmniboxSuggestionDispositionSwitchToTab
};

/// Where a window is in Browser's two-phase close model (browser.h), as
/// reported by `windowCloseStateForWindowId:`.
typedef NS_ENUM(NSInteger, PhiWindowCloseState) {
    /// No resolvable browser (mid-teardown or delete-scheduled) — the window
    /// will drop from the Mac window map on its own.
    PhiWindowCloseStateGone = 0,
    /// The beforeunload phase is in flight: a prompt is up, or the close is
    /// unwinding after the user chose to leave.
    PhiWindowCloseStateAttemptingClose = 1,
    /// Alive with the attempting flag cleared — the user kept this window.
    PhiWindowCloseStateNotAttempting = 2,
    /// Past the beforeunload phase: every tab agreed to close and the unload
    /// handlers are running. Nothing is waiting on the user from here.
    PhiWindowCloseStateUnloading = 3,
};

/// What a `materializeGhostWindow:` attempt did. The two refusals are told
/// apart because they demand opposite things of the caller's own parked
/// record — the one thing it can act on.
typedef NS_ENUM(NSInteger, PhiGhostMaterializeOutcome) {
    /// Rebuilt as a live window, announced through mainBrowserWindowCreated.
    PhiGhostMaterializeOutcomeMaterialized = 0,
    /// Refused for now, with nothing changed: the profile is not loaded
    /// (deleted, never loaded, or still initializing), a reopen replay of it
    /// is still in flight, or a service the rebuild needs is not up. The
    /// ghost is still parked and asking again once that replay has settled
    /// can still succeed, so the caller must KEEP its record — dropping it
    /// would send the next switch to a fresh window that stands beside the
    /// parked one as a doubled Space.
    PhiGhostMaterializeOutcomeRefusedForNow = 1,
    /// No such ghost is parked. Nothing changed either, but nothing ever
    /// will: the caller's record is stale and may be dropped.
    PhiGhostMaterializeOutcomeNoSuchGhost = 2,
};

@protocol PhiChromiumBridgeDelegate <NSObject>
@property (nonatomic, copy, readonly, nullable) void (^extensionChangedCallback)(NSArray<NSDictionary *> *list, int64_t windowId);
- (NSView * _Nullable)getWebContentSuperView;
// lift cycle
- (void)initApplication;
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId;
- (BOOL)runQuitConfirmAlert;

// tab service
- (void)newTabCreatedWithInfo:(NSDictionary *)tabInfo windowId:(int64_t)windowId;
/// Called synchronously, as is the `context:` variant, before Chromium writes a
/// closed tab's recently-closed entry. Until it returns, `tabId` still resolves
/// for calls such as `setAIChatPanelRecord:forTabId:`.
- (void)tabWillBeRemove:(int64_t)tabId windowId:(int64_t)windowId;
- (void)tabTitleUpdated:(int64_t)tabId title:(NSString *)title windowId:(int64_t)windowId;
- (void)activeTabChanged:(int64_t)tabId index:(int)index windowId:(int64_t)windowId;
/// Full-strip tab -> index map for one window, emitted on insert / move /
/// remove. It is authoritative: the client re-sequences its visible order to
/// match. `windowId` identifies the owning window; `0` means Chromium could
/// not resolve one and the client falls back to the active window — a guess
/// that silently drops the correction for whichever window actually moved, so
/// senders should pass a real id whenever they have one. Suppressed while that
/// window's restoredWindowSnapshot batch is open, because the snapshot payloads
/// already carry final indices.
- (void)tabIndicesUpdated:(NSDictionary<NSNumber *, NSNumber *> *)tabIndices windowId:(int64_t)windowId;

// ==========================================================================
// DevTools embedding (Chromium → Mac notification)
// ==========================================================================

/// Called when DevTools has attached (docked) to a tab.
/// Mac should add the devToolsNativeView to the tab's hostView (full-size, Z-below content).
/// @param tabId The inspected tab's Chromium tab ID
/// @param windowId The window ID containing the tab
/// @param devToolsNativeView The DevTools frontend NSView to embed
- (void)devToolsDidAttachToTab:(int64_t)tabId
                      windowId:(int64_t)windowId
                  devToolsView:(NSView*)devToolsNativeView;

/// Called when DevTools has detached from a tab (closed or switched to undocked).
/// Mac should remove the devToolsView and restore webContentView to full size.
- (void)devToolsDidDetachFromTab:(int64_t)tabId
                        windowId:(int64_t)windowId;

/// Called when the inspected page bounds change (DevTools JS resizes the content area).
/// Mac should update webContentView.frame accordingly.
/// @param bounds The rect where the content NSView should be placed (relative to hostView)
/// @param hide If YES, the content NSView should be completely hidden (e.g. device emulation fullscreen)
- (void)updateInspectedPageBounds:(CGRect)bounds
                         forTabId:(int64_t)tabId
                         windowId:(int64_t)windowId
             hideInspectedContents:(BOOL)hide;

// ==========================================================================
// Agent operating mask for the user's Spaces (Chromium → Mac notification)
// ==========================================================================

/// A remote-debugging (CDP) client just drove a tab that lives in one of the
/// USER's Spaces — synthetic input, a navigation, or a file-input population.
/// Page automation never passes through the Mac client (the app hands the
/// connection's fd to the DevTools server), so this is the only way the app
/// learns that one of its own tabs is under an agent; agent Spaces derive
/// their mask from state the app already owns and never report here.
///
/// The browser coalesces per driving session: the first command on a tab,
/// then at most once a second while that session keeps driving. Treat a
/// report as "arm or re-arm the mask on `tabId`" — a session naming a
/// different tab has MOVED, so its previous tab should be unmasked.
///
/// @param tabId The driven tab (the same id space as every other bridge tabId)
/// @param windowId The window that owns the tab right now
/// @param sessionId Opaque, stable per driving session; identifies the driver's
///        hold on this tab, and is the key `agentDidStopOperatingUserSpaceTab`
///        reports against.
- (void)agentDidOperateUserSpaceTab:(int64_t)tabId
                           windowId:(int64_t)windowId
                          sessionId:(int64_t)sessionId;

/// That session is still working on `tabId` without driving it — reading the
/// DOM, evaluating script, taking a screenshot. This must NEVER raise a mask:
/// opening a tab and reading it is not claiming it. It exists so a mask that is
/// already up survives the gaps between an agent's rounds, which are far longer
/// than the gaps between its individual commands. Throttled to one a second per
/// session.
- (void)agentDidObserveUserSpaceTab:(int64_t)tabId
                           windowId:(int64_t)windowId
                          sessionId:(int64_t)sessionId;

/// The driving session behind `sessionId` went away — the client detached, its
/// connection died, or the target closed. A real close event, which the app
/// cannot observe any other way; without it "finished driving" could only ever
/// be a timeout.
- (void)agentDidStopOperatingUserSpaceTab:(int64_t)tabId
                                sessionId:(int64_t)sessionId;

// ==========================================================================
// First paint (Chromium -> Mac notification)
// ==========================================================================

/// Called when a tab has completed its first visually non-empty paint.
/// Kiosk windows remount their focused tab and finish opening on it (traffic
/// lights, kiosk-opened capture, profile replacement); the page container of
/// a normal window does not wait for it.
/// @param tabId The Chromium tab ID that is ready to display
/// @param windowId The window ID containing the tab
- (void)tabReadyToDisplay:(int64_t)tabId windowId:(int64_t)windowId;

// Content fullscreen
- (void)tabContentFullscreenChanged:(int64_t)tabId
                           windowId:(int64_t)windowId
                       isFullscreen:(BOOL)isFullscreen;

// ==========================================================================
// Tab groups (Chromium → Mac notification)
// ==========================================================================

/// A new tab group exists in `windowId`. tokenHex is the 32-char uppercase
/// hex token (base::Token::ToString format). color is a lowercase wire
/// string ("blue"/"red"/...). initialTabIds enumerates the Phi-stable tab
/// ids placed into the group at creation time. May fire from a normal user
/// "Add to new group" action or from a cross-window detach (token preserved).
- (void)tabGroupCreated:(int64_t)windowId
                tokenHex:(NSString *)tokenHex
                   title:(NSString *)title
                   color:(NSString *)color
             isCollapsed:(BOOL)isCollapsed
           initialTabIds:(NSArray<NSNumber *> *)initialTabIds;

/// Tab group's visuals changed (title / color / isCollapsed). Fires both
/// from explicit user actions and from an auto-bookkeeping event right
/// after group creation. Mac side should overwrite the cached visual data
/// idempotently.
- (void)tabGroupVisualDataChanged:(int64_t)windowId
                          tokenHex:(NSString *)tokenHex
                             title:(NSString *)title
                             color:(NSString *)color
                       isCollapsed:(BOOL)isCollapsed;

/// Tab group closed. Mac side should drop the group entry from the
/// per-window groups dict. Closure reason is intentionally not propagated.
- (void)tabGroupClosed:(int64_t)windowId tokenHex:(NSString *)tokenHex;

/// A tab joined a tab group. windowId and tabId are pre-resolved (the
/// underlying WebContents may be in transition during teardown). Mac side
/// should set the tab's groupToken and append it to the group's
/// orderedTabIds (idempotent).
- (void)tabJoinedGroup:(int64_t)windowId
                 tabId:(int64_t)tabId
              tokenHex:(NSString *)tokenHex;

/// A tab left a tab group. Mac side should clear the tab's groupToken and
/// remove it from the group's orderedTabIds; if orderedTabIds becomes
/// empty, also drop the group entry (defensive cleanup, see spec § 1.4).
- (void)tabLeftGroup:(int64_t)windowId
               tabId:(int64_t)tabId
            tokenHex:(NSString *)tokenHex;

// extension service
- (void)extensionsLoaded:(NSArray<NSDictionary *> *)extensions;
- (void)extensionTriggered:(NSString *)extensionId;
- (void)extensionPinned:(NSString *)extensionId;
- (void)extensionUnpinned:(NSString *)extensionId;
- (void)extensionMoved:(NSString *)extensionId toIndex:(int)newIndex;

/// Called when an extension install request completes for a single extension.
/// @param extensionId The Chrome Web Store extension ID
/// @param status One of: @"success", @"skipped", @"disabled", @"blocked", @"failed"
- (void)extensionInstallResult:(NSString *)extensionId status:(NSString *)status;

// auto completion
- (void)omniboxResultChanged:(NSArray<NSDictionary *> *)matches originalInput:(NSString *)originalInput windowId:(int64_t)windowId;

// Status/Link hover management
- (void)targetURLChanged:(int64_t)tabId windowId:(int64_t)windowId url:(NSString *)url;

- (BOOL)commandDispatch:(id)sender window:(NSWindow*)window;
- (BOOL)handleKeyEquivalent:(NSEvent*)event window:(NSWindow*)window;
- (BOOL)dispatchCommand:(int)commandId window:(NSWindow*)window;

// Login management
- (BOOL)canShowChromiumWindow;
- (BOOL)canOpenExternalLinksInKiosk;
- (BOOL)isPhiGuestMode;
/// Phi Memory collection for the profile with this directory basename, for
/// the signed-in account. NO whenever the setting cannot be read yet.
- (BOOL)isMemoryCollectionEnabledForProfileId:(NSString *)profileId;
- (void)showLoginUI;
- (NSString *)getAuth0AccessTokenSyncly;

// Import management
- (void)importStarted:(BrowserType)browserType;
- (void)importItemProgress:(BrowserType)browserType started:(BOOL)started;
- (void)importCompleted:(BrowserType)browserType success:(BOOL)success;

// Download management - notifications from Chromium to Phi
/// Called when a download event occurs. The Phi app should query download details if needed.
/// @param eventType The type of download event
/// @param guid The unique identifier of the download item
/// @param downloadItem The download item wrapper containing meta information (may be nil for REMOVED/DESTROYED events)
- (void)downloadEventOccurred:(DownloadEventType)eventType
                         guid:(NSString *)guid
                 downloadItem:(id<DownloadItemWrapper> _Nullable)downloadItem
                    profileId:(NSString *)profileId
               isOffTheRecord:(BOOL)isOffTheRecord;

- (NSString *)getNativeSettings;
/// Returns whether Phi extensions should be kept enabled (Mac is source of truth).
/// Called synchronously by the policy provider — must not block.
- (BOOL)shouldEnablePhiExtensions;
/// Whether agent tooling may operate the user's own Spaces (the Settings ▸
/// Developer ▸ "Allow agents to operate your Spaces" toggle; Mac is the source
/// of truth). When NO, the DevTools session gate blocks remote-debugging (CDP)
/// clients from inspecting or driving tabs that live in the user's Spaces —
/// their own agent-Space tabs and the user's local DevTools stay allowed.
/// Called synchronously on the UI thread per gated command — must not block.
- (BOOL)agentUserSpaceOperationsEnabled;
/// Whether a backup import is in progress; preinstalled apps reads it to defer
/// extension preinstall. Called synchronously — must not block.
- (BOOL)isBackupImporting;
/// Whether a window whose tab strip is (or starts out) empty should be
/// refilled with a new tab. Mirrors the "New tab behavior" setting (Mac is the
/// source of truth): YES for New Tab Page — the last-tab-close refill tab and
/// the new-window seed tab are created as before; NO for Omnibox — the window
/// enters placeholder mode instead and the Mac client opens the omnibox over
/// it. Called synchronously on the UI thread — must not block.
- (BOOL)shouldAutoCreateTabInEmptyWindow;
/// Whether newly created profiles should auto-install the iCloud Passwords
/// extension (the OOBE password-manager choice; the Mac preference is the
/// source of truth). Read by the Chromium-side preinstall flow. Called
/// synchronously — must not block.
- (BOOL)shouldAutoInstallICloudPasswords;
/// Whether auto picture-in-picture (pop out playing video when the user
/// switches tabs or apps) is allowed. The Mac preference is the source of
/// truth. Called synchronously — must not block.
- (BOOL)isAutoPictureInPictureEnabled;
/// Whether auto picture-in-picture windows should additionally park (tuck)
/// at the screen edge after they appear. Derived from the Mac-side
/// three-state auto picture-in-picture setting; only meaningful when
/// isAutoPictureInPictureEnabled is YES. The Mac preference is the source of
/// truth. Called synchronously — must not block.
- (BOOL)isAutoPipParkEnabled;
- (BOOL)handleDeeplinkWithUrlString:(NSString *)urlString windowId:(int64_t)windowId;
- (void)toggleChatSidebar:(NSNumber * _Nullable)show;
/// `toggleChatSidebar:` for the Browser window `windowId` (the calling
/// tab's); -1 when the caller has no tab, which means the active window.
- (void)toggleChatSidebar:(NSNumber * _Nullable)show windowId:(int64_t)windowId;
- (void)showFeedbackDialog;

/// A navigation matched a Space URL rule whose action is "ask first", so
/// Chromium cancelled it instead of routing silently. The Mac client should
/// prompt the user to choose a destination Space and open `urlString` there,
/// or re-open it in `sourceWindowId` if the user keeps it where it is.
/// `defaultSpaceId` is the rule's configured target Space — the suggested
/// default selection in the prompt.
- (void)askSpaceForURL:(NSString *)urlString
        defaultSpaceId:(NSString *)defaultSpaceId
        sourceWindowId:(int64_t)sourceWindowId
        sourceIsNewTab:(BOOL)sourceIsNewTab
        ordinaryNewTab:(BOOL)ordinaryNewTab;

- (void)routeURLInSpace:(NSString *)spaceId
                    url:(NSString *)urlString
         sourceWindowId:(int64_t)sourceWindowId
         ordinaryNewTab:(BOOL)ordinaryNewTab
         sourceIsNewTab:(BOOL)sourceIsNewTab;

- (void)askSpaceForURL:(NSString *)urlString
        defaultSpaceId:(NSString *)defaultSpaceId
        sourceWindowId:(int64_t)sourceWindowId
        sourceIsNewTab:(BOOL)sourceIsNewTab;

/// The user picked a Space from the web-content right-click "Open link as"
/// submenu. The Mac client should open `urlString` as a new foreground tab in
/// the Space identified by `spaceId`, spawning/activating its window if it is
/// not currently open. `sourceWindowId` is the window the right-click happened
/// in (used to resolve the source slot for window placement).
- (void)openLinkInSpace:(NSString *)spaceId
                    url:(NSString *)urlString
         sourceWindowId:(int64_t)sourceWindowId;

/// A silent (non-"ask") Space URL rule matched, but the target Space's window
/// is not currently open, so Chromium cancelled the navigation instead of
/// routing it. The Mac client should spawn/activate the Space identified by
/// `spaceId` and open `urlString` as a new foreground tab there, bypassing
/// Space URL routing for that one re-open. `sourceWindowId` is the window the
/// navigation originated in (used to resolve the slot the Space is surfaced
/// in). Same destination as the "ask first" flow, minus the prompt.
- (void)routeURLInSpace:(NSString *)spaceId
                    url:(NSString *)urlString
         sourceWindowId:(int64_t)sourceWindowId;

/// A Space URL rule routed a navigation that started from a new tab / native NTP
/// to a DIFFERENT Space, so the URL is opening elsewhere. The Mac client should
/// reset `windowId`'s active new-tab page back to a clean state: submitting the
/// URL from the NTP omnibox hid the NTP's native controls in anticipation of a
/// page load that never happens here, leaving a blank tab. A no-op if that
/// window's active tab is not a new tab / NTP.
- (void)refreshNewTabInWindow:(int64_t)windowId;

// ==========================================================================
// Split view notifications (Chromium → Mac)
// splitId is a SplitTabId serialized via base::Token::ToString()
// ==========================================================================

/// Called when a split is created. `tabIds` holds the panes' tab ids in slot
/// order (two to four; slot 0 is left in a vertical split, top in a
/// horizontal one) and `fractions` each pane's share of the split axis in the
/// same order, summing to 1. `title` is the split's name and `icon` its
/// IconPicker storage value, each empty when it has none.
- (void)splitCreated:(NSString *)splitId
              tabIds:(NSArray<NSNumber *> *)tabIds
              layout:(NSString *)layout   // @"vertical" | @"horizontal"
           fractions:(NSArray<NSNumber *> *)fractions
               title:(NSString *)title
                icon:(NSString *)icon
            windowId:(int64_t)windowId;

/// Called when a split's layout, pane shares, name or icon change.
- (void)splitVisualsChanged:(NSString *)splitId
                     layout:(NSString *)layout
                  fractions:(NSArray<NSNumber *> *)fractions
                      title:(NSString *)title
                       icon:(NSString *)icon
                   windowId:(int64_t)windowId;

/// Called when the split's panes change: a reorder (reverseTabsInSplit,
/// moveTabInSplit) or a pane joining or leaving a split that stays up
/// (addTabToSplit, removeTabFromSplit, closing one pane of three or four).
/// `tabIds` is the full new membership in slot order.
- (void)splitContentsChanged:(NSString *)splitId
                      tabIds:(NSArray<NSNumber *> *)tabIds
                    windowId:(int64_t)windowId;

/// Called when a split is disbanded.
- (void)splitRemoved:(NSString *)splitId windowId:(int64_t)windowId;

/// Right-click "Open link in split view" — Chromium asks Mac to open `url`
/// as a fresh pane paired with the tab identified by `partnerTabId`. Routed
/// through Swift so the pendingSplitPartner marker dance can prevent the
/// partner pane from bouncing HIDDEN → VISIBLE and rendering blank.
- (void)openLinkAsSplitPartnerWithPartnerTabId:(int64_t)partnerTabId
                                           url:(NSString *)url
                                      windowId:(int64_t)windowId;

/// Right-click "Open Link in Peek View" — Chromium asks Mac to open `url` in
/// the floating Peek panel bound to the tab identified by `sourceTabId`.
- (void)openLinkAsPeekWithSourceTabId:(int64_t)sourceTabId
                                  url:(NSString *)url
                             windowId:(int64_t)windowId;

/// Whether the Mac client currently offers the "Open Link in Peek View"
/// context-menu surface: YES while the Peek feature toggle (Settings ›
/// General) is on AND a sidebar layout is active — Peek is a sidebar-layout
/// surface, so the traditional (Comfortable) layout disables it too. The
/// renderer context menu hides the item while this returns NO. Called
/// synchronously on the UI thread at menu-build time. Callers must guard
/// with respondsToSelector: (skew).
- (BOOL)isPeekLinkSurfaceEnabled;

/// Whether the new foreground tab that the tab identified by `sourceTabId`
/// opens for `url` will open in the Peek panel on the client's own initiative
/// (the automatic Peek of a pinned tab's or Bookmark Tab's link to another
/// site). Chromium asks as it creates the tab, before the client hears of it:
/// the client marks a Peek only after the tab's load has started, so while
/// this returns YES Chromium keeps that load in its window
/// (phi::PhiLinkTabMarker), and a URL rule cannot take a redirect of it away
/// from the Peek. Called synchronously on the UI thread. Callers must guard
/// with respondsToSelector: (skew).
- (BOOL)opensAutoPeekForLinkFromTabId:(int64_t)sourceTabId
                                  url:(NSString *)url
                             windowId:(int64_t)windowId;

/// Where the client draws the icon of the extension `extensionId` in the window
/// `windowId`, or the window's Extensions button when that icon is not shown:
/// an NSRect in Chromium screen coordinates (top-left origin), the same rect a
/// click there passes to triggerExtensionWithId:rectInScreen:windowId:. nil
/// when the window shows neither. Chromium asks as it opens an action popup no
/// click asked for (the extension's keyboard shortcut,
/// chrome.action.openPopup()). Called synchronously on the UI thread. Callers
/// must guard with respondsToSelector: (skew).
- (NSValue * _Nullable)extensionPopupAnchorRectForExtensionId:(NSString *)extensionId
                                                     windowId:(int64_t)windowId;

/// Right-click "Open in Reading Mode" — Chromium asks Mac to show Reader View
/// for the tab identified by `tabId`. Reader View is the Mac client's: it
/// extracts the article and swaps a native surface over the tab's content, so
/// Chromium can only name the tab and hand the request across.
- (void)openReaderViewForTabId:(int64_t)tabId windowId:(int64_t)windowId;

@optional

/// Give a paired Athena companion a chance to drain before Chromium closes
/// any Browser. Return true when the completion decides whether quit
/// continues.
- (BOOL)holdForPairedUpdate:(void (^)(BOOL ready))completion;

/// On the UI thread, resolve the starting URL once. A nil profile uses
/// Chromium's normal profile selection. Incognito Space supplies its synthetic
/// profile ID with incognito set. A declined request must not navigate.
/// Clients implementing this callback also host the read-only authentication Kiosk.
- (void)resolveAuthenticationKioskWithCommittedOriginForURL:(NSURL *)url
                               requestID:(NSUUID *)requestID
                              completion:(void (^)(PhiAuthenticationKioskDecision decision, NSString * _Nullable profileId, BOOL incognito))completion
    NS_SWIFT_NAME(resolveAuthenticationKiosk(for:requestID:completion:));
- (void)cancelAuthenticationKioskSelection:(NSUUID *)requestID
    NS_SWIFT_NAME(cancelAuthenticationKioskSelection(_:));

/// A companion app's page action was chosen in the web-content right-click
/// menu (the list `setPageActionContextMenu:` pushed). The Mac client sends
/// `pageActions.invoked` to the channel `channelId` that registered
/// `actionId`, and to no other. `info` keys:
///   @"tabId"         (NSNumber *, int64) — the tab the menu was opened in.
///   @"windowId"      (NSNumber *, int64) — its window, 0 when it has none.
///   @"url"           (NSString *)        — the page's URL.
///   @"title"         (NSString *)        — the tab's title.
///   @"selectionText" (NSString *)        — the selected text; may be empty.
///   @"linkUrl"       (NSString *)        — the link right-clicked; may be empty.
///   @"isIncognito"   (NSNumber *, BOOL)  — an off-the-record profile.
- (void)pageActionInvoked:(NSString *)actionId
                channelId:(NSString *)channelId
                     info:(NSDictionary<NSString *, id> *)info;

- (BOOL)advanceNativeOmniboxSession:(NSString*)sessionID
    bindingToken:(NSString*)bindingToken request:(uint64_t)request windowId:(int64_t)windowId
    NS_SWIFT_NAME(advanceNativeOmniboxSession(_:bindingToken:request:windowId:));

/// Whether Phi's Mac omnibox and the NTP search box use the unified omnibox
/// session. Off when the selector is missing.
- (BOOL)isUnifiedOmniboxEnabled;

/// V2 native data bridge. These selectors are browser-process only; no renderer
/// identity, URL or entity identifier is accepted as selection authority.
- (NSString* _Nullable)beginNativeOmniboxSession:(NSString*)sessionID
    windowId:(int64_t)windowId profileId:(NSString*)profileID
    targetTabId:(NSNumber* _Nullable)targetTabID
    NS_SWIFT_NAME(beginNativeOmniboxSession(_:windowId:profileId:targetTabId:));
- (void)queryNativeOmniboxSession:(NSString*)sessionID
    bindingToken:(NSString*)bindingToken request:(uint64_t)request
    windowId:(int64_t)windowId
    completion:(void (^)(NSString* _Nullable json, NSString* status))completion
    NS_SWIFT_NAME(queryNativeOmniboxSession(_:bindingToken:request:windowId:completion:));
- (void)stopNativeOmniboxSession:(NSString*)sessionID request:(uint64_t)request
    windowId:(int64_t)windowId
    NS_SWIFT_NAME(stopNativeOmniboxSession(_:request:windowId:));
- (void)endNativeOmniboxSession:(NSString*)sessionID windowId:(int64_t)windowId
    NS_SWIFT_NAME(endNativeOmniboxSession(_:windowId:));
- (void)executeNativeOmniboxSession:(NSString*)sessionID
    bindingToken:(NSString*)bindingToken request:(uint64_t)request
    windowId:(int64_t)windowId frozenEntityJSON:(NSString*)frozenEntityJSON
    mutationEpoch:(NSString*)mutationEpoch pinScope:(NSString*)pinScope
    learningText:(NSString*)learningText
    duplicateSplit:(BOOL)duplicateSplit
    completion:(void (^)(NSString* status, NSString* _Nullable effect))completion
    NS_SWIFT_NAME(executeNativeOmniboxSession(_:bindingToken:request:windowId:frozenEntityJSON:mutationEpoch:pinScope:learningText:duplicateSplit:completion:));
/// Runs a Phi command chosen from the native omnibox. `status` is
/// "accepted" once Phi has taken the command, otherwise "rejected" or "stale".
/// `learningText` is the normalized input the command was chosen for.
- (void)executeNativeOmniboxCommand:(NSString*)sessionID
    bindingToken:(NSString*)bindingToken request:(uint64_t)request
    windowId:(int64_t)windowId commandId:(NSString*)commandID
    learningText:(NSString*)learningText
    completion:(void (^)(NSString* status))completion
    NS_SWIFT_NAME(executeNativeOmniboxCommand(_:bindingToken:request:windowId:commandId:learningText:completion:));
/// An ordinary row was chosen while native rows were shown for this
/// normalized input; the next matching input prefers no native default.
- (void)recordOrdinaryOmniboxChoice:(NSString*)sessionID
    bindingToken:(NSString*)bindingToken request:(uint64_t)request
    windowId:(int64_t)windowId learningText:(NSString*)learningText
    NS_SWIFT_NAME(recordOrdinaryOmniboxChoice(_:bindingToken:request:windowId:learningText:));
/// The user deleted history of `profileId` in [begin, end), seconds since
/// 1970; `end` is infinity for an open range. Omnibox choices recorded in
/// that range are forgotten.
- (void)omniboxHistoryDeletedForProfile:(NSString*)profileId
    begin:(double)begin end:(double)end
    NS_SWIFT_NAME(omniboxHistoryDeleted(profileId:begin:end:));
/// The visible history of `profileId` gained a visit or lost visits. Sent
/// once that Profile has served a native History request. No visit details.
- (void)historyChangedForProfile:(NSString *)profileId
                          change:(PhiHistoryChange)change
    NS_SWIFT_NAME(historyChanged(profileId:change:));

/// Hosted-window mode: Chromium asked to show or activate a hosted browser
/// window — a routed navigation landing in another Space's window, a page
/// calling window.focus(), chrome.windows.update({focused: true}), a tab
/// activated by an extension. The window itself never appears; the Mac client
/// presents that window's Space in its slot instead, which is the outcome the
/// ordered-in NSWindow used to produce through key-window adoption. Not sent
/// for inactive shows (restored siblings), so a restore burst never switches
/// Spaces.
- (void)windowRequestedPresentation:(int64_t)windowId;
/// Show the initial shell without taking focus when activate is NO.
- (void)windowRequestedPresentation:(int64_t)windowId activate:(BOOL)activate;

/// Hosted-window mode: Chromium changed the fullscreen state of a hosted
/// browser's (never shown) window — a page's fullscreen request or exit,
/// the fullscreen command, press-and-hold Esc leaving fullscreen — and
/// the shell presenting it should follow. `fullscreen` is the state
/// Chromium now holds; put the shell into it if it is not there or on its
/// way there already. The transitions the client started itself
/// (`setHostedFullscreen:forWindowId:`) come back through here too and are
/// no-ops by that rule.
- (void)windowRequestedFullscreen:(BOOL)fullscreen forWindowId:(int64_t)windowId;
/// targetDisplayId is the macOS display ID, or -1 for the current display.
- (void)windowRequestedFullscreen:(BOOL)fullscreen
                     forWindowId:(int64_t)windowId
                 targetDisplayId:(int64_t)targetDisplayId;

/// Queried synchronously on the browser UI thread before each highlight copy.
/// Read the current native preference without blocking. NO skips authentication
/// and the short-link request; the original highlight URL is copied instead.
/// Changes apply to the next copy. Clients omitting this selector default to YES.
- (BOOL)isShortHighlightLinkEnabled;

/// Whether picture-in-picture windows (manual and automatic, video and
/// document) can also appear on other apps' fullscreen desktops. The Mac
/// preference is the source of truth. Queried synchronously on the browser UI
/// thread each time a picture-in-picture window is about to show, so a change
/// applies to the next one shown. Must not block. Clients omitting this
/// selector get the behaviour from before the switch existed (NO).
- (BOOL)isPictureInPictureOnFullscreenDesktopsEnabled;

/// Browser-window fullscreen only. The localized message contains the plain
/// keycap text. Return YES when shown or opted out, NO for Chromium fallback.
/// The existing dismissToast:windowId: callback ends this hint on early exit.
- (BOOL)showBrowserFullscreenExitHint:(int64_t)windowId
                              toastId:(NSString *)toastId
                              message:(NSString *)message
                               keycap:(NSString *)keycap;

/// Page fullscreen only. Chromium owns the timeout and calls the returned
/// block on hide. Return nil for the Chromium bubble, a no-op for opt-out.
- (void (^ _Nullable)(void))showContentFullscreenExitHint:(int64_t)windowId
                                                  message:(NSString *)message
                                                   keycap:(NSString *)keycap;

/// Presents a native toast synchronously on the browser UI (main) thread.
/// `message` is already localized and formatted. `tabId` identifies the source
/// tab (0 for window-scoped notices); `shareURL` is empty unless sharing a link.
/// `toastId` is a UUID used for lifecycle updates. An empty id lets Phi own the
/// lifetime, including pausing while the Share menu is open. Duration is seconds.
/// Return NO if the target cannot present it, so Chromium can use its own UI.
- (BOOL)showToast:(int64_t)tabId
         windowId:(int64_t)windowId
          toastId:(NSString *)toastId
          message:(NSString *)message
         shareURL:(NSString *)shareURL
         duration:(NSTimeInterval)duration;
/// Dismiss only the matching toast, never a newer native confirmation.
- (void)dismissToast:(NSString *)toastId windowId:(int64_t)windowId;

/// Copy Link to Highlight completed, including the existing-highlight action.
/// Called on the browser UI thread after the clipboard write. `url` is the
/// nonempty URL actually copied: a short URL when `isShortLink` is YES, otherwise
/// Chromium's original text-fragment URL (timeout, signed out or API failure).
/// `tabId` is the Phi-stable tab id; `windowId` is its owning window's session id.
/// Phi should present its own copied-link UI here; do not write the clipboard
/// again. Chromium's native highlight toast is suppressed in Phi builds.
/// No event is sent if the source document is gone before copy, or if Data
/// Controls replaces the copied link. Older clients may omit this callback.
- (void)linkToHighlightCopied:(int64_t)tabId
                    windowId:(int64_t)windowId
                         url:(NSString *)url
                 isShortLink:(BOOL)isShortLink;

// Per-window extension action badge state (text/colors/visibility/enabled).
// Keys: windowId, extensionId, tabId, badgeText, backgroundColor, textColor,
// visible (false only for a page action hidden on this tab — remove from
// layout), enabled (false => a click falls back to the context menu),
// grayscale (true => render the icon grayed out, keep it laid out).
// Semantics mirror Chrome's ExtensionActionViewModel: grayscale only when the
// action is disabled AND the extension cannot interact with the page.
- (void)badgeInfoChanged:(NSDictionary *)info;
// Per-window dynamic extension action icon. Keys: windowId, extensionId, tabId,
// iconData (PNG NSData, empty => no dynamic icon), dipSize, scale.
- (void)actionIconChanged:(NSDictionary *)info;
// Renderer crash page (Chromium → Mac). tabId/windowId are pre-resolved (the
// WebContents may be mid-teardown). `data` keys: title, message, buttonLabel,
// helpLinkLabel, errorCodeText, tips (NSArray<NSString*>), helpLinkUrl,
// showFeedbackButton, errorCode, isRepeatedlyCrashing, kind, terminationStatus.
// The crash-page staleness token is owned by the Mac side (not sent here).
- (void)showCrashPage:(int64_t)tabId
             windowId:(int64_t)windowId
                 data:(NSDictionary *)data;
// Hide/dismiss the crash page (renderer recovered).
- (void)hideCrashPage:(int64_t)tabId windowId:(int64_t)windowId;
// Optional metadata-rich variants for richer native tab orchestration.
/// Two-phase removal: synchronous lifetime work, then one actual model delta.
- (void)tabWillDetach:(int64_t)tabId windowId:(int64_t)windowId;
/// Dictionary payload containing removals, indices and the optional final active tab.
- (void)tabsRemovedSnapshot:(NSDictionary *)snapshot windowId:(int64_t)windowId;
/// Native duplicates, split changes and final order/selection in one owned payload.
- (void)tabsInsertedSnapshot:(NSDictionary *)snapshot windowId:(int64_t)windowId;

- (void)tabWillBeRemove:(int64_t)tabId
               windowId:(int64_t)windowId
                 context:(NSDictionary<NSString *, id> *)context;
/// Restore-aware variant of `mainBrowserWindowCreated:type:profileId:windowId:`
/// — preferred by the bridge when implemented. `restoredFromWindowId` is
/// non-zero only when Chromium session restore re-created this window from
/// the previous session, and then carries the PREVIOUS session's windowId
/// for it (the id the Mac client saw — and may have persisted — last run).
/// `windowId` is always the fresh per-run id; the two never coincide by
/// contract, only by counter accident, so match restore snapshots against
/// `restoredFromWindowId` exclusively.
///
/// The reserved value `-1` means session restore created this window because
/// the profile's session held no restorable window at all. It re-creates no
/// saved window, so it is never a snapshot key — but it is still the restore's
/// stand-in for the window group being reopened, and the client places it by
/// profile instead.
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId
            restoredFromWindowId:(int64_t)restoredFromWindowId;
/// Space-aware variant of the above — preferred by the bridge when implemented.
/// `restoredSpaceId` is non-nil only when the tab-restore stack (Cmd+Shift+T,
/// "Reopen Closed Window") re-created this window, and then names the Space it
/// belonged to when it closed.
///
/// It is NOT interchangeable with `restoredFromWindowId`: that one is a window
/// id the client matches against its own snapshot, whereas tab restore keeps no
/// usable window id at all (a restored entry's tab `browser_id` is 0 and its
/// `original_id` is another entry's id), so the Space identity itself travels
/// inside the restore entry. The two are mutually exclusive — session restore
/// reports the window id, tab restore reports the Space.
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId
            restoredFromWindowId:(int64_t)restoredFromWindowId
                 restoredSpaceId:(NSString * _Nullable)restoredSpaceId;
/// Undo-stack variant of the above — preferred by the bridge when implemented.
/// `restoredClosedWindowId` is non-zero only when the tab-restore stack
/// re-created this window, and then carries the PREVIOUS session's windowId of
/// the window that entry describes (stamped into the entry when it closed). It
/// travels with `restoredSpaceId`: an entry carrying no Space reports neither.
///
/// It is NOT `restoredFromWindowId` and must not be matched against the restore
/// snapshot. That one names a window session restore replayed into its saved
/// slot; this one names a window the undo stack has just rebuilt as a brand-new
/// window group, which claims no saved slot and consumes no snapshot entry.
///
/// Its one use: the client retires its own parked-ghost bookkeeping for that
/// window. Chromium has already dropped the parked record for the same id
/// before this call, so a client that keeps its half would send the user's next
/// switch to that Space into a materialization that can only fail.
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId
            restoredFromWindowId:(int64_t)restoredFromWindowId
                 restoredSpaceId:(NSString * _Nullable)restoredSpaceId
          restoredClosedWindowId:(int64_t)restoredClosedWindowId;
/// Kiosk presentation context. The cursorZoom kind carries screen-coordinate
/// anchorX / anchorY. The webAuthenticationSession kind requests a read-only
/// location indicator for the lifetime of the window.
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId
            restoredFromWindowId:(int64_t)restoredFromWindowId
                 restoredSpaceId:(NSString * _Nullable)restoredSpaceId
          restoredClosedWindowId:(int64_t)restoredClosedWindowId
             presentationContext:(NSDictionary<NSString *, id> * _Nullable)presentationContext;
/// Window-close variant of the above — preferred by the bridge when
/// implemented. `windowCloseId` is non-nil only when Undo Close re-created this
/// window as a member of a Window that closed as a whole (mac ADR 0013): the id
/// the client sent with `setWindowCloseId:forWindowIds:frontWindowId:` when
/// that Window closed. Every member Undo Close brings back reports the same id,
/// the one the Window was presenting first and with `isWindowCloseFront` YES;
/// the client puts them all into one Window until `windowCloseSetDidSettle:`
/// reports that id. It travels with `restoredSpaceId`.
- (void)mainBrowserWindowCreated:(NSWindow *)window
                            type:(ChromiumBrowserType)browserType
                       profileId:(NSString *)profileId
                        windowId:(int64_t)windowId
            restoredFromWindowId:(int64_t)restoredFromWindowId
                 restoredSpaceId:(NSString * _Nullable)restoredSpaceId
          restoredClosedWindowId:(int64_t)restoredClosedWindowId
             presentationContext:(NSDictionary<NSString *, id> * _Nullable)presentationContext
                   windowCloseId:(NSString * _Nullable)windowCloseId
              isWindowCloseFront:(BOOL)isWindowCloseFront;
/// Undo Close has brought back every member of the window close
/// `windowCloseId` it could find; no further window will report that id.
- (void)windowCloseSetDidSettle:(NSString *)windowCloseId;
// Relationship snapshot version increases monotonically per window.
- (void)tabRelationshipSnapshotChanged:(NSDictionary *)snapshot
                             windowId:(int64_t)windowId
                               version:(int64_t)version;
/// One restored saved window delivered as a single batch (T3A snapshot seam).
/// Called SYNCHRONOUSLY inside Chromium's session-restore replay stack when
/// the window's replay finishes; per-tab newTabCreatedWithInfo /
/// activeTabChanged / tabIndicesUpdated / split / relationship events for
/// this window were withheld while it replayed. Ownership of the payload
/// transfers to the Mac client before this returns; the client may defer
/// application, but MUST NOT call back into Chromium synchronously here.
/// Snapshot keys:
///   tabs — NSArray<NSDictionary*> of newTabCreatedWithInfo-shaped payloads
///     in Chromium's final strip order; index/url/title/groupIdHex are
///     final values, and each creationContext's insertAfterTabId anchors the
///     PRECEDING entry (first entry has none).
///   splitEvents — NSArray<NSDictionary*> of this window's split events in
///     fire order ("type": created|visualsChanged|contentsChanged|removed,
///     plus splitId/tabIds/layout/fractions/title/icon as applicable);
///     apply after the tabs.
///   activeTabId — NSNumber (int64), the window's final active tab; absent
///     when the window has none. Apply last.
/// A trailing tabRelationshipSnapshotChanged for this window follows this
/// call when the replay produced one.
- (void)restoredWindowSnapshot:(NSDictionary<NSString *, id> *)snapshot
                      windowId:(int64_t)windowId;
// Returns keyEquivalent/modifierFlags to replace all bindings, or
// excludedKeyEquivalents to remove matching defaults only. Nil inherits defaults.
- (nullable NSDictionary<NSString*, id>*)keyEquivalentOverrideForCommand:
    (int)commandId;

/// Handle a message from an extension synchronously.
/// @param type Message type from the extension
/// @param payload Message payload (JSON string)
/// @param requestId The unique request ID for response correlation
/// @param senderId The Chromium-attributed extension ID that sent the message.
/// Security-sensitive handlers must authorize this value exactly; payload data
/// must never be used as sender identity.
/// @return Response string if handled synchronously, nil for async handling
- (NSString * _Nullable)handleExtensionMessage:(NSString *)type
                                      payload:(NSString *)payload
                                    requestId:(NSString *)requestId
                                      senderId:(NSString *)senderId;

// ==========================================================================
// Placeholder mode (Chromium → Mac notification)
// ==========================================================================

/// Window entered placeholder mode: the TabStripModel just became empty and
/// the Browser is showing an out-of-band `chrome://dino` WebContents.
/// Mac must:
///   1. Attach wrapper.nativeView to the content area.
///   2. Set BrowserState.isInPlaceholderMode = true (UI bindings respond).
///   3. Retain wrapper for the duration of placeholder mode.
/// @param windowId The window's session id.
/// @param wrapper The WebContentWrapper for the placeholder WebContents.
- (void)windowDidEnterPlaceholderMode:(int64_t)windowId
                      placeholderView:(id<WebContentWrapper>)wrapper;

/// Window exited placeholder mode: a real tab was inserted into TabStripModel.
/// Mac must SYNCHRONOUSLY before returning:
///   1. Detach the placeholder NSView from the view hierarchy.
///   2. Release the wrapper (lifetime owned by Chromium; nativeView dies on return).
///   3. Set BrowserState.isInPlaceholderMode = false.
/// A subsequent newTabCreatedWithInfo + activeTabChanged provides the new tab.
/// @param windowId The window's session id.
- (void)windowDidExitPlaceholderMode:(int64_t)windowId;

// ==========================================================================
// Extension side panel (Chromium → Mac notification)
// ==========================================================================

/// The extension side panel shown in `windowId` changed. Fires when a panel
/// opens, when the shown content is replaced (another extension's panel, or
/// the global/contextual entry recomputation after a tab switch), and when
/// the panel closes. One panel per window; it survives tab switches, so the
/// adopted NSView must NOT participate in per-tab view churn.
///
/// Non-nil `info` + `wrapper` = open / content change. Mac must adopt
/// wrapper.nativeView as the window's extension side panel view, replacing
/// any previously adopted panel view.
///
/// Nil `info` + nil `wrapper` = closed. Mac must SYNCHRONOUSLY detach the
/// previously adopted panel NSView before returning: Chromium destroys the
/// panel's view (and with it that NSView) right after this call returns.
///
/// `info` keys: extensionId (NSString), displayName (NSString), iconPNG
/// (NSData, PNG bytes; absent when no icon is available).
///
/// The panel WebContents stays owned by Chromium's extension view host —
/// never call `close` on `wrapper`. Request closure through
/// `closeExtensionSidePanel:` instead.
- (void)extensionSidePanelChanged:(int64_t)windowId
                             info:(NSDictionary<NSString *, id> * _Nullable)info
                        panelView:(id<WebContentWrapper> _Nullable)wrapper;

/// The current Phi account's display info, shown on the chrome://settings
/// account row. Same nickname/email source as the Mac client's account
/// settings page. Keys: nickname (NSString), email (NSString), avatarPNG
/// (NSData, PNG bytes). Return nil — or omit any key — when the value is
/// unavailable (signed out, not yet fetched); Chromium falls back per field
/// to the local Chromium profile display. Called synchronously on the UI
/// thread per settings page load — must not block (answer from cache).
- (NSDictionary<NSString *, id> * _Nullable)getPhiAccountInfo;

/// Stable native sync identity, independent of access-token renewal or reauth.
/// Return {subject: NSString, email: NSString (optional)} when signed in, an
/// empty dictionary for confirmed sign-out, and nil while restoring a session.
/// Optional for older clients. Called synchronously on the UI thread.
- (nullable NSDictionary<NSString *, id> *)getPhiSyncAccountInfo;

/// The user pressed "export account data" on the Phi account subpage in
/// chrome://settings. Mac owns the verification UI and all authenticated
/// network calls; Chromium only relays the action. Called on the UI thread —
/// return promptly and present asynchronously.
- (void)startPhiAccountDataExport;

/// The user pressed "delete account and data" on the Phi account subpage in
/// chrome://settings. Mac owns everything from here: the warning dialog that
/// names the account, the deletion request, clearing the local credentials
/// and data, and quitting. Chromium keeps no state of its own about the flow
/// and does not wait for a result. Called on the UI thread — return promptly
/// and present asynchronously, never from inside this call.
- (void)startPhiAccountDeletion;

/// The effective UMA metrics + crash reporting consent changed. Carries the
/// exact value isMetricsReportingEnabled returns at the same instant (the
/// guest-mode carve-out applied), delivered synchronously on the browser
/// main thread when the consent preference is written — from every source:
/// the chrome://settings toggle, setMetricsReportingEnabled:completion:, or
/// enterprise policy. Changes only: only real transitions of the effective
/// value arrive — no baseline push at startup (read the initial state via
/// isMetricsReportingEnabled) and no repeats of the last delivered value,
/// so each call is itself a meaningful signal. A change initiated through
/// the bridge setter echoes back here with the state actually in effect (a
/// policy-refused change corrects itself through this channel). Guest-mode
/// entry/exit alone does not fire this — no preference write happens, and
/// the Mac client owns those transitions.
- (void)metricsReportingEnabledChanged:(BOOL)enabled;

/// One product-analytics event captured by Chromium browser-process code
/// through the phi_analytics component — the single Chromium egress into the
/// client's PostHog pipeline (chromium ADR 0008). Delivered synchronously on
/// the browser main thread, once per event, in capture order, from the moment
/// the framework installs its dispatch at launch (events captured earlier
/// queue, bounded, and drain in order through this call). `eventName` is
/// snake_case with a feature-scope prefix and `module` names the originating
/// functional area — both registered in the README beside phi_analytics.h;
/// `properties` carries JSON-shaped values only (NSString / NSNumber /
/// NSNull / NSArray / NSDictionary), never site-level or user-content data.
/// The client owns everything past this call: it stamps the provenance
/// properties, enforces the PostHog reserved-name rule, applies its own
/// not-initialized no-op, and hands the event to the PostHog SDK under the
/// existing identity and consent stance. Delivery is best-effort — an event
/// racing process exit may be lost, and nothing is retried.
/// (`module:` sits mid-line deliberately: Clang's modules mode parses a
/// line-initial `module` token as a module directive.)
- (void)captureAnalyticsEvent:(NSString *)eventName module:(NSString *)module
                   properties:(NSDictionary<NSString *, id> *)properties;

/// The eager window id set for a COLD START replay, or nil to replay
/// everything the session file holds (today's behaviour).
///
/// A cold start's replay is started by Chromium, not by the client, so the
/// client has no call of its own to attach an eager set to the way a Dock
/// reopen does (`restorePreviousSessionWithPreferredProfile:eagerWindowIds:…`).
/// Chromium asks instead: once per profile it is about to replay,
/// SYNCHRONOUSLY, on the main thread, from inside the replay. Answer from
/// state already in memory — the restore snapshot — and do not block.
///
/// The contract of the returned set is the reopen one, unchanged: every saved
/// normal window whose id is absent from it is parked instead of rebuilt, and
/// the client hears what was actually parked through
/// `coldStartParkedGhostWindows:`. It is therefore a reverse whitelist, and an
/// EMPTY array is a valid answer meaning "park everything" — return nil, not
/// an empty array, when there is nothing to gate (no snapshot, feature off,
/// no account bound yet). Asked once per profile with the same snapshot in
/// hand, so the answer must be idempotent.
///
/// Never asked while the client's own reopen is in flight: that replay
/// already carries its eager set, or deliberately carries none.
- (nullable NSArray<NSNumber *> *)coldStartEagerWindowIds;

/// The plan-shaped cold-start answer, asked INSTEAD of
/// `coldStartEagerWindowIds` by a framework that understands it (the old
/// selector stays as the older-framework fallback and must keep answering
/// consistently). Same pull, same timing, same idempotency contract.
///
/// Keys: @"eager" carries exactly what `coldStartEagerWindowIds` would have
/// returned; @"closedGroup" names the saved windows that belong to window
/// groups the user closed by hand (the snapshot's parked-only entries).
/// Chromium retires a closed-group window at the replay seam — neither
/// rebuilt nor parked, and its "Reopen Closed Window" undo entry survives —
/// instead of parking it forever. A window in neither array parks exactly as
/// before. A missing @"closedGroup" key reads as empty. nil = unarmed, the
/// full replay, exactly like the old selector's nil.
- (nullable NSDictionary<NSString *, NSArray<NSNumber *> *> *)coldStartRestorePlan;

/// Which profiles own the eager windows of THIS cold start — profile
/// directory basenames, the landing group's owner first — or nil to keep the
/// replay order Chromium already has (today's behaviour).
///
/// Asked ONCE per cold start, before any profile replays, synchronously on the
/// main thread. Same gate, same classification and same tick as
/// `coldStartRestorePlan`, so a profile named here is one whose replay is
/// about to hand a window back; answer from memory and do not block.
///
/// Chromium replays its stored profile list in order and launches only the
/// head of it synchronously. When THAT replay hands nothing back — which is
/// what a profile whose every saved window is parked does — the upstream
/// startup fallback opens a plain new-tab-page window, and it used to stand
/// next to the window a later profile restored. Chromium moves the first name
/// in this list that it is actually replaying to the head; a name it is not
/// replaying is skipped, and an empty or unmatched list leaves the order
/// exactly as it was.
///
/// This is a reordering, never a suppression: the fallback window still opens
/// whenever a launch restores nothing at all, so answering here can only
/// change WHICH profile leads, never whether a window appears.
///
/// Read-only and idempotent, like the pulls above.
- (nullable NSArray<NSString *> *)coldStartPreferredProfiles;

/// What Chromium has parked after a cold-start replay: profile directory
/// basename → previous-session window ids, in adoption order — the whole
/// ghost registry, exactly as `parkedCompletion:` reports it for a reopen.
///
/// Delivered once per replayed profile rather than once for the whole cold
/// start, because a cold start has no single settlement: the primary
/// profile replays synchronously and secondary profiles asynchronously, with
/// no point at which all of them are known to be done. The registry only
/// grows across those calls, so a window missing from one of them may simply
/// belong to a profile that has not replayed yet — absence here is NOT
/// evidence that a window was not parked, which is the one way this differs
/// from the reopen receipt.
- (void)coldStartParkedGhostWindows:
    (NSDictionary<NSString *, NSArray<NSNumber *> *> *)parkedWindowIdsByProfileId;

/// The receipt with the replay half attached, delivered INSTEAD of
/// `coldStartParkedGhostWindows:` by a framework that knows this selector
/// (implement both; the plain one keeps serving an older framework). Same
/// parked registry, same per-profile timing and growth contract.
///
/// `profileBasename` names the profile whose replay this receipt settles;
/// `replayedWindowIds` are the previous-session window ids that replay
/// matched from the eager set — the windows being rebuilt right now. The
/// replay scanned that profile's WHOLE session file before reporting, so an
/// eager id whose window belongs to this profile and which is absent from
/// `replayedWindowIds` names a window the file no longer holds: no window
/// will ever arrive for it, this launch or any later one. That is the
/// settlement signal the client's cold-start repair hangs on — per profile,
/// with no timer and no all-profiles barrier.
- (void)coldStartParkedGhostWindows:
            (NSDictionary<NSString *, NSArray<NSNumber *> *> *)parkedWindowIdsByProfileId
        replayedForProfile:(NSString *)profileBasename
         replayedWindowIds:(NSArray<NSNumber *> *)replayedWindowIds;

/// phinomenonPrivate.openPhiChat has opened its Phi Chat window from the page
/// in the tab identified by `tabId` — Chromium asks Mac to collapse the AI
/// Chat panel that tab is, so the conversation is not left on screen twice.
/// The ids name the calling tab as of the request, not whichever tab or
/// window has focus by now (the new window takes it), and only that panel:
/// panels in other tabs and windows stay as they are. Nothing to do when the
/// tab is no AI Chat panel (the new tab page, a Phi Chat window) or has
/// closed since. Sent before the request resolves; never on failure. Callers
/// must guard with respondsToSelector: (skew).
- (void)collapseAIChatForTabId:(int64_t)tabId windowId:(int64_t)windowId;

// Sync key layer (M2-4). Returns nil while the key layer is locked or this
// profile has no resolved sync key. Keys: @"uuid" (NSString, account-global
// profile UUID), @"passphrase" (NSString, 64-char lowercase hex).
- (nullable NSDictionary<NSString *, id> *)getPhiProfileSyncInfo:(NSString *)profileId;

/// Content blocking of `profileId` published a new rule generation or changed
/// status (active / building / degraded / disabled). Re-read the settings
/// with -getContentBlockingSettings:completion:. UI thread.
- (void)contentBlockingStatusChanged:(NSString *)profileId;

/// The content surface of browser window `windowId` (chromium ADR 0014): a
/// window whose page area the client hosts, a Space instance or a standalone
/// Incognito window (chromium ADR 0016). `hostingView` shows the pixels of
/// every web view mounted below the view it is added to, which becomes the
/// hosting container; web views already mounted there switch over as it is
/// added. Sent once, right after mainBrowserWindowCreated for the same
/// `windowId`, and only while the PhiContentSurface feature is on: without it
/// every web view draws itself as before. Add the view to the window's page
/// area, above the backdrop and below every tab's view, and leave it there,
/// except that a page lifted into content fullscreen takes it along into the
/// fullscreen overlay and gives it back on exit (mac ADR 0010); moving it out
/// of its container does not take the web views still in that container off
/// the surface. It draws only while shown in a window, so hiding it, or an
/// ancestor, stops a background window drawing. Chromium
/// owns the surface and tears it down with the window's browser; the view
/// then draws nothing until the client drops it.
- (void)contentSurfaceCreated:(int64_t)windowId
                  hostingView:(NSView *)hostingView;

/// The Phi Chat app opened `urlStrings`: a link in a chat answer
/// (phinomenonPrivate.openExternalUrl), a new-tab link, a navigation leaving
/// the chat page, or a context-menu search / "Go to". They are external links
/// (chromium ADR 0019): open them the way links from other applications are
/// opened, behind browser access, after the session restore when every window
/// is closed, under the Kiosk setting and the Space URL rules, and give them
/// back through application:openURLs:. They come from no other application,
/// and page content chooses them, so they are never a deeplink or a sign-in
/// callback. Return YES once the client has taken them: Chromium then drops
/// them. NO, or a client without this method, has Chromium open them itself as
/// before. Main thread only. Callers must guard with respondsToSelector:
/// (skew).
- (BOOL)openPhiChatLinks:(NSArray<NSString *> *)urlStrings;

/// The tab sharing state visible from `windowId` changed. `snapshot` uses the
/// keys documented at -getTabSharingSnapshotWithWindowId:. Sent only when the
/// window's view of the selected session changes. Main thread. Callers must
/// guard with respondsToSelector: (skew).
- (void)tabSharingSnapshotDidChange:(NSDictionary<NSString *, id> *)snapshot
                           windowId:(int64_t)windowId;

@end

@protocol PhiChromiumBridgeProtocol <NSObject>
@property (nonatomic, weak) id<PhiChromiumBridgeDelegate> delegate;

/// Creates a detached WebContents loading `urlString` on the profile of the
/// Browser identified by `windowId`, and returns a wrapper around it. Used by
/// the native-NTP omnibox path, whose tab has no live WebContents for the
/// navigation to reuse. The bridge owns the contents; it is never inserted
/// into a TabStripModel. Call `close` on the wrapper when its tab goes away —
/// that releases the owned contents (window close releases any leftovers).
/// Returns nil when no Browser matches `windowId` (the window closed in
/// flight) or the URL is invalid; the caller falls back to a regular tab.
- (id<WebContentWrapper> _Nullable)newWebContentsForUrl:(NSString *)urlString
                                                windowId:(int64_t)windowId;

/// When enabled, mouse-downs whose hit view is WebContents remain page-owned
/// instead of moving the native window.
- (void)setWebContentsOwnsMouseDown:(BOOL)ownsMouseDown
                           windowId:(int64_t)windowId;

// Resolves `urlString` against the Space URL routing table for `windowId` and,
// if a rule matches, hands the URL off through the same routing path the
// navigation throttle uses (prompt for a Space, spawn a Space's window, or open
// in an already-open Space window) and returns YES. Returns NO when no rule
// matches (or the URL already belongs in this window's Space), so the caller
// should open it locally as usual.
//
// The omnibox calls this for the empty-Space paths (native NTP / no tab), whose
// navigation runs on a detached WebContents the throttle can't attribute to a
// Browser — so routing must be decided here, before the local open.
- (BOOL)routeURLIfSpaceRuleMatches:(NSString *)urlString windowId:(int64_t)windowId;

// Returns YES when `urlA` and `urlB` share a registrable domain (eTLD+1) or
// host -- the same predicate CrossDomainNewTabNavigationThrottle uses
// (net SameDomainOrHost with INCLUDE_PRIVATE_REGISTRIES). Returns NO when
// either URL fails to parse. The Mac side uses this to judge whether a
// bound tab's child navigation leaves the bound site (Peek). Callers must
// guard with respondsToSelector: (framework/client version skew).
- (BOOL)isSameSiteForURL:(NSString *)urlA url:(NSString *)urlB;

/// When `windowId` no longer resolves to a browser, a tab with a non-empty
/// `customGuid` is dropped: the GUID binds it to that window, and opening it
/// elsewhere would lose the binding. Without a GUID the URL opens in a new
/// window.
- (void)createNewTabWithUrl:(NSString*)urlString
                   windowId:(int64_t)windowId
                 customGuid:(NSString* _Nullable)customGuid
           focusAfterCreate:(BOOL)focus;
/// Like the call above, for a tab the user opens from a pin or bookmark: its
/// load counts as a visit to a known destination (most visited sites), as
/// opening a bookmark does in Chrome.
- (void)createNewTabWithUrl:(NSString*)urlString
                   windowId:(int64_t)windowId
                 customGuid:(NSString* _Nullable)customGuid
           focusAfterCreate:(BOOL)focus
          fromPinOrBookmark:(BOOL)fromPinOrBookmark;
/// Creates a tab only when `windowId` resolves to a live browser. Unlike the
/// legacy tab-creation calls, this never falls back to opening another window.
/// Returns NO without side effects when the target cannot be resolved.
- (BOOL)createNewTabStrictlyWithUrl:(NSString *)urlString
                           windowId:(int64_t)windowId
                   focusAfterCreate:(BOOL)focus;
- (void)placeNewTabWithWindowId:(int64_t)windowId
                         tabId:(int64_t)tabId
                   beforeTabId:(int64_t)anchorTabId;

- (BOOL)createOrdinaryTabWithUrl:(NSString *)url
                         windowId:(int64_t)windowId
                   activateWindow:(BOOL)activateWindow
               bypassSpaceRouting:(BOOL)bypassSpaceRouting;

- (BOOL)routeURLIfSpaceRuleMatches:(NSString *)url
                          windowId:(int64_t)windowId
                    ordinaryNewTab:(BOOL)ordinaryNewTab;

/// PHI-1817: synchronous submission receipts for validated native entities.
/// Exact window only; no dormant queue, URL fallback, or cross-window lookup.
/// Callers must negotiate both selectors before enabling native execution.
/// Native presentation transport; v1 remains separate. JSON replies use the
/// same bounded v2 envelopes as the document API. Native callers never supply
/// a Profile, Space, entity payload or URL to select.
- (void)performOmniboxV2Operation:(NSString *)operation
                    requestJSON:(NSString *)requestJSON
                       windowId:(int64_t)windowId
                     completion:(void (^)(NSString *responseJSON))completion
    NS_SWIFT_NAME(performOmniboxV2Operation(_:requestJSON:windowId:completion:));

- (BOOL)revokeOmniboxSearchContextForWindow:(int64_t)windowId
                      expectedBindingToken:(NSString *)token
                                    reason:(NSString *)reason
    NS_SWIFT_NAME(revokeOmniboxSearchContext(windowId:expectedBindingToken:reason:));

// Pins or bookmarks in the bound scope changed. Live sessions with this
// binding re-read their native snapshot; nothing else is revoked.
- (BOOL)refreshOmniboxNativeDataForWindow:(int64_t)windowId
                     expectedBindingToken:(NSString *)token
    NS_SWIFT_NAME(refreshOmniboxNativeData(windowId:expectedBindingToken:));

- (BOOL)createOmniboxEntityTabWithUrl:(NSString *)urlString
                           windowId:(int64_t)windowId
                         customGuid:(NSString * _Nullable)customGuid
    NS_SWIFT_NAME(createOmniboxEntityTab(url:windowId:customGuid:));
- (BOOL)activateOmniboxEntityTabWithId:(int64_t)tabId
                            windowId:(int64_t)windowId
                  expectedCustomGuid:(NSString *)customGuid
    NS_SWIFT_NAME(activateOmniboxEntityTab(tabId:windowId:expectedCustomGuid:));

- (void)createQuickLookupTabWithWindowId:(int64_t)windowId
                               customGuid:(NSString* _Nullable)customGuid;
/// Same missing-window rule as the `focusAfterCreate:` variant above: a tab
/// with a non-empty `customGuid` is dropped, one without opens a new window.
- (void)createNewTabWithUrl:(NSString*)urlString
                    atIndex:(NSInteger)index
                   windowId:(NSInteger)windowId
                 customGuid:(NSString* _Nullable)customGuid;

// Unlike createNewTabWithUrl, this reuses an existing tab for the same URL when possible.
- (void)openTabWithUrl:(NSString *)urlString windowId:(int64_t)windowId;

- (NSDictionary<NSString *, id> *)getSearchTabsDataWithWindowId:(int64_t)windowId;

- (BOOL)activateSearchTabWithTabId:(int64_t)tabId
                          windowId:(int64_t)windowId;

- (BOOL)openRecentlyClosedSearchEntryWithSessionId:(int64_t)sessionId
                                          windowId:(int64_t)windowId;

- (void)moveTabWithWindowId:(int64_t)windowId
                      tabId:(int64_t)tabId
                beforeTabId:(int64_t)anchorTabId;
- (void)moveTabWithWindowId:(int64_t)windowId
                      tabId:(int64_t)tabId
                 afterTabId:(int64_t)anchorTabId;
- (void)moveTabToFirstWithWindowId:(int64_t)windowId
                             tabId:(int64_t)tabId;
- (void)moveTabToLastWithWindowId:(int64_t)windowId
                            tabId:(int64_t)tabId;
- (void)moveTabsToNewWindowWithWindowId:(int64_t)windowId
                                 tabIds:(NSArray<NSNumber *> *)tabIds;

/// Native multi-tab commands. Unknown IDs are ignored; split partners are included.
- (void)closeTabsWithWindowId:(int64_t)windowId
                       tabIds:(NSArray<NSNumber *> *)tabIds;
- (void)duplicateTabsWithWindowId:(int64_t)windowId
                           tabIds:(NSArray<NSNumber *> *)tabIds;

/// Restores pages as unloaded background tabs in one batch, delivered as a
/// single tabsInsertedSnapshot. `order` is the desired order: each entry is
/// either @{@"tabId"} for a live anchor tab or @{@"key", @"url", @"title"}
/// for a page to restore, plus an optional @"customTitle" and @"customIcon"
/// (see updateTabCustomTitle: and updateTabCustomIcon:). `groups` entries hold @"keys" plus @"tokenHex" to
/// rejoin a live group, or @"title", @"color" and @"collapsed" to create one.
/// `splits` entries hold @"keys" (two to four, in pane order), @"layout",
/// @"fractions" and an optional @"title" and @"icon". Returns the new tab id for each
/// restored key.
- (NSDictionary<NSString *, NSNumber *> *)
    restoreTabsWithWindowId:(int64_t)windowId
                      order:(NSArray<NSDictionary *> *)order
                     groups:(NSArray<NSDictionary *> *)groups
                     splits:(NSArray<NSDictionary *> *)splits;
/// Same as above. With |loadInBackground|, the restored tabs then load in
/// `order` after the snapshot, a few at a time (a split's panes together);
/// loading stops when free memory runs low, and tabs left unloaded load when
/// activated. Restored tabs are never selected either way.
- (NSDictionary<NSString *, NSNumber *> *)
    restoreTabsWithWindowId:(int64_t)windowId
                      order:(NSArray<NSDictionary *> *)order
                     groups:(NSArray<NSDictionary *> *)groups
                     splits:(NSArray<NSDictionary *> *)splits
           loadInBackground:(BOOL)loadInBackground;

/// Which of the closed `tabIds` were reopened outside restoreTabs, by Reopen
/// Closed Tab or History, and are open in any window of `windowId`'s Profile:
/// the closed id to the id of the tab open now. An id that is itself open maps
/// to itself; an id with no open tab has no key. Reads only. Callers must guard
/// with respondsToSelector: (framework/client version skew).
- (NSDictionary<NSNumber*, NSNumber*>*)
    reopenedTabsWithWindowId:(int64_t)windowId
                closedTabIds:(NSArray<NSNumber*>*)tabIds;

/// Keeps the AI Chat panel record of the page tab `tabId` for undo close
/// (chromium ADR 0017). Chromium never reads it: it writes it into the tab's
/// recently-closed entry and hands it back as `aiChatPanelRecord` in the
/// newTabCreatedWithInfo payload of the tab undo close restores. nil or empty
/// clears it. Unknown tabs are ignored. Callers must guard with
/// respondsToSelector: (framework/client version skew).
- (void)setAIChatPanelRecord:(nullable NSString *)record
                    forTabId:(int64_t)tabId;

// ==========================================================================
// Space URL routing (Mac → Chromium)
// ==========================================================================

/// Push the current Space URL routing table down to Chromium. Replaces the
/// entire table atomically; send on every change. Chromium does not diff.
///
/// `rules` is an array of dictionaries; required keys per entry:
///   @"targetSpaceId" (NSString *)               — the destination Space.
///   @"host"          (NSString *)               — "github.com" (exact),
///                                                 "*.foo.com" (suffix) or
///                                                 "*needle*" (host contains).
///   @"pathPrefix"    (NSString * _Nullable)     — optional path prefix match.
///   @"ask"           (NSNumber * _Nullable)     — bool; when YES a match is
///                                                 not routed silently — the
///                                                 navigation is cancelled and
///                                                 `askSpaceForURL:...` fires.
///   @"sortOrder"     (NSNumber *)               — stable tie-break, asc wins.
///
/// `spaceWindowMap` maps NSString spaceId -> NSNumber windowId (int64).
/// Spaces whose window is not currently open should be omitted; rules whose
/// targetSpaceId is not in the map are treated as no-match.
- (void)setSpaceRoutingTable:(NSArray<NSDictionary<NSString *, id> *> *)rules
              spaceWindowMap:(NSDictionary<NSString *, NSNumber *> *)spaceWindowMap;

/// Tell Chromium which Space a window is presented as.
///
/// Chromium needs its own copy because the tab-restore stack ("recently closed")
/// is recorded inside Chromium's close handshake, synchronously in
/// `Browser::OnWindowClosing()` — before AppKit delivers `windowWillClose`. It
/// must therefore already hold the Space to stamp into the restore entry; the
/// Mac client cannot supply it after the fact. The `spaceWindowMap` above cannot
/// serve: it carries one entry per slot's VISIBLE window, so a Space whose
/// window is hidden behind a sibling is absent from it.
///
/// Call once per window as it registers with its slot — a window's Space never
/// changes. Pass an empty `spaceId` to forget a window early; Chromium
/// otherwise drops the entry when the window's Browser is destroyed.
- (void)setWindowSpace:(NSString *)spaceId forWindowId:(int64_t)windowId;

/// Push the Space list shown in the web-content right-click "Open Link In
/// Space" submenu. Replaces the whole list atomically; send on every change to
/// the Space set, a Space's name or Profile, or which window a Space is open in.
///
/// `spaces` is an array of dictionaries; keys per entry:
///   @"spaceId"  (NSString *)               — the Space's wire identity.
///   @"name"     (NSString *)               — user-facing Space name.
///   @"windowId" (NSNumber *)               — int64 of the Space's currently
///                                            open window, or 0 if none. Used to
///                                            exclude the current Space from the
///                                            submenu in the right-clicked window.
///   @"profileId" (NSString *)              — the Profile the Space is bound to.
///                                            Read when a closed tab goes back
///                                            to a Space with no open window:
///                                            unless this is the tab's Profile,
///                                            or without the key, it goes to the
///                                            current window instead.
- (void)setOpenLinkSpaceMenu:(NSArray<NSDictionary<NSString *, id> *> *)spaces;

/// Push the companion apps' page actions shown in the web-content right-click
/// menu (`menu` `context` or `both`). Replaces the whole list atomically; send
/// on every registration change. A click comes back as
/// `pageActionInvoked:channelId:info:`.
///
/// `actions` is an array of dictionaries; keys per entry:
///   @"channelId"     (NSString *)              — the registering channel.
///   @"actionId"      (NSString *)              — the action's id.
///   @"title"         (NSString *)              — the row's title.
///   @"contexts"      (NSArray<NSString *> *)   — any of @"page", @"selection",
///                                                @"link".
///   @"documentUrlPatterns" (NSArray<NSString *> *) — `chrome.contextMenus`
///                                                match patterns; empty or
///                                                absent means every page.
///   @"incognito"     (NSNumber *, BOOL)        — shown off the record too.
- (void)setPageActionContextMenu:(NSArray<NSDictionary<NSString *, id> *> *)actions;

/// Open `url` as a new foreground tab in `windowId`, bypassing Space URL
/// routing for that one navigation. Used by the "ask every time" flow after
/// the user has chosen a Space: re-opening the URL there must not be caught
/// by the same rule and prompted again (which would loop). The bypass is a
/// one-shot exemption matched on (url, windowId).
///
/// `activateWindow` controls whether the open also makes the target window
/// key and front. Pass NO when the Mac side's Space-switch animation owns
/// window fronting — the routed switch keeps the LEAVING window front until
/// the animation settles, and activating the target here would surface it
/// mid-animation (the switch would land with no visible animation). The tab
/// is still appended as the window's foreground tab either way.
- (void)openTabBypassingSpaceRoutingWithUrl:(NSString *)url
                                    windowId:(int64_t)windowId
                              activateWindow:(BOOL)activateWindow;

/// Navigate `windowId`'s ACTIVE tab to `url` IN PLACE, bypassing Space URL
/// routing for that one navigation. Used by the "ask every time" flow when the
/// user keeps the URL in the current Space and the active tab is a new tab /
/// NTP: the URL replaces that NTP directly instead of spawning a separate tab.
/// Like `openTabBypassingSpaceRoutingWithUrl:`, the bypass is a one-shot
/// exemption matched on (url, windowId) so the same rule doesn't re-prompt in a
/// loop. Falls back to opening a new tab if the window has no active tab.
- (void)navigateActiveTabBypassingSpaceRoutingWithUrl:(NSString*)url
                                             windowId:(int64_t)windowId;

/// Opens `url` in a new Kiosk inheriting the exact profile of
/// `sourceWindowId`, including off-the-record profiles. Returns NO when the
/// source Browser is gone, the URL is invalid, or Kiosk creation fails; the
/// ask-rule caller then re-opens the cancelled navigation in the source.
- (BOOL)openURLInKiosk:(NSString *)url
        sourceWindowId:(int64_t)sourceWindowId;

/// Create a new tab group containing the given Phi-stable tab ids in
/// `windowId`. Returns the new group's 32-char uppercase hex token, or an
/// empty string on failure. `title` and `color` are optional (pass nil to
/// keep Chromium default); `color` is the lowercase wire string
/// ("blue"/"red"/...).
- (NSString *)createGroupFromTabsWithWindowId:(int64_t)windowId
                                       tabIds:(NSArray<NSNumber *> *)tabIds
                                        title:(NSString * _Nullable)title
                                        color:(NSString * _Nullable)color;

/// Add the given Phi-stable tab ids to an existing group identified by
/// `tokenHex` in `windowId`.
- (void)addTabsToGroupWithWindowId:(int64_t)windowId
                            tabIds:(NSArray<NSNumber *> *)tabIds
                          tokenHex:(NSString *)tokenHex;

/// Remove the given Phi-stable tab ids from whichever group they belong
/// to (the group is preserved unless the last tab leaves).
- (void)removeTabsFromGroupWithWindowId:(int64_t)windowId
                                 tabIds:(NSArray<NSNumber *> *)tabIds;

/// Atomically create a new tab inside the group identified by `tokenHex`,
/// inserted at the end of the group's range in the strip. The new tab
/// loads the New Tab URL and is foregrounded.
- (void)createTabInGroupWithWindowId:(int64_t)windowId
                            tokenHex:(NSString *)tokenHex;

- (void)createTabInGroupWithWindowId:(int64_t)windowId
                            tokenHex:(NSString *)tokenHex
                                  url:(NSString *)url
                           groupIndex:(NSInteger)groupIndex
                     focusAfterCreate:(BOOL)focusAfterCreate;

/// Close the group identified by `tokenHex` (closes all of its tabs).
- (void)closeGroupWithWindowId:(int64_t)windowId
                      tokenHex:(NSString *)tokenHex;

/// Reposition the group identified by `tokenHex` so that it starts at
/// `toIndex` in the strip.
- (void)moveGroupWithWindowId:(int64_t)windowId
                     tokenHex:(NSString *)tokenHex
                      toIndex:(NSInteger)toIndex;

/// Reposition the group identified by `tokenHex` so that its **last**
/// member lands immediately before `anchorTabId` in the strip.
/// `anchorTabId` MUST NOT be a member of the group; if it is, the call
/// logs WARNING and is a no-op. Anchor-based analog of
/// moveTabWithWindowId:tabId:beforeTabId: for whole groups; lets Mac
/// avoid computing absolute TabStripModel indices.
- (void)moveGroupWithWindowId:(int64_t)windowId
                     tokenHex:(NSString *)tokenHex
                  beforeTabId:(int64_t)anchorTabId;

/// Reposition the group identified by `tokenHex` so that its **first**
/// member lands immediately after `anchorTabId` in the strip. Same
/// constraints as the beforeTabId variant.
- (void)moveGroupWithWindowId:(int64_t)windowId
                     tokenHex:(NSString *)tokenHex
                   afterTabId:(int64_t)anchorTabId;

/// Cross-window: move the group identified by `tokenHex` from
/// `sourceWindowId` to `targetWindowId`, landing **before** the tab
/// identified by `anchorTabId` in the target strip. Group identity
/// (TabGroupId/token), active member, and member order are preserved —
/// Chromium runs an atomic detach + insert via
/// `TabStripModel::DetachTabGroupForInsertion` +
/// `InsertDetachedTabGroupAt`. If the target index would fall inside
/// another group on the target strip, it is clamped to the nearest
/// boundary. Failure paths (window/group/anchor lookup miss, same
/// source/target window) log WARNING and no-op.
- (void)moveGroupWithWindowId:(int64_t)sourceWindowId
                     tokenHex:(NSString *)tokenHex
                   toWindowId:(int64_t)targetWindowId
                  beforeTabId:(int64_t)anchorTabId;

/// Cross-window: same constraints as the beforeTabId variant; lands
/// **after** the anchor in the target strip.
- (void)moveGroupWithWindowId:(int64_t)sourceWindowId
                     tokenHex:(NSString *)tokenHex
                   toWindowId:(int64_t)targetWindowId
                   afterTabId:(int64_t)anchorTabId;

/// Cross-window: same as the beforeTabId variant, but lands at strip index
/// `toIndex` in the target. Works on a target window with no tabs.
- (void)moveGroupWithWindowId:(int64_t)sourceWindowId
                     tokenHex:(NSString *)tokenHex
                   toWindowId:(int64_t)targetWindowId
                      toIndex:(NSInteger)toIndex;

/// Tear-off: move the group identified by `tokenHex` into a new
/// Browser window. Group identity, active member, and member order
/// are preserved. Mirrors upstream `MoveGroupToNewWindow` helper in
/// chrome/browser/ui/browser_commands.cc. New window inherits the
/// source profile; placement is left to the caller (Mac side uses
/// `TabDraggingSession.recordPendingTearOffWindowPlacement` +
/// `.mainBrowserWindowCreated` notification, identical to single-tab
/// tear-off).
- (void)moveGroupToNewWindowWithWindowId:(int64_t)sourceWindowId
                                tokenHex:(NSString *)tokenHex;

/// Update the group's display title (empty string clears to Chromium auto).
- (void)updateTabGroupTitleWithWindowId:(int64_t)windowId
                                tokenHex:(NSString *)tokenHex
                                   title:(NSString *)title;

/// Update the group's color via lowercase wire string ("blue"/"red"/...).
- (void)updateTabGroupColorWithWindowId:(int64_t)windowId
                                tokenHex:(NSString *)tokenHex
                                   color:(NSString *)color;

/// Update the group's collapsed state (YES collapses, NO expands).
- (void)updateTabGroupCollapsedWithWindowId:(int64_t)windowId
                                    tokenHex:(NSString *)tokenHex
                                 isCollapsed:(BOOL)isCollapsed;
// Wrapped by base::apple::CallWithEHFrame for Chromium-side exception handling.
- (void)callWithEHFrame:(void (^)(void))block;
/// Opens |url| in a new browser window.
/// |profileId| is the on-disk profile basename (same wire format as
/// `mainBrowserWindowCreated:profileId:`). Pass nil to use the last-used
/// profile (preserves single-profile behavior for menu ⌘N / dock reopen).
/// Caller is responsible for `ensureProfileLoaded:` for unloaded profiles
/// — passing an unknown/unloaded `profileId` falls back to the last-used
/// profile with a logged warning.
- (void)openURLInNewWindow:(NSString *)url
                 profileId:(NSString * _Nullable)profileId;
/// Opens |urls| in one new browser window: the first valid URL becomes the
/// active tab, the rest follow in order as background tabs. Invalid URLs are
/// skipped; nothing opens when none is valid. |profileId| follows
/// `openURLInNewWindow:profileId:`, including the last-used fallback.
- (void)openURLsInNewWindow:(NSArray<NSString *> *)urls
                  profileId:(NSString * _Nullable)profileId;
/// Creates a new Browser window of |browserType| bound to |profileId|
/// (same wire format as above; nil = last-used profile). Unlike
/// `openURLInNewWindow:profileId:` there is NO fallback for an
/// unknown/unloaded |profileId|: the Mac side pairs the returned window
/// with the Space that requested the profile, and a substituted profile
/// would surface another profile's pinned tabs inside that Space — the
/// call returns nil instead. Callers `ensureProfileLoaded:` first.
/// Returns a dictionary with keys: @"window" (NSWindow*), @"windowId"
/// (NSNumber*), @"windowType" (NSNumber* of ChromiumBrowserType),
/// @"profileId" (NSString*, the basename actually used). Returns nil when
/// the window could not be created; callers must handle the nil result.
/// Pass |hidden| = YES to skip Chromium's post-create Show(): the caller
/// owns the reveal and surfaces the NSWindow itself once the window is
/// ready (frame applied, seed tab created) — the Space spawn path uses
/// this so an empty, unpainted window never flashes on screen.
- (nullable NSDictionary<NSString *, id> *)createBrowserWithWindowType:(ChromiumBrowserType)browserType
                                                            profileId:(NSString * _Nullable)profileId
                                                                hidden:(BOOL)hidden;

/// Hosted-window mode: mints a window id from the Browser session-id
/// generator without creating a Browser. The Mac client keys the Space's
/// session on it up front — sidebar, pinned tabs and bookmarks are built
/// before the Space is first visited — and hands it back through
/// `createBrowserWithWindowType:profileId:hidden:reservedWindowId:` on the
/// first switch, so the Browser that arrives carries the id the session
/// already has. Ids are as unique as minted ones; an unused reservation is
/// simply never seen again.
- (int64_t)reserveWindowId;

/// `createBrowserWithWindowType:profileId:hidden:` for a window id obtained
/// from `reserveWindowId`. Pass 0 to mint one as usual.
- (nullable NSDictionary<NSString *, id> *)createBrowserWithWindowType:(ChromiumBrowserType)browserType
                                                            profileId:(NSString * _Nullable)profileId
                                                               hidden:(BOOL)hidden
                                                     reservedWindowId:(int64_t)reservedWindowId;

/// Creates a hidden agent-Space browser window: TYPE_NORMAL, never Show()n by
/// Chromium, omitted from session restore, and starting in agent mode (window
/// activation, content fullscreen, and omnibox focus are suppressed; tab
/// contents are kept force-visible so the renderer stays paintable while the
/// window is ordered out). The Mac client surfaces the window when the user
/// switches to its Space. Same return shape and strict no-fallback profile
/// resolution as `createBrowserWithWindowType:profileId:`; nil on failure.
- (nullable NSDictionary<NSString *, id> *)createAgentBrowserWithProfileId:
    (NSString * _Nullable)profileId;

/// Flips the per-window agent-mode bit of an agent-Space browser. Pass NO when
/// the user takes control (restores normal activation/visibility semantics)
/// and YES when control is handed back to the agent (re-asserts forced tab
/// visibility). No-op when `windowId` doesn't resolve to a live agent browser.
- (void)setAgentMode:(BOOL)enabled windowId:(int64_t)windowId;
- (void)tryToTerminateApplication:(NSApplication*)app;
- (void)stopTryingToTerminateApplication:(NSApplication*)app;
- (void)applicationWillFinishLaunching:(NSNotification*)notification;
- (void)applicationDidFinishLaunching:(NSNotification*)notification;
- (void)applicationWillTerminate:(NSNotification*)aNotification;
- (void)application:(NSApplication*)sender openURLs:(NSArray<NSURL*>*)urls;
- (BOOL)applicationShouldHandleReopen:(NSApplication*)theApplication
                    hasVisibleWindows:(BOOL)hasVisibleWindows;
// Phi: Route a main-menu command (and its validation) to PhiAppController for
// the no-key-window case, so File-menu items like New Tab/New Window work when
// no browser window is open. Mirrors upstream AppController acting as NSApp's
// delegate; here NSApp's delegate is the Swift AppController, which forwards.
- (void)commandDispatchFromMenu:(id)sender;
- (BOOL)validateUserInterfaceItemFromMenu:(id<NSValidatedUserInterfaceItem>)item;

/// Call whenever NSApp's accessibilityRole is read. Turns on basic web page
/// accessibility until quit, which Hover Text, Hover Typing and other
/// non-VoiceOver assistive technology need. Does nothing before Chromium has
/// created the main menu or while VoiceOver is on. Main thread only.
- (void)applicationAccessibilityRoleRequested;
- (NSMenu*)applicationDockMenu:(NSApplication*)sender;
- (BOOL)application:(NSApplication*)application
    willContinueUserActivityWithType:(NSString*)userActivityType;
- (BOOL)application:(NSApplication*)application
    continueUserActivity:(NSUserActivity*)userActivity
      restorationHandler:(void (^)(NSArray<id<NSUserActivityRestoring>>*))restorationHandler;

/// Each dictionary includes id, name, icon, version, isPinned, pinnedIndex,
/// and isForcePinned. Chromium's complete snapshot is authoritative.
- (void)getAllExtensionsWithCompletion:(void (^)(NSArray<NSDictionary *> *))completion windowId:(int64_t)windowId;
- (void)triggerExtensionWithId:(NSString *)extensionId pointInScreen:(NSPoint)pointInScreen windowId:(int64_t)windowId;
/// Preferred trigger: anchors the popup to the clicked icon's screen rect
/// (Chromium screen coords, top-left origin). The popup's top edge aligns
/// below the rect, right edge to the rect's right edge, mirroring when space
/// runs out. The point-based selector above is a legacy thin wrapper that
/// passes a zero-size rect.
- (void)triggerExtensionWithId:(NSString *)extensionId rectInScreen:(NSRect)rectInScreen windowId:(int64_t)windowId;
- (void)triggerExtensionContextMenuWithId:(NSString *)extensionId pointInScreen:(NSPoint)pointInScreen windowId:(int64_t)windowId;
- (void)pinExtensionWithId:(NSString *)extensionId windowId:(int64_t)windowId;
- (void)unpinExtensionWithId:(NSString *)extensionId windowId:(int64_t)windowId;
- (void)movePinnedExtensionWithId:(NSString *)extensionId toIndex:(int)newIndex windowId:(int64_t)windowId;

/// Close the extension side panel showing in `windowId` (the Mac client's
/// close entry point, e.g. the panel header's close button). Routes to the
/// window's SidePanelUI::Close, so the extension observes the same event
/// sequence as an icon toggle-close. No-op when the window is gone or no
/// panel is showing.
- (void)closeExtensionSidePanel:(int64_t)windowId;

/// Enable all three Phi built-in extensions.
/// Mac must update its own state before calling this so that
/// shouldEnablePhiExtensions returns YES during policy checks.
- (void)enablePhiExtensions;

/// Disable all three Phi built-in extensions.
/// This is the AI switch going off: Phi Chat is taken away as well (its window
/// closes, the app and its shim are uninstalled), and the chat profile is left
/// out of the disable/clear pass; see phi_ai_switch.h.
/// @param clearData If YES, also clear all extension storage data
///        (IndexedDB, localStorage, cookies, chrome.storage, Cache Storage, etc.)
/// Mac must update its own state before calling this so that
/// shouldEnablePhiExtensions returns NO during policy checks.
- (void)disablePhiExtensions:(BOOL)clearData;

/// Opens Phi Chat on the sidecar route `path` (such as @"/settings/private-ai"),
/// by the rules of phinomenonPrivate.openPhiChat({ path }): a chat window on
/// that route already is brought to the front as it is; otherwise the most
/// recently active one is brought to the front and taken to the route, without
/// a reload when it shows the chat page; a window opens only when none is,
/// installing Phi Chat on first use - and then one for each request waiting
/// that has joined no other (requests for the same path join). Leaves every
/// AI Chat panel alone; see phi_chat_web_app.h. Must be called on the main
/// thread. Callers must guard with respondsToSelector: (skew).
/// `completion` fires at most once, on the UI thread: success=YES once a
/// window shows the route or is on its way to it, otherwise NO with the
/// extension API's error string - @"openPhiChat: invalid path" (`path` does
/// not start with '/'), @"openPhiChat: AI features are off" or
/// @"openPhiChat: could not open the window". An invalid path, or the AI
/// switch off at the call, fires it before this returns. The AI switch going
/// off later fires @"openPhiChat: AI features are off" while the request
/// still waits to be served, and @"openPhiChat: could not open the window"
/// once a window is opening for it. Otherwise it is held until a window
/// opens or the request fails - seconds on first use, while Phi Chat
/// installs - so capture the caller weakly in it. It may never fire, for
/// example if the browser quits first.
- (void)openPhiChatAtPath:(NSString *)path
               completion:(nullable void (^)(BOOL success, NSString * _Nullable error))completion;

/// Install one or more extensions from Chrome Web Store by their IDs.
/// Results are reported per-extension via extensionInstallResult:status: delegate callback.
/// Status values: @"success", @"skipped", @"disabled", @"blocked", @"failed"
/// @param extensionIds Array of Chrome Web Store extension IDs to install
/// @param windowId The window ID (used to resolve target Profile)
- (void)installExtensionsWithIds:(NSArray<NSString *> *)extensionIds
                        windowId:(int64_t)windowId;

/// Install one or more Chrome Web Store extensions into a specific profile,
/// resolved by its on-disk basename. The profile must already be loaded (call
/// `ensureProfileLoaded:` first). Mirrors the OOBE iCloud Passwords choice onto
/// newly created profiles. Results report via extensionInstallResult:status:.
- (void)installExtensionsWithIds:(NSArray<NSString *> *)extensionIds
                       profileId:(NSString *)profileId;

- (NSArray <id<BookmarkWrapper>> *)getAllBookmarksWithWindowId:(int64_t)windowId;
- (void)removeAllBookmarksWithWindowId:(int64_t)windowId;
- (void)bookmarkCurrentTabWithWindowId:(int64_t)windowId;
- (void)addBookmarkWithURL:(NSString *)urlString title:(NSString *)title parent:(NSInteger)parentId windowId:(int64_t)windowId;
- (void)removeBookmarkWithId:(NSInteger)bookmarkId windowId:(int64_t)windowId;
- (void)moveBookmarkWithId:(NSInteger)bookmarkId toParent:(NSInteger)newParentId index:(NSInteger)newIndex windowId:(int64_t)windowId;
- (void)addBookmarkFolderWithTitle:(NSString *)title parent:(NSInteger)parentId windowId:(int64_t)windowId;

- (void)clearWebsiteCache:(NSString *)website windowId:(int64_t)windowId;
- (void)clearWebsiteCookies:(NSString *)website windowId:(int64_t)windowId;

// Autocomplete
/// Reads the window profile's search-engine and site-search keyboard shortcut.
/// YES means Tab or Space; NO means Tab only. Reads the current preference on
/// each call. Returns NO if the window is unavailable or shutting down.
- (BOOL)isSearchEngineSpaceShortcutEnabledForWindowId:(int64_t)windowId;

/// Expands the selected engine's search template without requesting suggestions.
/// Returns an empty string for an unavailable engine, empty query, or invalid URL.
- (NSString *)keywordSearchURLForKeyword:(NSString *)keyword
                                  query:(NSString *)query
                               windowId:(int64_t)windowId;
- (void)requestAutoCompleteSuggestionsForText:(NSString *)text preventInlineAutoComplete:(BOOL)preventInlineAutoComplete windowId:(int64_t)windowId;
- (void)stopAutoCompleteSuggestions:(int64_t)windowId;
- (void)selectSuggestionAtLine:(size_t)line
                       windowId:(int64_t)windowId
                    disposition:(PhiOmniboxSuggestionDisposition)disposition;
- (void)deleteSuggestionAtLine:(size_t)line windowId:(int64_t)windowId;

/// Execute a Chromium command on the specified window.
/// Goes through Chromium's internal command handling (e.g. chrome::ExecuteCommand),
/// which includes beforeunload checks and proper lifecycle management.
/// @param commandId The Chromium command ID (e.g. IDC_CLOSE_TAB = 34015)
/// @param windowId The window ID to execute the command on
- (void)executeCommand:(int)commandId windowId:(int64_t)windowId;

/// Whether a Chromium command is currently enabled on the specified window,
/// as read by the menu bar (chrome::IsCommandEnabled). NO when no browser
/// matches the window ID.
/// @param commandId The Chromium command ID (e.g. IDC_RESTORE_TAB = 34028)
/// @param windowId The window ID to query
- (BOOL)isCommandEnabled:(int)commandId windowId:(int64_t)windowId;

// ==========================================================================
// Session restore concealment (Mac → Chromium)
// ==========================================================================

/// Tells Chromium that a restored window is one of the sibling-Space windows
/// the Mac client keeps concealed for the restore burst.
///
/// Concealment drops the window's alpha to zero, which Chromium cannot see:
/// the window and its selected restored tab both stay VISIBLE, so session
/// restore would eagerly start a navigation for a window nobody can see —
/// once per concealed Space, all of it competing with the landing window for
/// the main thread. While the flag is set, the selected tab is replayed but
/// not loaded.
///
/// Send YES from inside the window-created callback (slot registration runs
/// there, before Chromium replays the tabs) and NO when the window is
/// revealed — clearing the flag starts the skipped load, so the Space the
/// user switches to is never a blank page. Both directions are idempotent
/// and a `windowId` that no longer resolves is a no-op.
- (void)setRestoredSiblingConcealed:(BOOL)concealed windowId:(int64_t)windowId;

// ==========================================================================
// Hosted window mode (Mac → Chromium)
// ==========================================================================

/// Every TYPE_NORMAL, non-shadow browser (Space windows, Incognito Spaces,
/// agent Spaces, and session-restored windows alike) is hosted: its own
/// NSWindow is never shown by Chromium — Show()/Activate()/fullscreen on it
/// are no-ops, and its visibility and activity are answered from the
/// presentation state below. The Mac client presents a hosted browser by
/// mounting its tabs' native views into a client-owned shell window bound
/// with `setPresentationHost:forWindowId:`.

/// Binds a hosted browser to the client-owned shell NSWindow that presents
/// it. From then on Chromium attaches that browser's child windows —
/// permission and other bubbles, the find bar, dialogs and sheets — to the
/// shell instead of to the hidden browser window, and treats the browser as
/// visible for child-ordering whenever the shell is. Pass nil to unbind (the
/// binding also clears itself when the browser closes). A `windowId` that
/// does not resolve to a hosted browser is a no-op.
- (void)setPresentationHost:(nullable NSWindow *)shellWindow
                forWindowId:(int64_t)windowId;

/// Marks a hosted browser as the one currently presented in its shell (YES)
/// or as a background Space of that shell (NO). Presenting into a key shell
/// activates the browser's widget as a key change on a real window would,
/// so the activation order Chromium uses for
/// "the current window" (keyboard commands, chrome.windows.getLastFocused,
/// new tabs from the Dock menu) follows Space switches; the previously
/// presented browser of the same shell becomes inactive. Send YES after the
/// entering Space's view tree is installed and NO for the leaving one; both
/// directions are idempotent. YES requires a prior
/// `setPresentationHost:forWindowId:` for the window and is ignored (logged)
/// without one. Tab visibility is not driven here — mounting and detaching
/// the tab's native view already does that.
- (void)setPresented:(BOOL)presented forWindowId:(int64_t)windowId;

/// Mirrors the shell's native fullscreen state onto the hosted browser it
/// presents. Chromium never fullscreens the hidden browser window, so a
/// transition the user starts on the shell (the green button, the
/// fullscreen menu item) reaches it only through this call: send YES/NO
/// from the shell's will-enter/will-exit fullscreen callbacks for the
/// presented browser, and again when a browser is presented into a shell
/// that is already fullscreen. Chromium then runs the same
/// fullscreen-state change a real window's transition would — in
/// particular a NO releases a tab's DOM fullscreen, which otherwise stays
/// on inside the windowed shell. Idempotent, so the transitions Chromium
/// itself started (content fullscreen, which the client answers by
/// fullscreening the shell) are no-ops here. When the browser is the one
/// the shell presents, the shell's other hosted browsers bound at that time
/// (the window's background Space instances) take the same state within
/// this call, with no exit instruction and no `windowRequestedFullscreen:`
/// back: their change completes at once, ahead of the presented browser's,
/// which waits for the shell to settle. A browser bound afterwards takes
/// the state at the next report or at its own present.
- (void)setHostedFullscreen:(BOOL)fullscreen forWindowId:(int64_t)windowId;
/// Complete an explicit-display request after the native shell has settled.
- (void)hostedFullscreenTransitionDidCompleteForWindowId:(int64_t)windowId;
/// Start the browser fullscreen Esc hold after native controls decline Esc.
/// Call the returned block once on key-up or cancellation, even if the shell
/// has since switched sessions. Nil leaves the event to AppKit.
- (void (^ _Nullable)(void))beginHostedFullscreenEscapeForWindowId:(int64_t)windowId
    NS_SWIFT_NAME(beginHostedFullscreenEscape(windowId:));

/// Run only the presented browser's pre-responder shortcut handlers. The
/// original event must belong to its shell. Handled includes intentionally
/// dropped key repeats; PassToMainMenu (Phi's placeholder-mode short circuit)
/// must bypass the shell's web view so AppKit runs the menu action.
- (PhiKeyEquivalentHandling)preHandleHostedKeyEquivalent:(NSEvent*)event
                                             forWindowId:(int64_t)windowId;
/// Run the presented browser's post-responder shortcut handlers after the
/// shell's responder chain declined the event (a native text field was first
/// responder). Executes non-menu browser commands; PassToMainMenu leaves
/// menu-backed ones to AppKit.
- (PhiKeyEquivalentHandling)postHandleHostedKeyEquivalent:(NSEvent*)event
                                              forWindowId:(int64_t)windowId;

/// Mirrors key status onto the hosted browser a shell presents, separately
/// from presentation: a browser stays presented (on screen in its shell)
/// while its shell is not the key window. YES activates the browser's widget
/// (as its own window becoming key would) and makes it the only active
/// hosted one; NO deactivates it. Send NO when the shell resigns key to a window
/// outside it — another shell, a standalone Incognito or Kiosk window,
/// another application — but not to one of its own child windows (a find
/// bar, bubble or dialog Chromium parented to it), which keeps a real
/// browser window active too. `setPresented:YES` already activates when the
/// shell is key or owns the key window, so YES is only needed when key
/// returns to a shell whose presented browser did not change. Both
/// directions are idempotent.
- (void)setHostedActive:(BOOL)active forWindowId:(int64_t)windowId;

// ==========================================================================
// Window-group close (Mac → Chromium)
// ==========================================================================

/// Tells Chromium that a browser-window close has finished settling on the Mac
/// side — either the closed window was the whole gesture, or the Space slot's
/// teardown cascade has drained. Chromium records every window close as pending
/// and waits for this: profiles that still have a window commit their pending
/// closes (the user closed that window group and kept working), profiles left
/// without one keep them, so the stored session still describes the layout that
/// was closed. Must NOT be sent while a slot is still tearing down, or the
/// group gets committed a window at a time and only its last Space survives a
/// restore.
- (void)windowGroupCloseDidSettle;

/// Announces a window-driven close of a whole Window (mac ADR 0013), before
/// the client issues the first close of its cascade: `windowIds` are the
/// Chromium windows of every Space instance that closes under it, and
/// `frontWindowId` the one the Window is presenting. Chromium stamps
/// `windowCloseId` into each member's recently-closed entry, so Undo Close of
/// any of them brings back all of them. A window's record is dropped with its
/// Browser; an empty `windowCloseId` drops it earlier (the windows a vetoed
/// cascade left open). Callers must guard with respondsToSelector: (version
/// skew).
- (void)setWindowCloseId:(NSString *)windowCloseId
            forWindowIds:(NSArray<NSNumber *> *)windowIds
           frontWindowId:(int64_t)frontWindowId;

/// Same record, also naming the Space instances the closing Window still had
/// parked as lazy-restore ghosts — preferred by the client when implemented.
/// Each `parkedGhosts` item is `@{ @"windowId": NSNumber (the parked window
/// id), @"spaceId": NSString, @"profileId": NSString }`. Chromium keeps
/// `windowCloseId` and the Space with each named ghost's parked record (it
/// lasts across relaunch with the record), and Undo Close of the Window
/// materializes them into it, reporting each with its Space, the close id and
/// `restoredClosedWindowId` set to the parked window id. The client must then
/// keep Chromium's parked record when it retires its own. An empty
/// `windowCloseId` takes the stamp back off the named ghosts too.
- (void)setWindowCloseId:(NSString *)windowCloseId
            forWindowIds:(NSArray<NSNumber *> *)windowIds
           frontWindowId:(int64_t)frontWindowId
            parkedGhosts:(NSArray<NSDictionary<NSString *, id> *> * _Nullable)parkedGhosts;

/// Marks a window whose close the user cannot undo (mac ADR 0013). Today
/// only a member Undo Close brought back for a Space that is gone (deleted,
/// moved to another Profile, or an Agent Space) is marked. Windows retired
/// only to be replaced close by NSWindow -close, which records nothing; a
/// path moved to IDC_CLOSE_WINDOW must send this mark first. When a marked
/// window closes, nothing goes on the recently-closed list — neither the
/// window nor its tabs or groups. Send it before the close; the mark lasts
/// until the window is gone.
/// Callers must guard with respondsToSelector: (version skew).
- (void)markWindowRecordsNothingOnClose:(int64_t)windowId;

/// Closes the windows of one Window together, or none of them. Every page is
/// asked through beforeunload, in the order of `windowIds`, before the first
/// window closes. `completion` runs once on the main thread, possibly before
/// this returns: YES after every window was told to close, NO when this closed
/// none, because the user stayed on a page or because a quit has taken over
/// and closes the windows itself.
- (void)closeWindowGroup:(NSArray<NSNumber *> *)windowIds
              completion:(void (^)(BOOL closing))completion;

/// Read-only probe for the window-group close cascade: reports where a
/// window is in Browser's two-phase close (browser.h). The Mac client polls
/// this at each veto-recovery deadline and treats a cascade as vetoed only
/// when every surviving window reports NotAttempting; see
/// `windowGroupCloseDidSettle` for the settle contract this protects.
- (PhiWindowCloseState)windowCloseStateForWindowId:(int64_t)windowId;

/// Enters placeholder mode for a window whose tab strip is empty: a Browser the
/// Mac client just created without seeding a tab (the Omnibox "New tab
/// behavior"), for which Chromium's own last-tab-close path never fires.
/// Returns YES when the window is in placeholder mode on return (already was,
/// or entered now) and NO when it still needs a tab: the strip is not empty,
/// the window cannot hold a placeholder (Incognito, non-normal windows), or
/// `windowId` resolves to no live Browser. On NO the caller seeds a tab as
/// before. Callers must guard with respondsToSelector: (version skew).
- (BOOL)enterPlaceholderModeIfEmptyForWindowId:(int64_t)windowId;

// Favicon service
- (void)getFaviconForURL:(NSString *)urlString completion:(void (^)(NSData * _Nullable faviconData))completion;
- (void)getFaviconForURL:(NSString *)urlString profileId:(NSString * _Nullable)profileId completion:(void (^)(NSData * _Nullable faviconData))completion;
/// Like getFaviconForURL:profileId:completion:, except that when the
/// profile's favicon database holds no icon for the page it first downloads
/// the site's own <origin>/favicon.ico (no cookies or credentials) and stores
/// it as an on-demand icon, so the answer is what every later lookup answers.
/// Answers nil for an invalid URL, a profile that is not loaded, a page that
/// is not http(s), or an icon URL that could not be downloaded this session.
/// The on-demand icon never replaces an existing one and is replaced by the
/// page's own icon on the first real visit. Meant for the Bookmarks and
/// pinned tabs a Migration or a browser-data import just wrote; answers for
/// a profile no window was ever opened on. A call still in flight when the
/// profile shuts down (its last window closed) is dropped without an answer,
/// as getFaviconForURL:'s is — callers must not assume every call settles.
- (void)getOrFetchFaviconForURL:(NSString *)urlString
                      profileId:(NSString * _Nullable)profileId
                     completion:(void (^)(NSData * _Nullable faviconData))completion;

// Thumbnail service
/// Returns cached JPEG thumbnail data for a tab, or nil if unavailable.
/// This is a synchronous call that reads from in-memory cache.
/// @param tabId The Chromium tab ID
- (NSData * _Nullable)thumbnailForTab:(int64_t)tabId;

- (void)submitFeedbackWithParams:(NSDictionary *)params windowId:(int64_t)windowId;
- (void)getFeedbackSystemLogsTextWithWindowId:(int64_t)windowId
                                   completion:(void (^ _Nonnull)(NSString * _Nullable text))completion;

- (void)notifyLoginCompleted;
- (void)notifyRebuildMenuAfterLogin;

- (void)beginHandlingWebAuthenticationSessionRequest:
    (ASWebAuthenticationSessionRequest*)request;
- (void)cancelWebAuthenticationSessionRequest:
    (ASWebAuthenticationSessionRequest*)request;

// Import management
- (void)importBrowserDataFromBrowserType:(BrowserType)browserType profile:(NSString *)profile dataTypes:(nullable NSArray<NSString *> *)dataTypes windowId:(int64_t)windowId;

/// Profile-addressed twin of the call above: resolves the Chromium-side importer
/// through the target Profile's on-disk basename instead of an open window, so a
/// caller can import into a Profile that has no window (Migration fills the
/// Profiles it has just created). `targetProfileId` must name a loaded Profile;
/// an empty or unknown basename fails through importCompleted:success: with
/// success = NO rather than falling back to the current Profile. Completion stays
/// keyed by browser type, exactly as the window-addressed path.
- (void)importBrowserDataFromBrowserType:(BrowserType)browserType profile:(NSString *)profile dataTypes:(nullable NSArray<NSString *> *)dataTypes targetProfileId:(NSString *)targetProfileId;

/// Import data from a user-picked file (e.g. a bookmarks HTML file). The Mac side
/// does no parsing: Chromium sniffs the file type, parses it, and stages the result
/// into its BookmarkModel; completion is reported through the existing
/// importCompleted:success: delegate with BrowserTypeFile. `filePath` is absolute.
- (void)importDataFromFilePath:(NSString *)filePath windowId:(int64_t)windowId
    NS_SWIFT_NAME(importData(fromFilePath:windowId:));

// Download management
/// Get all download items with full metadata
/// @param windowId The window ID (used to find the Browser object)
/// @return Array of DownloadItemWrapper objects
- (NSArray<id<DownloadItemWrapper>> *)getAllDownloadItemsWithWindowId:(int64_t)windowId;

/// Queries regular profiles, loading each profile and its download history first.
/// nil selects all registered profiles; an empty array selects none. Duplicate IDs
/// are ignored. Invalid/unavailable IDs are returned in failedProfileIds; no fallback.
/// Completion runs on the UI thread. Off-the-record sessions are never included.
- (void)getDownloadItemsForProfileIds:(NSArray<NSString *> * _Nullable)profileIds
    completion:(void (^)(NSArray<id<DownloadItemWrapper>> *items, NSArray<NSString *> *failedProfileIds))completion
    NS_SWIFT_NAME(getDownloadItems(forProfileIds:completion:));

/// Profile-addressed operations load regular profiles and their download history
/// as needed, retaining the profile until the operation has been dispatched.
- (void)pauseDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)resumeDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)cancelDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)removeDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)openDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)showDownloadInFinderWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)validateDangerousDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;
- (void)validateInsecureDownloadWithGuid:(NSString *)guid profileId:(NSString *)profileId;


/// Get a single download item by GUID
/// @param guid The unique identifier of the download item
/// @param windowId The window ID (used to find the Browser object)
/// @return The download item wrapper, or nil if not found
- (id<DownloadItemWrapper> _Nullable)getDownloadItemWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Pause a download
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)pauseDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Resume a paused download
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)resumeDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Cancel a download
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)cancelDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Remove a download from the list (does not delete the file)
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)removeDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Open a downloaded file
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)openDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Show a downloaded file in Finder
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)showDownloadInFinderWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Validate (keep) a dangerous download, allowing it to proceed
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)validateDangerousDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

/// Validate (keep) an insecure download, allowing it to proceed
/// @param guid The unique identifier of the download item
/// @param windowId The window ID
- (void)validateInsecureDownloadWithGuid:(NSString *)guid windowId:(int64_t)windowId;

- (void)nativeSettingsChanged:(NSString *)settings;

// Asks Chromium to rebuild the main menu after shortcut settings change.
- (void)requestRebuildMainMenu;

// Main thread only. Configured hidden aliases, including WebContents-only ones.
// Each entry contains commandId, keyEquivalent, modifierFlags, and source.
- (NSArray<NSDictionary<NSString*, id>*>*)shortcutBindings;

/// Whether UMA metrics + crash reporting is enabled — the state of the
/// "Help improve Phi's features and performance" toggle in chrome://settings.
/// Reflects the effective consent value (Phi defaults this to ON until the
/// user explicitly opts out, so the backing pref may be absent from Local
/// State). Main thread only.
- (BOOL)isMetricsReportingEnabled;

/// The UMA client id used to identify this browser install in metrics
/// uploads — a random 36-char lowercase UUID, unrelated to any account.
/// Returns nil while metrics reporting is disabled (opting out clears the
/// id; re-enabling generates a fresh one) or before the id is first
/// created. Main thread only.
- (NSString * _Nullable)getMetricsClientId;

/// Flips the UMA metrics + crash reporting consent through the same runtime
/// path as the chrome://settings toggle, so the persisted pref, the client
/// id lifecycle (opting out clears it; re-enabling mints a fresh one), and
/// the live start/stop of uploads all follow. `completion` runs once on the
/// main thread with the state actually in effect afterwards — it can differ
/// from `enabled` when the value is policy-managed. Main thread only.
- (void)setMetricsReportingEnabled:(BOOL)enabled
                        completion:(void (^)(BOOL effectiveEnabled))completion;

/// The app-level "restore previous session" switch, held in Chromium local
/// state (an absent key means on). The Mac settings toggle reads and writes it
/// through these; the cold-start path reads the same pref directly, so the two
/// never diverge. Main thread only.
- (BOOL)isRestorePreviousSessionEnabled;
- (void)setRestorePreviousSessionEnabled:(BOOL)enabled;

/// Adaptive Dark Mode darkens pages that have no dark appearance of their own
/// while they prefer dark, that is while Phi's appearance is dark. A site is a
/// page's host. The app-level switch, off by default, covers sites without a
/// choice of their own. Both live in Chromium local state, shared by every
/// profile, and a change applies to open pages at once. Main thread only.
- (BOOL)isAdaptiveDarkModeEnabled;
- (void)setAdaptiveDarkModeEnabled:(BOOL)enabled;

/// The site of `url`, or @"" for a page that is not http(s).
- (NSString *)adaptiveDarkModeSiteForURL:(NSString *)url;

/// The sites with a choice of their own, mapped to it (NSNumber BOOL).
- (NSDictionary<NSString *, NSNumber *> *)adaptiveDarkModeSiteChoices;

/// Whether Adaptive Dark Mode is on for `site`: its own choice, else the
/// app-level switch.
- (BOOL)isAdaptiveDarkModeEnabledForSite:(NSString *)site;
- (void)setAdaptiveDarkModeEnabled:(BOOL)enabled forSite:(NSString *)site;

/// Drops `site`'s own choice so the app-level switch covers it again.
- (void)removeAdaptiveDarkModeSiteChoice:(NSString *)site;

/// History retention: how many days of browsing history every profile keeps
/// before Chromium deletes it, held in Chromium local state (absent means 90).
/// 0 keeps history forever. setHistoryRetentionDays: applies to every loaded
/// profile at once; negative values are ignored. Main thread only.
- (NSInteger)historyRetentionDays;
- (void)setHistoryRetentionDays:(NSInteger)days;

/// MV2 support: the app-level setting that lets Manifest V2 extensions
/// install and run in every profile, held in Chromium local state (an absent
/// key means off). It applies only after Phi restarts: setMV2SupportEnabled:
/// changes the setting but never what this run allows. isMV2SupportInEffect
/// is the value this run read from the setting at startup, so the two differ
/// while a change waits for a restart. Main thread only.
- (BOOL)isMV2SupportEnabled;
- (void)setMV2SupportEnabled:(BOOL)enabled;
- (BOOL)isMV2SupportInEffect;

/// Marks Sign out's session-restore discard (Mac ADR 0012). Call this on both
/// Sign out paths once the Sign out is committed, before closing the windows.
/// The mark is recorded in Chromium local state and written to disk at once;
/// unless consumeSignOutSessionDiscard takes it first, the next launch empties
/// Session restore and Undo Close for every profile before it restores
/// anything, even after a quit or crash. It also makes every window open now
/// close without leave-page (beforeunload) prompts, which is why it must come
/// before the windows close. Main thread only.
- (void)markSignOutSessionDiscard;

/// Consumes what markSignOutSessionDiscard left, in the same run: call it
/// before committing a signed-in account and before entering Guest, so the
/// mark never outlives the return of browser access. Synchronous: whatever it
/// carries out is visible to any restore that starts after it returns. A no-op
/// when nothing is marked. Main thread only.
- (void)consumeSignOutSessionDiscard;

/// Updates Chromium's process-local routing cache for external links. Phi
/// UserDefaults remains the persisted source of truth. Main thread only.
- (void)setOpenExternalLinksInKioskEnabled:(BOOL)enabled;

/// Updates Chromium's process-local cache for Command-Option link clicks.
/// Phi UserDefaults remains the persisted source of truth. Main thread only.
- (void)setOpenKioskOnCommandOptionClickEnabled:(BOOL)enabled;

/// Restores the previous session mid-session for a Dock reopen or an external
/// link that arrives with no window open, mirroring cold start: every profile
/// that owned a window when the app last had windows is reloaded and its last
/// session replayed. `preferredProfileId` (a profile directory basename, the
/// same wire id mainBrowserWindowCreated reports) names the profile whose
/// session replays first — pass the active Space's profile so its window's
/// content is ready earliest; pass nil to keep the stored order. Every profile
/// is still restored immediately either way. `completion` runs once, after
/// every profile's restore has settled (a started replay settles when its
/// browsers and tabs have been created; a skipped or refused profile settles
/// immediately), so no more restored windows can appear after it runs. YES
/// iff at least one window will appear; the caller can fall back to opening a
/// plain window on NO, which settles as promptly as before since nothing
/// replayed. Gate this on isRestorePreviousSessionEnabled. Main thread only.
- (void)restorePreviousSessionWithPreferredProfile:(NSString * _Nullable)preferredProfileId
                                        completion:(void (^)(BOOL restoredAnyWindow))completion;

/// Same restore, plus the lazy-restore eager filter. `eagerWindowIds` names
/// the previous-session window ids (the wire ids the previous run's windows
/// carried, which restored windows echo as `restoredFromWindowId`) to rebuild
/// eagerly this reopen; every other window of the previous session is parked
/// as a ghost — kept in its profile's session file, ready to materialize on
/// demand — instead of being rebuilt. Pass nil to restore everything: exactly
/// the selector above, and the safe fallback whenever no eager set is known.
/// An empty array is a valid armed state in which every window parks; ids
/// that name no window of the previous session are ignored. The
/// `restoredAnyWindow` contract is unchanged — it reports whether any
/// profile started a replay, not whether a window appeared, and the two DO
/// diverge: the filter is a reverse whitelist, so an eager set naming only
/// ids the session file no longer holds matches nothing, parks every window
/// and still reports YES. The receipt selector below reports that case and
/// says what actually got parked, and is what the client calls today; this
/// one is kept as the rollback carrier — parking without a receipt leaves
/// the client holding a prediction nothing ever checks. Main thread only.
- (void)restorePreviousSessionWithPreferredProfile:(NSString * _Nullable)preferredProfileId
                                    eagerWindowIds:(NSArray<NSNumber *> * _Nullable)eagerWindowIds
                                        completion:(void (^)(BOOL restoredAnyWindow))completion;

/// Same restore and the same `eagerWindowIds` contract as the selector
/// above, with the settlement reported instead of a bare BOOL.
///
/// `parkedWindowIdsByProfileId` is what Chromium ACTUALLY has parked when
/// the restore settles: profile directory basename → previous-session window
/// ids, in adoption order. It is the whole ghost registry, not just what this
/// reopen diverted — a profile this reopen never replayed keeps whatever an
/// earlier one parked for it — and it is authoritative: replace whatever the
/// caller predicted with it rather than merging the two. An empty dictionary
/// means nothing is parked (including when Chromium refused to arm), so the
/// caller must clear its records, not keep its prediction. A window in it
/// that the caller cannot map back to a Space is a real parked window with no
/// way to reach it: report it, never drop it silently.
///
/// `eagerFilterMatchedNothing` is YES when this reopen armed a non-empty
/// eager set and none of those ids named a window of any replayed profile:
/// everything parked and no window came back, whatever `restoredAnyWindow`
/// says. The caller's eager set went stale.
///
/// The `parkedCompletion:` label distinguishes this from the BOOL-only shape
/// above, so a caller's selector probe rejects a framework that cannot report
/// a receipt instead of silently keeping its own guess. Main thread only.
- (void)restorePreviousSessionWithPreferredProfile:(NSString * _Nullable)preferredProfileId
                                    eagerWindowIds:(NSArray<NSNumber *> * _Nullable)eagerWindowIds
                                  parkedCompletion:(void (^)(BOOL restoredAnyWindow,
                                                             NSDictionary<NSString *, NSArray<NSNumber *> *> *parkedWindowIdsByProfileId,
                                                             BOOL eagerFilterMatchedNothing))completion;

/// Same restore and the same settlement receipt as the selector above, with
/// the arming carried as a plan dictionary instead of a bare eager array.
///
/// Keys: @"eager" is the eager array, contract unchanged. @"closedGroup"
/// names the saved windows belonging to window groups the user closed by
/// hand (the caller's parked-only entries). Chromium retires a closed-group
/// window at the replay seam instead of parking it: not rebuilt, its session
/// record dropped at the next rebuild, and its "Reopen Closed Window" undo
/// entry left alone so cmd+shift+t can bring the group back. Retirement is
/// per window and only with the undo entry actually on the stack — a
/// closed-group window with no undo entry to answer for it parks exactly as
/// before, so nothing can be lost to a record the undo stack never got. A
/// window in neither array parks as before. A missing @"closedGroup" key
/// reads as empty; a nil `restorePlan` restores everything, exactly like a
/// nil `eagerWindowIds`. The receipt may still name a closed-group window
/// whose retirement is pending (it is checked against the undo stack after
/// the stack loads); such a window disappears from the registry once its
/// retirement lands. Main thread only.
- (void)restorePreviousSessionWithPreferredProfile:(NSString * _Nullable)preferredProfileId
                                       restorePlan:(NSDictionary<NSString *, NSArray<NSNumber *> *> * _Nullable)restorePlan
                                  parkedCompletion:(void (^)(BOOL restoredAnyWindow,
                                                             NSDictionary<NSString *, NSArray<NSNumber *> *> *parkedWindowIdsByProfileId,
                                                             BOOL eagerFilterMatchedNothing))completion;

/// Materializes the ghost window parked as `previousSessionWindowId` for
/// `profileId` (a profile directory basename, the same wire id
/// mainBrowserWindowCreated reports): rebuilds it as a live window — tabs,
/// pins, groups and split layout intact — that shows immediately and is
/// announced through mainBrowserWindowCreated with restoredFromWindowId ==
/// previousSessionWindowId before `completion` runs, which is how the caller
/// re-attaches it to its Space. `completion` runs synchronously before this
/// returns, with what happened (`PhiGhostMaterializeOutcome`): rebuilt,
/// refused for now, or refused because no such ghost is parked. On either
/// refusal nothing changed — no window appeared — and only the last one means
/// the record is stale; a ghost refused for now stays materializable. Do not
/// fall back to opening a plain window on a refusal: the session file may
/// still describe the parked window, and a fallback would stand beside it as
/// a doubled Space. The `outcomeCompletion:` label distinguishes this from
/// the earlier `completion:(void (^)(BOOL))` shape, so a caller's selector
/// probe rejects a framework that can only answer yes-or-no instead of
/// misreading its result. Main thread only.
- (void)materializeGhostWindow:(int32_t)previousSessionWindowId
                     profileId:(NSString *)profileId
             outcomeCompletion:(void (^)(PhiGhostMaterializeOutcome outcome))completion;

/// `materializeGhostWindow:profileId:outcomeCompletion:` for a window id
/// obtained from `reserveWindowId`: the rebuilt window adopts it as its
/// window id (hosted-window mode, where the Mac side's session for the Space
/// already exists under that id). Pass 0 to mint one as usual.
- (void)materializeGhostWindow:(int32_t)previousSessionWindowId
                     profileId:(NSString *)profileId
              reservedWindowId:(int64_t)reservedWindowId
             outcomeCompletion:(void (^)(PhiGhostMaterializeOutcome outcome))completion;

/// Drops the ghost window parked as `previousSessionWindowId` for `profileId`
/// without rebuilding it — the session-side half of closing a Space whose
/// window exists only as a ghost (the Space was deleted, or its window group
/// was closed). The parked record is retired under a window-closed command
/// and the session file is rewritten without it, so the window can neither be
/// materialized later nor replayed as a loose window by the next unfiltered
/// restore. `completion` runs synchronously before this returns: YES on
/// success; NO when no such ghost is parked or the profile is not loaded, and
/// then nothing changed. Main thread only.
- (void)dropGhostWindow:(int32_t)previousSessionWindowId
              profileId:(NSString *)profileId
             completion:(void (^)(BOOL ok))completion;

#pragma mark - Security / Certificate

/// Get security state and certificate chain for a tab.
/// @param tabId The tab ID. Pass <= 0 to use active tab in the window.
/// @param windowId The window ID. Pass <= 0 to use the active window.
/// @return Dictionary containing the serialized committedOrigin (opaque: "null"),
///         security_state/SSLStatus fields and cert chain
///         DER encoded as Base64 strings.
- (NSDictionary<NSString *, id> * _Nullable)getTabSecurityInfo:(int64_t)tabId
                                                       windowId:(int64_t)windowId;

#pragma mark - Extension Messaging

/// Post a message from the native app to all extensions
/// @param type Message type to broadcast
/// @param payload Message payload (JSON string) to broadcast
/// @return YES if accepted for broadcast; NO if payload invalid or too large
- (BOOL)broadcastMessageToExtensionsWithType:(NSString *)type
                                   payload:(NSString *)payload;

/// Post a message from the native app to one extension in one loaded profile,
/// over onAppMessage. Unlike the broadcast it reaches no other extension, no
/// other profile and no CDP observer.
/// @param profileId The profile directory basename
/// @return YES if dispatched; NO if the profile is not loaded or the payload
///         is invalid or too large
- (BOOL)sendMessageToExtensionWithId:(NSString *)extensionId
                           profileId:(NSString *)profileId
                                type:(NSString *)type
                             payload:(NSString *)payload;

/// Send a response back to an extension's pending request
/// @param requestId The request ID from the original extension message
/// @param response The response message
- (void)sendResponseForExtensionRequest:(NSString *)requestId response:(NSString *)response;

/// Send an error back to an extension's pending request (extension can catch with try/catch)
/// @param requestId The request ID from the original extension message
/// @param error The error message
- (void)sendErrorForExtensionRequest:(NSString *)requestId error:(NSString *)error;

/// Handle a message from an extension. Tries handling via delegate.
/// If delegate returns a string, responds immediately (sync).
/// If delegate returns nil, delegate must call sendResponseForExtensionRequest later (async).
/// If delegate not implemented, responds with error immediately.
/// @param type Message type from the extension
/// @param payload Message payload (JSON string)
/// @param requestId The unique request ID for response correlation
/// @param senderId The Chromium-attributed extension ID that sent the message.
/// Async request-scoped responses must use sendResponseForExtensionRequest;
/// broadcastMessageToExtensions must not carry private response data.
- (void)onExtensionMessage:(NSString *)type
                   payload:(NSString *)payload
                 requestId:(NSString *)requestId
                  senderId:(NSString *)senderId;

// ==========================================================================
// Split view control (Mac → Chromium)
// ==========================================================================

/// Create a split from two to four existing tabs, in the given pane order.
/// The split stands where `anchorTabId`, one of `tabIds`, stands: Chromium
/// lines the other tabs up around it in that order, in its group. Returns
/// the split ID string, or nil when a tab is missing, already split, or
/// repeated, the anchor is not one of them, or the anchor is grouped and a
/// tab cannot join a tab group.
- (NSString * _Nullable)createSplitWithTabIds:(NSArray<NSNumber *> *)tabIds
                                   anchorTabId:(int64_t)anchorTabId
                                        layout:(NSString *)layout
                                      windowId:(int64_t)windowId;

/// Disband a split (tabs remain open, just no longer side-by-side).
- (void)removeSplit:(NSString *)splitId windowId:(int64_t)windowId;

/// Change split orientation (@"vertical" side-by-side, @"horizontal" stacked).
- (void)updateSplitLayout:(NSString *)splitId layout:(NSString *)layout windowId:(int64_t)windowId;

/// Set every pane's share of the split axis, in slot order (one entry per
/// pane, summing to 1). Chromium echoes the accepted shares through
/// splitVisualsChanged.
- (void)updateSplitFractions:(NSString *)splitId
                   fractions:(NSArray<NSNumber *> *)fractions
                    windowId:(int64_t)windowId;

/// Name the split; an empty title clears the name. Chromium keeps it with the
/// session and echoes it through splitVisualsChanged.
- (void)updateSplitTitle:(NSString *)splitId
                   title:(NSString *)title
                windowId:(int64_t)windowId;

/// Set the split's icon, an IconPicker storage value; an empty icon clears
/// it. Kept and echoed like updateSplitTitle:title:windowId:.
- (void)updateSplitIcon:(NSString *)splitId
                   icon:(NSString *)icon
               windowId:(int64_t)windowId;

/// Reverse the pane order of the split (a pair swaps).
- (void)reverseTabsInSplit:(NSString *)splitId windowId:(int64_t)windowId;

/// Add `tabId` (a tab in no split) to `splitId` as pane `slotIndex`
/// (clamped to the end). The tab moves next to the split and takes its
/// group and pinned state; the new pane gets an equal share. Ignored once
/// the split holds four panes. Echoed as splitContentsChanged plus
/// splitVisualsChanged.
- (void)addTabToSplit:(NSString *)splitId
                tabId:(int64_t)tabId
            slotIndex:(int)slotIndex
             windowId:(int64_t)windowId;

/// Take `tabId` out of its split; the other panes stay split and the tab
/// lands right after them. A pair dissolves (splitRemoved) instead.
- (void)removeTabFromSplitWithTabId:(int64_t)tabId windowId:(int64_t)windowId;

/// Move `tabId` to pane `slotIndex` of its split.
- (void)moveTabInSplitWithTabId:(int64_t)tabId
                         toSlot:(int)slotIndex
                       windowId:(int64_t)windowId;

/// Mark `tabId` as the soon-to-be partner of a split currently being formed.
/// While marked, the active-tab visibility path skips the OCCLUDED transition
/// and the deferred-HIDDEN flip for that tab. Used by "Open as Split" so the
/// existing tab does not bounce through HIDDEN (which RenderWidgetHostViewCocoa
/// does not always cleanly resume from) before its pane is mounted in the
/// split. The mark is cleared automatically when the split is established
/// (CreateSplit) or the tab leaves the strip; callers should also clear
/// explicitly on timeout or failure paths.
- (void)markPendingSplitPartnerWithTabId:(int64_t)tabId
                                windowId:(int64_t)windowId;
- (void)clearPendingSplitPartnerWithTabId:(int64_t)tabId
                                 windowId:(int64_t)windowId;

/// Cross-tab reordering: replace or swap one pane of a split with another tab in the strip.
/// @param splitId   Target split.
/// @param slotIndex The pane to replace, 0 to the split's pane count - 1.
/// @param otherTabId The tab outside the split that moves in.
/// @param swap      YES → other tab takes the slot; the evicted tab moves right
///                  next to the split and joins its tab group, if any.
///                  NO  → kReplace (evicted tab is closed).
/// If no pane of the split is currently active, the targeted slot is
/// activated first so Chromium's "split contains the active tab" invariant
/// holds. Callers should not rely on focus being preserved across this call.
- (void)swapTabInSplit:(NSString *)splitId
              slotIndex:(int)slotIndex
              withTabId:(int64_t)otherTabId
                   swap:(BOOL)swap
               windowId:(int64_t)windowId;

/// Move the entire split (every pane) as a block to a new position in the tab strip.
/// Pin/group state of the split is preserved.
- (void)moveSplit:(NSString *)splitId
          toIndex:(int)toIndex
         windowId:(int64_t)windowId;

/// Returns the split ID for a tab, or nil if the tab is not currently in a split.
- (NSString * _Nullable)getSplitIdForTabId:(int64_t)tabId windowId:(int64_t)windowId;

/// Returns all active split ID strings in the given window.
- (NSArray<NSString *> *)listSplitsInWindow:(int64_t)windowId;

/// The background color the tab's page reported, or nil before it reports
/// one.
- (NSColor * _Nullable)pageBackgroundColorForTabId:(int64_t)tabId
                                          windowId:(int64_t)windowId;

// ==========================================================================
// Profile management (Mac → Chromium)
// ==========================================================================

/// Enumerates every on-disk profile known to Chromium's
/// ProfileAttributesStorage. Each dict has keys:
///   @"profileId" (NSString *)   — on-disk basename, the wire identity.
///   @"displayName" (NSString *) — user-facing name.
///   @"isLoaded" (NSNumber/BOOL) — currently in memory.
///   @"isInUse" (NSNumber/BOOL)  — any live Browser is bound to it.
/// Synchronous; safe to poll on each Mac-side refresh.
- (NSArray<NSDictionary<NSString *, id> *> *)listProfiles;

/// Creates a new on-disk profile via Chromium's CreateMultiProfileAsync.
/// `completion` fires on the UI thread with the new profile's basename, or
/// nil on failure.
- (void)createProfileWithDisplayName:(NSString *)displayName
                          completion:(void (^)(NSString * _Nullable profileId))completion;

/// Schedules `profileId` for deletion. Rejects (success=NO) if any live
/// Browser is bound to it — Phi's Space↔Profile binding is immutable so a
/// live Browser implies an active Space; Mac is expected to refuse the
/// affordance up front, this is a backstop.
- (void)deleteProfile:(NSString *)profileId
           completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Renames `profileId` to `displayName`. `completion` fires on the UI thread
/// with success/error. Pure metadata update on ProfileAttributesStorage — does
/// not touch the Space↔Profile binding or any live Browser.
- (void)renameProfile:(NSString *)profileId
        toDisplayName:(NSString *)displayName
           completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Ensures `profileId` is loaded into memory. Short-circuits if already
/// loaded. SpaceManager calls this before spawning a window for a Space on a
/// not-yet-loaded profile (first cross-profile activation per session).
- (void)ensureProfileLoaded:(NSString *)profileId
                 completion:(void (^)(BOOL success))completion;

/// Ensures the Incognito Space's parent profile is loaded so the Space's
/// dedicated off-the-record profile can be materialized synchronously at
/// window spawn. The OTR itself is purely in-memory: it is created on first
/// spawn, destroyed when its last window closes (that is the Space's
/// clear-on-close), and never touches disk. Callers must invoke this before
/// `createBrowserWithWindowType:ChromiumBrowserTypeIncognitoSpace` — that
/// spawn path refuses to create a window while the parent is not in memory,
/// same no-fallback contract as an unknown profileId.
- (void)ensureIncognitoSpaceProfileLoaded:(void (^)(BOOL success))completion;

// ==========================================================================
// Per-profile search, download & data settings (Mac → Chromium)
// ==========================================================================

/// Lists `profileId`'s default-search-provider candidates. `completion` fires
/// on the UI thread with one dict per engine — keys @"id" (sync GUID),
/// @"name", @"keyword", @"isDefault" — or nil on failure. Loads the profile
/// and its TemplateURLService first if needed, so it may be async for a
/// profile that isn't currently in memory.
- (void)listSearchEngines:(NSString *)profileId
               completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> * _Nullable engines))completion;

/// Sets `profileId`'s default search engine to the engine whose sync GUID is
/// `engineId` (from -listSearchEngines:). `completion` fires on the UI thread
/// with success/error.
- (void)setDefaultSearchEngine:(NSString *)profileId
                      engineId:(NSString *)engineId
                    completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Reads `profileId`'s default download directory as a filesystem path.
/// `completion` fires on the UI thread with the path, or nil on failure.
- (void)getDownloadLocation:(NSString *)profileId
                 completion:(void (^)(NSString * _Nullable path))completion;

/// Sets `profileId`'s default download directory to `path`. `completion` fires
/// on the UI thread with success/error.
- (void)setDownloadLocation:(NSString *)profileId
                       path:(NSString *)path
                 completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Reads `profileId`'s content blocking state. `completion` fires on the UI
/// thread with the snapshot, or nil and an error.
- (void)getContentBlockingSettings:(NSString *)profileId
                        completion:(void (^)(id<PhiContentBlockingSettings> _Nullable settings, NSString * _Nullable error))completion;

/// Turns one of the three Privacy pane toggles on or off. The rule set is
/// rebuilt in the background; `contentBlockingStatusChanged:` reports it.
- (void)setContentBlockingCategory:(NSString *)profileId
                          category:(PhiContentBlockingCategory)category
                           enabled:(BOOL)enabled
                        completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Records the user's choice for one Advanced sheet list (`listId` from
/// PhiContentBlockingListInfo). Unknown ids fail.
- (void)setContentBlockingList:(NSString *)profileId
                        listId:(NSString *)listId
                       enabled:(BOOL)enabled
                    completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Adds a custom filter list to `profileId`: either `url` (http(s), downloaded
/// and refreshed daily) or `rules` (filter text stored as given), exactly one
/// non-empty. `completion` fires on the UI thread with the new list id, or nil
/// and an error.
- (void)addContentBlockingCustomList:(NSString *)profileId
                                name:(NSString *)name
                                 url:(NSString * _Nullable)url
                               rules:(NSString * _Nullable)rules
                          completion:(void (^)(NSString * _Nullable listId, NSString * _Nullable error))completion;

/// Removes a custom list and its stored text. Unknown ids fail.
- (void)removeContentBlockingCustomList:(NSString *)profileId
                                 listId:(NSString *)listId
                             completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Downloads every enabled downloadable list again now; `contentBlockingStatusChanged:`
/// reports the rebuild when one changed.
- (void)refreshContentBlockingLists:(NSString *)profileId
                         completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Downloads the given lists now, whether or not they are checked. Every
/// download is an explicit user action: Chromium never fetches a list on its
/// own. Fails when none of the ids is a downloadable list.
- (void)downloadContentBlockingLists:(NSString *)profileId
                             listIds:(NSArray<NSString *> *)listIds
                          completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Deletes a list's downloaded text and unchecks it so it is not fetched
/// again until the user asks. Fails for the bundled Phi list and unknown ids.
- (void)deleteContentBlockingListDownload:(NSString *)profileId
                                   listId:(NSString *)listId
                               completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Adds (`enabled` YES) or removes a registrable-domain exception where
/// blocking is off for `profileId`.
- (void)setContentBlockingSiteException:(NSString *)profileId
                                 domain:(NSString *)domain
                                enabled:(BOOL)enabled
                             completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// The domain `setContentBlockingSiteException:` keys the page at `url` by:
/// its registrable domain, or its host when it has none (an IP address,
/// localhost). Empty for URLs that are not http(s). Synchronous, UI thread,
/// needs no profile; the toolbar toggle uses it so it matches the service.
- (NSString *)contentBlockingSiteExceptionDomainForURL:(NSString *)url;

// Native History. Every call names a loaded regular Profile; there is no
// fallback to another Profile and off-the-record history is never served.
// Filtering, counting, grouping and paging run in Chromium. Times are seconds
// since 1970; `begin` 0 means unbounded. `end` is the query's snapshot cutoff
// (not in the future): visits at or after it never appear in any page of
// that query. `keyword` matches the stored title and URL with Chromium's
// history word matching. `host` is empty or one exact host (see
// -normalizedHistoryHost:); subdomains never match. `cursor` is @"" for the
// first page and otherwise the `nextCursor` of the same query; `nextCursor`
// is @"" on the last page. A cursor is bound to the Profile, the normalized
// filter, `end` and the history state, and fails with
// PhiHistoryStatusInvalidCursor instead of skipping. A non-empty `requestId`
// can be passed to -cancelHistoryRequest:profileId:. `completion` runs
// exactly once on the UI thread; on failure the arrays are empty.

/// Single visits, newest first, ordered by (visit time, visit ID). `limit`
/// is clamped to 1...150.
- (void)queryHistoryVisitsForProfile:(NSString *)profileId
                           requestId:(NSString *)requestId
                             keyword:(NSString *)keyword
                                host:(NSString *)host
                               begin:(NSTimeInterval)begin
                                 end:(NSTimeInterval)end
                              cursor:(NSString *)cursor
                               limit:(NSInteger)limit
                          completion:(void (^)(PhiHistoryStatus status,
                                               NSArray<id<PhiHistoryVisit>> *visits,
                                               NSString *nextCursor))completion
    NS_SWIFT_NAME(queryHistoryVisits(profileId:requestId:keyword:host:begin:end:cursor:limit:completion:));

/// Visits grouped by full URL and local day, ordered by each group's latest
/// matching visit. `dayStarts` are the starts of the local days, strictly
/// ascending, at most 4000, the first at or before `begin` (so `begin` must
/// not be 0); a visit belongs to the last day start at or before it.
- (void)queryHistoryGroupsForProfile:(NSString *)profileId
                           requestId:(NSString *)requestId
                             keyword:(NSString *)keyword
                                host:(NSString *)host
                               begin:(NSTimeInterval)begin
                                 end:(NSTimeInterval)end
                           dayStarts:(NSArray<NSNumber *> *)dayStarts
                              cursor:(NSString *)cursor
                               limit:(NSInteger)limit
                          completion:(void (^)(PhiHistoryStatus status,
                                               NSArray<id<PhiHistoryGroup>> *groups,
                                               NSString *nextCursor))completion
    NS_SWIFT_NAME(queryHistoryGroups(profileId:requestId:keyword:host:begin:end:dayStarts:cursor:limit:completion:));

/// The matching visits of `groupId`, newest first. Pass the filter and
/// dayStarts of the groups query that returned it.
- (void)queryHistoryGroupVisitsForProfile:(NSString *)profileId
                                requestId:(NSString *)requestId
                                  groupId:(NSString *)groupId
                                  keyword:(NSString *)keyword
                                     host:(NSString *)host
                                    begin:(NSTimeInterval)begin
                                      end:(NSTimeInterval)end
                                dayStarts:(NSArray<NSNumber *> *)dayStarts
                                   cursor:(NSString *)cursor
                                    limit:(NSInteger)limit
                               completion:(void (^)(PhiHistoryStatus status,
                                                    NSArray<id<PhiHistoryVisit>> *visits,
                                                    NSString *nextCursor))completion
    NS_SWIFT_NAME(queryHistoryGroupVisits(profileId:requestId:groupId:keyword:host:begin:end:dayStarts:cursor:limit:completion:));

/// Visits next to `anchorVisitId` before `end`, without keyword, host or date
/// filter. `older` pages run newest first, the others oldest first; both
/// start at the anchor and exclude it. `limit` is clamped to 1...50.
- (void)queryHistoryContextForProfile:(NSString *)profileId
                            requestId:(NSString *)requestId
                        anchorVisitId:(NSString *)anchorVisitId
                                  end:(NSTimeInterval)end
                                older:(BOOL)older
                               cursor:(NSString *)cursor
                                limit:(NSInteger)limit
                           completion:(void (^)(PhiHistoryStatus status,
                                                NSArray<id<PhiHistoryVisit>> *visits,
                                                NSString *nextCursor))completion
    NS_SWIFT_NAME(queryHistoryContext(profileId:requestId:anchorVisitId:end:older:cursor:limit:completion:));

/// Deletes exactly these visits (at most 500), never other visits of the same
/// URL or day, and fires Chromium's history deletion observers. Every distinct
/// ID lands in one of the three arrays; `alreadyGone` were not in the history
/// any more. Local only: no History sync delete directive is sent, so a
/// copy already synced elsewhere is not removed. Cannot be cancelled.
/// PhiHistoryStatusDisallowed when policy forbids deleting history.
- (void)deleteHistoryVisits:(NSArray<NSString *> *)visitIds
                  profileId:(NSString *)profileId
                 completion:(void (^)(PhiHistoryStatus status,
                                      NSArray<NSString *> *deleted,
                                      NSArray<NSString *> *alreadyGone,
                                      NSArray<NSString *> *failed))completion
    NS_SWIFT_NAME(deleteHistoryVisits(_:profileId:completion:));

/// Clears the Profile's history in `period` like Chrome's Clear browsing data
/// dialog, synced history included, and fires the history deletion observers.
/// With `includeSiteDataAndCache` it also clears cookies, other site data and
/// cached files. PhiHistoryStatusDisallowed when policy forbids deleting
/// history; PhiHistoryStatusUnavailable when a data type fails to clear.
- (void)clearBrowsingDataForProfile:(NSString *)profileId
                         timePeriod:(PhiClearTimePeriod)period
            includeSiteDataAndCache:(BOOL)includeSiteDataAndCache
                         completion:(void (^)(PhiHistoryStatus status))completion
    NS_SWIFT_NAME(clearBrowsingData(profileId:timePeriod:includeSiteDataAndCache:completion:));

/// The subset of `visitIds` (at most 500) that still exist.
- (void)existingHistoryVisits:(NSArray<NSString *> *)visitIds
                    profileId:(NSString *)profileId
                   completion:(void (^)(PhiHistoryStatus status,
                                        NSArray<NSString *> *existing))completion
    NS_SWIFT_NAME(existingHistoryVisits(_:profileId:completion:));

/// Completes the request with PhiHistoryStatusCancelled if it is still
/// running.
- (void)cancelHistoryRequest:(NSString *)requestId profileId:(NSString *)profileId
    NS_SWIFT_NAME(cancelHistoryRequest(_:profileId:));

/// The exact host a History host filter uses for `input` (a hostname or an
/// http(s) URL): lowercase, IDN as punycode, no trailing dot. @"" when it is
/// not usable. Synchronous, UI thread.
- (NSString *)normalizedHistoryHost:(NSString *)input;

/// Opens one of `profileId`'s data/settings pages in a browser window for that
/// profile (creating one if needed). `page` is one of @"privacy",
/// @"passwords", @"payments", @"notifications", @"clearBrowserData".
/// `completion` fires on the UI thread with success/error.
- (void)openProfileDataPage:(NSString *)profileId
                       page:(NSString *)page
                 completion:(void (^)(BOOL success, NSString * _Nullable error))completion;

/// Lists `profileId`'s installed extensions (enabled and disabled, excluding
/// built-in component entries, apps, and themes). `completion` fires on the UI
/// thread with one dict per extension — keys @"id" (Chrome Web Store id),
/// @"name", @"enabled", @"icon" (a `data:image/png;base64,...` URL, empty when
/// unavailable) — or nil on failure. Loads the profile and waits for its
/// extension system first if needed, so it may be async for a profile that
/// isn't currently in memory.
- (void)listProfileExtensions:(NSString *)profileId
                   completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> * _Nullable extensions))completion;

// ==========================================================================
// DevTools agent transport (Mac → Chromium)
// ==========================================================================

/// Hands a connected, app-authenticated socket fd to the DevTools server,
/// which adopts it as one CDP client connection (the FD-injection transport
/// behind agent access — the browser listens on nothing; the Mac client owns
/// the Unix-domain listener and vets every peer before it gets here).
/// Callable from any thread. The browser ALWAYS takes ownership of `fd`:
/// returns YES when the connection was handed to the DevTools server, NO when
/// the injection transport is not running (early browser startup, before the
/// DevTools server registers) — `fd` is closed either way, never by the caller.
- (BOOL)attachDevToolsConnectionWithFD:(int)fd;

/// Severs every injected CDP connection immediately (the user revoked agent
/// access). Closing the app-side listener stops NEW connections; this cleans
/// up the ones already attached, which then unwind through the DevTools
/// server's normal EOF path. Callable from any thread.
- (void)closeAllDevToolsConnections;

/// The tabs whose agent operating mask the user has taken back. While a tab is
/// in this set the browser refuses drive commands (synthetic input, navigation,
/// file-input population) aimed at it from remote-debugging clients, answering
/// with a protocol error — so a driver cannot decline to honor the takeover the
/// way a cooperative signal would let it. Replaces the whole set; pass an empty
/// array to clear. The Mac client is the source of truth and re-pushes on every
/// change. Must be called on the main thread.
- (void)setUserReclaimedTabs:(NSArray<NSNumber *> *)tabIds;

@optional

/// Only a freshly created Athena host can opt in to normal session
/// persistence, once, on explicit handback to the user.
- (nullable NSDictionary<NSString *, id> *)createAthenaSidebarWithProfileId:(NSString *)profileId
    NS_SWIFT_NAME(createAthenaSidebar(profileId:));
- (nullable NSDictionary<NSString *, id> *)createIncognitoAthenaSidebar
    NS_SWIFT_NAME(createIncognitoAthenaSidebar());
- (BOOL)promoteAthenaSidebarWindow:(int64_t)windowId
    NS_SWIFT_NAME(promoteAthenaSidebar(windowId:));

/// Restarts the existing OS request at its original URL in the selected Profile.
/// A failed switch leaves the current authorization page active.
- (void)switchAuthenticationWindow:(int64_t)windowId
                         toProfile:(NSString *)profileId
                        completion:(void (^)(BOOL switched))completion
    NS_SWIFT_NAME(switchAuthenticationProfile(windowId:profileId:completion:));

/// Phi auth session state changed on the Mac side (login, logout, token
/// renewal completion, reauthentication required). No payload by design:
/// Chromium re-reads the session via GetAuth0AccessTokenSyncly() and
/// reconciles, so redundant or coalesced calls are harmless. Optional so an
/// older framework paired with a newer Mac client degrades to poll-only.
- (void)notifyPhiAuthStateChanged;

/// Read-only status for an already loaded Profile. Missing capability means checking.
- (void)getProfileSyncStatus:(NSString *)profileId
                 completion:(void (^)(NSDictionary<NSString *, id> * _Nullable status,
                                      NSString * _Nullable error))completion
    NS_SWIFT_NAME(getProfileSyncStatus(_:completion:));

// Payload-free ping: profile sync keys became available or changed on the
// Mac side. Chromium re-pulls via getPhiProfileSyncInfo:.
- (void)notifyPhiSyncKeysChanged;

// M4 routing metadata. Empty profileUUID + dataTypeIds requests account catch-up.
// Optional for compatibility with an older polling-only framework.
- (void)notifyPhiSyncInvalidationForAccount:(NSString *)accountId
                              profileUUID:(NSString *)profileUUID
                              dataTypeIds:(NSArray<NSNumber *> *)dataTypeIds
                        excludingClientId:(NSString *)excludingClientId
    NS_SWIFT_NAME(notifyPhiSyncInvalidation(forAccount:profileUUID:dataTypeIds:excludingClientId:));

// Same as above. userInitiated (Sync Now) also retries Chromium sync right
// away instead of waiting out exponential backoff from an earlier failure.
// Optional for compatibility with frameworks that only have the 4-arg form.
- (void)notifyPhiSyncInvalidationForAccount:(NSString *)accountId
                              profileUUID:(NSString *)profileUUID
                              dataTypeIds:(NSArray<NSNumber *> *)dataTypeIds
                        excludingClientId:(NSString *)excludingClientId
                            userInitiated:(BOOL)userInitiated
    NS_SWIFT_NAME(notifyPhiSyncInvalidation(forAccount:profileUUID:dataTypeIds:excludingClientId:userInitiated:));

/// Rounds the corners of `webContent`'s pixels and stacks them among the other
/// web views drawn by the same content surface (chromium ADR 0014): a higher
/// `zOrder` draws above a lower one, and a web view the surface has just
/// attached draws above all the others until this stacks it. The Mac client
/// decides both, as views does for a WebView upstream; Chromium only applies
/// them. Does nothing while `webContent` draws itself, and nothing carries
/// over to a later attach (a cross-window drag, a hosting view installed over
/// mounted web views), so call it again whenever the web view is mounted or
/// laid out below the hosting container. Optional so an older framework
/// without content surfaces ignores it.
- (void)setContentHosting:(id<WebContentWrapper>)webContent
            topLeftRadius:(CGFloat)topLeftRadius
           topRightRadius:(CGFloat)topRightRadius
        bottomRightRadius:(CGFloat)bottomRightRadius
         bottomLeftRadius:(CGFloat)bottomLeftRadius
                   zOrder:(NSInteger)zOrder;

/// As setContentHosting: above, for a web view with no WebContentWrapper,
/// addressed by its NSView instead. Only docked DevTools needs it, as the
/// client gets nothing for it but the NSView in
/// devToolsDidAttachToTab:windowId:devToolsView:. Address every web view that
/// has a wrapper by its wrapper. Optional so an older framework ignores it.
- (void)setContentHostingForWebView:(NSView *)webView
                      topLeftRadius:(CGFloat)topLeftRadius
                     topRightRadius:(CGFloat)topRightRadius
                  bottomRightRadius:(CGFloat)bottomRightRadius
                   bottomLeftRadius:(CGFloat)bottomLeftRadius
                             zOrder:(NSInteger)zOrder
    NS_SWIFT_NAME(setContentHosting(forWebView:topLeftRadius:topRightRadius:bottomRightRadius:bottomLeftRadius:zOrder:));

/// As setContentHosting: above, and also tells where the web view is and the
/// part of it that shows, as views places and clips a WebView upstream: on
/// every layout, including one that moves only an ancestor, which the web
/// view's own views do not see, and to what a sliding panel leaves visible.
/// Both rects are in the window's coordinates, in points, flipped to a
/// top-left origin by the window's height, as Chromium keeps a view's bounds
/// in its window. `clipInWindow` is the part of `frameInWindow` its clipping
/// ancestors leave visible, empty when none is. Optional so an older
/// framework ignores it; call setContentHosting: above when it does.
- (void)setContentHosting:(id<WebContentWrapper>)webContent
            frameInWindow:(NSRect)frameInWindow
             clipInWindow:(NSRect)clipInWindow
            topLeftRadius:(CGFloat)topLeftRadius
           topRightRadius:(CGFloat)topRightRadius
        bottomRightRadius:(CGFloat)bottomRightRadius
         bottomLeftRadius:(CGFloat)bottomLeftRadius
                   zOrder:(NSInteger)zOrder;

/// As setContentHosting:frameInWindow:clipInWindow: above, for a web view
/// addressed by its NSView, as setContentHostingForWebView: is. Optional so
/// an older framework ignores it; call setContentHostingForWebView: when it
/// does.
- (void)setContentHostingForWebView:(NSView *)webView
                      frameInWindow:(NSRect)frameInWindow
                       clipInWindow:(NSRect)clipInWindow
                      topLeftRadius:(CGFloat)topLeftRadius
                     topRightRadius:(CGFloat)topRightRadius
                  bottomRightRadius:(CGFloat)bottomRightRadius
                   bottomLeftRadius:(CGFloat)bottomLeftRadius
                             zOrder:(NSInteger)zOrder
    NS_SWIFT_NAME(setContentHosting(forWebView:frameInWindow:clipInWindow:topLeftRadius:topRightRadius:bottomRightRadius:bottomLeftRadius:zOrder:));

/// Whether this launch was silent: the browser was started with no startup
/// window, as the Phi Chat app's shim and Sentinel start it to show Phi Chat,
/// so the cold-launch restore did not run (chromium ADR 0019). NO for a hidden
/// login-item launch, whose first Dock reopen Chromium restores itself. Fixed
/// for the life of the process. Optional so an older framework reads as not
/// silent. Main thread only.
- (BOOL)isSilentLaunch;

/// Whether `window` is one of Chromium's picture-in-picture windows: a video
/// picture-in-picture window from its first show, or a document
/// picture-in-picture browser window from its creation. Answered by Chromium
/// so the Mac client never guesses from window classes or levels. Cheap
/// enough to call while validating menu items. Optional so an older framework
/// reads as NO, no window being picture-in-picture. Main thread only.
- (BOOL)isPictureInPictureWindow:(NSWindow *)window
    NS_SWIFT_NAME(isPictureInPictureWindow(_:));

/// Appends `url` as a background tab: the window's active tab stays, and the
/// window is not activated. Chromium marks the tab as a link tab before its
/// load starts, as it does a Cmd-clicked link's: a URL rule leaves the load,
/// every server redirect of it and the page's own redirects without a user
/// gesture (location.replace, a meta refresh) in this window, and routes the
/// first other navigation in the tab, such as a click or a typed URL. Used
/// when a pinned tab or Bookmark Tab is separated into a normal tab, so the
/// page the user kept stays in the current Space even when a URL rule matches
/// it. Optional so the client can fall back to an ordinary background tab on
/// an older framework.
- (void)openBackgroundTabBypassingSpaceRoutingWithUrl:(NSString *)url
                                             windowId:(int64_t)windowId;

/// Tab sharing snapshot keys (window-scoped; another profile's session is
/// never included):
///   @"revision"        (NSNumber *, uint64) — increases on every change.
///   @"selectedSession" (NSDictionary *, absent when there is none) — the
///                      latest started getDisplayMedia() session:
///     @"sessionId"        (NSString *)  — opaque; pass back unchanged.
///     @"capturerTabId"    (NSNumber *, int64) — the sharing (meeting) tab.
///     @"capturerWindowId" (NSNumber *, int64) — absent when not in a window.
///     @"surfaceType"      (NSString *)  — @"tab", @"window" or @"screen".
///     @"sharedTabId"      (NSNumber *, int64) — tab surfaces only.
///     @"sharedWindowId"   (NSNumber *, int64) — tab surfaces only.
///     @"state"            (NSString *)  — @"active" or @"switching".
///     @"canSwitch"        (NSNumber *, BOOL) — the session can switch tabs.
/// Switch result keys:
///   @"status" (NSString *) — @"success", @"stale", @"notAllowed", @"failed".
///   @"reason" (NSString *, absent on success) — sessionEnded,
///             selectionChanged, busy, switchingUnsupported, targetUnavailable,
///             profileMismatch, policyBlocked, sourceChangeFailed,
///             handleUnavailable or shutdown.
/// Returns the tab sharing snapshot visible from `windowId`. Main thread.
- (NSDictionary<NSString *, id> *)getTabSharingSnapshotWithWindowId:(int64_t)windowId;

/// Whether `sessionId` can switch its shared tab to `targetTabId` right now.
/// Returns a switch result; @"success" means allowed. Re-checked by
/// -switchSharedTab..., so a stale answer can never bypass a policy.
/// Main thread.
- (NSDictionary<NSString *, id> *)
    getTabSharingSwitchAvailabilityForSessionId:(NSString *)sessionId
                                 targetWindowId:(int64_t)targetWindowId
                                    targetTabId:(int64_t)targetTabId;

/// Replaces the shared tab of `expectedSessionId`, which must still be the
/// latest started session, with `targetTabId` without restarting the share.
/// `completion` runs exactly once on the main thread with a switch result;
/// @"success" means the capture engine finalized the new source.
- (void)switchSharedTabWithExpectedSessionId:(NSString *)expectedSessionId
                              targetWindowId:(int64_t)targetWindowId
                                 targetTabId:(int64_t)targetTabId
                                  completion:(void (^)(NSDictionary<NSString *, id> *result))completion;

@end

typedef NS_ENUM(NSInteger, PhiMediaControlAction) {
  PhiMediaControlActionPlay,
  PhiMediaControlActionPause,
  PhiMediaControlActionSeekTo,
  PhiMediaControlActionEnterPictureInPicture,
  PhiMediaControlActionExitPictureInPicture,
  PhiMediaControlActionPreviousTrack,
  PhiMediaControlActionNextTrack,
};

/// All access is on Chromium's UI/main thread. One observer per controller.
/// Snapshot schema and migration notes: docs/adr/phi-native-media-controls.md.
@protocol PhiMediaControls <NSObject>
/// Replaces the observer and immediately sends the current state (possibly nil).
/// Capture the consumer weakly; this controller retains the block until stopped.
- (void)startObserving:(void (^)(NSDictionary<NSString*, id>* _Nullable))observer;
/// Detaches the MediaSession observer and invalidates outstanding tokens.
/// Does not change playback or close picture-in-picture.
- (void)stopObserving;
/// Fresh position/state while observing; nil without a controllable session.
- (nullable NSDictionary<NSString*, id>*)snapshot;
/// YES means dispatched, not that the page accepted or completed the action.
/// seconds is used only for SeekTo. Unsupported and stale actions return NO.
- (BOOL)performAction:(PhiMediaControlAction)action
       expectedToken:(NSString*)expectedToken
             seconds:(double)seconds;
/// Reads the sole player's element volume once and publishes it asynchronously.
/// Snapshots only return the cached volume; they never query the renderer.
- (BOOL)readVolumeWithExpectedToken:(NSString*)expectedToken
    NS_SWIFT_NAME(readVolume(expectedToken:));
/// Sets the element volume and publishes the applied value asynchronously.
/// Finite values clamp to [0, 1]; unsupported/stale requests return NO.
- (BOOL)setVolume:(double)volume expectedToken:(NSString*)expectedToken;
/// Sets tab mute; the session and element volume are kept.
/// Unsupported and stale requests return NO.
- (BOOL)setMuted:(BOOL)muted expectedToken:(NSString*)expectedToken;
@end

/// One entry of a tab's Back or Forward list.
@protocol PhiNavigationHistoryEntry <NSObject>
/// Identifies the entry within its tab; stays valid while the entry exists.
@property (nonatomic, assign, readonly) NSInteger uniqueId;
@property (nonatomic, copy, readonly) NSString *url;
/// The page title, or the URL when the page has none.
@property (nonatomic, copy, readonly) NSString *title;
@end

@protocol WebContentWrapper <NSObject>

/// Lazily created, scoped exclusively to this wrapper's WebContents.
@property(nonatomic, strong, readonly) id<PhiMediaControls> mediaControls;

@property(nonatomic, weak, readonly, nullable) NSView *nativeView;
@property(nonatomic, assign, readonly) BOOL isLoading;
@property(nonatomic, assign, readonly) PhiTabLoadingState loadingState;
@property(nonatomic, assign, readonly) BOOL isFocused;
@property(nonatomic, assign, readonly) CGFloat loadProgress;
@property(nonatomic, copy, readonly, nullable) NSString *favIconURL;
@property(nonatomic, copy, readonly, nullable) NSData *favIconData;
@property(nonatomic, assign, readonly) NSInteger favIconRevision;
@property(nonatomic, assign, readonly) BOOL canGoBack;
@property(nonatomic, assign, readonly) BOOL canGoForward;
@property(nonatomic, copy, readonly, nullable) NSString *title;
@property(nonatomic, copy, readonly, nullable) NSString *urlString;
@property(nonatomic, copy, readonly, nullable)
    NSDictionary<NSString*, id>* securityInfo;
@property(nonatomic, assign, readonly) BOOL isCurrentlyAudible;
@property(nonatomic, assign, readonly) BOOL isAudioMuted;
@property(nonatomic, assign, readonly) BOOL isCapturingAudio;
@property(nonatomic, assign, readonly) BOOL isCapturingVideo;
@property(nonatomic, assign, readonly) BOOL isCapturingWindow;
@property(nonatomic, assign, readonly) BOOL isCapturingDisplay;
@property(nonatomic, assign, readonly) BOOL isCapturingTab;
@property(nonatomic, assign, readonly) BOOL isBeingMirrored;
@property(nonatomic, assign, readonly) BOOL isSharingScreen;
@property(nonatomic, assign, readonly) BOOL isInContentFullscreen;

/// YES after Chromium has discarded this tab's renderer-backed page to
/// reclaim memory. KVO-observable; returns to NO when the tab starts loading
/// again.
@property(nonatomic, assign, readonly) BOOL isDiscarded;

/// YES while this tab holds navigation history it has not loaded yet — a tab
/// restored from the previous session or duplicated from another tab, plus any
/// tab Chromium has discarded. Phi never loads a restored background tab on
/// its own, so for most restored tabs this is a steady state rather than a
/// transient one. The Chromium side calls this a *dormant* tab; see
/// `docs/adr/0009-dormant-restored-tabs.md` in the Chromium repo.
/// KVO-observable, cleared when the tab starts loading. `isDiscarded` is the
/// narrower flag, and the two only differ before that first load: unloaded
/// without discarded is a tab that has never been loaded in this session.
/// Afterwards they track each other.
@property(nonatomic, assign, readonly) BOOL isUnloaded;

/// Chromium's native verdict on whether this tab's page is a distillable
/// article — upstream DOM Distiller's AdaBoost model over features Blink
/// computes during layout, delivered after parse and again after load, so
/// reading it costs nothing and no script is injected. Positive-only for
/// Reader View: upstream suppresses short articles and non-HTTPS pages, so
/// NO means "no native verdict", never "not readable" — the extraction
/// probe stays the authority on that side. Reset to NO when a new page
/// commits; a same-document (SPA) navigation keeps the last verdict.
@property(nonatomic, assign, readonly) BOOL isDistillable;

/// The representative color of the page's top visual region, computed by
/// Phi's main-frame JavaScript detector. KVO-observable. Nil before the script
/// reports a color, after a navigation commits an error page or a document the
/// script does not run on (such as chrome:// and view-source pages), or
/// renderer loss. Any other cross-document navigation keeps the previous color
/// until the new document reports, and drops it if no report arrives within 3
/// seconds.
@property(nonatomic, strong, readonly, nullable) NSColor* pageColor;

/// Whether the page shows only a light appearance: its root or body paints a
/// light background, or, with no background of its own, it uses neither a dark
/// color scheme nor light text. Meaningful while the page is asked to prefer
/// dark. `completion` runs on the main thread with NO when the page is gone.
- (void)checkPageLacksDarkAppearanceWithCompletion:
    (void (^)(BOOL lacksDarkAppearance))completion;

/// Whether Adaptive Dark Mode is darkening the page right now: NO for a page
/// with a dark appearance of its own, or one that opts out. `completion` runs
/// on the main thread with NO when the page is gone.
- (void)checkPageIsDarkenedWithCompletion:
    (void (^)(BOOL isDarkened))completion;

/// DevTools page target id for this tab, or nil when the contents are gone.
/// Lets the app open its own CDP session on the tab through the FD-injection
/// transport (`AppDevToolsPageSession`) — the app is the client, no listener
/// and no consent prompt. Reader View uses it to run extraction inside the
/// page; the credential autofill path takes the same id from its caller.
/// Creating the agent host does not attach a debugger or show any UI.
@property(nonatomic, copy, readonly, nullable) NSString* devToolsTargetId;

/// Captures an accessibility snapshot of this tab and returns it as
/// `{ rootId, nodes: [ { id, role, name, level, url, children } ], pageCount,
/// complete }`, or nil when nothing could be captured.
///
/// Exists because the PDF plugin's subtree is unreachable any other way: it is
/// only populated once the BROWSER pushes an AXMode containing kWebContents,
/// which neither CDP's accessibility domain nor RequestAXTreeSnapshot does.
/// Accessibility is enabled for the capture only and released immediately
/// after; no screen reader is involved and no platform AT is enabled.
///
/// The plugin builds its tree page by page, so a long document would otherwise
/// block the caller for seconds. `minimumPages` returns early once that many
/// pages exist — pass 0 to wait for the whole document. `complete` reports
/// whether the tree had stopped growing, so the caller knows to ask again.
/// `timeoutMs` bounds the wait; pass 0 for the default. `completion` always
/// runs, on the main thread.
- (void)requestAccessibilityTreeSnapshotWithMinimumPages:(NSInteger)minimumPages
                                               timeoutMs:(NSInteger)timeoutMs
                                              completion:
    (void (^)(NSDictionary<NSString*, id>* _Nullable snapshot))completion;

- (void)close;
- (void)reload;
- (void)reloadBypassingCache;
/// As Chrome's "Empty Cache and Hard Reload": empties the profile's whole HTTP
/// cache, not only this site's, then reloads bypassing the cache.
- (void)reloadClearingCache;
/// Whether a DevTools window, docked or undocked, inspects this tab.
@property(nonatomic, readonly) BOOL isDevToolsOpen;
- (void)goBack;
- (void)goForward;
/// Opens a copy of this tab, history included, in a new tab and goes back (or
/// forward) there. `foreground` activates the new tab.
- (void)goBackInNewTabInForeground:(BOOL)foreground
    NS_SWIFT_NAME(goBackInNewTab(foreground:));
- (void)goForwardInNewTabInForeground:(BOOL)foreground
    NS_SWIFT_NAME(goForwardInNewTab(foreground:));
/// The entries before (or after) the current one, nearest first, at most as
/// many as Chrome lists for a right-click on Back/Forward.
- (NSArray<id<PhiNavigationHistoryEntry>> *)navigationHistoryEntriesForward:(BOOL)forward
    NS_SWIFT_NAME(navigationHistoryEntries(forward:));
/// Goes to an entry from navigationHistoryEntriesForward:; does nothing once
/// the entry is gone.
- (void)goToNavigationHistoryEntry:(NSInteger)uniqueId
    NS_SWIFT_NAME(goToNavigationHistoryEntry(uniqueId:));
/// As goToNavigationHistoryEntry:, in a copy of this tab opened in a new tab.
- (void)goToNavigationHistoryEntryInNewTab:(NSInteger)uniqueId
                                foreground:(BOOL)foreground
    NS_SWIFT_NAME(goToNavigationHistoryEntryInNewTab(uniqueId:foreground:));
- (void)stopLoading;
- (void)navigateToURL:(NSString *)urlString;
/// navigateToURL for a bound tab (Pinned tab, Bookmark Tab): the load stays in
/// this tab even when `urlString` is on another site, where a bound tab's
/// cross-site navigation is otherwise re-opened as a Peek or a new tab. The
/// tab's binding is not touched. Covers this one load only, and only when the
/// request starts at `urlString`; a later redirect or script jump is re-opened
/// as usual.
- (void)navigateInPlaceToURL:(NSString *)urlString;
- (void)setAsActiveTab;
- (void)moveSelfToIndex:(NSInteger)newIndex selectAfterMove:(BOOL)selectAfterMove;
- (void)moveSelfToNewWindow:(BOOL)activateNewWindow;
- (void)moveSelfToWindow:(int64_t)targetWindowId atIndex:(NSInteger)insertIndex;

/// Cross-window: move this tab to `targetWindowId`, inserting it
/// immediately before `anchorTabId` and joining `targetGroupTokenHex`.
- (void)moveSelfToWindow:(int64_t)targetWindowId
   andAddToGroupTokenHex:(NSString *)targetGroupTokenHex
             beforeTabId:(int64_t)anchorTabId;

/// Cross-window: same as above but inserts after `anchorTabId`.
- (void)moveSelfToWindow:(int64_t)targetWindowId
   andAddToGroupTokenHex:(NSString *)targetGroupTokenHex
              afterTabId:(int64_t)anchorTabId;

/// Split-aware tear-off: when the receiver belongs to a split, move EVERY pane
/// of the split (preserving layout and shares) into a new window as a single
/// user-visible operation. The move is not transactional — the source split is
/// dissolved, the panes are detached, a new window is created, and the tabs
/// are re-inserted and re-grouped; observers see those intermediate states.
/// When the receiver is not in a split, behaves identically to moveSelfToNewWindow:.
- (void)moveSplitToNewWindow:(BOOL)activateNewWindow;
/// Split-aware cross-window move: when the receiver belongs to a split, move
/// EVERY pane of the split into the target window starting at insertIndex,
/// preserving layout and shares. Same intermediate-state caveat as
/// moveSplitToNewWindow:. When not in a split, behaves identically to
/// moveSelfToWindow:atIndex:.
- (void)moveSplitToWindow:(int64_t)targetWindowId atIndex:(NSInteger)insertIndex;
- (void)updateTabCustomValue:(NSString *)customValue;
/// The name the user gave this tab, shown in place of the page title. Chromium
/// keeps it with the session and the tab's recently-closed entry and hands it
/// back as `customTitle` in the newTabCreatedWithInfo payload. An empty string
/// clears it.
- (void)updateTabCustomTitle:(NSString *)title;
/// The icon the user gave this tab, an IconPicker storage value shown in place
/// of the favicon. Kept and handed back as `customIcon` like
/// updateTabCustomTitle:. An empty string clears it.
- (void)updateTabCustomIcon:(NSString *)icon;
/// Marks/unmarks this tab as the Mac client's floating Peek surface.
/// While marked, Chromium suppresses link-open surfaces that assume a
/// normally hosted pane (split view via context menu or Option-click,
/// nested Peek). Callers must guard with respondsToSelector: (skew).
- (void)updateIsPeekSurface:(BOOL)isPeekSurface;
/// Tells Chromium whether the Peek panel shows this tab's page right now.
/// The peek tab is never strip-active (its opener is), so while presented
/// Chromium's page commands — Reload, Stop, Zoom, Print, Save Page, View
/// Source, DevTools, Find — act on it instead of the active tab. Hidden
/// peeks of unfocused openers stay marked as peek surfaces but are not
/// presented. Callers must guard with respondsToSelector: (skew).
- (void)updateIsPeekPresented:(BOOL)presented;
- (void)focus;
- (void)restoreFocus;
- (void)updateSecurityState:(NSDictionary *)securityState;
- (void)setAudioMuted:(BOOL)muted;
- (void)toggleAudioMuted;
- (void)muteAudio;
- (void)unmuteAudio;

@optional
/// Whether Chromium keeps this tab loaded. While YES, Memory Saver and
/// memory-pressure unloading skip the tab; an extension's explicit
/// chrome.tabs.discard and the unload of a frozen page whose memory keeps
/// growing still go through. Every new WebContents starts at NO and the value
/// is not saved with the session, so the client pushes it whenever it binds a
/// wrapper and whenever the value changes. The Mac client is the only writer.
/// Optional so a newer client keeps working with an older framework.
- (void)setPhiKeepLoaded:(BOOL)keepLoaded;
/// Whether this tab is bound in a way its custom value cannot carry: today a
/// pane of an open Split Bookmark. While YES, Space URL rules leave every
/// navigation inside the tab in place, as they do for a pinned tab or
/// Bookmark Tab; nothing else treats it as bound, so its cross-site
/// navigations still load in it. Every new WebContents starts at NO and the
/// value is not saved with the session, so the client pushes it again when it
/// binds a restored split. The Mac client is the only writer. Optional so a
/// newer client keeps working with an older framework.
- (void)setPhiBoundTab:(BOOL)bound;
@end

@protocol BookmarkWrapper <NSObject>
@property(nonatomic, copy, readonly, nullable) NSString *title;
@property(nonatomic, copy, readonly, nullable) NSString *urlString;
@property(nonatomic, copy, readonly, nullable) NSString *favIconURL;
@property(nonatomic, assign, readonly) NSInteger guid;
@property(nonatomic, assign, readonly) BOOL isFolder;
@property(nonatomic, assign, readonly) NSInteger indexInParent;
@property(nonatomic, copy, readonly) NSArray<id<BookmarkWrapper>> *children;
@end

/// Protocol for download item metadata wrapper
/// Provides read-only access to download item information
@protocol DownloadItemWrapper <NSObject>

// Identification
@property(nonatomic, copy, readonly) NSString *guid;
/// Owning regular profile basename (or the Incognito Space wire ID).
@property(nonatomic, copy, readonly) NSString *profileId;
@property(nonatomic, assign, readonly) BOOL isOffTheRecord;
@property(nonatomic, copy, readonly) NSString *url;
@property(nonatomic, copy, readonly) NSString *mimeType;

// Progress info
@property(nonatomic, assign, readonly) NSInteger state;  // DownloadItem::DownloadState (0=IN_PROGRESS, 1=COMPLETE, 2=CANCELLED, 3=INTERRUPTED)
@property(nonatomic, assign, readonly) int64_t totalBytes;
@property(nonatomic, assign, readonly) int64_t receivedBytes;
@property(nonatomic, assign, readonly) NSInteger percentComplete;  // -1 if unknown
@property(nonatomic, assign, readonly) int64_t currentSpeed;  // bytes per second

// Time info
@property(nonatomic, assign, readonly) int64_t startTime;  // milliseconds since epoch
@property(nonatomic, assign, readonly) int64_t endTime;    // milliseconds since epoch, 0 if not complete

// File operation capabilities
@property(nonatomic, assign, readonly) BOOL canShowInFolder;
@property(nonatomic, assign, readonly) BOOL canOpenDownload;
@property(nonatomic, assign, readonly) BOOL fileExternallyRemoved;
@property(nonatomic, assign, readonly) BOOL shouldOpenFileBasedOnExtension;

// Download control capabilities
@property(nonatomic, assign, readonly) BOOL canResume;
@property(nonatomic, assign, readonly) BOOL isPaused;
@property(nonatomic, assign, readonly) BOOL isDone;
@property(nonatomic, assign, readonly) BOOL isTemporary;

// Safety state
@property(nonatomic, assign, readonly) BOOL isDangerous;
@property(nonatomic, assign, readonly) NSInteger dangerType;
@property(nonatomic, assign, readonly) BOOL isInsecure;
@property(nonatomic, assign, readonly) NSInteger insecureDownloadStatus;

// Progress state
@property(nonatomic, assign, readonly) BOOL allDataSaved;
@property(nonatomic, assign, readonly) BOOL totalBytesKnown;

// Special types
@property(nonatomic, assign, readonly) BOOL isSavePackageDownload;

// Download metadata
@property(nonatomic, assign, readonly) NSInteger downloadSource;
@property(nonatomic, copy, readonly) NSString *remoteAddress;

// File paths and names
@property(nonatomic, copy, readonly) NSString *targetFilePath;
@property(nonatomic, copy, readonly) NSString *fileNameToReportUser;
@property(nonatomic, copy, readonly) NSString *currentPath;

/// Convert to NSDictionary for JSON serialization
- (NSDictionary *)toDictionary;

@end

NS_ASSUME_NONNULL_END
#endif /* PhiChromiumBridgeHeader_h */
