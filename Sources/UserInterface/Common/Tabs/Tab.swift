// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Combine
import Security

/// Tracks whether focus is in web content or the AI Chat sidebar.
enum FocusTarget {
    case webContent
    case aiChat
}

protocol WebContentRepresentable {
    var url: String? { get }
    var webContentWrapper: (WebContentWrapper & NSObject)? { get }
}

struct TabSecurityInfo {
    let isSecure: Bool?  // nil for not fully secure
    let certificates: [SecCertificate]
    let raw: [String: Any]

    var locationOrigin: String? {
        raw["committedOrigin"] as? String
    }

    init(isSecure: Bool, certificates: [SecCertificate], raw: [String: Any]) {
        self.isSecure = isSecure
        self.certificates = certificates
        self.raw = raw
    }

    static let empty = TabSecurityInfo(isSecure: false, certificates: [], raw: [:])

    init(dictionary: [String: Any]?) {
        let dict = dictionary ?? [:]
        let securityLevel = dict["securityLevel"] as? Int ?? 0
        let hasCertificate = dict["hasCertificate"] as? Bool ?? false
        if securityLevel == 0 {
            self.isSecure = nil
        } else {
            self.isSecure = (securityLevel == 3) && hasCertificate
        }
        self.certificates = Self.makeCertificates(from: dict["certificateChainBase64"])
        self.raw = dict
    }

    private static func makeCertificates(from value: Any?) -> [SecCertificate] {
        guard let base64Chain = value as? [String] else {
            return []
        }
        return base64Chain.compactMap { base64 in
            guard let der = Data(base64Encoded: base64) else {
                return nil
            }
            return SecCertificateCreateWithData(nil, der as CFData)
        }
    }
}

class Tab: WebContentRepresentable {
    private(set) var index: Int = 0
    @Published var isActive: Bool = false
    @Published private(set) var faviconUrl: String?
    @Published private(set) var cachedFaviconData: Data?
    @Published private(set) var liveFaviconData: Data?
    @Published private(set) var liveFaviconRevision: Int = 0
    @Published private(set) var hasWebContent = false
    @Published private(set) var isDiscarded = false
    @Published private(set) var isUnloaded = false
    @Published private(set) var pageColor: NSColor?
    @Published private(set) var adaptiveDarkMode: AdaptiveDarkModePageState = .inactive {
        didSet {
            if adaptiveDarkMode == .inactive { endAdaptiveDarkModeAnnouncement() }
        }
    }
    /// For a few seconds after the tab's page is first darkened, the address
    /// bar shows the dark mode button and says so in place of the URL.
    @Published private(set) var isAnnouncingAdaptiveDarkMode = false
    private var hasAnnouncedAdaptiveDarkMode = false
    private var adaptiveDarkModeAnnouncementEnd: DispatchWorkItem?
    @Published private(set) var isLoading = false
    @Published private(set) var loadingProgress: CGFloat = 1
    @Published private(set) var canGoBack: Bool = false
    @Published private(set) var canGoForward: Bool = false
    @Published private(set) var isCurrentlyAudible: Bool = false
    @Published private(set) var isAudioMuted: Bool = false
    @Published private(set) var isMediaSessionMuted: Bool = false
    var isMuted: Bool { isAudioMuted || isMediaSessionMuted }
    var audioMutePublisher: AnyPublisher<Bool, Never> {
        $isAudioMuted.combineLatest($isMediaSessionMuted)
            .map { $0 || $1 }.removeDuplicates().eraseToAnyPublisher()
    }
    @Published private(set) var isCapturingAudio: Bool = false
    @Published private(set) var isCapturingVideo: Bool = false
    @Published private(set) var isCapturingWindow: Bool = false
    @Published private(set) var isCapturingDisplay: Bool = false
    @Published private(set) var isCapturingTab: Bool = false
    @Published private(set) var isBeingMirrored: Bool = false
    @Published private(set) var isSharingScreen: Bool = false
    /// Whether this tab is currently in HTML5 content fullscreen. Driven by
    /// the bridge event `tabContentFullscreenChanged`. The container view
    /// controller subscribes to this to re-parent `hostView` on/off the
    /// window's top-level overlay layer.
    @Published var isInContentFullscreen: Bool = false
    @Published var isPinned = false {
        didSet { pushKeepLoaded() }
    }
    /// Hex token of the Chromium tab group this tab belongs to, or nil when
    /// the tab is ungrouped. Mirrors `chrome.tabGroups` membership; updated
    /// by `BrowserState.handleTabJoinedGroup` / `handleTabLeftGroup`.
    @Published var groupToken: String?
    @Published var title: String = ""
    /// When the wrapper last reported a title (uptime nanoseconds, 0 before
    /// its first report). See `takePageTitle(_:sentAt:)`.
    private var wrapperTitleReportedAt: UInt64 = 0
    @Published var url: String?
    @Published private(set) var securityInfo: TabSecurityInfo = .empty
    
    /// Per-tab AI Chat sidebar collapsed state.
    @Published var aiChatCollapsed: Bool = true
    @Published var aiChatEnabled: Bool = false
    /// The AI Chat panel this tab had when it was closed, handed back with the
    /// tab undo close restored; consumed when the tab arrives.
    var restoredAIChatPanel: AIChatPanelRecord?

    /// Whether Sidecar has completed at least one response for this tab.
    @Published var hasPairedChat: Bool = false
    /// Whether Sidecar has submitted or streamed a response for the current chat.
    @Published var hasStartedChatGeneration: Bool = false
    /// Whether Sidecar is submitting or streaming a response for this tab.
    @Published var isPairedChatGenerating: Bool = false

    /// Native renderer crash-page state, set by `PhiChromiumCoordinator` from
    /// the `showCrashPage` bridge event and cleared on teardown. Non-nil drives
    /// the content host to show the crash view in place of the dead web content
    /// (the tab's `webContentView` is intentionally NOT niled on crash).
    @Published var crashState: CrashPageData?

    /// Whether the address bar should draw its reader button for this tab.
    ///
    /// Two positive signals feed it — Chromium's distillability verdict
    /// (`isDistillable` sink in `setupObservers`) and the Reader extension's
    /// in-page probe push (`noteExtensionReaderOfferable`); a navigation
    /// re-judge (`refreshReaderOfferability`) is what turns it off again.
    /// Deliberately only the button reads this: the View menu, the shortcut,
    /// and the page context menu offer the reader regardless, so a page this
    /// misjudges still opens through any of them.
    @Published private(set) var isReaderOfferable: Bool = false

    /// Whether the Phi Reader extension's surface is showing in this tab.
    ///
    /// The extension reports it over the bridge (`reader.state`) when its
    /// reader page mounts in the tab or the tab navigates away from it, and
    /// `BrowserState.toggleReaderView` reads it to decide between
    /// `reader.open` and `reader.close`.
    @Published var extensionReaderActive: Bool = false

    /// The URL the reader extension's probe last judged offerable. Held so
    /// `refreshReaderOfferability` cannot rescind the grant while the tab is
    /// still on that document: the refresh races the extension's push (a
    /// slow page drops `isLoading` after the probe has already reported),
    /// and without this a page the probe accepted but Chromium's model
    /// declined — a link-digest article, say — went dark again.
    private var extensionOfferedURLString: String?

    /// Marks the tab offerable on the reader extension's probe verdict.
    ///
    /// Positive-only, mirroring the native distillability sink: the
    /// extension's YES lights the button, and its NO is "no verdict", never a
    /// rescission — the native signals keep their own say.
    func noteExtensionReaderOfferable(forURLString urlString: String?) {
        extensionOfferedURLString = urlString
        guard !isReaderOfferable else { return }
        isReaderOfferable = true
    }

    /// Use native NTP rendering when the tab URL is an NTP URL.
    /// Only ever set for off-the-record tabs (see
    /// `BrowserState.consumePendingNativeNTP`). The flag is set after the
    /// title binding's initial emission, so re-derive the placeholder title
    /// on the flip — without this the sidebar keeps the raw
    /// "chrome://newtab/" Chromium reported before the mark arrived.
    var usesNativeNTP: Bool = false {
        didSet {
            guard usesNativeNTP, !oldValue else { return }
            applyIncognitoNTPTitleIfUntitled()
        }
    }

    /// Whether this tab is currently rendered by the native NTP view (rather
    /// than Chromium's WebContents). Mirrored from `WebContentViewController.contentMode`
    /// so consumers outside the view controller (e.g. key-event dispatch) can
    /// reliably tell that no WebContents is visible.
    var isShowingNativeNTP: Bool = false

    // =========================================================================
    // DevTools embedding state
    // =========================================================================

    /// Whether a docked DevTools is currently attached to this tab.
    var devToolsAttached: Bool = false
    /// The DevTools NSView (owned by Chromium, we just hold a reference).
    var devToolsView: NSView?
    /// Last known inspected page bounds (for restoring on tab switch).
    var inspectedPageBounds: CGRect?
    /// Whether the inspected content should be hidden (e.g. device emulation fullscreen).
    var hideInspectedContents: Bool = false

    /// Last known focus target used when restoring tab focus.
    var lastFocusTarget: FocusTarget? = .webContent
    
    /// Called when the tab's web content becomes focused.
    var onFocusGained: (() -> Void)?
    
    @Published private(set) var webContentWrapper: (WebContentWrapper & NSObject)?
    private var wantsTransparentChatCanvas = false
    private var chatCanvas: EmbeddedChatCanvas?
    let parent: Tab? = nil
    let subTabs: [Tab] = []
    var guid: Int
    var guidInLocalDB: String? = nil
    /// Stable logical identity retained when a pinned record is copied to a
    /// different scope and receives a new physical database guid.
    var pinnedLineageId: String?
    /// An IconPicker storage value shown in place of the favicon: a pinned
    /// record's saved icon, or one the user gave the tab. Chromium keeps a
    /// copy with the tab's session, like `storedTitle`.
    @Published var customIcon: String? {
        didSet {
            guard customIcon != oldValue, !isSavedRecord else { return }
            webContentWrapper?.updateTabCustomIcon(customIcon ?? "")
        }
    }
    var iconPopover: NSPopover?
    var profileId: String?
    /// Whether a profile-scoped repository result can update this tab's
    /// persisted favicon snapshot. App-scoped pinned rows have no profile
    /// owner, so their profile-specific fallback remains display-only.
    var allowsProfileScopedFaviconPersistence = true
    var windowId: Int = 0
    /// The Space whose sidebar or strip the last context menu for this tab was
    /// opened from; its actions run against it (see `Tab+Sidebar`). Pinned
    /// records carry no `windowId`, and the key window's Space is not the
    /// right-clicked one when the click lands in another window.
    weak var contextMenuOwnerState: BrowserState?
    weak var contextMenuAnchorView: NSView?
    var isOpenned = true
    /// A saved or user-given title that bypasses title KVO from
    /// `webContentWrapper`. Chromium keeps a copy with the tab's session, so
    /// a renamed tab keeps its name across restore and undo close.
    var storedTitle: String? {
        didSet {
            guard storedTitle != oldValue, !isSavedRecord else { return }
            webContentWrapper?.updateTabCustomTitle(storedTitle ?? "")
        }
    }
    /// Built from a saved row, such as a pinned record. It can share its live
    /// tab's wrapper but keeps its saved title and icon to itself: Chromium
    /// holds only the names and icons given to the live tab.
    private(set) var isSavedRecord = false
    /// The view showing this tab, in the sidebar or the tab bar, shows its
    /// inline rename field.
    @Published var isEditingTitle = false
    /// Original URL persisted in the database for pinned tabs, immune to navigation KVO.
    var pinnedUrl: String?
    /// Locally replaced saved URLs awaiting store publication, in write order.
    var pendingSavedURLReplacements: [String] = []
    /// Creation date persisted on the pinned-tab record, exported as
    /// ADD_DATE by the Netscape bookmark HTML export. nil for tabs not
    /// built from a pinned record.
    var pinnedCreatedDate: Date?
    var lastSeen: Date?
    /// guid of the pinned-tab record that forms the other half of a pinned
    /// split. Mirrors `TabDataModel.splitPartnerGuid` for the in-memory copy
    /// of pinned-tab record-Tabs so the sidebar can detect the pair without a
    /// live `SplitGroup`. nil for non-split pinned tabs and for live Chromium
    /// tabs that aren't bound to a pinned record.
    var splitPartnerGuid: String?
    /// guid of every pinned-tab record of a pinned split of three or four
    /// panes, this one included. Mirrors `TabDataModel.splitPaneGuids`. Empty
    /// for a solo pin and for a pair, which `splitPartnerGuid` links.
    var splitPaneGuids: [String] = []
    /// Persisted layout for a pinned split. Nil for ordinary pinned tabs;
    /// legacy paired rows without a value are interpreted as side-by-side.
    var splitLayout: SplitLayout?
    // The Chromium tab, its driver and its order survive a sidebar loan.
    // Only the local visual projection excludes the lent tab.
    var isLentToAthena = false
    var webContentView: NSView? { webContentWrapper?.nativeView }
    
    private var cancellables = Set<AnyCancellable>()
    private var faviconSnapshotUpdater: ((Data, String) -> Void)?
    /// Held apart from `cancellables`, which `setupObservers` clears wholesale
    /// on every wrapper swap; this pipeline watches the tab's own published
    /// state and must outlive the wrapper bindings.
    private var readerOfferabilityTrigger: AnyCancellable?
    private var aiOutputNavigationTrigger: AnyCancellable?
    private static let isUnloadedSelector = NSSelectorFromString("isUnloaded")
    private static let pageColorSelector = NSSelectorFromString("pageColor")
    
    init(guid: Int = UUID().hashValue,
         url: String?,
         isActive: Bool,
         index: Int,
         title: String? = "",
         webContentView: (WebContentWrapper & NSObject)? = nil,
         customGuid: String? = nil,
         windowId: Int = 0,
         profileId: String? = nil,
         faviconData: Data? = nil) {
        self.guid = guid
        self.url = url
        self.isActive = isActive
        self.index = index
        self.title = title ?? ""
        self.webContentWrapper = webContentView
        self.guidInLocalDB = customGuid
        self.windowId = windowId
        self.profileId = profileId
        self.cachedFaviconData = faviconData
        setupObservers(for: webContentView)
        setupReaderOfferabilityTrigger()
        setupAIOutputNavigationTrigger()
    }

    /// Re-judges the reader button whenever the page plausibly changed: a
    /// load finishing, or the URL moving without one (an SPA navigation).
    /// Debounced so a redirect chain judges once, at its destination.
    private func setupReaderOfferabilityTrigger() {
        readerOfferabilityTrigger = Publishers.Merge(
            $isLoading.removeDuplicates().filter { !$0 }.map { _ in () },
            $url.removeDuplicates().map { _ in () }
        )
        .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
        .sink { [weak self] in
            self?.refreshReaderOfferability()
        }
    }

    /// NTP hosts Sidecar in the content tab itself. Navigating away destroys
    /// that Sidecar without closing a hidden AI Chat tab, so clear its badge
    /// state when the tab leaves the NTP document.
    private func setupAIOutputNavigationTrigger() {
        aiOutputNavigationTrigger = $url
            .removeDuplicates()
            .scan((previous: String?.none, current: String?.none)) { transition, current in
                (previous: transition.current, current: current)
            }
            .dropFirst()
            .sink { [weak self] transition in
                guard let self,
                      transition.previous?.isNTP == true,
                      transition.current?.isNTP != true else { return }
                let tabId = self.guid
                let windowId = self.windowId
                Task { @MainActor in
                    SidecarAIOutputStateStore.shared.removeConversation(
                        boundTo: tabId,
                        windowId: windowId
                    )
                }
            }
    }

    /// Re-judges the button from the signals in hand: the URL gate and
    /// Chromium's distillability verdict. The heavier judgement — Phi's
    /// readerable probe and the site rules — lives in the Reader extension,
    /// which pushes its positive verdicts over the bridge
    /// (`noteExtensionReaderOfferable`); this reset is what turns the button
    /// off again when the tab navigates somewhere unreadable.
    private func refreshReaderOfferability() {
        isReaderOfferable =
            ReaderExtractionService.canOfferReader(forURLString: url)
            && (webContentWrapper?.isDistillable == true
                || (extensionOfferedURLString != nil
                    && extensionOfferedURLString == url))
    }
    
    private func observeAdaptiveDarkMode() {
        $url.removeDuplicates()
            .sink { [weak self] url in
                guard let self, let site = self.adaptiveDarkMode.site,
                      url.flatMap(AdaptiveDarkModePreference.site(forURL:)) != site else { return }
                self.adaptiveDarkMode = .inactive
            }
            .store(in: &cancellables)

        // The delay lets Chromium apply a changed setting or appearance to the
        // page before it is checked.
        Publishers.MergeMany(
            $isLoading.removeDuplicates().filter { !$0 }.map { _ in () }.eraseToAnyPublisher(),
            $isActive.removeDuplicates().filter { $0 }.map { _ in () }.eraseToAnyPublisher(),
            $pageColor.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: AdaptiveDarkModePreference.didChange)
                .map { _ in () }.eraseToAnyPublisher(),
            NSApplication.shared.publisher(for: \.effectiveAppearance).map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.refreshAdaptiveDarkMode() }
        .store(in: &cancellables)
    }

    private func refreshAdaptiveDarkMode() {
        guard isActive else { return }
        guard let wrapper = webContentWrapper,
              NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
              let site = url.flatMap(AdaptiveDarkModePreference.site(forURL:)) else {
            adaptiveDarkMode = .inactive
            return
        }
        // A page turned off for its site keeps the button to turn it back on,
        // only while Adaptive Tint is on for other websites.
        guard AdaptiveDarkModePreference.isEnabled(forSite: site) else {
            let canTurnBackOn = AdaptiveDarkModePreference.isEnabled && adaptiveDarkMode.site == site
            adaptiveDarkMode = canTurnBackOn ? .turnedOff(site: site) : .inactive
            return
        }
        wrapper.checkPageIsDarkened { [weak self, weak wrapper] isDarkened in
            guard let self, let wrapper, self.webContentWrapper === wrapper,
                  self.url.flatMap(AdaptiveDarkModePreference.site(forURL:)) == site,
                  AdaptiveDarkModePreference.isEnabled(forSite: site) else { return }
            self.adaptiveDarkMode = isDarkened ? .darkened(site: site) : .inactive
            if isDarkened { self.announceAdaptiveDarkMode() }
        }
    }

    private func announceAdaptiveDarkMode() {
        guard !hasAnnouncedAdaptiveDarkMode else { return }
        hasAnnouncedAdaptiveDarkMode = true
        isAnnouncingAdaptiveDarkMode = true
        let end = DispatchWorkItem { [weak self] in self?.endAdaptiveDarkModeAnnouncement() }
        adaptiveDarkModeAnnouncementEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: end)
    }

    private func endAdaptiveDarkModeAnnouncement() {
        adaptiveDarkModeAnnouncementEnd?.cancel()
        adaptiveDarkModeAnnouncementEnd = nil
        if isAnnouncingAdaptiveDarkMode { isAnnouncingAdaptiveDarkMode = false }
    }

    /// Turns Adaptive Tint off for the page's site, or back on by letting the
    /// setting for other websites cover it again.
    @MainActor
    func toggleAdaptiveDarkMode() {
        guard let site = adaptiveDarkMode.site else { return }
        if adaptiveDarkMode.isDarkened {
            adaptiveDarkMode = .turnedOff(site: site)
            AdaptiveDarkModePreference.setEnabled(false, forSite: site)
        } else {
            adaptiveDarkMode = .darkened(site: site)
            AdaptiveDarkModePreference.removeChoice(forSite: site)
        }
        AdaptiveDarkModePrompt.markHandled()
    }

    private func setupObservers<Wrapper: WebContentWrapper & NSObject>(for wrapper: Wrapper?) {
        MainActor.assumeIsolated {
            chatCanvas = nil
            if wantsTransparentChatCanvas { enableTransparentChatCanvas() }
        }
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        liveFaviconData = nil
        liveFaviconRevision = 0
        pageColor = nil
        adaptiveDarkMode = .inactive
        isCurrentlyAudible = false
        isAudioMuted = false
        isMediaSessionMuted = false
        // A pinned tab or bookmark outlives its WebContents; without a reset
        // its last capture state stays on screen after the contents close.
        isCapturingAudio = false
        isCapturingVideo = false
        isCapturingWindow = false
        isCapturingDisplay = false
        isCapturingTab = false
        isBeingMirrored = false
        isSharingScreen = false
        hasWebContent = wrapper != nil
        isDiscarded = wrapper?.isDiscarded ?? false
        if let wrapper, wrapper.responds(to: Self.isUnloadedSelector) {
            isUnloaded = wrapper.isUnloaded
        } else {
            isUnloaded = false
        }

        guard let wrapper else {
            return
        }

        // A new WebContents starts out not kept loaded.
        pushKeepLoaded()
        if !isSavedRecord {
            if let storedTitle, !storedTitle.isEmpty {
                wrapper.updateTabCustomTitle(storedTitle)
            }
            if let customIcon {
                wrapper.updateTabCustomIcon(customIcon)
            }
        }

        // A change can come on whichever thread wrote it (the sync engine
        // writes off the main thread).
        PhiPreferences.GeneralSettings.keepPinnedTabsLoaded.sharedValuePublisher
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isPinned else { return }
                self.pushKeepLoaded()
            }
            .store(in: &cancellables)

        // Older frameworks do not implement this getter or its KVO key.
        if wrapper.responds(to: Self.pageColorSelector) {
            pageColor = wrapper.pageColor
            wrapper.publisher(for: \.pageColor, options: [.new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak wrapper] color in
                    guard let self, let wrapper,
                          self.webContentWrapper === wrapper else { return }
                    self.pageColor = color
                }
                .store(in: &cancellables)
        }

        faviconUrl = wrapper.favIconURL
        liveFaviconData = wrapper.favIconData
        liveFaviconRevision = wrapper.favIconRevision
        updateCachedFaviconData(
            wrapper.favIconData,
            sourceURLString: wrapper.urlString
        )
        
        wrapper.publisher(for: \.favIconURL)
            .assign(to: \.faviconUrl, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.favIconData)
            .sink { [weak self, weak wrapper] data in
                guard let self, let wrapper else { return }
                self.liveFaviconData = data
                self.updateCachedFaviconData(
                    data,
                    sourceURLString: wrapper.urlString
                )
            }
            .store(in: &cancellables)

        wrapper.publisher(for: \.favIconRevision)
            .assign(to: \.liveFaviconRevision, on: self)
            .store(in: &cancellables)
        
        wrapper.publisher(for: \.isLoading)
            .sink { [weak self] loading in
                guard let self else { return }
                self.isLoading = loading
                if !loading, self.wantsTransparentChatCanvas {
                    MainActor.assumeIsolated { self.enableTransparentChatCanvas() }
                }
                if !loading {
                    MainActor.assumeIsolated { AdaptiveDarkModePrompt.tabDidFinishLoading(self) }
                }
            }
            .store(in: &cancellables)

        observeAdaptiveDarkMode()

        wrapper.publisher(for: \.isDiscarded)
            .removeDuplicates()
            .assign(to: \.isDiscarded, on: self)
            .store(in: &cancellables)

        if wrapper.responds(to: Self.isUnloadedSelector) {
            wrapper.publisher(for: \.isUnloaded)
                .removeDuplicates()
                .assign(to: \.isUnloaded, on: self)
                .store(in: &cancellables)
        }
        
        wrapper.publisher(for: \.loadProgress)
            .assign(to: \.loadingProgress, on: self)
            .store(in: &cancellables)

        // Chromium's native distillability verdict (see `isDistillable` in
        // the bridge header). A rising edge re-judges the button; the
        // verdict lands after parse and again after load, so it can arrive
        // well after `isLoading` fell — a hydrating SPA. NO never rescinds:
        // it means "no native verdict", and the Reader extension's own
        // probe push stands.
        wrapper.publisher(for: \.isDistillable)
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in
                guard let self, !self.isReaderOfferable else { return }
                self.refreshReaderOfferability()
            }
            .store(in: &cancellables)

        wrapper.publisher(for: \.canGoBack)
            .assign(to: \.canGoBack, on: self)
            .store(in: &cancellables)
        
        wrapper.publisher(for: \.canGoForward)
            .assign(to: \.canGoForward, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCurrentlyAudible)
            .assign(to: \.isCurrentlyAudible, on: self)
            .store(in: &cancellables)

        if wrapper.responds(to: NSSelectorFromString("isMediaSessionMuted")) {
            wrapper.publisher(for: \.isMediaSessionMuted)
                .assign(to: \.isMediaSessionMuted, on: self)
                .store(in: &cancellables)
        }

        wrapper.publisher(for: \.isAudioMuted)
            .assign(to: \.isAudioMuted, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCapturingAudio)
            .assign(to: \.isCapturingAudio, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCapturingVideo)
            .assign(to: \.isCapturingVideo, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCapturingWindow)
            .assign(to: \.isCapturingWindow, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCapturingDisplay)
            .assign(to: \.isCapturingDisplay, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isCapturingTab)
            .assign(to: \.isCapturingTab, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isBeingMirrored)
            .assign(to: \.isBeingMirrored, on: self)
            .store(in: &cancellables)

        wrapper.publisher(for: \.isSharingScreen)
            .assign(to: \.isSharingScreen, on: self)
            .store(in: &cancellables)

#if DEBUG
        installIssue259CaptureFlagsDebugLoggingIfEnabled()
#endif
        
        wrapper.publisher(for: \.title)
            .replaceNil(with: "")
            .sink { [weak self] title in
                self?.applyWrapperTitle(title)
            }
            .store(in: &cancellables)
        
        // The first value is the wrapper's title when bound, not a report.
        wrapper.publisher(for: \.title)
            .dropFirst()
            .sink { [weak self] _ in
                self?.wrapperTitleReportedAt = DispatchTime.now().uptimeNanoseconds
            }
            .store(in: &cancellables)

        wrapper.publisher(for: \.urlString)
            .sink { [weak self] urlString in
                guard let self else { return }
                let previousURLString = self.url
                self.url = urlString
                self.clearFaviconDataIfPageURLChanged(from: previousURLString, to: urlString)
            }
            .store(in: &cancellables)

        wrapper.publisher(for: \.securityInfo)
            .map { value in
                TabSecurityInfo(dictionary: value)
            }
            .assign(to: \.securityInfo, on: self)
            .store(in: &cancellables)
        
        $url
            .map(Self.supportsAIChat(urlString:))
            .assign(to: \.aiChatEnabled, on: self)
            .store(in: &cancellables)
        
        wrapper.publisher(for: \.isFocused)
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self] _ in
                self?.onFocusGained?()
            }
            .store(in: &cancellables)
    }

    /// Tells Chromium whether to keep this tab loaded: a Pinned tab is kept
    /// loaded while the Keep pinned tabs loaded setting is on, so Memory
    /// Saver and memory pressure leave it alone.
    ///
    /// Two `Tab`s can share one wrapper: the live strip tab and the pinned
    /// record bound to it. A tab restored, opened from its saved entry or
    /// dragged into the pinned area keeps a live tab that is not `isPinned`;
    /// only its record is. Each pushes its own value when it binds the
    /// wrapper and on every `isPinned` assignment, unchanged values included:
    /// unpinning such a tab assigns `false` to the live tab, which has to
    /// overwrite the record's `true`. A change of the setting pushes only
    /// from a `Tab` that is `isPinned`, the only kind whose value it changes;
    /// the live tab's unchanged `false` could otherwise land after the
    /// record's `true`. The optional call skips frameworks that predate the
    /// selector.
    private func pushKeepLoaded() {
        webContentWrapper?.setPhiKeepLoaded?(
            isPinned && PhiPreferences.GeneralSettings.keepPinnedTabsLoaded.loadValue())
    }

    static func supportsAIChat(urlString: String?) -> Bool {
        guard let urlString else { return false }
        return !urlString.hasPrefix("phi://")
            && !urlString.hasPrefix("chrome://")
    }
    
    func setWebContentsWrapper(wrapper: (WebContentWrapper & NSObject)?) {
        if let currentWrapper = webContentWrapper,
           let wrapper,
           currentWrapper === wrapper {
            return
        }
        if webContentWrapper == nil, wrapper == nil {
            return
        }

        self.webContentWrapper = wrapper
        setupObservers(for: wrapper)
    }

    /// The shared sidebar tab owns its canvas session across pane reparenting.
    @MainActor
    func enableTransparentChatCanvas() {
        wantsTransparentChatCanvas = true
        if chatCanvas == nil, let wrapper = webContentWrapper {
            chatCanvas = EmbeddedChatCanvas(wrapper: wrapper)
        }
        chatCanvas?.apply()
    }

    func setFaviconSnapshotUpdater(_ updater: @escaping (Data, String) -> Void) {
        faviconSnapshotUpdater = updater
    }
    
    func updateCachedFaviconData(_ data: Data?, sourceURLString: String? = nil) {
        let resolvedSourceURLString = sourceURLString ?? url
        if let pinnedUrl {
            guard let canonicalPinnedURL = canonicalFaviconURLString(pinnedUrl),
                  canonicalFaviconURLString(resolvedSourceURLString) == canonicalPinnedURL else {
                return
            }
        }
        guard let data, cachedFaviconData != data else { return }
        cachedFaviconData = data
        if let resolvedSourceURLString {
            faviconSnapshotUpdater?(data, resolvedSourceURLString)
        }
    }

    func hydrateCachedFaviconData(_ data: Data?) {
        guard let data, cachedFaviconData != data else { return }
        cachedFaviconData = data
    }

    func updateProfileScopedFaviconData(_ data: Data?, sourceURLString: String?) {
        guard allowsProfileScopedFaviconPersistence else { return }
        updateCachedFaviconData(data, sourceURLString: sourceURLString)
    }

    private func clearFaviconDataIfPageURLChanged(from oldURLString: String?, to newURLString: String?) {
        guard let oldURLString = Self.normalizedNonEmptyURLString(oldURLString),
              let newURLString = Self.normalizedNonEmptyURLString(newURLString),
              Self.faviconHostChanged(from: oldURLString, to: newURLString) else {
            return
        }

        let oldLiveBytes = liveFaviconData?.count ?? 0
        let oldCachedBytes = cachedFaviconData?.count ?? 0
        liveFaviconData = nil
        cachedFaviconData = nil
        AppLogDebug(
            "[FaviconFlow] tab.clearFaviconForURLChange " +
            "tabId=\(guid) oldURL=\(oldURLString) newURL=\(newURLString) " +
            "oldLiveBytes=\(oldLiveBytes) oldCachedBytes=\(oldCachedBytes)"
        )
    }

    private static func normalizedNonEmptyURLString(_ urlString: String?) -> String? {
        guard let urlString else { return nil }
        let trimmedURLString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedURLString.isEmpty ? nil : trimmedURLString
    }

    private static func faviconHostChanged(from oldURLString: String, to newURLString: String) -> Bool {
        guard let oldHost = normalizedFaviconHost(oldURLString),
              let newHost = normalizedFaviconHost(newURLString) else {
            return oldURLString != newURLString
        }
        return oldHost != newHost
    }

    private static func normalizedFaviconHost(_ urlString: String) -> String? {
        guard let host = URL(string: urlString)?.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
    
    /// Shows a title the page set, which Chromium sent at `sentAt` (uptime
    /// nanoseconds), unless the wrapper has reported a title since. The
    /// wrapper's title, set by each navigation's metadata, reaches the tab
    /// within Chromium's call, while page titles come through EventBus a
    /// main-queue turn later; the wrapper's later report is Chromium's newer
    /// title. Going back to an entry whose title is unchanged sends no new
    /// page title, so an older one landing last would stay (a redirector
    /// page's, when its jump is re-homed and the tab goes back).
    func takePageTitle(_ title: String, sentAt: UInt64) {
        guard wrapperTitleReportedAt <= sentAt,
              storedTitle?.isEmpty != false else { return }
        self.title = title
    }

    /// Applies a stored custom title. The title observer reads this value on every update.
    func applyStoredTitle(_ title: String) {
        storedTitle = title
        self.title = title
    }

    /// Keeps the title a saved item showed once this, its live tab, leaves
    /// it, when the user gave it one: told by it differing from the title
    /// this tab already shows.
    func adoptSavedTitle(_ title: String?) {
        guard let title, !title.isEmpty, title != self.title else { return }
        applyStoredTitle(title)
    }

    func adoptNameAndIcon(ofPinnedRecord record: Tab) {
        adoptSavedTitle(record.customTitle)
        customIcon = record.customIcon
    }

    /// Names the tab; an empty name goes back to the page's own title.
    func rename(to newTitle: String) {
        guard !newTitle.isEmpty else {
            storedTitle = nil
            applyWrapperTitle(webContentWrapper?.title ?? "")
            return
        }
        applyStoredTitle(newTitle)
    }

    private func applyWrapperTitle(_ wrapperTitle: String) {
        if let storedTitle, !storedTitle.isEmpty {
            title = storedTitle
        } else if let page = NativeTabPage(url: url) {
            title = page.tabTitle
        } else if usesNativeNTP, Self.isUntitledNTPTitle(wrapperTitle, url: url) {
            // A blank off-the-record chrome://newtab has no page
            // title, so Chromium reports the raw URL — e.g. in an
            // Incognito Space's dedicated OTR profile, whose NTP
            // WebUI does not load. Show the incognito NTP name the
            // primary OTR profile's real NTP would carry.
            title = Self.incognitoNewTabTitle
        } else {
            title = wrapperTitle
        }
    }

    /// Placeholder title for native-NTP (off-the-record) new-tab pages.
    static let incognitoNewTabTitle = NSLocalizedString("common.newTabPage.incognitoTitle", value: "New Incognito Tab",
        comment: "Tab title shown for an incognito new-tab page rendered by the native NTP")

    /// Replace an untitled newtab title with the incognito NTP placeholder.
    /// Called when `usesNativeNTP` flips on, catching titles that arrived
    /// before the mark; later Chromium title updates go through the same
    /// check in the title binding.
    private func applyIncognitoNTPTitleIfUntitled() {
        guard storedTitle?.isEmpty != false,
              Self.isUntitledNTPTitle(title, url: url) else { return }
        title = Self.incognitoNewTabTitle
    }

    /// True when Chromium supplied no real page title for a new-tab page:
    /// the tab is (still) on the NTP — or has no URL yet — and the reported
    /// title is empty or just the raw newtab URL echoed back.
    private static func isUntitledNTPTitle(_ chromiumTitle: String, url: String?) -> Bool {
        guard url == nil || url?.isEmpty == true || url?.isNTP == true else { return false }
        return chromiumTitle.isEmpty || chromiumTitle.isNTP
    }
    
    func setActive(_ active: Bool) {
        self.isActive = active
    }
    
    func setIndex(_ index: Int) {
        if index != self.index {
            self.index = index
        }
    }
    
    /// Shared by tab surfaces so double-click closing keeps the existing lifecycle guards.
    @discardableResult
    func closeOnDoubleClick(modifierFlags: NSEvent.ModifierFlags) -> Bool {
        guard !isPinned,
              PhiPreferences.GeneralSettings.doubleClickToCloseTabs.loadValue(),
              modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else {
            return false
        }
        close()
        return true
    }

    /// A user close: it becomes an entry in the Space's Undo history.
    @objc func close() {
        close(recordingUndo: true)
    }

    func close(recordingUndo: Bool) {
        // While the agent controls its Space, the watching user cannot close
        // its tabs (the ✕ button, split close, ⌘W all funnel here) — the agent
        // drives tab lifecycle over CDP. Taking control re-enables it.
        if windowId != 0,
           let state = BrowserWindowControllersManager.shared.getBrowserState(for: windowId),
           MainActor.assumeIsolated({ AgentSpaceManager.shared.isAgentOwned(state.spaceId) }) {
            return
        }
        let recordUndo = { [self] in
            guard recordingUndo, windowId != 0,
                  let state = BrowserWindowControllersManager.shared.getBrowserState(for: windowId) else { return }
            MainActor.assumeIsolated { state.expectUndoableClose(of: [self]) }
        }
        if isActive, windowId != 0 {
            let manager = BrowserWindowControllersManager.shared
            let state = manager.getBrowserState(for: windowId)
            // Closing the last tab in the active Space via the UI X button:
            // tag the slot so the resulting browser auto-close falls into
            // the switch-to-sibling branch (mirrors the old
            // CommandDispatcher.IDC_CLOSE_TAB behavior). In an Incognito
            // Space the close ends the Space itself, so route it into the
            // confirmed teardown instead of dispatching the tab close — on
            // confirm the Space's window close takes this tab with it, on
            // cancel nothing must close.
            if let state, state.tabs.count <= 1,
               let controller = manager.controller(for: windowId) {
                if state.isIncognitoSpace {
                    MainActor.assumeIsolated {
                        SpaceManager.shared.requestCloseIncognitoSpace(spaceId: controller.spaceId)
                    }
                    return
                }
                controller.slot?.markTabDrivenClose(for: controller.spaceId)
            }
            recordUndo()
            state?.prepareForActiveTabClose(tabId: guid)
            // Let Chromium handle active-tab teardown to avoid close flicker.
            ChromiumLauncher.sharedInstance().bridge?.executeCommand(
                Int32(CommandWrapper.IDC_CLOSE_TAB.rawValue),
                windowId: Int64(windowId)
            )
        } else {
            recordUndo()
            webContentWrapper?.close()
        }
    }
    
    func makeSelfActive() {
        webContentWrapper?.setAsActiveTab()
    }

    /// Performs the Option-click split action for this tab. The focused tab
    /// is either a plain tab, which this tab pairs with, or a pane of a
    /// split with room, which this tab joins as the pane right
    /// after it. This tab itself must not belong to a split — including a
    /// persisted pinned split whose panes are not live — or callers receive
    /// `false` and preserve their normal selection behavior instead.
    @MainActor
    @discardableResult
    func performSplitAction(in browserState: BrowserState) -> Bool {
        guard let route = splitActionRoute(in: browserState) else {
            return false
        }
        // A closed pinned entry has no live Chromium tab to pair directly.
        // Treat it as the target URL: the focused tab stays where it is and a
        // fresh pane created from the saved URL lands right after it.
        if !isOpenned {
            guard let pinnedDBGuid = guidInLocalDB,
                  !pinnedDBGuid.isEmpty,
                  let pinnedURL = pinnedUrl ?? url,
                  !pinnedURL.isEmpty,
                  browserState.pinnedTabs.contains(where: {
                      $0.guidInLocalDB == pinnedDBGuid
                  }) else {
                return false
            }
            let navigateURL = URLProcessor.processUserInput(pinnedURL)
            switch route {
            case let .splitWithFocused(focusedTabId):
                browserState.makeTabNormalOpened(tabId: focusedTabId)
                return browserState.openNewTabAsSplit(
                    partnerTabId: focusedTabId,
                    partnerNavigateURL: navigateURL
                )
            case let .joinFocusedSplit(insertion):
                return browserState.openNewTabIntoSplit(
                    splitId: insertion.splitId,
                    slot: insertion.slot,
                    navigateURL: navigateURL
                )
            case .openNewPartner, .openNewPane:
                return false
            }
        }

        guard browserState.tabs.contains(where: { $0.guid == guid }) else {
            return false
        }

        switch route {
        case .openNewPartner:
            browserState.makeTabNormalOpened(tabId: guid)
            return browserState.openNewTabAsSplit(partnerTabId: guid)
        case let .openNewPane(insertion):
            return browserState.openNewTabIntoSplit(
                splitId: insertion.splitId,
                slot: insertion.slot,
                navigateURL: nil
            )
        case let .splitWithFocused(focusedTabId):
            browserState.makeTabNormalOpened(tabId: guid)
            browserState.makeTabNormalOpened(tabId: focusedTabId)
            return browserState.createSplit(
                leftTabId: focusedTabId,
                rightTabId: guid,
                layout: .vertical
            ) != nil
        case let .joinFocusedSplit(insertion):
            // `addTabToSplit` normalizes the tab and the split itself.
            return browserState.addTabToSplit(
                insertion.splitId,
                tabId: guid,
                slot: insertion.slot
            )
        }
    }

    /// Whether `performSplitAction` would put this tab in a split with the
    /// focused tab, rather than opening a new pane beside this tab.
    @MainActor
    func canSplitWithFocusedTab(in browserState: BrowserState) -> Bool {
        switch splitActionRoute(in: browserState) {
        case .splitWithFocused, .joinFocusedSplit:
            return true
        case .openNewPartner, .openNewPane, nil:
            return false
        }
    }

    @MainActor
    private func splitActionRoute(in browserState: BrowserState) -> TabSplitActionRoute? {
        guard let focusedTab = browserState.focusingTab,
              browserState.tabs.contains(where: { $0.guid == focusedTab.guid }) else {
            return nil
        }
        // Where a new pane joins the focused tab's split, when it can take one.
        let focusedSplitInsertion: TabSplitActionRoute.SplitInsertion? = {
            guard let group = browserState.splitGroup(forTabId: focusedTab.guid),
                  group.canAddPane,
                  // Fail closed while a pane of the focused split is still arriving.
                  group.tabIds.allSatisfy({ tabId in browserState.tabs.contains { $0.guid == tabId } }),
                  let slot = group.slot(of: focusedTab.guid) else { return nil }
            return TabSplitActionRoute.SplitInsertion(splitId: group.id, slot: slot + 1)
        }()
        return TabSplitActionRoute.resolve(
            selectedTabId: guid,
            focusedTabId: focusedTab.guid,
            // Keep the direct live-group check fail-closed while a
            // partner pane is still arriving. Membership also catches
            // pinned records whose synthetic guid hides a live pane,
            // plus persisted pinned pairs with no live group yet.
            selectedTabIsInSplit:
                browserState.splitGroup(forTabId: guid) != nil ||
                browserState.splitMembership(forCellTab: self) != nil,
            focusedTabIsInSplit:
                browserState.splitGroup(forTabId: focusedTab.guid) != nil ||
                browserState.splitMembership(forCellTab: focusedTab) != nil,
            focusedSplitInsertion: focusedSplitInsertion
        )
    }
    
    func goBack() {
        webContentWrapper?.goBack()
    }
    
    func goForward() {
        webContentWrapper?.goForward()
    }

    func goBack(forButtonClick event: NSEvent?) {
        if let foreground = Self.newTabForeground(forButtonClick: event) {
            webContentWrapper?.goBackInNewTab(foreground: foreground)
        } else {
            goBack()
        }
    }

    func goForward(forButtonClick event: NSEvent?) {
        if let foreground = Self.newTabForeground(forButtonClick: event) {
            webContentWrapper?.goForwardInNewTab(foreground: foreground)
        } else {
            goForward()
        }
    }

    /// As in Chrome: ⌘-click on Back/Forward opens the page in a new
    /// background tab, ⌘⇧-click in a new foreground tab. Nil for a plain click.
    static func newTabForeground(forButtonClick event: NSEvent?) -> Bool? {
        guard let event, event.type == .leftMouseUp, event.modifierFlags.contains(.command) else {
            return nil
        }
        return event.modifierFlags.contains(.shift)
    }
    
    func reload() {
        webContentWrapper?.reload()
    }

    func reloadBypassingCache() {
        webContentWrapper?.reloadBypassingCache()
    }
    
    func stopLoading() {
        webContentWrapper?.stopLoading()
    }

    func toggleAudioMuted() {
        guard let wrapper = webContentWrapper else { return }
        if wrapper.responds(to: NSSelectorFromString("toggleAudioMuted")) {
            wrapper.toggleAudioMuted()
        } else {
            wrapper.setAudioMuted(!isAudioMuted)
        }
    }

    func setAudioMuted(_ muted: Bool) {
        webContentWrapper?.setAudioMuted(muted)
    }

    func muteAudio() {
        webContentWrapper?.muteAudio()
    }

    func unmuteAudio() {
        webContentWrapper?.unmuteAudio()
    }
    
    /// Toggles the AI Chat sidebar for this tab.
    func toggleAIChat(_ collapse: Bool? = nil) {
        guard collapse == true
                || PhiPreferences.AISettings.phiAIEnabled.loadValue() else {
            aiChatCollapsed = true
            return
        }
        if let collapse {
            aiChatCollapsed = collapse
        } else {
            aiChatCollapsed.toggle()
        }
    }
    
    /// Updates the last known focus target for this tab.
    func updateFocusTarget(_ target: FocusTarget?) {
        lastFocusTarget = target
    }
    
    func tearDown() {
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }
}

/// Resolves the command an Option-click should dispatch without entangling
/// pointer handling with BrowserState mutation. The route stays nil whenever
/// the selected tab is already a pane of another split, or the focused tab's
/// split cannot take a pane (already four panes), allowing each
/// view to fall back to its established selection path.
enum TabSplitActionRoute: Equatable {
    /// Where a new pane joins the focused tab's split: the split and the
    /// slot right after the focused pane.
    struct SplitInsertion: Equatable {
        let splitId: String
        let slot: Int
    }

    /// Option-click on the focused plain tab: open a new-tab pane beside it.
    case openNewPartner
    /// Option-click on the focused pane of a split: open a new-tab pane
    /// right after it.
    case openNewPane(SplitInsertion)
    /// Pair the selected tab with the focused plain tab.
    case splitWithFocused(tabId: Int)
    /// The selected tab joins the focused tab's split as the pane right
    /// after the focused one.
    case joinFocusedSplit(SplitInsertion)

    /// - Parameter focusedSplitInsertion: Non-nil when the focused tab is a
    ///   pane of a split with room for another pane. Ignored
    ///   unless `focusedTabIsInSplit`.
    static func resolve(selectedTabId: Int,
                        focusedTabId: Int?,
                        selectedTabIsInSplit: Bool,
                        focusedTabIsInSplit: Bool,
                        focusedSplitInsertion: SplitInsertion? = nil) -> Self? {
        guard let focusedTabId else { return nil }
        if selectedTabId == focusedTabId {
            guard focusedTabIsInSplit else { return .openNewPartner }
            return focusedSplitInsertion.map { .openNewPane($0) }
        }
        guard !selectedTabIsInSplit else { return nil }
        guard focusedTabIsInSplit else { return .splitWithFocused(tabId: focusedTabId) }
        return focusedSplitInsertion.map { .joinFocusedSplit($0) }
    }
}

extension Tab {
    enum `Type` {
        case normal, parent, sub
    }
}

extension Tab: Equatable {
    static func == (lhs: Tab, rhs: Tab) -> Bool {
        return lhs.guidInLocalDB == rhs.guidInLocalDB && lhs.guid == rhs.guid
    }
}

extension Tab: Hashable {
    // `guidInLocalDB` changes while a tab is live (pin, bookmark, split), and
    // AppKit hash tables such as NSOutlineView's item map bridge to this hash.
    // Hashing a mutable field strands their entries and crashes later lookups.
    func hash(into hasher: inout Hasher) {
        hasher.combine(guid)
    }
}

extension Tab: CustomStringConvertible {
    var description: String { "\(Unmanaged.passUnretained(self).toOpaque()) title: \(title), url: \(url ?? ""), favicon: \(faviconUrl ?? ""), isActive: \(isActive), guid:\(guidInLocalDB ?? "") - (\(guid)"
    }
}

extension Tab {
    convenience init(with dbModel: TabDataModel) {
        self.init(guid: -1,
                  url: dbModel.url.absoluteString,
                  isActive: false,
                  index: dbModel.index,
                  title: dbModel.title,
                  webContentView: nil,
                  customGuid: dbModel.guid,
                  profileId: dbModel.profile?.profileId ?? dbModel.profileId,
                  faviconData: dbModel.favicon)
        self.isSavedRecord = true
        self.isOpenned = false
        self.isPinned = (dbModel.dataType == .pinnedTab)
        self.allowsProfileScopedFaviconPersistence =
            dbModel.profile != nil || dbModel.profileId?.isEmpty == false
        self.storedTitle = dbModel.title
        if dbModel.dataType == .pinnedTab {
            self.customIcon = dbModel.icon == "default" ? nil : dbModel.icon
            self.pinnedLineageId = dbModel.pinLineageId ?? dbModel.guid
            self.pinnedUrl = dbModel.url.absoluteString
            self.pinnedCreatedDate = dbModel.createdDate
            self.splitPartnerGuid = dbModel.splitPartnerGuid
            self.splitPaneGuids = dbModel.decodedSplitPaneGuids
            if dbModel.splitPartnerGuid?.isEmpty == false || !self.splitPaneGuids.isEmpty {
                self.splitLayout = dbModel.layout.flatMap(SplitLayout.init(rawValue:)) ?? .vertical
            }
            self.lastSeen = dbModel.lastSeen
        }
    }
}

extension Tab {
    /// True when this pinned record is persisted as part of a split.
    var hasPersistedSplitLink: Bool {
        splitPartnerGuid?.isEmpty == false || !splitPaneGuids.isEmpty
    }

    var isPinnedOrInDB: Bool {
        return isPinned || guidInLocalDB?.isEmpty ?? true == false
    }
}

extension Tab {
    var isNTP: Bool {
        url?.isNTP ?? false
    }
}

extension Tab {
    /// Microphone or camera capture — drives the red recording badge only.
    var isCapturingMedia: Bool {
        isCapturingAudio || isCapturingVideo
    }

    /// Tab running screen capture (e.g. a video-call tab presenting).
    var isPresentingScreenShare: Bool {
        isSharingScreen && !isBeingMirrored
    }

    /// Tab whose content is sent to a remote peer (mirrored capture target).
    var isBeingSharedRemotely: Bool {
        isBeingMirrored
    }

    /// Any favicon or sidebar capture glyph for this tab.
    var showsCaptureIndicator: Bool {
        isCapturingMedia || isPresentingScreenShare || isBeingSharedRemotely
    }
}

#if DEBUG
extension Tab {
    /// Temporary instrumentation for #259 — remove before merge. Enable with
    /// `PHI_CAPTURE_FLAGS_DEBUG=1` in the scheme environment or shell.
    fileprivate func installIssue259CaptureFlagsDebugLoggingIfEnabled() {
        guard ProcessInfo.processInfo.environment["PHI_CAPTURE_FLAGS_DEBUG"] == "1" else { return }

        let flagPublishers: [AnyPublisher<Void, Never>] = [
            $isCapturingAudio.map { _ in () }.eraseToAnyPublisher(),
            $isCapturingVideo.map { _ in () }.eraseToAnyPublisher(),
            $isCapturingWindow.map { _ in () }.eraseToAnyPublisher(),
            $isCapturingDisplay.map { _ in () }.eraseToAnyPublisher(),
            $isCapturingTab.map { _ in () }.eraseToAnyPublisher(),
            $isBeingMirrored.map { _ in () }.eraseToAnyPublisher(),
            $isSharingScreen.map { _ in () }.eraseToAnyPublisher(),
        ]

        Publishers.MergeMany(flagPublishers)
            .debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                let host = self.url.flatMap { URL(string: $0)?.host } ?? "—"
                AppLogWarn(
                    "[issue-259 capture] tabId=\(self.guid) windowId=\(self.windowId) "
                        + "active=\(self.isActive) host=\(host) "
                        + "audio=\(self.isCapturingAudio) video=\(self.isCapturingVideo) "
                        + "capturingWindow=\(self.isCapturingWindow) capturingDisplay=\(self.isCapturingDisplay) "
                        + "capturingTab=\(self.isCapturingTab) mirrored=\(self.isBeingMirrored) "
                        + "sharingScreen=\(self.isSharingScreen)"
                )
            }
            .store(in: &cancellables)
    }
}
#endif

extension Tab {
    /// Test seam: the capture flags are normally driven by Chromium KVO,
    /// which is absent in unit tests. Lets tests exercise the recording
    /// indicator path without a live WebContents.
    func setCaptureStateForTesting(audio: Bool = false,
                                   video: Bool = false,
                                   sharingScreen: Bool = false,
                                   beingMirrored: Bool = false) {
        isCapturingAudio = audio
        isCapturingVideo = video
        isSharingScreen = sharingScreen
        isBeingMirrored = beingMirrored
    }

    func setAudibleForTesting(_ audible: Bool) {
        isCurrentlyAudible = audible
    }
}

extension String {
    var isNTP: Bool {
        hasPrefix("chrome://newtab") || hasPrefix("phi://newtab")
    }

    var isLocalUrlString: Bool {
        hasPrefix("chrome://newtab") ||
        hasPrefix("phi://newtab") ||
        hasPrefix("chrome://conversation") ||
        hasPrefix("phi://skills") ||
        hasPrefix("chrome://skills")
    }
}
