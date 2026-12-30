// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Foundation
import Combine
import AppKit
@MainActor
class OmniBoxViewModel: ObservableObject {
    @Published private(set) var state = OmniBoxState()
    
    weak var delegate: OmniBoxActionDelegate?
    
    private let configuration: OmniBoxConfiguration
    private var cancellables = Set<AnyCancellable>()
    private let chromiumBridge = ChromiumLauncher.sharedInstance().bridge
    private let browserState: BrowserState
    private let searchCoordinator = OmniBoxSearchCoordinator()
    private let enableUnifiedOmnibox: Bool
    private var v2Client: OmniboxNativeUIClient?
    private var presentationEpoch: UInt64 = 0
    private var presentationActive = false
    private var v2Restarts = 0
    private var pendingV2Enter: PendingV2Enter?
    private var resumingV2Enter = false
    /// Suggestions come from the V2 session, which adds pins and bookmarks.
    private(set) var routesOmniboxV2 = false
    private let keywordSearchURLBuilder: (String, String) -> String?
    private let searchEngineSpaceShortcutProvider: () -> Bool
    /// Hands a chosen match (its result line and open disposition) to
    /// Chromium, which opens it. Tests substitute a recorder: the peek paths
    /// must never reach it.
    private let suggestionSelector: (Int, PhiOmniboxSuggestionDisposition) -> Void
    /// Carries the unified session's operations. Tests substitute a fake
    /// session; nil goes through the Chromium bridge.
    private let unifiedOmniboxTransport: OmniboxNativeUIClient.Transport?
    private let unifiedOmniboxNow: () -> Date
    @Published private(set) var isSearchEngineSpaceShortcutEnabled = false
    private(set) var preventInlineCompletion: Bool = false
    
    @Published private(set) var canUseTemporaryText = false
    @Published private(set) var keywordSearchHint: OmniBoxKeywordSearchEngine?
    @Published private(set) var selectedSearchEngine: OmniBoxKeywordSearchEngine?
    /// Lists only Phi commands, matched locally instead of by Chromium.
    @Published private(set) var isCommandMode = false
    /// Whether an Omnibox that opened empty still waits for its first rows.
    /// The panel stays out of sight meanwhile and appears together with them.
    @Published private(set) var awaitsOpeningRows = false
    private var openingRowsDeadline: Task<Void, Never>?
    private static let openingRowsWait: UInt64 = 100_000_000
    private var suggestionsQuery: String?
    private var keywordSearchDestination: (query: String, url: String)?
    
    var opennedFromCurrentTab = false
    /// Whether an address-bar submission opens a NEW tab instead of
    /// navigating the focused tab in place, so a bound tab keeps its page
    /// (`BrowserState.addressBarNavigationOpensNewTab(for:)` says which).
    /// Tracked separately from `opennedFromCurrentTab`, which still
    /// describes where the omnibox was opened from — the Cmd+L toggle reads
    /// that.
    private var opensSubmissionInNewTab = false
    /// The tab an address-bar open describes and a submission navigates:
    /// the page in front of the user (`BrowserState.pageCommandTarget`), so
    /// a presented peek's tab rather than the opener behind the panel.
    var currentTab: Tab?
    /// Whether `currentTab` was a presented peek when the omnibox was aimed
    /// at it. A peek can close under the omnibox without a focus change
    /// (page JS `window.close()`, teardown): its opener stays focused, so
    /// only this flag tells the dismissal sink and a late submission that
    /// the target is gone.
    private var targetsPresentedPeek = false
    private var openedFromGroupOverview = false
    private(set) var openTraceSession: OmniBoxTraceSession?
    /// When set, a submission is not opened in this window: it resolves to
    /// its destination URL and is handed here instead. The Kiosk launcher
    /// uses it to open the chosen page in a Kiosk that does not exist yet.
    /// Kept across `reset()`; the owner clears it when its session ends.
    var submissionURLHandler: ((String) -> Void)?
    /// Whether ⌘+Enter (or ⌘-click) opens a page in a background tab. The
    /// native new tab page turns it off: there is no page to stay on.
    var opensCommandSubmissionInBackground = true

    /// Picking the pane of `BrowserState.pendingSplitPreview`.
    var isChoosingSplitPane: Bool {
        browserState.pendingSplitPreview?.isCommitted == false
    }

    /// Whether Tab in an empty input enters command mode.
    var offersCommandMode: Bool {
        enableUnifiedOmnibox && !isCommandMode && selectedSearchEngine == nil
            && submissionURLHandler == nil && !isChoosingSplitPane
    }

    /// Whether the field shows a row chosen with the arrow keys instead of
    /// what was typed. Over an empty input the field is then not empty.
    var showsChosenRowText: Bool {
        canUseTemporaryText && state.selectedIndex >= 0
    }

    /// The submission target: the focused tab itself, or a fresh tab.
    private var navigatesCurrentTab: Bool {
        opennedFromCurrentTab && !opensSubmissionInNewTab
    }

    /// Claims the tab this submission is about to spawn so the Peek pipeline
    /// leaves it alone. Older frameworks report an omnibox-opened foreground
    /// tab as a link-foreground child of the focused tab, which on
    /// a bookmark/pinned-bound row is indistinguishable from a link click —
    /// and would become a Peek. An omnibox submission never means "peek this".
    ///
    /// Keyed off `focusingTab` rather than `currentTab`: the standalone
    /// omnibox (Cmd+T / Cmd+L overlay) never sets `currentTab`, and a stale
    /// one can outlive the address-bar open that set it.
    private func claimUpcomingNewTab() {
        guard let opener = browserState.focusingTab,
              browserState.addressBarNavigationOpensNewTab(for: opener) else { return }
        browserState.noteAddressBarWillOpenNewTab(openerTabId: opener.guid)
    }

    private var shouldCreateInGroupOverview: Bool {
        openedFromGroupOverview || browserState.groupOverviewState != nil
    }
    
    // MARK: - Initialization
    
    init(configuration: OmniBoxConfiguration = .default, windowState: BrowserState,
         keywordSearchURLBuilder: ((String, String) -> String?)? = nil,
         searchEngineSpaceShortcutProvider: (() -> Bool)? = nil,
         suggestionSelector: ((Int, PhiOmniboxSuggestionDisposition) -> Void)? = nil,
         enableUnifiedOmnibox: Bool = false,
         unifiedOmniboxTransport: OmniboxNativeUIClient.Transport? = nil,
         unifiedOmniboxNow: @escaping () -> Date = Date.init) {
        self.enableUnifiedOmnibox = enableUnifiedOmnibox
        self.unifiedOmniboxTransport = unifiedOmniboxTransport
        self.unifiedOmniboxNow = unifiedOmniboxNow
        self.configuration = configuration
        self.browserState = windowState
        let bridge = chromiumBridge
        let windowId = windowState.windowId.int64Value
        self.keywordSearchURLBuilder = keywordSearchURLBuilder ?? { keyword, query in
            guard let bridge,
                  bridge.responds(to: #selector(PhiChromiumBridgeProtocol.keywordSearchURL(forKeyword:query:windowId:))) else { return nil }
            return bridge.keywordSearchURL(forKeyword: keyword, query: query, windowId: windowId)
        }
        self.searchEngineSpaceShortcutProvider = searchEngineSpaceShortcutProvider ?? {
            guard let bridge,
                  bridge.responds(to: #selector(PhiChromiumBridgeProtocol.isSearchEngineSpaceShortcutEnabled(forWindowId:))) else { return false }
            return bridge.isSearchEngineSpaceShortcutEnabled(forWindowId: windowId)
        }
        self.suggestionSelector = suggestionSelector ?? { line, disposition in
            bridge?.selectSuggestion(atLine: line, windowId: windowId, disposition: disposition)
        }
        setupBindings()
    }
    
    deinit {
    }
    
    /// An Enter, click or delete that arrived before the current query's rows
    /// could be selected. It runs once those rows arrive, as the legacy
    /// omnibox would.
    private struct PendingV2Enter {
        let epoch: UInt64
        let text: String
        /// The explicitly chosen row; nil for the default.
        let rowKey: String?
        /// A clicked row: without it nothing runs.
        let requiresRow: Bool
        let commandKeyPressed: Bool
        /// The row's delete button rather than the row.
        var deletes = false
    }

    /// Pins and bookmarks are offered only where a submission opens a new tab
    /// or replaces a blank one: Cmd+L on a page navigates that page in place.
    private var offersNativeRows: Bool {
        guard enableUnifiedOmnibox, !isChoosingSplitPane, !shouldCreateInGroupOverview,
              !targetsPresentedPeek else { return false }
        guard opennedFromCurrentTab else { return true }
        return currentTab.map { $0.isNTP || $0.url == "about:blank" } ?? false
    }

    func beginV2Presentation() {
        endV2Presentation()
        presentationActive = true
        v2Restarts = 0
        routesOmniboxV2 = offersNativeRows
        if routesOmniboxV2 { startV2Client() }
        if wantsZeroState {
            awaitOpeningRows()
            requestZeroState()
        }
    }

    /// Bounds how long the panel stays out of sight when its rows are slow.
    private func awaitOpeningRows() {
        awaitsOpeningRows = true
        openingRowsDeadline?.cancel()
        openingRowsDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: Self.openingRowsWait) } catch { return }
            self?.settleOpeningRows()
        }
    }

    private func settleOpeningRows() {
        openingRowsDeadline?.cancel()
        openingRowsDeadline = nil
        if awaitsOpeningRows { awaitsOpeningRows = false }
    }

    /// Whether an empty input lists the most visited sites. Not while a
    /// submission is a page picked for another window, and not in an
    /// Incognito or Kiosk window, where Chromium serves no unified session.
    private var offersZeroState: Bool {
        routesOmniboxV2 && selectedSearchEngine == nil && !isCommandMode && submissionURLHandler == nil
            && !browserState.isIncognito && !browserState.isKioskWindow
    }

    /// Chromium answers an empty query with the most visited sites; none of
    /// them is selected until the user picks one.
    private func requestZeroState() {
        canUseTemporaryText = false
        _ = searchCoordinator.beginRequest(query: "", source: .inputChange)
        if v2Client == nil { startV2Client() }
        v2Client?.query(text: "", preventInline: true)
    }

    private var wantsZeroState: Bool {
        offersZeroState && state.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func requestZeroStateIfEmpty() {
        guard wantsZeroState else { return }
        requestZeroState()
    }

    func endV2Presentation() {
        presentationActive = false
        presentationEpoch += 1
        stopV2Routing()
    }

    private func updateV2Routing() {
        guard presentationActive, routesOmniboxV2 != offersNativeRows else { return }
        if routesOmniboxV2 {
            stopV2Routing()
        } else {
            routesOmniboxV2 = true
            v2Restarts = 0
            startV2Client()
            requestZeroStateIfEmpty()
        }
    }

    private func stopV2Routing() {
        settleOpeningRows()
        routesOmniboxV2 = false
        pendingV2Enter = nil
        let old = v2Client
        v2Client = nil
        old?.finish()
    }

    private func startV2Client() {
        let epoch = presentationEpoch
        let bridge = chromiumBridge
        let windowID = browserState.windowId.int64Value
        let transport: OmniboxNativeUIClient.Transport = unifiedOmniboxTransport ?? { operation, payload, completion in
            guard let bridge,
                  bridge.responds(to: #selector(PhiChromiumBridgeProtocol.performOmniboxV2Operation(_:requestJSON:windowId:completion:))) else {
                completion(["status": "missing_api"]); return
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else {
                completion(["status": "closed"]); return
            }
            bridge.performOmniboxV2Operation(operation, requestJSON: json, windowId: windowID) { encoded in
                DispatchQueue.main.async {
                    guard let data = encoded.data(using: .utf8), data.count <= 144 * 1024,
                          let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        completion(["status": "closed"]); return
                    }
                    completion(response)
                }
            }
        }
        let client = OmniboxNativeUIClient(transport: transport, now: unifiedOmniboxNow)
        v2Client = client
        client.onRows = { [weak self, weak client] rows, text in
            guard let self, let client, self.presentationEpoch == epoch, self.v2Client === client else { return }
            self.applyIncomingSuggestions(rows, for: text)
            self.settleOpeningRows()
            self.resumePendingV2Enter()
        }
        client.onMode = { [weak self, weak client] mode in
            guard let self, mode == .legacy, self.presentationEpoch == epoch, self.v2Client === client else { return }
            AppLogInfo("[OmniboxV2] session unsupported, using legacy suggestions")
            self.stopV2Routing()
            self.performSearchAtonce()
        }
        client.onClosed = { [weak self, weak client] reason in
            guard let self, self.presentationEpoch == epoch, self.v2Client === client else { return }
            self.recoverV2Session(reason: reason)
        }
        client.onSelectFinished = { status in
            guard status != "accepted" else { return }
            AppLogWarn("[OmniboxV2] selection finished with status: \(status)")
        }
        // A submission that is handed off is a URL: a command cannot answer it.
        client.begin(targetID: browserState.focusingTab?.guid, offersCommands: submissionURLHandler == nil)
    }

    /// A session that expired or lost its context is replaced; one that cannot
    /// serve this presentation falls back to legacy suggestions.
    private func recoverV2Session(reason: String) {
        // `document_gone`: the target tab committed a new page, e.g. a new
        // split pane finishing its first load while the omnibox is open.
        let recoverable: Set<String> = ["idle_expired", "context_changed", "store_closed", "document_gone"]
        v2Client = nil
        // An empty Omnibox left open expires every minute. Its rows only exist
        // in the unified session, so that never uses up the restarts.
        let refreshesZeroState = reason == "idle_expired" && wantsZeroState
        guard recoverable.contains(reason), refreshesZeroState || v2Restarts < 3, offersNativeRows else {
            AppLogInfo("[OmniboxV2] session closed (\(reason)), using legacy suggestions")
            stopV2Routing()
            performSearchAtonce()
            return
        }
        if refreshesZeroState {
            AppLogDebug("[OmniboxV2] session closed (\(reason)), listing the sites again")
        } else {
            v2Restarts += 1
            AppLogInfo("[OmniboxV2] session closed (\(reason)), restarting")
        }
        startV2Client()
        performSearchAtonce()
    }

    /// Holds an Enter until the current query's rows can be selected. Returns
    /// whether it was held. A row the user `picked` by clicking is looked up
    /// again by its identity, so a stale click never runs another row.
    private func deferV2EnterIfNeeded(for target: OmniBoxSuggestion?, commandKeyPressed: Bool,
                                      picked: Bool = false) -> Bool {
        // An empty input has no default to hold an Enter for, only a chosen row.
        guard routesOmniboxV2, !resumingV2Enter,
              state.inputText.trimmingCharacters(in: .whitespacesAndNewlines).count >= configuration.minInputLength
                || target?.v2Token != nil else {
            return false
        }
        let client = v2Client
        if let client, let token = target?.v2Token {
            if client.canSelect(token) { return false }
        } else if let client, target == nil, client.hasSettledSnapshot {
            return false
        }
        let isDefault = target == nil ||
            (target?.allowedToBeDefault == true && state.suggestions.first?.v2Token == target?.v2Token)
        let sameQuery = target?.v2Token?.request == client?.request
        pendingV2Enter = PendingV2Enter(epoch: presentationEpoch, text: state.inputText,
                                        rowKey: picked ? target?.v2RowKey
                                            : (isDefault || !sameQuery ? nil : target?.v2RowKey),
                                        requiresRow: picked,
                                        commandKeyPressed: commandKeyPressed)
        if client?.isAwaitingSnapshot != true {
            performSearchAtonce()
        }
        return true
    }

    private func resumePendingV2Enter() {
        guard let pending = pendingV2Enter else { return }
        guard pending.epoch == presentationEpoch, pending.text == state.inputText else {
            pendingV2Enter = nil
            return
        }
        guard v2Client?.hasSettledSnapshot == true else { return }
        pendingV2Enter = nil
        resumingV2Enter = true
        defer { resumingV2Enter = false }
        guard let rowKey = pending.rowKey else {
            guard !pending.requiresRow else {
                NSSound.beep()
                return
            }
            handleEnterPressed(commandKeyPressed: pending.commandKeyPressed)
            return
        }
        guard let index = state.suggestions.firstIndex(where: { $0.v2RowKey == rowKey }) else {
            AppLogInfo("[OmniboxV2] held Enter dropped: chosen row is gone")
            NSSound.beep()
            return
        }
        if pending.deletes {
            deleteSuggestion(at: index)
            return
        }
        state.selectedIndex = index
        handleNavigationAction(for: state.suggestions[index], commandKeyPressed: pending.commandKeyPressed)
    }

    /// Chromium no longer retains the row: asks again, then deletes the row
    /// with the same identity.
    private func holdV2Delete(of suggestion: OmniBoxSuggestion) {
        guard !resumingV2Enter, let rowKey = suggestion.v2RowKey else { return }
        pendingV2Enter = PendingV2Enter(epoch: presentationEpoch, text: state.inputText, rowKey: rowKey,
                                        requiresRow: true, commandKeyPressed: false, deletes: true)
        if v2Client?.isAwaitingSnapshot != true {
            performSearchAtonce()
        }
    }

    // MARK: - Private Setup

    func refreshSearchEngineSpaceShortcut() {
        isSearchEngineSpaceShortcutEnabled = searchEngineSpaceShortcutProvider()
    }
    
    private func setupBindings() {
        NotificationCenter.default.publisher(for: .omniboxNativeContextInvalidated, object: browserState)
            .sink { [weak self] notification in
                // Rows from the old context can no longer be selected.
                guard let self, self.routesOmniboxV2, let client = self.v2Client else { return }
                client.close(reason: notification.userInfo?["reason"] as? String ?? "context_changed")
            }
            .store(in: &cancellables)
        state.$inputText
            .sink { [weak self] text in
                self?.handleInputChanged(text)
            }
            .store(in: &cancellables)

        // Persistent subscription so every Chromium suggestion update for the current query
        // is applied. Chromium emits multiple `OnResultChanged` callbacks per request as
        // providers respond at different speeds; the previous per-request `await` model only
        // consumed the first one, which made the on-screen suggestions diverge from
        // AutocompleteController state and caused selectSuggestion line mismatches.
        browserState.searchSuggestionChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] suggestions, originalString in
                self?.handleIncomingSuggestions(suggestions, for: originalString)
            }
            .store(in: &cancellables)

        // The page an address-bar open describes can vanish without a focus
        // change: a presented peek closing itself (page JS `window.close()`,
        // teardown) leaves its opener focused, so the container's focus
        // observer that dismisses the omnibox never fires. Dismiss here
        // instead — a submission must never fall through to the opener
        // behind the gone panel. `@Published` emits before storing, so the
        // sink judges the value it is handed.
        browserState.peekState.$peeksByOpener
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] peeksByOpener in
                guard let self, self.targetsPresentedPeek, let currentTab = self.currentTab,
                      !peeksByOpener.values.contains(where: { $0.guid == currentTab.guid }) else { return }
                AppLogInfo("omni: presented peek \(currentTab.guid) closed under the omnibox — dismissing")
                self.targetsPresentedPeek = false
                self.delegate?.omniBoxDidClear()
            }
            .store(in: &cancellables)
    }

    private func handleIncomingSuggestions(_ results: [[String: Any]], for query: String) {
        guard !routesOmniboxV2 else { return }
        applyIncomingSuggestions(results, for: query)
    }

    private func applyIncomingSuggestions(_ results: [[String: Any]], for query: String) {
        guard selectedSearchEngine == nil, !isCommandMode,
              query == Self.searchText(for: state.inputText, unified: routesOmniboxV2),
              searchCoordinator.shouldAcceptResponse(forQuery: query) else {
            logOpenTrace(stage: "response-ignored", details: "query=\(query) reason=stale")
            return
        }
        logOpenTrace(stage: "response-received", details: "query=\(query) resultCount=\(results.count)")
        suggestionsQuery = query
        handleSearchResults(results: results)
    }
    
    func beginOpenTrace(trigger: String, addressViewPresent: Bool) {
        #if DEBUG
        let session = OmniBoxTraceSession(trigger: trigger)
        openTraceSession = session
        session.log(stage: "open-trigger", details: "addressViewPresent=\(addressViewPresent)")
        #endif
    }

    func logOpenTrace(stage: String, details: String? = nil, once: Bool = false) {
        #if DEBUG
        if once {
            openTraceSession?.logOnce(stage: stage, details: details)
        } else {
            openTraceSession?.log(stage: stage, details: details)
        }
        #endif
    }

    func updateStatus(with tab: Tab?, suppressAutomaticSearch: Bool = false) {
        if browserState.groupOverviewState != nil {
            updateStatusForGroupOverview()
            return
        }
        openedFromGroupOverview = false
        guard let tab else {
            return
        }
        leaveCommandMode()
        currentTab = tab
        targetsPresentedPeek = browserState.peekState.peekTab(withId: tab.guid) != nil
        // Opening the omnibox via the address bar (sidebar or webcontent) always represents
        // the current tab as the navigation target, including NTP — typing a URL should
        // replace the blank NTP rather than spawn a new tab.
        opennedFromCurrentTab = true
        opensSubmissionInNewTab = browserState.addressBarNavigationOpensNewTab(for: tab)
        updateV2Routing()
        if tab.isNTP || tab.url == "about:blank" {
            logOpenTrace(
                stage: "prefill-current-tab",
                details: "suppressAutomaticSearch=\(suppressAutomaticSearch) urlLength=0 isBlank=true"
            )
            state.inputText = ""
            return
        }
        // A reader page stands in for its article: edit (and re-submit) the
        // article's URL rather than the extension page's.
        let rawURL = tab.url ?? ""
        let prefilledText = URLProcessor.phiBrandEnsuredUrlString(
            ReaderExtensionBridge.sourceURLString(fromReaderPageURL: rawURL) ?? rawURL)
        if suppressAutomaticSearch {
            searchCoordinator.prepareForPrefilledOpen(
                text: prefilledText,
                minInputLength: configuration.minInputLength
            )
        }
        logOpenTrace(
            stage: "prefill-current-tab",
            details: "suppressAutomaticSearch=\(suppressAutomaticSearch) urlLength=\(prefilledText.count)"
        )
        state.inputText = prefilledText
    }

    func updateStatusForGroupOverview() {
        leaveCommandMode()
        currentTab = nil
        targetsPresentedPeek = false
        opennedFromCurrentTab = false
        opensSubmissionInNewTab = false
        openedFromGroupOverview = true
        updateV2Routing()
        searchCoordinator.prepareForPrefilledOpen(
            text: "",
            minInputLength: configuration.minInputLength
        )
        state.inputText = ""
    }

    func setCurrentTab(_ tab: Tab?) {
        if browserState.groupOverviewState != nil {
            updateStatusForGroupOverview()
            return
        }
        currentTab = tab
        targetsPresentedPeek = tab.map { browserState.peekState.peekTab(withId: $0.guid) != nil } ?? false
        openedFromGroupOverview = false
        opensSubmissionInNewTab = tab.map { browserState.addressBarNavigationOpensNewTab(for: $0) } ?? false
        if tab?.isNTP == true || tab?.url == "about:blank" {
            state.inputText = ""
            opennedFromCurrentTab = true
        } else {
            opennedFromCurrentTab = tab != nil
        }
        updateV2Routing()
    }
    
    func updateInputText(_ text: String, suppressAutoComplete: Bool = false) {
        preventInlineCompletion = suppressAutoComplete
        state.inputText = text
    }
    
    func setFocused(_ focused: Bool) {
        state.isFocused = focused
    }
    
    func clickSuggestionAtIndex(_ index: Int) {
        if index >= 0, index < state.suggestions.count {
            let suggestion = state.suggestions[index]
            handleNavigationAction(for: suggestion, commandKeyPressed: isCommandKeyPressed, picked: true)
        }
    }
    
    func selectNextSuggestion() {
        canUseTemporaryText = true
        state.selectNextSuggestion()
        updateKeywordSearchHint(selectedIndex: state.selectedIndex)
    }
    
    func selectPreviousSuggestion() {
        canUseTemporaryText = true
        state.selectPreviousSuggestion()
        updateKeywordSearchHint(selectedIndex: state.selectedIndex)
    }
    
    func handleEnterPressed(commandKeyPressed: Bool = false) {
        if let engine = selectedSearchEngine {
            guard !state.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if let destination = keywordSearchDestination, destination.query == state.inputText {
                openURL(destination.url, commandKeyPressed: commandKeyPressed)
                return
            }
            guard let url = keywordSearchURLBuilder(engine.keyword, state.inputText), !url.isEmpty else {
                NSSound.beep()
                return
            }
            openURL(url, commandKeyPressed: commandKeyPressed)
            return
        }
        if isCommandMode {
            if let commandID = state.selectedSuggestion?.commandID { runCommand(commandID) }
            return
        }
        if deferV2EnterIfNeeded(for: state.selectedSuggestion, commandKeyPressed: commandKeyPressed) {
            return
        }
        if let selected = state.selectedSuggestion {
            handleNavigationAction(for: selected, commandKeyPressed: commandKeyPressed)
        } else if !state.inputText.isEmpty {
            let url = URLProcessor.processUserInput(state.inputText)
            openURL(url, commandKeyPressed: commandKeyPressed)
        }
    }

    private func canUseKeywordSearchSuggestion(_ suggestion: OmniBoxSuggestion, for input: String) -> Bool {
        guard let engine = suggestion.keywordSearchEngine,
              input.count >= configuration.minInputLength else { return false }
        // Chromium owns keyword matching. While its replacement results are pending,
        // retain only query-free hints whose literal keyword still matches this input.
        return suggestionsQuery?.trimmingCharacters(in: .whitespacesAndNewlines) == input
            || (suggestion.url.isEmpty && engine.keyword.lowercased().hasPrefix(input.lowercased()))
    }

    private func updateKeywordSearchHint(selectedIndex: Int, inputText: String? = nil) {
        let input = (inputText ?? state.inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = state.suggestions.indices.contains(selectedIndex) ? state.suggestions[selectedIndex] : nil
        let suggestion = selected.flatMap { canUseKeywordSearchSuggestion($0, for: input) ? $0 : nil }
            ?? state.suggestions.first { canUseKeywordSearchSuggestion($0, for: input) }
        let engine = suggestion?.keywordSearchEngine
        if keywordSearchHint != engine {
            keywordSearchHint = engine
        }
    }

    var canAcceptKeywordSearchWithSpace: Bool {
        let input = state.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selectedSearchEngine == nil, isSearchEngineSpaceShortcutEnabled,
              let suggestion = state.selectedSuggestion,
              suggestion.type == .searchEngine else { return false }
        return canUseKeywordSearchSuggestion(suggestion, for: input)
    }

    @discardableResult
    func acceptKeywordSearchWithSpace() -> Bool {
        guard canAcceptKeywordSearchWithSpace else { return false }
        return acceptKeywordSearch()
    }

    @discardableResult
    func acceptKeywordSearch(keyword: String? = nil) -> Bool {
        guard selectedSearchEngine == nil else { return false }
        let input = state.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let suggestion: OmniBoxSuggestion?
        if let keyword {
            suggestion = state.suggestions.first {
                $0.keywordSearchEngine?.keyword == keyword && canUseKeywordSearchSuggestion($0, for: input)
            }
        } else {
            suggestion = state.selectedSuggestion.flatMap {
                canUseKeywordSearchSuggestion($0, for: input) ? $0 : nil
            } ?? state.suggestions.first {
                $0.keywordSearchEngine == keywordSearchHint && canUseKeywordSearchSuggestion($0, for: input)
            }
        }
        guard let suggestion, let engine = suggestion.keywordSearchEngine else { return false }
        let query = suggestion.keywordSearchQuery ?? ""
        keywordSearchDestination = suggestion.url.isEmpty ? nil : (query, suggestion.url)
        browserState.stopAutoCompletion()
        searchCoordinator.reset()
        suggestionsQuery = nil
        selectedSearchEngine = engine
        keywordSearchHint = nil
        canUseTemporaryText = false
        state.clearSuggestions()
        state.inputText = query
        return true
    }

    @discardableResult
    func exitKeywordSearchIfEmpty() -> Bool {
        guard let engine = selectedSearchEngine, state.inputText.isEmpty else { return false }
        keywordSearchDestination = nil
        selectedSearchEngine = nil
        state.inputText = engine.keyword
        return true
    }
    
    /// Unavailable while a submission is a page pick rather than an action.
    @discardableResult
    func enterCommandMode() -> Bool {
        guard offersCommandMode, state.inputText.isEmpty, !showsChosenRowText else { return false }
        isCommandMode = true
        showCommands(matching: "")
        return true
    }

    @discardableResult
    func exitCommandModeIfEmpty() -> Bool {
        guard isCommandMode, state.inputText.isEmpty else { return false }
        leaveCommandMode()
        requestZeroStateIfEmpty()
        return true
    }

    private func leaveCommandMode() {
        guard isCommandMode else { return }
        isCommandMode = false
        state.clearSuggestions()
    }

    var isInMode: Bool { selectedSearchEngine != nil || isCommandMode }

    /// Leaves a search engine or command mode for the plain, empty Omnibox.
    @discardableResult
    func leaveMode() -> Bool {
        guard isInMode else { return false }
        keywordSearchDestination = nil
        selectedSearchEngine = nil
        leaveCommandMode()
        state.inputText = ""
        return true
    }

    private func showCommands(matching query: String) {
        canUseTemporaryText = false
        state.suggestions = browserState.omniboxCommands(matching: query).map {
            OmniBoxSuggestion(command: $0, shortcut: browserState.omniboxShortcut(ofCommand: $0.id))
        }
        state.selectedIndex = state.suggestions.isEmpty ? -1 : 0
    }

    private func runCommand(_ commandID: String) {
        guard browserState.scheduleOmniboxCommand(commandID) else {
            NSSound.beep()
            return
        }
        finishNavigationAction()
    }

    private func handleNavigationAction(for suggeston: OmniBoxSuggestion, commandKeyPressed: Bool = false,
                                        picked: Bool = false) {
        if let commandID = suggeston.commandID {
            runCommand(commandID)
            return
        }
        if let engine = suggeston.keywordSearchEngine, suggeston.url.isEmpty {
            let input = state.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard canUseKeywordSearchSuggestion(suggeston, for: input) else { return }
            // The bridge requires search terms; use the generated URL only to resolve the engine's site.
            guard let searchURL = keywordSearchURLBuilder(engine.keyword, input),
                  var site = URLComponents(string: searchURL),
                  site.scheme == "https" || site.scheme == "http",
                  let host = site.host, !host.isEmpty else {
                NSSound.beep()
                return
            }
            site.path = "/"
            site.query = nil
            site.fragment = nil
            guard let url = site.url else { return }
            openURL(url.absoluteString, commandKeyPressed: commandKeyPressed)
            return
        }
        AppLogDebug("omni: handleNavigationAction suggeston: \(suggeston)")
        if shouldCreateInGroupOverview {
            let url = suggeston.url.isEmpty ? URLProcessor.processUserInput(state.inputText) : suggeston.url
            openURL(url, commandKeyPressed: commandKeyPressed)
            return
        }
        if suggeston.index >= 0 {
            selectSuggestion(suggeston, commandKeyPressed: commandKeyPressed, picked: picked)
        } else if !suggeston.url.isEmpty {
            openURL(suggeston.url, switchToTab: suggeston.hasTabMatch, commandKeyPressed: commandKeyPressed)
        }
    }

    private func selectSuggestion(_ suggestion: OmniBoxSuggestion, commandKeyPressed: Bool, picked: Bool = false) {
        if let submissionURLHandler {
            let url = suggestion.url.isEmpty
                ? URLProcessor.processUserInput(state.inputText) : suggestion.url
            AppLogDebug("omni: handing off suggestion line \(suggestion.index): \(url)")
            submissionURLHandler(url)
            finishNavigationAction()
            return
        }
        // Chromium would open the match in a tab of its own; the previewed
        // split pane needs the destination instead.
        if isChoosingSplitPane {
            openURL(suggestion.url.isEmpty
                    ? URLProcessor.processUserInput(state.inputText) : suggestion.url,
                    switchToTab: suggestion.hasTabMatch,
                    commandKeyPressed: commandKeyPressed)
            return
        }
        if deferV2EnterIfNeeded(for: suggestion, commandKeyPressed: commandKeyPressed, picked: picked) {
            return
        }
        let disposition = suggestionDisposition(for: suggestion, commandKeyPressed: commandKeyPressed)
        AppLogDebug("omni: select suggestion line: \(suggestion.index), disposition: \(disposition.rawValue)")
        if disposition == .currentTab, let currentTab {
            // Chromium opens a CURRENT_TAB match in the strip-active tab. A
            // peek's tab is never strip-active (its opener stays active
            // beneath the panel), so a submission aimed at the peek would
            // load into the opener, hidden behind the panel. Navigate the
            // peeked page directly instead; the match skips Chromium's
            // shortcut learning, as any native navigation does. Decided by
            // the flag, not by the peek still being presented: a peek that
            // closed meanwhile must drop the submission (navigateCurrentTab),
            // never hand it to Chromium and so to the opener.
            if targetsPresentedPeek {
                let url = suggestion.url.isEmpty
                    ? URLProcessor.processUserInput(state.inputText) : suggestion.url
                AppLogDebug("omni: navigating presented peek \(currentTab.guid) natively: \(url)")
                navigateCurrentTab(to: url)
                finishNavigationAction()
                return
            }
            browserState.closePeekForAddressBarNavigation(openerTabId: currentTab.guid)
            browserState.closeReaderOverlayForAddressBarNavigation(originTabId: currentTab.guid)
        }
        // Chromium hands the tab this disposition spawns to the Mac side as a
        // link-foreground child of `currentTab`; on a bound row that would be
        // diverted straight into a Peek. Claim it as an address-bar tab first.
        // Splits and commands are opened by Phi, never as a new Chromium tab.
        if disposition == .newForegroundTab || disposition == .newBackgroundTab,
           !suggestion.isNativeSplit, suggestion.v2Kind != "command" {
            claimUpcomingNewTab()
        }
        if routesOmniboxV2 {
            guard let token = suggestion.v2Token, let client = v2Client else { return }
            let status = client.select(token, ordinaryIntent: Self.v2Intent(for: disposition))
            guard status == "submitted" else {
                AppLogWarn("[OmniboxV2] cannot select row: \(status)")
                NSSound.beep()
                return
            }
        } else {
            suggestionSelector(suggestion.index, disposition)
        }
        finishNavigationAction()
    }

    private static func v2Intent(for disposition: PhiOmniboxSuggestionDisposition) -> String {
        switch disposition {
        case .currentTab: return "currentTab"
        case .switchToTab: return "switchToTab"
        case .newBackgroundTab: return "newBackgroundTab"
        default: return "newForegroundTab"
        }
    }

    private func suggestionDisposition(
        for suggestion: OmniBoxSuggestion,
        commandKeyPressed: Bool
    ) -> PhiOmniboxSuggestionDisposition {
        // A pin or bookmark switches like an open tab; the client opens the
        // entity for it.
        if commandKeyPressed, suggestion.hasTabMatch || suggestion.isNativeEntity {
            return .switchToTab
        }
        // ⌘ on any other page row opens it behind the current tab, as in
        // Chrome and Safari. Commands run in place whatever the modifier.
        if commandKeyPressed, opensCommandSubmissionInBackground, suggestion.v2Kind != "command" {
            return .newBackgroundTab
        }
        if navigatesCurrentTab {
            return .currentTab
        }
        return .newForegroundTab
    }
    
    private func openURL(_ url: String, switchToTab: Bool = false, commandKeyPressed: Bool = false) {
        AppLogDebug("omni: open url: \(url)")
        if let submissionURLHandler {
            submissionURLHandler(url)
        } else if shouldCreateInGroupOverview {
            Task { @MainActor [browserState] in
                browserState.createTabInCurrentOverviewGroup(url: url)
            }
        } else if switchToTab, commandKeyPressed,
                  browserState.commitSplitPreview(pairingTabWithURL: url) {
            // Hold-⌘ on an open tab pairs that tab into the previewed split.
        } else if browserState.commitSplitPreview(url: url) {
            // The submission opens as the previewed split pane.
        } else if switchToTab {
            if commandKeyPressed {
                browserState.openTab(url)
            } else {
                browserState.createOrdinaryTab(url)
            }
        } else if commandKeyPressed, opensCommandSubmissionInBackground {
            // ⌘+Enter: a new tab behind the current one.
            claimUpcomingNewTab()
            if !routeIfSpaceRuleMatches(url, ordinaryNewTab: true) {
                browserState.createTab(url, focusAfterCreate: false)
            }
        } else if navigatesCurrentTab {
            navigateCurrentTab(to: url)
        } else {
            // A new tab: the omnibox was opened outside the address bar, this
            // Space has no tab, or the focused row is bookmark/pinned-bound.
            // Opening the URL in the current window goes via a fresh
            // WebContents, which the Space-routing throttle would route —
            // except an "ask" rule's prompt gets suppressed on redirects here.
            // Resolve the rule up front so both ask and auto-route behave like
            // the live-tab path.
            claimUpcomingNewTab()
            if !routeIfSpaceRuleMatches(url, ordinaryNewTab: true) {
                browserState.createOrdinaryTab(url)
            }
        }
        finishNavigationAction()
    }

    /// Asks Chromium whether a Space URL rule routes `url` away from this
    /// window's Space; if so, Chromium performs the hand-off (prompt / spawn /
    /// open-in-window) and this returns `true`, meaning the caller must not open
    /// the URL locally. Needed for the empty-Space paths (native NTP / no tab),
    /// whose navigation runs on a detached WebContents the throttle can't see.
    private func routeIfSpaceRuleMatches(_ url: String, ordinaryNewTab: Bool = false) -> Bool {
        guard let chromiumBridge else { return false }
        if chromiumBridge.responds(to: #selector(PhiChromiumBridgeProtocol.routeURLIfSpaceRuleMatches(_:windowId:ordinaryNewTab:))) {
            return chromiumBridge.routeURLIfSpaceRuleMatches(
                url, windowId: browserState.windowId.int64Value, ordinaryNewTab: ordinaryNewTab)
        }
        return chromiumBridge.routeURLIfSpaceRuleMatches(url, windowId: browserState.windowId.int64Value)
    }

    private func navigateCurrentTab(to url: String) {
        if targetsPresentedPeek, let currentTab,
           browserState.peekState.peekTab(withId: currentTab.guid) == nil {
            // The peek closed under the omnibox and Enter landed before the
            // dismissal sink did: the page this submission was aimed at is
            // gone, so drop it rather than navigate the opener behind the
            // vanished panel (or a dead web contents).
            AppLogInfo("omni: presented peek \(currentTab.guid) is gone — dropping the submission")
            return
        }
        if let currentTab, let wrapper = currentTab.webContentWrapper {
            browserState.closePeekForAddressBarNavigation(openerTabId: currentTab.guid)
            browserState.closeReaderOverlayForAddressBarNavigation(originTabId: currentTab.guid)
            wrapper.navigate(toURL: url)
            return
        }

        // No live web contents in this tab (native NTP / empty Space). The
        // Space-routing throttle can't attribute the detached NTP WebContents to
        // a Browser, so resolve the rule up front and hand off if it matches.
        if routeIfSpaceRuleMatches(url) {
            return
        }

        guard let currentTab, currentTab.usesNativeNTP else {
            browserState.createTab(url)
            return
        }

        guard let wrapper = chromiumBridge?.newWebContents(
            forUrl: url,
            windowId: browserState.windowId.int64Value
        ) as? (WebContentWrapper & NSObject) else {
            browserState.createTab(url)
            return
        }
        currentTab.setWebContentsWrapper(wrapper: wrapper)
    }

    private func finishNavigationAction() {
        let epoch = presentationEpoch
        opennedFromCurrentTab = false
        opensSubmissionInNewTab = false
        targetsPresentedPeek = false
        openedFromGroupOverview = false
        delegate?.omniBoxDidClear()
        
        // Leave time for the hide animation to finish before resetting state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard self.presentationEpoch == epoch else { return }
            self.keywordSearchDestination = nil
            self.selectedSearchEngine = nil
            self.isCommandMode = false
            self.keywordSearchHint = nil
            self.state.reset()
        }
    }

    private var isCommandKeyPressed: Bool {
        NSEvent.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .contains(.command)
    }
    
    func reset() {
        endV2Presentation()
        opennedFromCurrentTab = false
        opensSubmissionInNewTab = false
        targetsPresentedPeek = false
        openedFromGroupOverview = false
        searchCoordinator.reset()
        suggestionsQuery = nil
        openTraceSession = nil
        keywordSearchDestination = nil
        selectedSearchEngine = nil
        isCommandMode = false
        keywordSearchHint = nil
        state.reset()
    }
    
    func deleteSuggestion(at index: Int) {
        guard index >= 0 && index < state.suggestions.count else { return }
        let suggestion = state.suggestions[index]
        AppLogDebug("omni: delete suggestion at index: \(suggestion.index) original text:\(state.inputText)")
        if routesOmniboxV2 {
            guard let token = suggestion.v2Token else { return }
            guard let client = v2Client, client.canSelect(token) else {
                holdV2Delete(of: suggestion)
                return
            }
            let epoch = presentationEpoch
            // The V2 session publishes nothing after a query is done; query again.
            client.delete(token) { [weak self, weak client] deleted in
                guard deleted, let self, let client, self.presentationEpoch == epoch, self.v2Client === client,
                      self.suggestionsQuery != nil, let query = self.searchCoordinator.currentQuery else { return }
                client.query(text: query, preventInline: self.preventInlineCompletion)
            }
            return
        }
        // Chromium will emit a refreshed `searchSuggestionChanged` event for the same query
        // after the entry is removed; the persistent subscription in `setupBindings`
        // will pick it up.
        chromiumBridge?.deleteSuggestion(atLine: suggestion.index, windowId: browserState.windowId.int64Value)
    }
    
    // MARK: - Private Methods
    
    private func handleInputChanged(_ text: String) {
        guard selectedSearchEngine == nil else {
            state.clearSuggestions()
            return
        }
        if isCommandMode {
            showCommands(matching: text)
            return
        }
        updateKeywordSearchHint(selectedIndex: state.selectedIndex, inputText: text)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty { settleOpeningRows() }
        if trimmedText.count < configuration.minInputLength {
            searchCoordinator.reset()
            suggestionsQuery = nil
            browserState.stopAutoCompletion()
            state.clearSuggestions()
            if trimmedText.isEmpty, offersZeroState {
                requestZeroState()
            } else {
                v2Client?.stop()
            }
            return
        }

        guard searchCoordinator.shouldPerformAutomaticSearch(for: text, minInputLength: configuration.minInputLength) else {
            logOpenTrace(stage: "skip-automatic-search", details: "reason=prefill queryLength=\(trimmedText.count)")
            return
        }

        performSearch(for: text, source: .inputChange)
    }
    
    func performSearchAtonce(source: OmniBoxSearchRequestSource = .manualRefresh) {
        performSearch(for: state.inputText, source: source)
    }
    
    /// The text a search for `input` sends. The unified session gets one
    /// trailing space when the input ends in whitespace: Chromium then leaves
    /// a URL completion out of the default, so a Phi command can lead.
    static func searchText(for input: String, unified: Bool) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard unified, !trimmed.isEmpty, input.last?.isWhitespace == true else { return trimmed }
        return trimmed + " "
    }

    private func performSearch(for query: String, source: OmniBoxSearchRequestSource) {
        guard selectedSearchEngine == nil, !isCommandMode else { return }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedQuery.count >= configuration.minInputLength else {
            if trimmedQuery.isEmpty, offersZeroState {
                requestZeroState()
            } else {
                state.clearSuggestions()
            }
            return
        }

        browserState.stopAutoCompletion()

        let searchText = Self.searchText(for: query, unified: routesOmniboxV2)
        let request = searchCoordinator.beginRequest(query: searchText, source: source)
        logOpenTrace(
            stage: "request-start",
            details: "request=\(request.id) source=\(request.source.rawValue) queryLength=\(searchText.count)"
        )

        canUseTemporaryText = false
        if routesOmniboxV2 {
            if v2Client == nil { startV2Client() }
            v2Client?.query(text: searchText, preventInline: preventInlineCompletion)
        } else {
            chromiumBridge?.requestAutoCompleteSuggestions(
                forText: searchText,
                preventInlineAutoComplete: preventInlineCompletion,
                windowId: browserState.windowId.int64Value
            )
        }
        AppLogDebug("omni: requestSuggestions for text:\(searchText), inlineCompletion: \(!preventInlineCompletion)")
    }
    
    private func handleSearchResults(results: [[String: Any]]) {
        let allowsTabSwitch = !browserState.isKioskWindow && submissionURLHandler == nil && !shouldCreateInGroupOverview
        let finalSuggestions = results.map {
            OmniBoxSuggestion(chromiumDic: $0, allowsTabSwitch: allowsTabSwitch,
                              shortcutOfCommand: browserState.omniboxShortcut(ofCommand:))
        }
            .filter { !$0.isEmpty && $0.isSupportedType }

        // Preserve the user's manual selection (arrow-key navigation) across streamed
        // updates for the same query, otherwise late provider responses would yank the
        // highlight back to the default row.
        let preserveManualSelection = canUseTemporaryText && state.selectedIndex >= 0
        let defaultIndex = finalSuggestions.first?.allowedToBeDefault == true ? 0 : -1
        let newSelectedIndex: Int
        if canUseTemporaryText, let engine = state.selectedSuggestion?.keywordSearchEngine {
            newSelectedIndex = finalSuggestions.firstIndex { $0.keywordSearchEngine == engine } ?? -1
        } else if preserveManualSelection {
            // A unified row is followed by its identity, since a later pass can
            // insert or drop rows above it. If it is gone the index is kept,
            // except past the end or on a command, which only runs when it is
            // chosen.
            let rowKey = state.selectedSuggestion?.v2RowKey
            if let rowKey, let index = finalSuggestions.firstIndex(where: { $0.v2RowKey == rowKey }) {
                newSelectedIndex = index
            } else if state.selectedIndex >= finalSuggestions.count
                        || (rowKey != nil && finalSuggestions[state.selectedIndex].v2Kind == "command") {
                newSelectedIndex = defaultIndex
            } else {
                newSelectedIndex = state.selectedIndex
            }
        } else {
            newSelectedIndex = defaultIndex
        }

        let suggestionsChanged = state.suggestions != finalSuggestions
        if suggestionsChanged {
            state.suggestions = finalSuggestions
        }
        updateKeywordSearchHint(selectedIndex: newSelectedIndex)
        if suggestionsChanged || state.selectedIndex != newSelectedIndex {
            state.selectedIndex = newSelectedIndex
        }

        logOpenTrace(
            stage: "results-applied",
            details: "query=\(searchCoordinator.currentQuery ?? "") suggestionCount=\(finalSuggestions.count) selectedIndex=\(state.selectedIndex)"
        )
    }
}
