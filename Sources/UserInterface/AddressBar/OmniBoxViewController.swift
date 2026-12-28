// Copyright 2026 Phinomenon Inc.
//
// Use of this source code is governed by an Apache license that can be
// found in the LICENSE file.

import Cocoa
import Combine
import SnapKit

/// A glow that leaves the mode badge's outline, spreading as it fades out.
final class OmniBoxBadgeGlowView: NSView {
    static let animationKey = "omniBoxBadgeGlow"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.shadowOffset = .zero
        layer?.shadowOpacity = 0
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Starts from the badge's resting shadow, `radius` wide.
    func play(color: CGColor, from radius: CGFloat) {
        guard let layer, !bounds.isEmpty else { return }
        layer.shadowColor = color
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2,
                                  cornerHeight: bounds.height / 2, transform: nil)
        let spread = CABasicAnimation(keyPath: "shadowRadius")
        spread.fromValue = radius
        spread.toValue = radius + 24
        let fade = CAKeyframeAnimation(keyPath: "shadowOpacity")
        fade.values = [0, 0.8, 0]
        fade.keyTimes = [0, 0.15, 1]
        let glow = CAAnimationGroup()
        glow.animations = [spread, fade]
        glow.duration = 0.8
        glow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(glow, forKey: Self.animationKey)
    }
}

class OmniBoxViewController: NSViewController {
    private let viewModel: OmniBoxViewModel
    private var cancellables = Set<AnyCancellable>()
    
    weak var actionDelegate: OmniBoxActionDelegate?
    
    // Published property for content size changes
    @Published var contentSize: NSSize = NSSize(width: boxWidth, height: OmniBoxViewController.inputHeight)
    static let boxWidth = 680.0
    static var inputHeight: CGFloat {
        InterfaceTextSize.omnibox.rowHeight(InterfaceTextSize.Base.Height.omniboxInput)
    }
    static let maxVisibleSuggestions = 5
    static var maxSuggestionHeight: CGFloat {
        CGFloat(maxVisibleSuggestions) * OmniBoxSuggestionView.rowHeight
            + OmniBoxSuggestionView.topPadding + OmniBoxSuggestionView.bottomPadding
    }
    // MARK: - UI Components
    
    private lazy var backgroundContainer: NSView = {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = Self.cornerRadius
        view.layer?.cornerCurve = .continuous
        view.phiLayer?.borderColor = NSColor.black.withAlphaComponent(0.2).cgColor <> NSColor.white.withAlphaComponent(0.2).cgColor
        view.clipsToBounds = true
        return view
    }()
    
    private static let cornerRadius: CGFloat = 14
    private var glassView: NSView?

    /// Solid, or Liquid Glass when Tinker asks for it.
    private func updateBackground() {
        if #available(macOS 26.0, *), Tinker.glassOmnibox() {
            guard glassView == nil else { return }
            let glass = NSGlassEffectView(frame: view.bounds)
            glass.cornerRadius = Self.cornerRadius
            glass.autoresizingMask = [.width, .height]
            view.addSubview(glass, positioned: .below, relativeTo: backgroundContainer)
            glassView = glass
            backgroundContainer.phiLayer?.backgroundColor = nil
            backgroundContainer.layer?.backgroundColor = nil
            backgroundContainer.layer?.borderWidth = 0
        } else {
            glassView?.removeFromSuperview()
            glassView = nil
            backgroundContainer.phiLayer?.setBackgroundColor(.searchPanelBackground)
            backgroundContainer.layer?.borderWidth = 1
        }
    }

    private lazy var shadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = .omniboxShadow
        shadow.shadowOffset = NSSize(width: 0, height: -20)
        shadow.shadowBlurRadius = 50
        return shadow
    }()
    
    private lazy var inputeAreaContainer: NSView = {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }()
    
    private lazy var separatorView: NSView = {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.phiLayer?.setBackgroundColor(.separator)
        return view
    }()
    
    private lazy var iconImageView: NSImageView = {
        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: NSLocalizedString("addressBar.searchIcon.initialAccessibilityLabel", value: "Search", comment: "Address bar - Initial accessibility description for the search icon"))
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = NSColor.secondaryLabelColor
        return imageView
    }()
    
    private lazy var textField: OmniBoxTextField = {
        let field = OmniBoxTextField()
        field.translatesAutoresizingMaskIntoConstraints = false
        field.omniBoxDelegate = self
        return field
    }()
    
    private lazy var suggestionView: OmniBoxSuggestionView = {
        let view = OmniBoxSuggestionView()
        view.showsSwitchToTabHint = showsSwitchToTabHint
        view.translatesAutoresizingMaskIntoConstraints = false
        view.delegate = self
        view.isHidden = true
        view.wantsLayer = true
        return view
    }()

    private let searchEngineBadge = NSView()
    private let badgeGlow = OmniBoxBadgeGlowView()
    private let searchEngineLabel = NSTextField(labelWithString: "")
    private let keywordHintLabel = NSTextField(labelWithString: "")
    
    private var suggestionViewHeightConstraint: NSLayoutConstraint?
    
    private var baseHeight: CGFloat { Self.inputHeight }
    
    var openningFromCurrenTab: Bool { viewModel.opennedFromCurrentTab }
    var showsSwitchToTabHintForTesting: Bool { showsSwitchToTabHint }
    var switchToTabAddsSplitForTesting: Bool { suggestionView.switchToTabAddsSplit }
    
    private weak var browserState: BrowserState?
    private let showsSwitchToTabHint: Bool

    static let modeChangeBounceKey = "omniBoxModeChangeBounce"
    var prefersReducedMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var modeChangeBounceStart: CFTimeInterval = 0
    // MARK: - Initialization
    init(viewModel: OmniBoxViewModel, state: BrowserState?) {
        self.viewModel = viewModel
        showsSwitchToTabHint = state?.isKioskWindow != true
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    // MARK: - Lifecycle
    
    override func loadView() {
        // The box is frame-sized by its host. Give its required input-row
        // constraints room before the first attachment/layout pass.
        view = NSView(frame: NSRect(origin: .zero, size: contentSize))
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        view.clipsToBounds = true
        view.wantsLayer = true
        view.shadow = shadow
        setupViews()
        setupBindings()
        
        viewModel.delegate = actionDelegate
    }
    
    override func viewDidAppear() {
        super.viewDidAppear()
        
        if let window = view.window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidResize),
                name: NSWindow.didResizeNotification,
                object: window
            )
        }
    }
    
    override func viewDidLayout() {
        super.viewDidLayout()
        // Changing mode also resizes the box, after its bounce has started.
        if view.layer?.animation(forKey: Self.modeChangeBounceKey) != nil {
            applyModeChangeBounce()
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        viewModel.reset()
        NotificationCenter.default.removeObserver(self)
        browserState?.stopAutoCompletion()
    }
    
    // MARK: - Setup
    
    private func setupViews() {
        view.addSubview(backgroundContainer)
        
        backgroundContainer.addSubview(inputeAreaContainer)
        inputeAreaContainer.addSubview(iconImageView)
        inputeAreaContainer.addSubview(textField)
        inputeAreaContainer.addSubview(searchEngineBadge)
        searchEngineBadge.addSubview(searchEngineLabel)
        inputeAreaContainer.addSubview(keywordHintLabel)
        inputeAreaContainer.addSubview(badgeGlow, positioned: .below, relativeTo: nil)
        searchEngineBadge.wantsLayer = true
        searchEngineBadge.clipsToBounds = false
        searchEngineBadge.layer?.shadowOffset = .zero
        searchEngineBadge.layer?.shadowRadius = 7
        searchEngineBadge.layer?.shadowOpacity = 0.2
        searchEngineLabel.textColor = .white
        searchEngineLabel.lineBreakMode = .byTruncatingTail
        searchEngineLabel.maximumNumberOfLines = 1
        keywordHintLabel.textColor = .secondaryLabelColor
        keywordHintLabel.lineBreakMode = .byTruncatingTail
        searchEngineBadge.isHidden = true
        keywordHintLabel.isHidden = true
        backgroundContainer.addSubview(suggestionView)
        backgroundContainer.addSubview(separatorView)
        setupConstraints()
        updateBackground()
        applyTextSizeFonts()
        applyIconScaling()
    }

    /// The default size keeps glyphs and favicons at their natural size;
    /// larger text sizes scale the icon up with the text.
    private func applyIconScaling() {
        iconImageView.imageScaling = InterfaceTextSize.omnibox == .standard
            ? .scaleProportionallyDown : .scaleProportionallyUpOrDown
        iconImageView.snp.updateConstraints { make in
            make.width.height.equalTo(Self.iconSize)
        }
    }

    private func applyTextSizeFonts() {
        let size = InterfaceTextSize.omnibox
        searchEngineLabel.font = size.font(InterfaceTextSize.Base.Font.title, weight: .semibold)
        keywordHintLabel.font = size.font(InterfaceTextSize.Base.Font.caption)
        searchEngineBadge.layer?.cornerRadius = Self.searchEngineBadgeHeight / 2
    }

    private static var iconSize: CGFloat {
        InterfaceTextSize.omnibox.faviconSize(InterfaceTextSize.Base.Icon.favicon)
    }

    private static var searchEngineBadgeHeight: CGFloat {
        InterfaceTextSize.omnibox.rowHeight(InterfaceTextSize.Base.Height.omniboxSearchEngineBadge)
    }

    private func interfaceTextSizeDidChange() {
        applyTextSizeFonts()
        textField.applyTextSize()
        inputeAreaContainer.snp.updateConstraints { make in
            make.height.equalTo(baseHeight)
        }
        searchEngineBadge.snp.updateConstraints { make in
            make.height.equalTo(Self.searchEngineBadgeHeight)
        }
        applyIconScaling()
        let suggestions = viewModel.state.suggestions
        updateSuggestions(suggestions)
        updateSuggestionViewHeight(for: suggestions.count)
    }
    
    private func setupConstraints() {
        backgroundContainer.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        
        inputeAreaContainer.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.height.equalTo(baseHeight)
            // High, not required: the natural width sizes the freestanding
            // Cmd+L panel (which frames this view at `contentSize`), but the
            // native NTP embeds the box in surfaces narrower than 680 — a
            // splitview pane — and frames it to fit (see
            // `NewTabViewController.updateContentLayout`). There the required
            // leading/trailing pins must win and compress the box instead of
            // fighting the frame.
            make.width.equalTo(Self.boxWidth).priority(.high)
        }
        
        iconImageView.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(16)
            make.centerY.equalToSuperview()
            make.width.height.equalTo(Self.iconSize)
        }
        
        textField.snp.makeConstraints { make in
            make.leading.equalTo(iconImageView.snp.trailing).offset(8)
            make.trailing.equalToSuperview().offset(-12)
            make.centerY.equalTo(iconImageView)
        }

        searchEngineBadge.snp.makeConstraints { make in
            make.leading.equalTo(iconImageView.snp.trailing).offset(8)
            make.centerY.equalTo(iconImageView)
            make.height.equalTo(Self.searchEngineBadgeHeight)
            make.width.lessThanOrEqualTo(160)
        }
        badgeGlow.snp.makeConstraints { make in
            make.edges.equalTo(searchEngineBadge)
        }
        searchEngineLabel.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(10)
            make.centerY.equalToSuperview()
        }
        keywordHintLabel.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(12)
            make.centerY.equalTo(iconImageView)
            make.width.lessThanOrEqualTo(200)
        }
        
        suggestionView.snp.makeConstraints { make in
            make.top.equalTo(inputeAreaContainer.snp.bottom)
            make.leading.trailing.equalTo(inputeAreaContainer)
        }
        
        suggestionViewHeightConstraint = suggestionView.heightAnchor.constraint(equalToConstant: 0)
        suggestionViewHeightConstraint?.isActive = true
        
        separatorView.snp.makeConstraints { make in
            make.top.equalTo(inputeAreaContainer.snp.bottom)
            make.leading.trailing.equalToSuperview().inset(18)
            make.height.equalTo(1)
        }
    }
    
    private func setupBindings() {
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in Tinker.glassOmnibox() }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateBackground() }
            .store(in: &cancellables)
        viewModel.$selectedSearchEngine.combineLatest(viewModel.$isCommandMode).combineLatest(
            viewModel.$keywordSearchHint,
            viewModel.state.$selectedIndex.combineLatest(viewModel.state.$suggestions),
            viewModel.$isSearchEngineSpaceShortcutEnabled
        )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] scope, hint, _, _ in
                self?.updateKeywordSearchUI(engine: scope.0, isCommandMode: scope.1, hint: hint)
            }
            .store(in: &cancellables)
        viewModel.state.$inputText
            .sink { [weak self] text in
                if self?.textField.stringValue != text {
                    self?.textField.updateDisplayText(text)
                }
            }
            .store(in: &cancellables)
        
        viewModel.state.$selectedIndex
            .combineLatest(viewModel.$canUseTemporaryText.removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { [weak self] selectedIndex, canUseTemporaryText in
                self?.updateSelectIndex(selectedIndex, canUseTempString: canUseTemporaryText)
            }
            .store(in: &cancellables)
        
        viewModel.state.$suggestions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] suggestions in
                guard let self else { return }
                self.updateSuggestions(suggestions)
            }
            .store(in: &cancellables)
        
        viewModel.state.$suggestions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] suggestions in
                self?.updateSuggestionViewHeight(for: suggestions.count)
            }
            .store(in: &cancellables)
        
        NotificationCenter.default.publisher(for: InterfaceTextSize.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.interfaceTextSizeDidChange() }
            .store(in: &cancellables)

        viewModel.state.$isShowingSuggestions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isShowing in
                self?.suggestionView.isHidden = !isShowing
                if isShowing {
                    let count = self?.viewModel.state.suggestions.count ?? 0
                    self?.logOpenTrace(stage: "suggestions-visible", details: "count=\(count)", once: true)
                }
            }
            .store(in: &cancellables)
    }
    
    func requestAtonce(source: OmniBoxSearchRequestSource = .manualRefresh) {
        if viewModel.state.inputText.isEmpty {
            contentSize = { contentSize }()
        } else {
            viewModel.performSearchAtonce(source: source)
        }
    }
    
    // MARK: - Public Methods

    func prepareForPresentation() {
        viewModel.beginV2Presentation()
        viewModel.refreshSearchEngineSpaceShortcut()
        suggestionView.switchToTabAddsSplit = viewModel.isChoosingSplitPane
        updatePlaceholder()
    }

    func handleKeywordSearchSpaceKeyDown(_ event: NSEvent) -> Bool {
        guard event.keyCode == 49, event.characters == " ",
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let window = textField.window, event.window === window,
              let editor = textField.textFiled.currentEditor() as? NSTextView,
              window.firstResponder === editor,
              !editor.hasMarkedText(),
              editor.selectedRange.length == 0,
              editor.selectedRange.location == (editor.string as NSString).length,
              viewModel.acceptKeywordSearchWithSpace() else { return false }
        textField.updateDisplayText(viewModel.state.inputText)
        textField.selectToEnd()
        playModeChangeBounce()
        return true
    }
    
    /// Whether Escape belongs to the field: in a search engine or command mode
    /// it leaves the mode there, after the input method, before it may close
    /// the box.
    var fieldTakesEscape: Bool {
        viewModel.isInMode && textField.textFiled.currentEditor() != nil
    }

    var isComposingText: Bool {
        (textField.textFiled.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    /// Routes submissions to `handler` instead of this window (see
    /// `OmniBoxViewModel.submissionURLHandler`); nil restores normal opens.
    /// A handed-off submission never switches to an open tab, so the hint
    /// that promises it is hidden meanwhile.
    func setSubmissionURLHandler(_ handler: ((String) -> Void)?) {
        viewModel.submissionURLHandler = handler
        updatePlaceholder()
        suggestionView.showsSwitchToTabHint = showsSwitchToTabHint && handler == nil
    }

    var isHandingOffSubmissions: Bool { viewModel.submissionURLHandler != nil }
    var showsSwitchToTabHintInSuggestionsForTesting: Bool { suggestionView.showsSwitchToTabHint }

    func setActionDelegate(_ delegate: OmniBoxActionDelegate) {
        self.actionDelegate = delegate
        viewModel.delegate = delegate
    }
    
    func focusTextField() {
        view.layoutSubtreeIfNeeded()
        view.window?.makeFirstResponder(textField)
    }
    
    func reset() {
        viewModel.reset()
    }

    func endV2Presentation() {
        viewModel.endV2Presentation()
    }

    var awaitsOpeningRows: Bool { viewModel.awaitsOpeningRows }
    var awaitsOpeningRowsPublisher: AnyPublisher<Bool, Never> {
        viewModel.$awaitsOpeningRows.eraseToAnyPublisher()
    }

    func updateStatus(with tab: Tab) {
        viewModel.updateStatus(with: tab)
    }

    func updateStatusForGroupOverview() {
        viewModel.updateStatusForGroupOverview()
    }

    func setCurrentTabForNavigation(_ tab: Tab?) {
        viewModel.setCurrentTab(tab)
    }

    func beginOpenTrace(trigger: String, addressViewPresent: Bool) {
        viewModel.beginOpenTrace(trigger: trigger, addressViewPresent: addressViewPresent)
    }

    func logOpenTrace(stage: String, details: String? = nil, once: Bool = false) {
        viewModel.logOpenTrace(stage: stage, details: details, once: once)
    }

    func updateStatus(with tab: Tab, suppressAutomaticSearch: Bool) {
        viewModel.updateStatus(with: tab, suppressAutomaticSearch: suppressAutomaticSearch)
    }

    func confirmSelection(commandKeyPressed: Bool = false) {
        viewModel.handleEnterPressed(commandKeyPressed: commandKeyPressed)
    }
    
    // MARK: - Private Methods

    private func updatePlaceholder() {
        textField.updateSearchPlaceholder(engineName: viewModel.selectedSearchEngine?.name,
                                          isChoosingSplitPane: viewModel.isChoosingSplitPane,
                                          isCommandMode: viewModel.isCommandMode,
                                          offersCommandMode: viewModel.offersCommandMode)
    }

    private func updateKeywordSearchUI(engine: OmniBoxKeywordSearchEngine?, isCommandMode: Bool,
                                       hint: OmniBoxKeywordSearchEngine?) {
        updatePlaceholder()
        let wasBadgeHidden = searchEngineBadge.isHidden
        if engine != nil {
            iconImageView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        }
        searchEngineLabel.stringValue = isCommandMode
            ? NSLocalizedString("addressBar.commandMode.badge", value: "Commands", comment: "Address bar - Badge before the input in command mode, which lists only Phi commands")
            : engine?.name ?? ""
        let accent = engine?.accentColor ?? .themeColor
        searchEngineBadge.phiLayer?.setBackgroundColor(accent)
        searchEngineBadge.phiLayer?.shadowColor = accent.cgColorMapperOptional
        searchEngineBadge.isHidden = engine == nil && !isCommandMode
        keywordHintLabel.stringValue = hint.map {
            if viewModel.canAcceptKeywordSearchWithSpace {
                return String(format: NSLocalizedString("addressBar.keywordSearch.tabOrSpaceHint", value: "Tab or Space to search %@", comment: "Address bar - Hint shown when Tab or Space can select the highlighted search engine; %@ is the engine name"), $0.name)
            }
            return String(format: NSLocalizedString("addressBar.keywordSearch.tabHint", value: "Tab to search %@", comment: "Address bar - Hint to press Tab to search with the named search engine"), $0.name)
        } ?? ""
        keywordHintLabel.isHidden = hint == nil || engine != nil
        textField.snp.remakeConstraints { make in
            make.leading.equalTo(searchEngineBadge.isHidden ? iconImageView.snp.trailing : searchEngineBadge.snp.trailing).offset(8)
            if !keywordHintLabel.isHidden {
                make.trailing.equalTo(keywordHintLabel.snp.leading).offset(-8)
            } else {
                make.trailing.equalToSuperview().inset(12)
            }
            make.centerY.equalTo(iconImageView)
        }
        if wasBadgeHidden, !searchEngineBadge.isHidden, !prefersReducedMotion() {
            inputeAreaContainer.layoutSubtreeIfNeeded()
            badgeGlow.play(color: accent.resolve(in: view).cgColor,
                           from: searchEngineBadge.layer?.shadowRadius ?? 0)
        }
    }

    /// Answers the key that enters or leaves a search engine or command mode.
    private func playModeChangeBounce() {
        guard !prefersReducedMotion() else { return }
        modeChangeBounceStart = CACurrentMediaTime()
        applyModeChangeBounce()
    }

    /// Arc's command bar bounce: a spring toward 0.95 (damping ratio 0.9,
    /// response 0.7 s) cut off after 0.1 s and played back, so the whole box
    /// dips about 1% and is back within 0.2 s.
    private func applyModeChangeBounce() {
        guard let layer = view.layer else { return }
        let targetScale: CGFloat = 0.95
        let response = 0.7, dampingRatio = 0.9
        // AppKit does not anchor backing layers at their center, so the
        // target carries the shift that keeps the box's center in place.
        let center = CGPoint(x: (0.5 - layer.anchorPoint.x) * view.bounds.width,
                             y: (0.5 - layer.anchorPoint.y) * view.bounds.height)
        let target = CATransform3DScale(
            CATransform3DMakeTranslation(center.x * (1 - targetScale), center.y * (1 - targetScale), 0),
            targetScale, targetScale, 1)
        let bounce = CASpringAnimation(keyPath: "transform")
        bounce.stiffness = pow(2 * .pi / response, 2)
        bounce.damping = 4 * .pi * dampingRatio / response
        bounce.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        bounce.toValue = NSValue(caTransform3D: target)
        bounce.duration = 0.1
        bounce.autoreverses = true
        bounce.beginTime = layer.convertTime(modeChangeBounceStart, from: nil)
        layer.add(bounce, forKey: Self.modeChangeBounceKey)
    }
    
    private func updateSuggestions(_ suggestions: [OmniBoxSuggestion]) {
        suggestionView.updateSuggestions(suggestions, selectedIndex: viewModel.state.selectedIndex, dataSourceChanged: true)
    }
    
    private func updateSelectIndex(_ selectedIndex: Int, canUseTempString: Bool = false) {
        guard viewModel.selectedSearchEngine == nil else { return }
        let suggestions = viewModel.state.suggestions
        suggestionView.updateSuggestions(suggestions, selectedIndex: selectedIndex, dataSourceChanged: false)
        if selectedIndex >= 0, selectedIndex < suggestions.count {
            let suggestion = suggestions[selectedIndex]
            AppLogDebug("Auto-completed: \(suggestion)")
            var canUseTempString = canUseTempString
            if selectedIndex == 0, suggestion.allowedToBeDefault {
                canUseTempString = false
            }
            textField.updateSelection(inlineCompletString: suggestion.inlineCompletionString,
                                      fillString: suggestion.fillIntoEdit,
                                      canUseTempString: canUseTempString,
                                      inlineCompletionEnabled: !viewModel.preventInlineCompletion && viewModel.keywordSearchHint == nil)
            
            OmniSuggestionIconProvier.updateImage(for: iconImageView,
                                                  with: suggestion,
                                                  defaultImage:  NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: NSLocalizedString("addressBar.searchIcon.suggestionFallbackAccessibilityLabel", value: "Search", comment: "Address bar - Accessibility description for the fallback search icon shown with suggestions")))
        } else {
            iconImageView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        }
    }
    
    @objc private func windowDidResize() {
        suggestionView.needsUpdateConstraints = true
    }
    
    // MARK: - Dynamic Height Management
    
    private func updateSuggestionViewHeight(for suggestionCount: Int) {
        let newHeight = calculateSuggestionViewHeight(for: suggestionCount)
        
        suggestionViewHeightConstraint?.constant = newHeight
        
        notifyContentSizeChange()
    }
    
    private func calculateSuggestionViewHeight(for suggestionCount: Int) -> CGFloat {
        if suggestionCount == 0 {
            return 0
        } else if suggestionCount <= Self.maxVisibleSuggestions {
            return CGFloat(suggestionCount) * OmniBoxSuggestionView.rowHeight + OmniBoxSuggestionView.topPadding + OmniBoxSuggestionView.bottomPadding
        } else {
            return Self.maxSuggestionHeight
        }
    }
    
    private func notifyContentSizeChange() {
        let totalHeight = baseHeight + (suggestionViewHeightConstraint?.constant ?? 0)
        let newContentSize = NSSize(width: Self.boxWidth, height: totalHeight)
        
        if contentSize != newContentSize {
            contentSize = newContentSize
        }
    }
    
    func getContentSize() -> NSSize {
        let totalHeight = baseHeight + (suggestionViewHeightConstraint?.constant ?? 0) + 1
        return NSSize(width: Self.boxWidth, height: totalHeight)
    }
}

// MARK: - OmniBoxTextFieldDelegate

extension OmniBoxViewController: OmniBoxTextFieldDelegate {
    func omniBoxTextFieldDidReceiveTabEvent(_ textField: OmniBoxTextField) {
        if viewModel.isCommandMode { return }
        if !viewModel.enterCommandMode() {
            guard viewModel.acceptKeywordSearch() else { return }
            textField.updateDisplayText(viewModel.state.inputText)
            textField.selectToEnd()
        }
        playModeChangeBounce()
    }

    func omniBoxTextFieldDidReceiveEmptyBackspaceEvent(_ textField: OmniBoxTextField) -> Bool {
        if !viewModel.exitCommandModeIfEmpty() {
            guard viewModel.exitKeywordSearchIfEmpty() else { return false }
            textField.updateDisplayText(viewModel.state.inputText)
            textField.selectToEnd()
        }
        playModeChangeBounce()
        return true
    }

    func omniBoxTextFieldDidReceiveEscapeEvent(_ textField: OmniBoxTextField) -> Bool {
        guard viewModel.leaveMode() else { return false }
        playModeChangeBounce()
        return true
    }

    func omniBoxTextFieldDidReceiveMoveDownEvent(_ textField: OmniBoxTextField) -> Bool {
        viewModel.selectNextSuggestion()
        return true
    }
    
    func omniBoxTextFieldDidReceiveMoveUpEvent(_ textField: OmniBoxTextField) -> Bool {
        viewModel.selectPreviousSuggestion()
        return true
    }
    
    func omniBoxTextFieldDidReceiveEnterEvent(_ textField: OmniBoxTextField, commandKeyPressed: Bool) -> Bool {
        viewModel.handleEnterPressed(commandKeyPressed: commandKeyPressed)
        return true
    }
    
    
    func omniBoxTextFieldDidChange(_ textField: OmniBoxTextField, suppressAutoComplete: Bool) {
        viewModel.updateInputText(textField.stringValue, suppressAutoComplete: suppressAutoComplete)
    }
    
    func omniBoxTextFieldDidBeginEditing(_ textField: OmniBoxTextField) {
        viewModel.setFocused(true)
    }
    
    func omniBoxTextFieldDidEndEditing(_ textField: OmniBoxTextField) {
        viewModel.setFocused(false)
    }
}

// MARK: - OmniBoxSuggestionViewDelegate

extension OmniBoxViewController: OmniBoxSuggestionViewDelegate {
    func suggestionView(_ suggestionView: OmniBoxSuggestionView, didClickSuggestion suggestion: OmniBoxSuggestion, at index: Int) {
        viewModel.clickSuggestionAtIndex(index)
    }
    
    func suggestionView(_ suggestionView: OmniBoxSuggestionView, didDeleteSuggestion suggestion: OmniBoxSuggestion, at index: Int) {
        viewModel.deleteSuggestion(at: index)
    }
}
